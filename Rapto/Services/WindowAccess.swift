import AppKit
import ApplicationServices
import Darwin

/// Window control is independent of permission to capture screen contents.
nonisolated enum WindowAccessScope: Equatable, Sendable {
    case denied, limited, full

    var title: String {
        switch self {
        case .denied: "No access"
        case .limited: "Selected apps"
        case .full: "All apps"
        }
    }

    var explanation: String {
        switch self {
        case .denied: "Open System Settings → Privacy & Security → System & App Protection Override. For full functionality, add Rapto and select “Override System Protections”. This gives Rapto full control of your Mac."
        case .limited: "Rapto can arrange windows only in apps you allow. It can’t switch desktops."
        case .full: "Rapto can manage windows in all apps."
        }
    }

    var settingsMenuTitle: String {
        WindowAccess.usesScopedPermissions
            ? "Window Control — \(title)…"
            : "Accessibility Is Turned Off — Open System Settings…"
    }

    var doctorStatus: String {
        switch self {
        case .denied: "error"
        case .limited: "warn"
        case .full: "ok"
        }
    }
}

/// Keep reading the current decision. A temporary grant can expire while the
/// general trust flag and the set of running apps both stay the same.
nonisolated struct WindowAccessProbe: Sendable {
    let trusted: @Sendable () -> Bool
    let allTarget: String?
    let query: @Sendable (_ target: String, _ prompt: Bool) -> Bool

    var scope: WindowAccessScope {
        guard trusted() else { return .denied }
        guard let allTarget else { return .full }
        return query(allTarget, false) ? .full : .limited
    }

    func canControl(_ identifier: String?, request: Bool = false) -> Bool {
        guard let allTarget else { return trusted() }
        guard let identifier, !identifier.isEmpty, identifier != allTarget else {
            // Helpers without a bundle identifier cannot be requested individually.
            return query(allTarget, false)
        }
        if query(identifier, false) { return true }
        // Ask First and an app outside the list both return false. Only a
        // deliberate user action may request that particular app, never all apps.
        guard request, trusted() else { return false }
        return query(identifier, true)
    }
}

nonisolated struct DesktopDragAccess {
    let scope: WindowAccessScope
    let targetAllowed: Bool

    var denialReason: String? {
        // Even a stay-on-desktop drag needs a system shortcut to carry the window.
        guard scope == .full else { return scope.explanation }
        guard targetAllowed else {
            return "Rapto can’t control this window. Check System & App Protection Override."
        }
        return nil
    }

    // A cached grab point by itself is insufficient if the system-wide event
    // check disagrees with full window control. Verify this press actually worked.
    func canCarry(observedMovement: Bool, eventPreflight: Bool) -> Bool {
        denialReason == nil && (observedMovement || eventPreflight)
    }
}

