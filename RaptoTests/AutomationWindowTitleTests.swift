import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import Rapto

@MainActor
@Suite("Window titles for automation")
struct AutomationWindowTitleTests {
    private func entry(_ id: CGWindowID, pid: pid_t = .max, title: String = "Editor Helper") -> WindowSwitcherEntry {
        WindowSwitcherEntry(
            window: SpaceBarWindowRef(windowID: id, pid: pid, title: title, ownerName: "Editor Helper"),
            appName: "Editor", spaceID: 2, displayID: "external", desktopNumber: 2,
            isFullScreen: false, isOnCurrentDesktop: false, displayName: "Display"
        )
    }

    @Test("Only missing titles are requested, grouped by owner, with exact IDs and stable order")
    func matching() async {
        let resolver = AutomationWindowTitles(canRead: { true }) { ids, pid, _, record in
            #expect(!Thread.isMainThread)
            if pid == 101 {
                #expect(ids == [11, 12])
                record(11, "First")
                record(12, "Second")
                record(13, "Stale")
                record(14, "Wrong owner")
                return
            }
            #expect(pid == 102 && ids == [14])
        }
        let entries = [
            entry(12, pid: 101, title: ""), entry(13, pid: 101, title: "Listed"),
            entry(14, pid: 102), entry(11, pid: 101)
        ]
        let result = await resolver.resolve(entries)
        #expect(result.map(\.id) == [12, 13, 14, 11])
        #expect(result.map(\.title) == ["Second", "Listed", "Editor", "First"])
    }

    @Test("Cache entries cannot cross processes, replace a listed title, or survive loss of access")
    func cacheScope() async {
        let calls = Mutex(0)
        var allowed = true
        // The full suite can occupy the main actor longer than the production cache lifetime.
        let resolver = AutomationWindowTitles(canRead: { allowed }, cacheLifetime: .seconds(30)) { _, pid, _, record in
            calls.withLock { $0 += 1 }
            record(11, "Document \(pid)")
        }
        let original = [entry(11, pid: 101)]
        let first = await resolver.resolve(original)
        let cached = await resolver.resolve(original)
        #expect(first.first?.title == "Document 101" && cached.first?.title == "Document 101")
        #expect(calls.withLock { $0 } == 1)
        let otherApp = await resolver.resolve([entry(11, pid: 102)])
        #expect(otherApp.first?.title == "Document 102")
        let listed = await resolver.resolve([entry(11, pid: 102, title: "New tab")])
        #expect(listed.first?.title == "New tab")
        _ = await resolver.resolve(original)
        allowed = false
        let denied = await resolver.resolve(original)
        #expect(denied.first?.title == "Editor")
        #expect(calls.withLock { $0 } == 3)
    }

    @Test("Only authorized apps are queried and a cached title disappears when its app loses access")
    func selectiveAccess() async {
        let calls = Mutex<[pid_t]>([])
        var allowed: pid_t = 101
        let resolver = AutomationWindowTitles(
            canReadApp: { $0 == allowed }, canRead: { true }, cacheLifetime: .seconds(30)
        ) { ids, pid, _, record in
            calls.withLock { $0.append(pid) }
            for id in ids { record(id, "Document \(pid)") }
        }
        let entries = [entry(11, pid: 101), entry(12, pid: 102)]
        let first = await resolver.resolve(entries)
        #expect(first.map(\.title) == ["Document 101", "Editor"])
        allowed = 102
        let second = await resolver.resolve(entries)
        #expect(second.map(\.title) == ["Editor", "Document 102"])
        #expect(calls.withLock { $0 } == [101, 102])
    }

    @Test("A permission change during lookup discards only the affected app's titles")
    func selectiveRevocationDuringRead() async {
        var checked = false
        let resolver = AutomationWindowTitles(canReadApp: { pid in
            if pid == 101 { return true }
            defer { checked = true }
            return !checked
        }, canRead: { true }) { ids, pid, _, record in
            for id in ids { record(id, "Document \(pid)") }
        }
        let result = await resolver.resolve([entry(11, pid: 101), entry(12, pid: 102)])
        #expect(result.map(\.title) == ["Document 101", "Editor"])
    }

    @Test("Losing access while reading titles discards the reply")
    func revokedDuringRead() async {
        var checks = 0
        let resolver = AutomationWindowTitles(canRead: {
            checks += 1
            return checks == 1
        }) { _, _, _, record in
            record(11, "Document")
        }
        let result = await resolver.resolve([entry(11)])
        #expect(result.first?.title == "Editor")
    }

