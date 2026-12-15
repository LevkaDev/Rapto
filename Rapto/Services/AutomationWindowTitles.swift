import ApplicationServices
import Foundation

/// Raycast and the CLI need a single reply. A slow window must not hold up the
/// main thread or hide titles already returned by other windows of the same app.
@MainActor
final class AutomationWindowTitles {
    typealias RecordTitle = @Sendable (CGWindowID, String) -> Void
    typealias Lookup = @Sendable (Set<CGWindowID>, pid_t, DispatchTime, @escaping RecordTitle) -> Void

    private final class Batch {
        let windows: [pid_t: Set<CGWindowID>]
        let deadline = DispatchTime.now() + .milliseconds(200)
        let expires: DispatchTime
        let done = DispatchGroup()
        var titles: [pid_t: [CGWindowID: String]] = [:]

        init(_ windows: [pid_t: Set<CGWindowID>], lifetime: DispatchTimeInterval) {
            self.windows = windows
            expires = .now() + lifetime
        }

        func waitForTitles() async {
            await withCheckedContinuation { continuation in
                // Both paths run on the main queue. Reply once, even if an
                // Accessibility call is still in progress at the deadline.
                var reply: CheckedContinuation<Void, Never>? = continuation
                let finish: @MainActor @Sendable () -> Void = {
                    reply?.resume()
                    reply = nil
                }
                done.notify(queue: .main) { finish() }
                DispatchQueue.main.asyncAfter(deadline: deadline) { finish() }
            }
        }
    }

    private let canRead: () -> Bool
    private let canReadApp: (pid_t) -> Bool
    private let cacheLifetime: DispatchTimeInterval
    private let lookup: Lookup
    private var cached: Batch?

    init(
        canReadApp: @escaping (pid_t) -> Bool = { WindowAccess.canControl(pid: $0) },
        canRead: @escaping () -> Bool = { AXIsProcessTrusted() },
        cacheLifetime: DispatchTimeInterval = .milliseconds(500),
        lookup: @escaping Lookup = { WindowTitleResolver.readTitles(for: $0, pid: $1, deadline: $2, record: $3) }
    ) {
        self.canRead = canRead
        self.canReadApp = canReadApp
        self.cacheLifetime = cacheLifetime
        self.lookup = lookup
    }

    func resolve(_ entries: [WindowSwitcherEntry]) async -> [WindowSwitcherEntry] {
        var windows: [pid_t: Set<CGWindowID>] = [:]
        var result = entries
        for (index, entry) in entries.enumerated() where entry.lacksListedTitle {
            windows[entry.window.pid, default: []].insert(entry.id)
            // The process name in the window list can differ from the localized app name.
            result[index].resolvedTitle = entry.appName
        }
        guard !windows.isEmpty, canRead() else {
            cached = nil
            return result
        }

        let readable = windows.filter { canReadApp($0.key) }
        guard !readable.isEmpty else {
            cached = nil
            return result
        }
        let batch = readTitles(readable)
        await batch.waitForTitles()
        guard canRead() else {
            cached = nil
            return result
        }
        // Per-app grants can change while another app is still answering.
        let allowed = Set(readable.keys.filter(canReadApp))
        if allowed.count != readable.count, cached === batch { cached = nil }
        for (index, entry) in entries.enumerated() where entry.lacksListedTitle {
            if allowed.contains(entry.window.pid), let title = batch.titles[entry.window.pid]?[entry.id], !title.isEmpty {
                result[index].resolvedTitle = title
            }
        }
        return result
    }

    private func readTitles(_ windows: [pid_t: Set<CGWindowID>]) -> Batch {
        if let cached, cached.windows == windows, .now() < cached.expires { return cached }
        let batch = Batch(windows, lifetime: cacheLifetime)
        cached = batch
        for (pid, ids) in windows {
            batch.done.enter()
            DispatchQueue.global(qos: .userInitiated).async { [lookup, deadline = batch.deadline] in
                lookup(ids, pid, deadline) { id, title in
                    DispatchQueue.main.async { batch.titles[pid, default: [:]][id] = title }
                }
                DispatchQueue.main.async { batch.done.leave() }
            }
        }
        // Share overlapping requests, but don't retain document names after the burst.
        DispatchQueue.main.asyncAfter(deadline: batch.expires) { [weak self, weak batch] in
            if self?.cached === batch { self?.cached = nil }
        }
        return batch
    }
}