nonisolated enum WindowAccess {
    // The deployment target and supported build SDKs predate the two target
    // constants. Never pass a guessed key: older systems ignore unknown options
    // and would report general trust for every target.
    private static func constant(_ name: String) -> String? {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let address = dlsym(handle, name),
              let value = address.load(as: Unmanaged<CFString>?.self)?.takeUnretainedValue(),
              CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        return value as String
    }

    private static let probe: WindowAccessProbe = {
        guard #available(macOS 27.3, *),
              let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let all = constant("kAXTrustedCheckTargetAllApplications") else {
            return WindowAccessProbe(trusted: { AXIsProcessTrusted() }, allTarget: nil, query: { _, _ in false })
        }
        return WindowAccessProbe(trusted: { AXIsProcessTrusted() }, allTarget: all) { target, prompt in
            let options: [String: Any] = [
                kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt,
                key: target
            ]
            return AXIsProcessTrustedWithOptions(options as CFDictionary)
        }
    }()

    static var usesScopedPermissions: Bool { probe.allTarget != nil }
    static var currentScope: WindowAccessScope { probe.scope }
    private static let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    /// Background observers, previews and layout maintenance must never prompt.
    /// On older systems the original general check still applies at each entry point.
    static func canControl(pid: pid_t) -> Bool {
        guard usesScopedPermissions, !testing, pid != getpid() else { return true }
        guard pid > 0 else { return false }
        let app = NSRunningApplication(processIdentifier: pid)
        return probe.canControl(AppBundleLookup.bundleIdentifier(for: app))
    }

    static func canControl(element: AXUIElement) -> Bool {
        guard usesScopedPermissions, !testing else { return true }
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success && canControl(pid: pid)
    }

    static func desktopDragAccess(pid: pid_t) -> DesktopDragAccess? {
        guard usesScopedPermissions, !testing else { return nil }
        return DesktopDragAccess(scope: currentScope, targetAllowed: canControl(pid: pid))
    }

    /// Reuse the current permission poll. In particular, never trigger Ask First
    /// or require Screen Recording to find an app whose window has no title.
    @MainActor
    static func restrictedApps(
        onScreen windows: [WindowInfo], blockedPIDs: Set<pid_t>, ignoredBundleIDs: Set<String>,
        isEligible: (WindowInfo) -> Bool, hiddenWindowIDs: (Set<CGWindowID>) -> Set<CGWindowID>?
    ) -> [String: String] {
        let candidates = windows.filter { window in
            guard blockedPIDs.contains(window.ownerPID), window.ownerPID != getpid(),
                  let id = window.bundleIdentifier, !id.isEmpty, !ignoredBundleIDs.contains(id),
                  !window.ownerName.isEmpty else { return false }
            return WindowClassifier.shared.isPlausibleRestrictedWindow(window) && isEligible(window)
        }
        guard !candidates.isEmpty, let hidden = hiddenWindowIDs(Set(candidates.map(\.windowID))) else { return [:] }
        var names: [String: String] = [:]
        for window in candidates where !hidden.contains(window.windowID) {
            if let id = window.bundleIdentifier { names[id] = window.ownerName }
        }
        return names
    }

    /// Keep empty slots in place, but never replace a layout with an empty
    /// one just because permission is missing. Decisions last for this pass only.
    @MainActor
    static func permittedAssignments(
        _ slots: [[WindowInfo]], allowed: (pid_t) -> Bool = { canControl(pid: $0) }
    ) -> [[WindowInfo]]? {
        var decisions: [pid_t: Bool] = [:]
        let result = slots.map { windows in
            windows.filter { window in
                let pid = window.ownerPID
                if let decision = decisions[pid] { return decision }
                let decision = allowed(pid)
                decisions[pid] = decision
                return decision
            }
        }
        if !decisions.isEmpty && result.allSatisfy(\.isEmpty) { return nil }
        return result
    }

    /// The caller must stop on failure. After a system prompt the focused
    /// window may have changed, so the user must repeat the action.
    static func explicitActionError(pid: pid_t) -> String? {
        guard usesScopedPermissions, !testing, pid != getpid() else { return nil }
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else {
            return "The selected app is no longer running."
        }
        if probe.canControl(AppBundleLookup.bundleIdentifier(for: app), request: true) { return nil }
        if !probe.trusted() { return WindowAccessScope.denied.explanation }
        let name = app.localizedName ?? "this app"
        return "Rapto needs permission to control \(name). Allow access in System & App Protection Override, then try again."
    }
}

extension AppState {
    func restrictedAutoTilingApps(
        in windows: [WindowInfo], blockedPIDs: Set<pid_t>, on screen: NSScreen
    ) -> [String: String] {
        guard !isPaused, !blockedPIDs.isEmpty, !isScreenPendingResume(screenManager.identifier(for: screen)) else {
            return [:]
        }
        let displayID = screenManager.displayIdentifier(for: screen)
        guard let desktop = spaceManager.authoritativeSpaceID(forDisplayID: displayID),
              spaceManager.displaySpaces.values.contains(where: { $0.spaceIDs.contains(desktop) }) else { return [:] }
        return WindowAccess.restrictedApps(
            onScreen: filterWindowsOnScreen(windows, screen: screen),
            blockedPIDs: blockedPIDs, ignoredBundleIDs: ignoredApps,
            isEligible: { window in
                guard !self.isWindowFloatingOrPendingReturn(windowID: window.windowID),
                      let app = NSRunningApplication(processIdentifier: window.ownerPID),
                      app.activationPolicy == .regular, !app.isHidden, !app.isTerminated else { return false }
                return !SettingsWindowDetector.shared.isSettingsWindow(window)
            },
            hiddenWindowIDs: { ids in
                let result = self.spaceManager.hiddenDesktopWindows(among: ids)
                if NSScreen.screensHaveSeparateSpaces, result.snapshotDisplayIDs?.contains(displayID) != true {
                    return nil
                }
                return result.hiddenWindowIDs
            }
        )
    }
}
