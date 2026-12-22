//
//  MissionControl.swift
//  Rapto
//
//  Detects whether Mission Control is open and whether macOS is showing the desktop.
//

import AppKit
import ApplicationServices

enum MissionControl {
    // MARK: - Workaround:
    // Cause: In macOS 27 the Mission Control elements belong to the WindowManager process,
    //        and the Dock keeps only an empty "mc" group.
    // Context: Look for the Mission Control screens in WindowManager first, then in the Dock
    //          (macOS 26). They sit directly in the application or in the "mc" group.
    /// The `mc.display` elements of the open Mission Control, empty when it is closed.
    static func displays() -> [AXUIElement] {
        for bundleID in ["com.apple.WindowManager", "com.apple.dock"] {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
                  WindowAccess.canControl(pid: app.processIdentifier) else { continue }
            let top = children(of: AXUIElementCreateApplication(app.processIdentifier))
            let candidates = top + top
                .filter { identifier(of: $0) == "mc" }
                .flatMap { children(of: $0) }
            let displays = candidates.filter { identifier(of: $0) == "mc.display" }
            if !displays.isEmpty { return displays }
        }
        return []
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private static func identifier(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXIdentifier" as CFString, &value) == .success else { return nil }
        return value as? String
    }
}

extension Notification.Name {
    static let missionControlDidOpen = Notification.Name("RaptoMissionControlDidOpen")
    static let missionControlDidClose = Notification.Name("RaptoMissionControlDidClose")
}

/// Posts `.missionControlDidOpen` / `.missionControlDidClose` as Mission Control opens and closes.
@MainActor
final class MissionControlWatcher {
    static let shared = MissionControlWatcher()

    private(set) var isOpen = false
    /// When Mission Control most recently closed, used to ignore manual desktop reordering right after exit.
    private(set) var lastClosedAt: Date?
    private var sentinel: NSPanel?
    private var occlusionObserver: NSObjectProtocol?
    private var desktopProbe: NSPanel?

    private init() {}

    // MARK: - Workaround:
    // Cause: Mission Control posts no events (neither the Dock nor WindowManager in macOS 27),
    //        and our .stationary windows (border, group indicators) stay on top of it.
    // Context: Mission Control hides an invisible 1×1 .transient window about 0.1 s after it opens
    //          and brings it back on close, so a change in its visibility is the event.
    //          It also fires when the screen locks; hiding the border there is fine too.
    func start() {
        guard sentinel == nil else { return }

        let panel = Self.makeInvisiblePanel(at: .zero)
        sentinel = panel
        let primary = NSScreen.screens.first?.frame ?? .zero
        desktopProbe = Self.makeInvisiblePanel(at: CGPoint(x: primary.midX.rounded(), y: primary.midY.rounded()))

        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.sentinelOcclusionChanged() }
        }
    }

    private static func makeInvisiblePanel(at origin: CGPoint) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: CGSize(width: 1, height: 1)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.orderFrontRegardless()
        return panel
    }

    // MARK: - Workaround: Show Desktop looks like windows moved by hand
    // Cause: Clicking the wallpaper (or the Show Desktop shortcut) slides every window to the
    //        screen edges. The window server reports the shifted positions, so with two displays
    //        a window can seem to be on the other one. macOS posts no event for it.
    // Context: An invisible window in the middle of the screen is shifted too, while AppKit
    //          still reports where it belongs. A difference means the desktop is being shown.
    /// Whether window positions are temporarily wrong because macOS is showing the desktop.
    var isDesktopShown: Bool {
        guard let desktopProbe, desktopProbe.windowNumber > 0,
              let primaryHeight = NSScreen.screens.first?.frame.height,
              let actual = WindowManager.liveFrame(of: CGWindowID(desktopProbe.windowNumber)) else { return false }
        return Self.isShifted(actual, from: desktopProbe.frame, primaryHeight: primaryHeight)
    }

    /// Compares a window server frame (origin at the top left) with an AppKit one (bottom left).
    nonisolated static func isShifted(_ actual: CGRect, from expected: CGRect, primaryHeight: CGFloat) -> Bool {
        abs(actual.minX - expected.minX) > 4 || abs(actual.minY - (primaryHeight - expected.maxY)) > 4
    }

    private func sentinelOcclusionChanged() {
        guard let sentinel else { return }
        let hidden = !sentinel.occlusionState.contains(.visible)
        guard hidden != isOpen else { return }
        isOpen = hidden
        if !hidden {
            lastClosedAt = Date()
        }
        debugLog("MissionControl", hidden ? "Mission Control opened" : "Mission Control closed")
        NotificationCenter.default.post(name: hidden ? .missionControlDidOpen : .missionControlDidClose, object: nil)
    }
}
