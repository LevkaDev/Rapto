//
//  FloatingWindowService.swift
//  Rapto
//
//  Service for managing floating windows that stay on top and are excluded from tiling.
//  Supports hotkey activation and modifier+double-click on window.
//

import Foundation
import AppKit
import os.log

private let logger = Logger(subsystem: "app.rapto.mac", category: "FloatingWindowService")

enum FloatingModifierKey: String, CaseIterable, Codable {
    case option = "option"
    case shift = "shift"
    case control = "control"
    case command = "command"
    case optionCommand = "optionCommand"
    
    var displayName: String {
        switch self {
        case .option: return "Option (⌥)"
        case .shift: return "Shift (⇧)"
        case .control: return "Control (⌃)"
        case .command: return "Command (⌘)"
        case .optionCommand: return "Option + Command (⌥⌘)"
        }
    }
    
    var eventModifierFlags: NSEvent.ModifierFlags {
        switch self {
        case .option: return .option
        case .shift: return .shift
        case .control: return .control
        case .command: return .command
        case .optionCommand: return [.option, .command]
        }
    }

    /// Exactly these keys, so Option doesn't also fire for Option + Command
    func matches(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.intersection([.shift, .control, .option, .command]) == eventModifierFlags
    }
}

/// A window's state before it was floated, used to restore it.
nonisolated struct FloatingWindowOrigin: Equatable, Sendable {
    let frame: CGRect
    let slotIndex: Int?  // nil if the window wasn't in a slot
    let wasGrouped: Bool
    let screenID: String?
    let spaceID: String?
    let templateID: UUID?

    init(
        frame: CGRect,
        slotIndex: Int?,
        wasGrouped: Bool,
        screenID: String?,
        spaceID: String? = nil,
        templateID: UUID? = nil
    ) {
        self.frame = frame
        self.slotIndex = slotIndex
        self.wasGrouped = wasGrouped
        self.screenID = screenID
        self.spaceID = spaceID
        self.templateID = templateID
    }
}

@MainActor
class FloatingWindowService {
    
    // MARK: - Properties
    
    private(set) var floatingWindowIDs: Set<CGWindowID> = []
    
    private(set) var floatingWindowPIDs: [CGWindowID: pid_t] = [:]
    
    private var originalStates: [CGWindowID: FloatingWindowOrigin] = [:]
    
    /// Restores a window that stopped floating (or returned from minimize/fullscreen).
    /// Set by AppState. Returns `true` when the delegate handled restoration (or intentionally kept
    /// the current frame); returns `false` to fall back to restoring `origin.frame`.
    var onRestoreWindow: ((WindowInfo, FloatingWindowOrigin) -> Bool)?

    /// Test/dependency seam for enumerating on-screen windows (defaults to `windowManager.enumerateWindows()`).
    var enumerateWindowsProvider: (() -> [WindowInfo])?

    /// Test/dependency seam for raising windows. `activateApp` is `true` on explicit user float and
    /// `false` on background raising (`kAXRaiseAction` only, preserving keyboard focus).
    var raiseWindowHandler: ((WindowInfo, _ activateApp: Bool) -> Bool)?

    /// Test/dependency seam for restoring a window to its pre-float frame.
    var restoreFrameHandler: ((WindowInfo, CGRect) -> Void)?

    /// Test/dependency seam for checking whether a floating window is minimized.
    var isWindowMinimizedChecker: ((WindowInfo) -> Bool)?

    /// Test/dependency seam for checking whether a returning window is still full screen.
    var isWindowFullScreenChecker: ((WindowInfo) -> Bool)?

    /// Test/dependency seam for checking whether a floating window still exists.
    var windowExistsChecker: ((CGWindowID) -> Bool)?

    /// Dynamic set of display screenIDs currently awaiting authoritative Space sync after Pause;
    /// pending returns associated with those displays stay queued across all callers.
    var excludedPendingReturnScreenIDs: (() -> Set<String>)?
    
    /// Takes the window out of its slot before floating it, as the hotkey does
    var onDoubleTap: ((WindowInfo) -> Void)?