    @Test("A slow window cannot hold the reply or discard other titles from the same app")
    func partialReply() async {
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        let resolver = AutomationWindowTitles(canRead: { true }) { _, pid, _, record in
            if pid == 101 {
                record(13, "Same app")
                _ = unblock.wait(timeout: .now() + 3)
                record(11, "Late")
            } else {
                record(12, "Ready")
            }
        }
        let result = await resolver.resolve([entry(11, pid: 101), entry(12, pid: 102), entry(13, pid: 101)])
        #expect(result.map(\.title) == ["Editor", "Ready", "Same app"])
    }

    @Test("Concurrent requests share the same lookup")
    func concurrentRequests() async {
        let calls = Mutex(0)
        let resolver = AutomationWindowTitles(canRead: { true }, cacheLifetime: .seconds(30)) { _, _, _, record in
            calls.withLock { $0 += 1 }
            record(11, "Document")
        }
        let entries = [entry(11)]
        async let first = resolver.resolve(entries)
        async let second = resolver.resolve(entries)
        let results = await [first, second]
        #expect(results.compactMap { $0.first?.title } == ["Document", "Document"])
        #expect(calls.withLock { $0 } == 1)
    }

    @Test("Cached titles expire after a tab change")
    func refresh() async throws {
        let tab = Mutex("First")
        let resolver = AutomationWindowTitles(canRead: { true }) { _, _, _, record in
            record(11, tab.withLock { $0 })
        }
        let entries = [entry(11)]
        let original = await resolver.resolve(entries)
        #expect(original.first?.title == "First")
        tab.withLock { $0 = "Second" }
        try await Task.sleep(for: .milliseconds(600))
        let refreshed = await resolver.resolve(entries)
        #expect(refreshed.first?.title == "Second")
    }

    #if !RAPTO_HEADLESS_TESTS
    @Test("An unknown title never duplicates the app name or exposes its process name")
    func fallback() async {
        let state = AppState(startServices: false)
        state.automationWindowTitles = AutomationWindowTitles(canRead: { false })
        state.spaceBarController.switcherWindowsProvider = { [entry(11), entry(12, title: "")] }
        let text = await RaptoCommandExecutor.handleCLI(arguments: ["windows"], appState: state)
        #expect(text.stdout == "  11\tDesktop 2 [Display]\tEditor\n  12\tDesktop 2 [Display]\tEditor\n")
    }

    @Test("AppleScript and both CLI formats use the same titles, including while paused")
    func scriptingAndCLI() async throws {
        let state = AppState(startServices: false)
        state.isPaused = true
        state.automationWindowTitles = AutomationWindowTitles(canRead: { true }) { _, _, _, record in
            record(11, "Plan\nPart\tA")
            record(12, "")
        }
        var snapshots = 0
        state.spaceBarController.switcherWindowsProvider = {
            snapshots += 1
            return [entry(11), entry(12)]
        }
        let script = await Scripting.windowsJSON(in: state)
        let rows = try #require(JSONSerialization.jsonObject(with: Data(script.utf8)) as? [[String: Any]])
        #expect(rows.compactMap { $0["title"] as? String } == ["Plan\nPart\tA", "Editor"])
        #expect(rows.compactMap { $0["id"] as? Int } == [11, 12])
        #expect(rows.first?["display"] as? String == "Display")
        #expect(rows.first?["desktop"] as? Int == 2)
        #expect(rows.first?["isCurrentDesktop"] as? Bool == false)
        #expect(rows.first?["isFullScreen"] as? Bool == false)
        let json = await RaptoCommandExecutor.handleCLI(arguments: ["windows", "--json"], appState: state)
        let cliRows = try #require(JSONSerialization.jsonObject(with: Data(json.stdout.utf8)) as? NSArray)
        #expect(cliRows.isEqual(to: rows))
        let text = await RaptoCommandExecutor.handleCLI(arguments: ["windows"], appState: state)
        #expect(text.stdout == "  11\tDesktop 2 [Display]\tEditor — Plan Part A\n  12\tDesktop 2 [Display]\tEditor\n")
        #expect(snapshots == 3)
    }

    @Test("The local control server waits for the asynchronous window list")
    func controlServer() async throws {
        let state = AppState(startServices: false)
        state.spaceBarController.switcherWindowsProvider = { [entry(11)] }
        state.automationWindowTitles = AutomationWindowTitles(canRead: { true }) { _, _, _, record in
            record(11, "Draft")
        }
        let path = "/tmp/rapto-test-\(UUID().uuidString).sock"
        let server = RaptoControlServer(socketPath: path) { request in
            await RaptoCommandExecutor.handleCLI(arguments: request.argv, appState: state)
        }
        try #require(server.start())
        defer { server.stop() }
        let response = await Task.detached {
            RaptoControlClient.send(arguments: ["windows"], to: .explicitSocket(path))
        }.value
        #expect(response == .success("  11\tDesktop 2 [Display]\tEditor — Draft\n"))
    }
    #endif
}
