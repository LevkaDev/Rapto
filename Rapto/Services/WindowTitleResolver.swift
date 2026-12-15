//
//  WindowTitleResolver.swift
//  Rapto
//
//  Reads window titles through Accessibility. The window list only carries
//  titles when Screen Recording is allowed, which Rapto does not require.
//

import ApplicationServices
import Foundation

@_silgen_name("_AXUIElementGetWindow")
private nonisolated func WindowTitleAXGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("_AXUIElementCreateWithRemoteToken")
private nonisolated func WindowTitleAXCreateWithRemoteToken(_ token: CFData) -> Unmanaged<AXUIElement>?

enum WindowTitleResolver {

    /// An app that does not answer in this time is skipped.
    private nonisolated static let messagingTimeout: Float = 0.25
    /// How long to look for the windows of one app that are on other desktops.
    private nonisolated static let otherDesktopsBudget: TimeInterval = 0.15
    private nonisolated static let remoteElementLimit: UInt64 = 1000

    /// Recheck each owner once when reusing a cache or publishing an asynchronous reply.
    static func accessibleTitles(
        _ titles: [CGWindowID: String], for entries: [WindowSwitcherEntry]
    ) -> [CGWindowID: String] {
        guard !titles.isEmpty else { return [:] }
        var access: [pid_t: Bool] = [:]
        var result: [CGWindowID: String] = [:]
        for entry in entries where entry.lacksListedTitle {
            guard let title = titles[entry.id] else { continue }
            let pid = entry.window.pid
            if access[pid] == nil { access[pid] = WindowAccess.canControl(pid: pid) }
            if access[pid] == true { result[entry.id] = title }
        }
        return result
    }

    /// Titles of the given windows, grouped by the app that owns them. Apps are
    /// asked in parallel. Safe to call off the main thread.
    nonisolated static func titles(for windowsByPID: [pid_t: Set<CGWindowID>]) -> [CGWindowID: String] {
        let requests = Array(windowsByPID)
        guard !requests.isEmpty else { return [:] }
        let lock = NSLock()
        var result: [CGWindowID: String] = [:]
        DispatchQueue.concurrentPerform(iterations: requests.count) { index in
            let found = titles(for: requests[index].value, pid: requests[index].key)
            lock.lock()
            result.merge(found) { _, new in new }
            lock.unlock()
        }
        return result
    }

    nonisolated static func titles(for windowIDs: Set<CGWindowID>, pid: pid_t) -> [CGWindowID: String] {
        var result: [CGWindowID: String] = [:]
        readTitles(for: windowIDs, pid: pid, deadline: nil) { result[$0] = $1 }
        return result
    }

    /// Deliver each title as it arrives, before checking potentially slow windows on other desktops.
    nonisolated static func readTitles(
        for windowIDs: Set<CGWindowID>, pid: pid_t, deadline: DispatchTime?,
        record: (CGWindowID, String) -> Void
    ) {
        var missing = windowIDs
        guard WindowAccess.canControl(pid: pid), AppResponsiveness.isResponding(pid) else { return }
        let application = AXUIElementCreateApplication(pid)
        guard setTimeout(application, deadline: deadline) else { return }

        var windowsRef: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windowsRef)
        if error == .cannotComplete || error == .apiDisabled { return }
        for window in windowsRef as? [AXUIElement] ?? [] {
            guard !missing.isEmpty else { return }
            if let deadline, !setTimeout(window, deadline: deadline) { return }
            readTitle(window, missing: &missing, record: record)
        }
        guard !missing.isEmpty else { return }

        // The app only lists its windows on the current desktop. The rest are
        // reached by their element ids, which apps hand out from zero upwards.
        var token = Data(count: 20)
        token.replaceSubrange(0..<4, with: withUnsafeBytes(of: pid) { Data($0) })
        token.replaceSubrange(8..<12, with: withUnsafeBytes(of: Int32(0x636f_636f)) { Data($0) })
        let searchLimit = DispatchTime.now() + otherDesktopsBudget
        let limit = min(deadline ?? searchLimit, searchLimit)
        for elementID in 0..<remoteElementLimit {
            if missing.isEmpty || .now() >= limit { break }
            token.replaceSubrange(12..<20, with: withUnsafeBytes(of: elementID) { Data($0) })
            guard let element = WindowTitleAXCreateWithRemoteToken(token as CFData)?.takeRetainedValue() else { continue }
            guard setTimeout(element, deadline: deadline) else { break }
            readTitle(element, missing: &missing, record: record)
        }
    }

    private nonisolated static func setTimeout(_ element: AXUIElement, deadline: DispatchTime?) -> Bool {
        var timeout = messagingTimeout
        if let deadline {
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline.uptimeNanoseconds > now else { return false }
            timeout = min(timeout, Float(deadline.uptimeNanoseconds - now) / 1_000_000_000)
        }
        AXUIElementSetMessagingTimeout(element, timeout)
        return true
    }

    private nonisolated static func readTitle(
        _ element: AXUIElement, missing: inout Set<CGWindowID>, record: (CGWindowID, String) -> Void
    ) {
        var windowID: CGWindowID = 0
        guard WindowTitleAXGetWindow(element, &windowID) == .success, missing.contains(windowID) else { return }
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
              roleRef as? String == kAXWindowRole as String else { return }
        missing.remove(windowID)
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success,
              let title = (titleRef as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return }
        record(windowID, title)
    }
}