    /// Called before a window is floated or unfloated
    var onFloatStateChanging: ((CGWindowID) -> Void)?

    /// A window in focus mode can't be floated by double-click
    var isWindowLocked: ((CGWindowID) -> Bool)?

    /// A double-click that also holds the focus mode modifier is left to focus mode
    var yieldsDoubleTap: ((NSEvent.ModifierFlags) -> Bool)?

    /// Last known info of floating windows, to check them while they are off screen
    private var floatingWindows: [CGWindowID: WindowInfo] = [:]

    /// Floating windows that were closed, minimized or went full screen, kept until they come back
    private struct PendingReturn {
        let ownerPID: pid_t
        let origin: FloatingWindowOrigin
    }
    private var pendingReturns: [CGWindowID: PendingReturn] = [:]

    /// A floating window has already left its slot when layout observers are rebuilt.
    var dockObserverPIDs: Set<pid_t> {
        Set(floatingWindowPIDs.values).union(pendingReturns.values.map(\.ownerPID))
    }
    var onDockObserversChanged: (() -> Void)?
    
    private var appActivationObserver: Any?
    private var appTerminationObserver: Any?
    
    // MARK: - Double-tap Detection
    
    private var mouseDownMonitor: Any?
    private var mouseUpMonitor: Any?
    private var lastClickTime: Date?
    private var lastClickWindowID: CGWindowID?
    private var mouseDownPosition: CGPoint?
    private let doubleTapInterval: TimeInterval = 0.3
    private let maxDragDistance: CGFloat = 10

    private(set) var isPaused: Bool = false
    private let observeMouseEvents: Bool
    
    var doubleTapEnabled: Bool = false
    
    var doubleTapModifier: FloatingModifierKey = .optionCommand
    
    private let accessibilityService: AccessibilityService
    private let windowManager: WindowManager
    private let screenManager: ScreenManager
    
    // MARK: - Initialization
    
    init(
        accessibilityService: AccessibilityService,
        windowManager: WindowManager,
        screenManager: ScreenManager,
        observeAppActivation: Bool = true,
        observeMouseEvents: Bool = true
    ) {
        self.accessibilityService = accessibilityService
        self.windowManager = windowManager
        self.screenManager = screenManager
        self.observeMouseEvents = observeMouseEvents

        if observeAppActivation {
            setupAppActivationObserver()
        }
    }
    
    deinit {
        if let observer = appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if let observer = appTerminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if let monitor = mouseDownMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = mouseUpMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }
    
    // MARK: - Double-tap & Pause Public Methods
    
    /// Temporarily suspends floating double-tap monitoring and background raising while Rapto is paused,
    /// preserving tracked floating windows and pending returns until resume.
    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if paused {
            removeDoubleTapMonitor()
            lastClickTime = nil
            lastClickWindowID = nil
            mouseDownPosition = nil
            debugLog("FloatingWindowService", "Paused floating monitoring and background raising")
        } else {
            updateDoubleTapMonitoring()
            debugLog("FloatingWindowService", "Resumed floating monitoring and background raising")
        }
    }

    func isDoubleTapModifierHeld(_ flags: NSEvent.ModifierFlags) -> Bool {
        !isPaused && doubleTapEnabled && doubleTapModifier.matches(flags)
    }
    
    func updateDoubleTapMonitoring() {
        if doubleTapEnabled && !isPaused && observeMouseEvents {
            setupDoubleTapMonitor()
        } else {
            removeDoubleTapMonitor()
        }
    }
    
    // MARK: - Always On Top Monitoring
    
    /// Keeps floating windows on top when another app is activated
    private func setupAppActivationObserver() {
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Extract app info before async context to avoid Sendable warning
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                self?.handleAppActivated(app: app)
            }
        }
        appTerminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            MainActor.assumeIsolated { self?.forgetTerminatedApp(pid) }
        }
    }

    func forgetTerminatedApp(_ pid: pid_t) {
        guard dockObserverPIDs.contains(pid) else { return }
        let active = floatingWindowPIDs.filter { $0.value == pid }
        for windowID in active.keys { forget(windowID) }
        pendingReturns = pendingReturns.filter { $0.value.ownerPID != pid }
        onDockObserversChanged?()
    }

    private func handleAppActivated(app: NSRunningApplication?) {
        guard let activatedApp = app else { return }
        handleApplicationActivated(pid: activatedApp.processIdentifier)
    }

    func handleApplicationActivated(pid activatedPID: pid_t) {
        guard !isPaused,
              !floatingWindowIDs.isEmpty,
              !SpaceBarController.isDrivingMouse,
              activatedPID != ProcessInfo.processInfo.processIdentifier else { return }

        let floatingPIDsInActivatedApp = floatingWindowPIDs.filter { $0.value == activatedPID }

        if floatingPIDsInActivatedApp.isEmpty {
            raiseAllFloatingWindows()
        }
    }

    func raiseAllFloatingWindows() {
        guard !isPaused, !floatingWindowIDs.isEmpty else { return }

        let currentWindows = enumerateWindowsProvider?() ?? windowManager.enumerateWindows()

        // Raise back-to-front so multiple floating windows preserve their relative z-order,
        // using silent kAXRaiseAction without activating their apps so keyboard focus stays intact.
        for window in currentWindows.reversed() where floatingWindowIDs.contains(window.windowID) {
            if let raiseWindowHandler {
                _ = raiseWindowHandler(window, false)
            } else {
                _ = accessibilityService.raiseWindowSilently(window)
            }
            logger.debug("Silently raised floating window \(window.windowID)")
        }
    }
    
    // MARK: - Public Methods
    
    func isFloating(windowID: CGWindowID) -> Bool {
        floatingWindowIDs.contains(windowID)
    }
    
    func toggleFloat(for window: WindowInfo, slotIndex: Int? = nil, wasGrouped: Bool = false) {
        if floatingWindowIDs.contains(window.windowID) {
            unfloat(window: window)
        } else {
            float(window: window, slotIndex: slotIndex, wasGrouped: wasGrouped)
        }
    }
    
    /// Floats a window: centers it on screen and raises it, remembering its slot to restore later.
    func float(
        window: WindowInfo,
        slotIndex: Int? = nil,
        wasGrouped: Bool = false,
        screenID: String? = nil,
        spaceID: String? = nil,
        templateID: UUID? = nil
    ) {
        guard !isPaused, !floatingWindowIDs.contains(window.windowID) else {
            logger.debug("Window already floating or service paused")
            return
        }
        onFloatStateChanging?(window.windowID)
        
        logger.info("Floating window \(window.windowID) from slot \(slotIndex?.description ?? "none"), grouped: \(wasGrouped), screen: \(screenID ?? "none"), space: \(spaceID ?? "none")")
        
        let origin = FloatingWindowOrigin(
            frame: window.frame,
            slotIndex: slotIndex,
            wasGrouped: wasGrouped,
            screenID: screenID,
            spaceID: spaceID,
            templateID: templateID
        )
        originalStates[window.windowID] = origin
        pendingReturns.removeValue(forKey: window.windowID)
        
        floatingWindowIDs.insert(window.windowID)
        floatingWindowPIDs[window.windowID] = window.ownerPID
        floatingWindows[window.windowID] = window
        onDockObserversChanged?()
        
        centerWindow(window)

        if let raiseWindowHandler {
            _ = raiseWindowHandler(window, true)
        } else {
            accessibilityService.raiseWindow(window)
        }
        
        debugLog("FloatingWindowService"," Floated '\(window.title)' - slot: \(slotIndex?.description ?? "none"), grouped: \(wasGrouped)")
    }
    
    /// Stops floating a window and restores it to its original slot or frame
    func unfloat(window: WindowInfo) {
        guard !isPaused, floatingWindowIDs.contains(window.windowID) else {
            logger.debug("Window is not floating or service paused")
            return
        }
        onFloatStateChanging?(window.windowID)
        
        let origin = originalStates[window.windowID]
        logger.info("Unfloating window \(window.windowID) to slot \(origin?.slotIndex?.description ?? "none")")
        
        forget(window.windowID)
        onDockObserversChanged?()
        if let origin {
            restore(window, to: origin)
        }
    }

    /// Stops tracking `windowID` as floating (and clears any pending Dock/fullscreen return)
    /// without restoring its previous slot or frame.
    /// Used when the user explicitly places a window into a layout (e.g., Manual overlay or `rapto move slot`).
    @discardableResult
    func unfloatWithoutRestoring(windowID: CGWindowID) -> Bool {
        let wasFloating = floatingWindowIDs.contains(windowID)
        let hadPendingReturn = pendingReturns.removeValue(forKey: windowID) != nil
        guard wasFloating || hadPendingReturn else { return false }
        if wasFloating {
            onFloatStateChanging?(windowID)
        }
        forget(windowID)
        onDockObserversChanged?()
        logger.info("Stopped floating window \(windowID) without restoring old slot (wasFloating=\(wasFloating), hadPendingReturn=\(hadPendingReturn))")
        return wasFloating || hadPendingReturn
    }

    func hasPendingReturn(ownerPID: pid_t) -> Bool {
        pendingReturns.values.contains { $0.ownerPID == ownerPID }
    }

    func hasPendingReturn(windowID: CGWindowID) -> Bool {
        pendingReturns[windowID] != nil
    }

    private func restore(_ window: WindowInfo, to origin: FloatingWindowOrigin) {
        if let onRestoreWindow, onRestoreWindow(window, origin) {
            return
        }
        restoreWindowFrame(window, to: origin.frame)
        debugLog("FloatingWindowService"," Restored '\(window.title)' to original frame")
    }

    private func forget(_ windowID: CGWindowID) {
        floatingWindowIDs.remove(windowID)
        floatingWindowPIDs.removeValue(forKey: windowID)
        floatingWindows.removeValue(forKey: windowID)
        originalStates.removeValue(forKey: windowID)
    }
    
    /// Stops floating, keeping the way back for when the window comes back
    private func leaveUntilWindowReturns(_ windowID: CGWindowID) {
        if let origin = originalStates[windowID], let pid = floatingWindowPIDs[windowID] {
            pendingReturns[windowID] = PendingReturn(ownerPID: pid, origin: origin)
        }
        forget(windowID)
    }

    /// The app can already be visible again by the time the delayed AX scan runs.
    /// Record the notification now, without changing the frame during the animation.
    func windowDidMinimize(_ windowID: CGWindowID, ownerPID: pid_t) {
        guard !isPaused, floatingWindowPIDs[windowID] == ownerPID else { return }
        leaveUntilWindowReturns(windowID)
        debugLog("FloatingWindowService", "Floating window \(windowID) minimized, waiting for Dock return")
    }

    /// Stops floating windows that were minimized or went full screen. Returns whether any did.
    @discardableResult
    func endForHiddenWindows() -> Bool {
        guard !isPaused else { return false }
        let isMinimized: (WindowInfo) -> Bool = isWindowMinimizedChecker ?? { self.accessibilityService.isWindowMinimized($0) }
        let isFullScreen: (WindowInfo) -> Bool = isWindowFullScreenChecker ?? { self.accessibilityService.isWindowFullScreen($0) }
        var ended = false
        for (windowID, window) in Array(floatingWindows) {
            if isMinimized(window) {
                debugLog("FloatingWindowService", "Floating window \(windowID) was minimized, no longer floating")
            } else if isFullScreen(window) {
                debugLog("FloatingWindowService", "Floating window \(windowID) went full screen, no longer floating")
            } else {
                continue
            }
            leaveUntilWindowReturns(windowID)
            ended = true
        }
        return ended
    }

    /// A window that stopped floating comes back from the Dock or from full screen; put it back safely.
    /// Windows associated with displays in `excludingScreenIDs` stay queued until those displays are confirmed.
    func returnPendingWindows(
        excludingScreenIDs: Set<String> = [],
        screenIDForWindow: ((WindowInfo) -> String)? = nil
    ) {
        guard !isPaused, !pendingReturns.isEmpty else { return }
        let excluded = excludingScreenIDs.union(excludedPendingReturnScreenIDs?() ?? [])
        let currentWindows = enumerateWindowsProvider?() ?? windowManager.enumerateWindows()
        let isFullScreen: (WindowInfo) -> Bool = isWindowFullScreenChecker ?? { self.accessibilityService.isWindowFullScreen($0) }
        let isMinimized = isWindowMinimizedChecker ?? { self.accessibilityService.isWindowMinimized($0) }
        let countBefore = pendingReturns.count
        defer {
            if pendingReturns.count != countBefore { onDockObserversChanged?() }
        }
        for window in currentWindows {
            guard let pending = pendingReturns[window.windowID] else { continue }
            guard pending.ownerPID == window.ownerPID else {
                pendingReturns.removeValue(forKey: window.windowID)
                continue
            }
            let origin = pending.origin
            if !excluded.isEmpty {
                if let originScreenID = origin.screenID, excluded.contains(originScreenID) {
                    continue
                }
                let currentScreenID = screenIDForWindow?(window) ?? screenManager.identifier(for: screenManager.screen(for: window))
                if excluded.contains(currentScreenID) {
                    continue
                }
            }
            // WindowServer can still list a window during its trip into the Dock.
            guard !isMinimized(window), !isFullScreen(window) else { continue }
            pendingReturns.removeValue(forKey: window.windowID)
            debugLog("FloatingWindowService", "Window \(window.windowID) is back, returning it safely")
            restore(window, to: origin)
        }
    }
    
    func getFloatingWindowIDs() -> Set<CGWindowID> {
        floatingWindowIDs
    }

    /// Floating windows plus hidden/minimized windows still waiting to return via `returnPendingWindows()`.
    func getFloatingAndPendingReturnWindowIDs() -> Set<CGWindowID> {
        floatingWindowIDs.union(pendingReturns.keys)
    }
    
    /// Forget floating windows that were closed. Returns whether any were.
    @discardableResult
    func cleanupClosedWindows() -> Bool {
        // Some apps report a minimized or full screen window as closed
        let exists: (CGWindowID) -> Bool = windowExistsChecker ?? { self.windowManager.windowExists($0) }
        let closedFloating = floatingWindowIDs.filter { !exists($0) }
        for windowID in closedFloating {
            leaveUntilWindowReturns(windowID)
        }
        
        if !closedFloating.isEmpty {
            debugLog("FloatingWindowService", "Forgot \(closedFloating.count) closed floating window(s): \(closedFloating)")
        }
        return !closedFloating.isEmpty
    }
    
    // MARK: - Private Methods
    
    private func centerWindow(_ window: WindowInfo) {
        // A shared desktop can span multiple displays. The pointer and the window
        // being floated can be on different screens when a shortcut is used.
        let area = screenManager.visibleCGFrame(for: screenManager.screen(for: window))
        let newPosition = CGPoint(x: area.midX - window.frame.width / 2,
                                  y: area.midY - window.frame.height / 2)
        let success = accessibilityService.setWindowPosition(window, position: newPosition)
        if success {
            logger.debug("Centered window at (\(newPosition.x), \(newPosition.y))")
        } else {
            logger.warning("Failed to center window")
        }
    }
    
    /// Restore a window to its original frame (CG coordinates, as `WindowInfo.frame`)
    private func restoreWindowFrame(_ window: WindowInfo, to frame: CGRect) {
        if let restoreFrameHandler {
            restoreFrameHandler(window, frame)
            return
        }
        _ = accessibilityService.setWindowFrame(window, frame: frame)
    }
    
    // MARK: - Double-tap Detection
    
    private func setupDoubleTapMonitor() {
        guard mouseDownMonitor == nil else { return }
        
        mouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            Task { @MainActor in
                self?.handleMouseDown(event)
            }
        }
        
        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            Task { @MainActor in
                self?.handleMouseUp(event)
            }
        }
        logger.debug("Double-tap monitor set up for floating")
    }
    
    private func removeDoubleTapMonitor() {
        if let monitor = mouseDownMonitor {
            NSEvent.removeMonitor(monitor)
            mouseDownMonitor = nil
        }
        if let monitor = mouseUpMonitor {
            NSEvent.removeMonitor(monitor)
            mouseUpMonitor = nil
        }
    }

    /// A click DoubleClickGuard hid from apps, which the monitors above don't get
    func handleHiddenClick(_ event: NSEvent) {
        guard !isPaused, mouseDownMonitor != nil else { return }
        if event.type == .leftMouseDown {
            handleMouseDown(event)
        } else if event.type == .leftMouseUp {
            handleMouseUp(event)
        }
    }

    /// The same click can come both from a monitor and from DoubleClickGuard
    private var lastHandledClick: (type: NSEvent.EventType, timestamp: TimeInterval)?

    private func isNewClick(_ event: NSEvent) -> Bool {
        if let last = lastHandledClick, last.type == event.type, last.timestamp == event.timestamp { return false }
        lastHandledClick = (event.type, event.timestamp)
        return true
    }
    
    private func handleMouseDown(_ event: NSEvent) {
        guard !isPaused, doubleTapEnabled, isNewClick(event) else { return }
        
        let modifierPressed = doubleTapModifier.matches(DoubleClickGuard.heldModifiers(of: event))
        guard modifierPressed else {
            mouseDownPosition = nil
            return
        }
        
        // Recorded to tell a drag from a click
        mouseDownPosition = NSEvent.mouseLocation
    }
    
    private func handleMouseUp(_ event: NSEvent) {
        guard !isPaused, doubleTapEnabled, isNewClick(event) else { return }
        
        let modifierPressed = doubleTapModifier.matches(event.modifierFlags)
        guard modifierPressed else {
            lastClickTime = nil
            lastClickWindowID = nil
            mouseDownPosition = nil
            return
        }
        
        // If mouseDownPosition is nil, the modifier key was not held at mouseDown:
        // the user pressed it during a drag (e.g., for swap), not for double-tap
        guard let downPos = mouseDownPosition else {
            lastClickTime = nil
            lastClickWindowID = nil
            return
        }
        
        let currentPos = NSEvent.mouseLocation
        let distance = hypot(currentPos.x - downPos.x, currentPos.y - downPos.y)
        if distance > maxDragDistance {
            mouseDownPosition = nil
            lastClickTime = nil
            lastClickWindowID = nil
            return
        }
        mouseDownPosition = nil
        
        let currentTime = Date()
        let mouseLocation = currentPos
        
        guard let windowUnderCursor = findWindowAt(mouseLocation) else {
            lastClickTime = nil
            lastClickWindowID = nil
            return
        }
        
        if let lastTime = lastClickTime,
           let lastWindowID = lastClickWindowID,
           lastWindowID == windowUnderCursor.windowID,
           currentTime.timeIntervalSince(lastTime) < doubleTapInterval {
            logger.debug("\(self.doubleTapModifier.displayName)+Double-tap detected on window \(windowUnderCursor.windowID) for floating")
            
            if yieldsDoubleTap?(event.modifierFlags) == true {
                debugLog("FloatingWindowService", "Double-click also holds the focus mode key, leaving it to focus mode")
            } else if isWindowLocked?(windowUnderCursor.windowID) == true {
                debugLog("FloatingWindowService", "Window \(windowUnderCursor.windowID) is in focus mode, not floating it")
            } else if let onDoubleTap {
                onDoubleTap(windowUnderCursor)
            } else {
                toggleFloat(for: windowUnderCursor)
            }
            
            lastClickTime = nil
            lastClickWindowID = nil
        } else {
            lastClickTime = currentTime
            lastClickWindowID = windowUnderCursor.windowID
        }
    }
    
    private func findWindowAt(_ point: CGPoint) -> WindowInfo? {
        let windows = windowManager.enumerateWindows()
        // CG coordinates are relative to the primary screen's top-left origin,
        // so the height comes from screens.first (primary screen), not main (focused screen)
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 0
        
        for window in windows {
            let windowFrameAppKit = CGRect(
                x: window.frame.origin.x,
                y: primaryScreenHeight - window.frame.origin.y - window.frame.height,
                width: window.frame.width,
                height: window.frame.height
            )
            
            if windowFrameAppKit.contains(point) {
                return window
            }
        }
        
        return nil
    }
}
