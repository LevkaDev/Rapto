//
//  AccessibilityService.swift
//  Rapto
//
//  Handles accessibility permission checking and window control via AXUIElement.
//

import Foundation
import AppKit
import ApplicationServices
import os.log

private let logger = Logger(subsystem: "app.rapto.mac", category: "AccessibilityService")

/// Private ApplicationServices symbol that maps an `AXUIElement` window directly to its `CGWindowID`,
/// working even for Electron apps that do not answer the `_AXWindowID` attribute.
@_silgen_name("_AXUIElementGetWindow")
private nonisolated func AccessibilityAXGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

class AccessibilityService {

    /// Blocks live Accessibility window mutations while running under XCTest so unit tests
    /// can never move, resize, raise, minimize, or close windows on the user's desktop.
    nonisolated static func allowsWindowControl(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment["XCTestConfigurationFilePath"] == nil
    }

    let allowsWindowControl: Bool

    init(
        configureSystemTimeout: Bool = true,
        allowsWindowControl: Bool = AccessibilityService.allowsWindowControl()
    ) {
        self.allowsWindowControl = allowsWindowControl
        guard configureSystemTimeout, allowsWindowControl else { return }
        // AX calls run on the main thread; the system default of 6 s per call lets one hung app freeze Rapto.
        // One second still leaves room for apps that are busy for a moment
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Float(AppResponsiveness.messagingTimeout))
    }
    
    // MARK: - AXUIElement Cache
    
    /// Cache of AXUIElement for windows without _AXWindowID (e.g., iTerm2)
    /// This prevents re-matching by position which can cause window confusion
    private var axElementCache: [CGWindowID: AXUIElement] = [:]
    
    /// Clear cache for a specific window (call when window is closed)
    func clearAXCache(for windowID: CGWindowID) {
        axElementCache.removeValue(forKey: windowID)
    }
    
    /// Clear entire AX cache (call on major layout changes)
    func clearAllAXCache() {
        axElementCache.removeAll()
        debugLog("AccessibilityService", "🧹 Cleared all AX element cache")
    }

    // MARK: - Minimum Window Sizes

    /// Sizes windows were seen refusing to shrink below. Such a window counts as placed at that size,
    /// so it isn't asked again and again for a size it won't take
    private var minimumSizes: [CGWindowID: CGSize] = [:]

    /// The frame a window ends up with when asked for `frame`: no smaller than it can get
    func expectedFrame(_ frame: CGRect, windowID: CGWindowID) -> CGRect {
        guard let minimum = minimumSizes[windowID] else { return frame }
        return CGRect(origin: frame.origin, size: CGSize(width: max(frame.width, minimum.width), height: max(frame.height, minimum.height)))
    }
    
    // MARK: - Permission Methods
    
    func checkPermission() -> Bool {
        let trusted = AXIsProcessTrusted()
        logger.info("Accessibility permission check: \(trusted)")
        return trusted
    }
    
    func requestPermission() {
        guard allowsWindowControl else { return }
        if WindowAccess.usesScopedPermissions {
            Self.openAccessibilitySettings()
            return
        }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    @MainActor
    static func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }
    
    // MARK: - Focused Window Detection
    
    /// Position of the app's focused window (AX, top-left origin), or nil if it has none.
    /// Uses the AX focused window, not the first window by z-order
    func getFocusedWindowPosition(for pid: pid_t) -> CGPoint? {
        guard WindowAccess.canControl(pid: pid), AppResponsiveness.isResponding(pid) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        
        var focusedWindowRef: CFTypeRef?
        let result = AppResponsiveness.shared.ask(pid) {
            AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focusedWindowRef)
        }
        
        guard result == .success, let focusedWindow = focusedWindowRef else {
            debugLog("AccessibilityService", "⚠️ No focused window for PID \(pid)")
            return nil
        }
        
        var positionRef: CFTypeRef?
        let posResult = AXUIElementCopyAttributeValue(focusedWindow as! AXUIElement, kAXPositionAttribute as CFString, &positionRef)
        
        guard posResult == .success, let positionValue = positionRef else {
            debugLog("AccessibilityService", "⚠️ Failed to get position of focused window for PID \(pid)")
            return nil
        }
        
        var position = CGPoint.zero
        if AXValueGetValue(positionValue as! AXValue, .cgPoint, &position) {
            debugLog("AccessibilityService", "Focused window position for PID \(pid): \(position)")
            return position
        }
        
        return nil
    }
    
    // MARK: - Window Control Methods
    
    /// Check if a window is accessible via AX API (i.e., on the current Space)
    /// Windows on other Spaces return empty window list from AXUIElementCopyAttributeValue
    func isWindowAccessible(_ window: WindowInfo) -> Bool {
        if TourSandboxWindows.contains(window.windowID) { return true }
        guard WindowAccess.canControl(pid: window.ownerPID), AppResponsiveness.isResponding(window.ownerPID) else { return false }
        let app = AXUIElementCreateApplication(window.ownerPID)
        
        var windowsRef: CFTypeRef?
        let result = AppResponsiveness.shared.ask(window.ownerPID) {
            AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef)
        }
        
        guard result == .success,
              let windows = windowsRef as? [AXUIElement],
              !windows.isEmpty else {
            // No windows accessible for this app - it's on another Space
            logger.debug("isWindowAccessible: No AX windows for PID \(window.ownerPID) (\(window.ownerName))")
            return false
        }
        
        if !window.title.isEmpty {
            for axWindow in windows {
                var titleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef) == .success,
                   let title = titleRef as? String {
                    if title == window.title {
                        return true
                    }
                    
                    // Flexible match: AX title contains CGWindow title or vice versa
                    // This handles cases like CGWindow="Inbox" vs AX="Inbox — Mail"
                    if title.contains(window.title) || window.title.contains(title) {
                        logger.debug("isWindowAccessible: Flexible match for window \(window.windowID)")
                        return true
                    }
                }
            }
            
            // No title match found - try matching by position/size
            // This handles cases where titles differ significantly
            for axWindow in windows {
                if matchesByFrame(axWindow: axWindow, window: window) {
                    logger.debug("isWindowAccessible: Frame match for window \(window.windowID)")
                    return true
                }
            }
            
            logger.debug("isWindowAccessible: No match for window \(window.windowID) among \(windows.count) AX windows")
            return false
        }
        
        // No title to match - assume accessible if app has any windows
        return true
    }
    
    private func matchesByFrame(axWindow: AXUIElement, window: WindowInfo) -> Bool {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        
        let posResult = AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &positionRef)
        let sizeResult = AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef)
        
        guard posResult == .success, sizeResult == .success else {
            return false
        }
        
        var position = CGPoint.zero
        var size = CGSize.zero
        
        if let posValue = positionRef {
            AXValueGetValue(posValue as! AXValue, .cgPoint, &position)
        }
        if let sizeValue = sizeRef {
            AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        }
        
        // Allow small tolerance for position (some windows report slightly different positions)
        let tolerance: CGFloat = 5.0
        let positionMatch = abs(position.x - window.frame.origin.x) <= tolerance &&
                           abs(position.y - window.frame.origin.y) <= tolerance
        let sizeMatch = abs(size.width - window.frame.size.width) <= tolerance &&
                       abs(size.height - window.frame.size.height) <= tolerance
        
        return positionMatch && sizeMatch
    }
    
    /// Whether a window can be found by its title: not empty and no other window of the app has it
    nonisolated static func titleIdentifiesWindow(_ title: String, among titles: [String?]) -> Bool {
        !title.isEmpty && titles.filter { $0 == title }.count == 1
    }
    
    func getAXWindow(for window: WindowInfo, overrideFrame: CGRect? = nil, excludeElements: Set<ObjectIdentifier>? = nil) -> AXUIElement? {
        // Never issue synchronous AX IPC to our own process (would deadlock the main thread)
        if TourSandboxWindows.contains(window.windowID) { return nil }
        debugLog("AccessibilityService", "🔎 getAXWindow: windowID=\(window.windowID), title='\(window.title)', CACHE_SIZE=\(axElementCache.count)")
        
        guard WindowAccess.canControl(pid: window.ownerPID), AppResponsiveness.isResponding(window.ownerPID) else { return nil }
        
        // Check cache first (for apps without _AXWindowID like iTerm2)
        if let cachedElement = axElementCache[window.windowID],
           excludeElements?.contains(ObjectIdentifier(cachedElement)) != true {
            // Verify cached element is still valid by checking position attribute
            var positionRef: CFTypeRef?
            let cacheCheck = AppResponsiveness.shared.ask(window.ownerPID) {
                AXUIElementCopyAttributeValue(cachedElement, kAXPositionAttribute as CFString, &positionRef)
            }
            if cacheCheck == .success, axWindowID(of: cachedElement).map({ $0 == window.windowID }) ?? true {
                return cachedElement
            } else if !AppResponsiveness.isResponding(window.ownerPID) {
                // The element is not stale, the app just did not answer. It is needed again
                // once the app does: a window without _AXWindowID is hard to match a second time
                return nil
            } else {
                axElementCache.removeValue(forKey: window.windowID)
                debugLog("AccessibilityService", "⚠️ CACHE STALE: Removed windowID=\(window.windowID)")
            }
        }
        
        let app = AXUIElementCreateApplication(window.ownerPID)
        
        var windowsRef: CFTypeRef?
        let result = AppResponsiveness.shared.ask(window.ownerPID) {
            AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef)
        }
        
        guard result == .success,
              let appWindows = windowsRef as? [AXUIElement] else {
            logger.error("Failed to get windows for PID \(window.ownerPID): \(result.rawValue)")
            return nil
        }

        logger.debug("Found \(appWindows.count) AX windows for PID \(window.ownerPID)")

        // Only windows without an ID can participate in position and title matching.
        // Another identified window is never a substitute, even at the same origin.
        var windows: [AXUIElement] = []
        var axWindowIDsFound: [CGWindowID] = []
        for axWindow in appWindows {
            guard let id = axWindowID(of: axWindow) else {
                windows.append(axWindow)
                continue
            }
            axWindowIDsFound.append(id)
            guard id == window.windowID else { continue }
            guard excludeElements?.contains(ObjectIdentifier(axWindow)) != true else { return nil }
            debugLog("AccessibilityService", "✅ Matched by window ID: \(window.windowID)")
            axElementCache[window.windowID] = axWindow
            return axWindow
        }
        guard !windows.isEmpty else { return nil }

        if !axWindowIDsFound.isEmpty {
            debugLog("AccessibilityService", "⚠️ _AXWindowID available but no match. Looking for: \(window.windowID), found: \(axWindowIDsFound)")
        } else {
            debugLog("AccessibilityService", "⚠️ _AXWindowID not available for PID \(window.ownerPID) (\(window.ownerName))")
        }
        
        // PRIORITY 2: Match by POSITION + SIZE from CGWindowList (most reliable for same-title windows!)
        // Use overrideFrame which contains fresh position AND size from CGWindowList
        if let freshFrame = overrideFrame {
            for axWindow in windows {
                if let exclude = excludeElements, exclude.contains(ObjectIdentifier(axWindow)) {
                    continue
                }
                var positionRef: CFTypeRef?
                var sizeRef: CFTypeRef?
                let posResult = AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &positionRef)
                let sizeResult = AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef)
                
                if posResult == .success, let posValue = positionRef {
                    var axPosition = CGPoint.zero
                    var axSize = CGSize.zero
                    AXValueGetValue(posValue as! AXValue, .cgPoint, &axPosition)
                    if sizeResult == .success, let szValue = sizeRef {
                        AXValueGetValue(szValue as! AXValue, .cgSize, &axSize)
                    }
                    
                    // Match if position is within 5 pixels (accounts for rounding)
                    let posMatch = abs(axPosition.x - freshFrame.origin.x) < 5 && abs(axPosition.y - freshFrame.origin.y) < 5
                    // Also check size if available (helps distinguish overlapping windows)
                    let sizeMatch = abs(axSize.width - freshFrame.size.width) < 10 && abs(axSize.height - freshFrame.size.height) < 10
                    
                    if posMatch && sizeMatch {
                        debugLog("AccessibilityService", "✅ Matched by CGPosition+Size: windowID=\(window.windowID)")
                        axElementCache[window.windowID] = axWindow
                        return axWindow
                    }
                }
            }
            for axWindow in windows {
                if let exclude = excludeElements, exclude.contains(ObjectIdentifier(axWindow)) {
                    continue
                }
                var positionRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &positionRef) == .success,
                   let posValue = positionRef {
                    var axPosition = CGPoint.zero
                    if AXValueGetValue(posValue as! AXValue, .cgPoint, &axPosition) {
                        let posMatch = abs(axPosition.x - freshFrame.origin.x) < 5 && abs(axPosition.y - freshFrame.origin.y) < 5
                        if posMatch {
                            debugLog("AccessibilityService", "✅ Matched by CGPosition (fallback): windowID=\(window.windowID)")
                            axElementCache[window.windowID] = axWindow
                            return axWindow
                        }
                    }
                }
            }
            debugLog("AccessibilityService", "⚠️ No AXWindow matched CGPosition for windowID=\(window.windowID)")
        }
        
        // PRIORITY 3: Try to match by window title (fallback for single-window apps)
        // Only a title no other window of the app has: two "zsh" terminals would both take the first one
        let titles = appWindows.map { axWindow -> String? in
            var titleRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef) == .success else { return nil }
            return titleRef as? String
        }
        if Self.titleIdentifiesWindow(window.title, among: titles) {
            for axWindow in windows {
                if let exclude = excludeElements, exclude.contains(ObjectIdentifier(axWindow)) {
                    continue
                }
                var titleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef) == .success,
                   let title = titleRef as? String,
                   title == window.title {
                    debugLog("AccessibilityService", "✅ Matched by title: '\(title)' for windowID=\(window.windowID)")
                    // Cache it, so later lookups for this windowID don't depend on matching the title again
                    axElementCache[window.windowID] = axWindow
                    return axWindow
                }
            }
        }
        
        // PRIORITY 4: Try to match by position AND size
        // Size matching matters when multiple windows are at the same position
        for axWindow in windows {
            if let exclude = excludeElements, exclude.contains(ObjectIdentifier(axWindow)) {
                continue
            }
            
            var positionRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            
            let posResult = AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &positionRef)
            let sizeResult = AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef)
            
            if posResult == .success,
               let posValue = positionRef {
                var position = CGPoint.zero
                if AXValueGetValue(posValue as! AXValue, .cgPoint, &position) {
                    let targetFrame = overrideFrame ?? window.frame
                    let targetPosition = targetFrame.origin
                    
                    // CGWindowList uses top-left origin, AX uses top-left too
                    let positionMatches = abs(position.x - targetPosition.x) < 50 &&
                                         abs(position.y - targetPosition.y) < 50
                    
                    if positionMatches {
                        // Also check size to distinguish overlapping windows:
                        // new windows have a different size than resized existing windows
                        var sizeMatches = true
                        if sizeResult == .success, let sizeValue = sizeRef {
                            var axSize = CGSize.zero
                            if AXValueGetValue(sizeValue as! AXValue, .cgSize, &axSize) {
                                let targetSize = targetFrame.size
                                // Size tolerance of 50px to account for rounding
                                sizeMatches = abs(axSize.width - targetSize.width) < 50 &&
                                             abs(axSize.height - targetSize.height) < 50
                            }
                        }
                        
                        if sizeMatches {
                            logger.debug("Matched window by position+size: AX=(\(position.x), \(position.y)), CG=(\(targetPosition.x), \(targetPosition.y))")
                            // Cache it: matching by position again later can confuse windows
                            axElementCache[window.windowID] = axWindow
                            return axWindow
                        }
                    }
                }
            }
        }
        
        // FALLBACK: If no exact match by position+size, try position only (with exclusion)
        // This handles edge cases where size might have changed
        for axWindow in windows {
            if let exclude = excludeElements, exclude.contains(ObjectIdentifier(axWindow)) {
                continue
            }
            
            var positionRef: CFTypeRef?
            let posResult = AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &positionRef)
            
            if posResult == .success, let posValue = positionRef {
                var position = CGPoint.zero
                if AXValueGetValue(posValue as! AXValue, .cgPoint, &position) {
                    let targetFrame = overrideFrame ?? window.frame
                    let targetPosition = targetFrame.origin
                    
                    let positionMatches = abs(position.x - targetPosition.x) < 50 &&
                                         abs(position.y - targetPosition.y) < 50
                    
                    if positionMatches {
                        logger.debug("Matched window by position only (size mismatch): AX=(\(position.x), \(position.y))")
                        axElementCache[window.windowID] = axWindow
                        return axWindow
                    }
                }
            }
        }
        
        // If only one window AND window title is empty (can't verify by title), use it
        // This is a safe fallback because we can't verify identity without a title
        if appWindows.count == 1 && window.title.isEmpty {
            if let first = windows.first {
                if let exclude = excludeElements, exclude.contains(ObjectIdentifier(first)) {
                    logger.debug("Single window fallback but element already used, skipping")
                } else {
                    logger.debug("Only one window available and target has no title, using it")
                    return first
                }
            }
        }
        
        // Don't fall back to an arbitrary window: that would resize the wrong window.
        // If we couldn't match by title or position, the target window may have been closed.
        // Returning a different window would cause unintended operations.
        logger.warning("No match for window \(window.windowID), possibly closed")
        return nil
    }
    
    @discardableResult
    func setWindowPosition(_ window: WindowInfo, position: CGPoint, file: String = #file, line: Int = #line, function: String = #function) -> Bool {
        guard allowsWindowControl else { return false }
        let caller = "\((file as NSString).lastPathComponent):\(line) \(function)"
        debugLog("AccessibilityService", " setWindowPosition '\(window.title)' to (\(position.x), \(position.y)) [caller: \(caller)]")
        
        guard let axWindow = getAXWindow(for: window) else {
            logger.error("Could not find AXWindow for window \(window.windowID)")
            return false
        }
        
        return WindowFrameWriter.withoutAnimations(pid: window.ownerPID) {
            WindowFrameWriter.setPosition(position, of: axWindow)
        }
    }

    @discardableResult
    func setWindowSize(_ window: WindowInfo, size: CGSize) -> Bool {
        guard allowsWindowControl else { return false }
        logger.info("Setting size for window \(window.windowID) to (\(size.width) x \(size.height))")
        
        guard let axWindow = getAXWindow(for: window) else {
            logger.error("Could not find AXWindow for window \(window.windowID)")
            return false
        }
        
        return WindowFrameWriter.withoutAnimations(pid: window.ownerPID) {
            WindowFrameWriter.setSize(size, of: axWindow)
        }
    }

    /// Snap Back should only update its saved frame once the whole move is confirmed.
    func setWindowPositionAndSize(_ window: WindowInfo, position: CGPoint, size: CGSize) -> (position: Bool, size: Bool) {
        let placed = setWindowFrame(window, frame: CGRect(origin: position, size: size))
        return (placed, placed)
    }

    /// Pre-cache AXWindow references for a batch of windows
    /// This should be called BEFORE moving any windows, as position-based matching
    /// will fail after windows move to positions where other windows were.
    func batchGetAXWindows(for windows: [WindowInfo]) -> [CGWindowID: AXUIElement] {
        var result: [CGWindowID: AXUIElement] = [:]
        
        // Use fresh frames from CGWindowList. The model's WindowInfo.frame holds the target frame
        // from the last redistribute, not the current one, so two windows with the same target
        // (a new window spawning at the same spot) would match the same element.
        let windowListInfo = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var freshFrames: [CGWindowID: CGRect] = [:]
        for info in windowListInfo {
            if let windowID = info[kCGWindowNumber as String] as? CGWindowID,
               let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
               let x = bounds["X"], let y = bounds["Y"],
               let w = bounds["Width"], let h = bounds["Height"] {
                freshFrames[windowID] = CGRect(x: x, y: y, width: w, height: h)
            }
        }
        
        debugLog("AccessibilityService", "🔍 batchGetAXWindows: \(windows.count) windows, \(freshFrames.count) fresh frames from CGWindowList")
        
        // Track used AXUIElements so one element is never matched to two windows.
        // This matters when several windows share a position (iTerm2)
        var usedAXElements: Set<ObjectIdentifier> = []
        
        for window in windows {
            let freshFrame = freshFrames[window.windowID]
            debugLog("AccessibilityService", "  🪟 Looking up windowID=\(window.windowID) '\(window.title)': freshFrame=\(freshFrame?.debugDescription ?? "nil")")
            if let axWindow = getAXWindow(for: window, overrideFrame: freshFrame, excludeElements: usedAXElements) {
                result[window.windowID] = axWindow
                usedAXElements.insert(ObjectIdentifier(axWindow))
            } else {
                debugLog("AccessibilityService", "    ❌ NOT FOUND AXElement for windowID=\(window.windowID)")
            }
        }
        
        logger.debug("Batch lookup: \(result.count)/\(windows.count) windows found")
        return result
    }
    
    /// A single window and target CG frame for `batchSetWindowFrames`.
    struct BatchFrameTarget {
        let window: WindowInfo
        let axWindow: AXUIElement?
        let frame: CGRect
        var isGapChange = false
        var displayBounds: CGRect? = nil

        // Automatic layout must not undo a display change made by the app.
        // Explicit moves, including cross-display commands, are unrestricted.
        var stayOnDisplay = false

        nonisolated func canPlace(at current: CGRect?) -> Bool {
            guard stayOnDisplay else { return true }
            guard let displayBounds, let current else { return false }
            return displayBounds.contains(CGPoint(x: current.midX, y: current.midY))
        }

        // Round edges together so adjacent fractional zones agree on the divider.
        // Rounding origin and size independently can move the far edge a full point.
        nonisolated var placementFrame: CGRect {
            guard isGapChange else { return frame }
            let x = frame.minX.rounded(), y = frame.minY.rounded()
            return CGRect(x: x, y: y, width: max(1, frame.maxX.rounded() - x),
                          height: max(1, frame.maxY.rounded() - y))
        }
    }

    /// Resolve both windows before moving either. After a partial swap they can
    /// overlap, so a second lookup by position could select the wrong sibling.
    @MainActor
    func swapWindowFrames(
        source: WindowInfo?, target: WindowInfo?, sourceFrame: CGRect, targetFrame: CGRect,
        sourceAX: AXUIElement? = nil, targetAX: AXUIElement? = nil,
        sourceWasDragged: Bool = false, recoverUnresponsiveTarget: Bool = false,
        transition: ((Bool) -> Void)? = nil,
        apply: (([BatchFrameTarget]) -> [CGWindowID: Bool])? = nil
    ) -> Bool {
        guard source != nil || target != nil else { return false }
        var moves: [BatchFrameTarget] = []
        var originals: [BatchFrameTarget] = []
        func prepare(_ window: WindowInfo?, _ cached: AXUIElement?, from: CGRect, to: CGRect) -> Bool {
            guard let window else { return true }
            var element = cached
            if apply == nil && !TourSandboxWindows.contains(window.windowID) {
                guard WindowAccess.canControl(pid: window.ownerPID), AppResponsiveness.isResponding(window.ownerPID) else { return false }
                let used = Set(moves.compactMap { $0.axWindow.map(ObjectIdentifier.init) })
                element = cached ?? getAXWindow(for: window, excludeElements: used)
                guard let element, !used.contains(ObjectIdentifier(element)) else { return false }
            }
            moves.append(BatchFrameTarget(window: window, axWindow: element, frame: to))
            originals.append(BatchFrameTarget(window: window, axWindow: element, frame: from))
            return true
        }
        let sourceReady = prepare(source, sourceAX, from: sourceFrame, to: targetFrame)
        let targetReady = prepare(target, targetAX, from: targetFrame, to: sourceFrame)
        func canRecoverTarget() -> Bool {
            guard recoverUnresponsiveTarget, let target else { return false }
            return !AppResponsiveness.isResponding(target.ownerPID)
        }
        var started = false
        defer { if started { transition?(false) } }
        func place(_ batch: [BatchFrameTarget]) -> [CGWindowID: Bool] {
            if let apply { return apply(batch) }
            return batchSetWindowFrames(batch) {
                if !started {
                    started = true
                    transition?(true)
                }
            }
        }
        guard sourceReady && (targetReady || canRecoverTarget()) else {
            // With a mouse gesture only the source has moved so far.
            if sourceWasDragged, sourceReady, let original = originals.first { _ = place([original]) }
            return false
        }
        let result = place(moves)
        let sourceOK = source.map { result[$0.windowID] == true } ?? true
        let targetOK = target.map { result[$0.windowID] == true } ?? true
        if sourceOK && targetOK { return true }
        // A managed drag can finish when the target app starts responding again.
        if sourceOK && canRecoverTarget() {
            debugLog("WindowSwapService", "Swap target will move when its app responds")
            return true
        }
        // Even a failed write may have moved or resized its window. The batch
        // skips windows already in place, including the untouched half.
        let restored = place(originals)
        let restoredCount = restored.values.filter { $0 }.count
        debugLog("WindowSwapService", "Swap cancelled, restored \(restoredCount)/\(originals.count) resolved window(s)")
        return false
    }

    /// One worker owns each box during concurrentPerform. The calling thread
    /// reads the outcome only after all app buckets have finished.
    private nonisolated final class PendingMove: @unchecked Sendable {
        let id: CGWindowID
        let pid: pid_t
        let element: AXUIElement
        let target: BatchFrameTarget
        let initial: CGRect?
        var current: CGRect?
        var accepted = false
        var departed = false
        var retriedShrink = false
        var retryBounds: CGRect?

        init(target: BatchFrameTarget, element: AXUIElement, current: CGRect?) {
            self.id = target.window.windowID
            self.pid = target.window.ownerPID
            self.element = element
            self.target = target
            self.initial = current
            self.current = current
        }
    }

    /// Whether two frames already match within `tolerance` points on every edge.
    nonisolated static func framesMatch(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 1.5) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }

    /// Groups target indices by owning PID while preserving relative order inside each app bucket.
    /// Distinct PIDs can safely receive AX frame updates concurrently; windows of the same app run in order.
    nonisolated static func groupTargetsByPID(_ items: [(index: Int, pid: pid_t)]) -> [[Int]] {
        var bucketIndexByPID: [pid_t: Int] = [:]
        var buckets: [[Int]] = []
        for item in items {
            if let bucketIndex = bucketIndexByPID[item.pid] {
                buckets[bucketIndex].append(item.index)
            } else {
                bucketIndexByPID[item.pid] = buckets.count
                buckets.append([item.index])
            }
        }
        return buckets
    }

    /// Moves and resizes multiple windows simultaneously so layout changes happen in one calm beat
    /// instead of a serial domino sequence. Windows already at their expected frame are skipped,
    /// distinct apps receive AX updates concurrently, and all windows share a single verification pass.
    @discardableResult
    func batchSetWindowFrames(
        _ targets: [BatchFrameTarget],
        onWillMove: (() -> Void)? = nil
    ) -> [CGWindowID: Bool] {
        guard allowsWindowControl else { return [:] }
        guard !targets.isEmpty else { return [:] }

        var results: [CGWindowID: Bool] = [:]
        let initialCGFrames = onScreenCGFramesByWindowID()

        var pending: [PendingMove] = []
        for target in targets {
            let wid = target.window.windowID
            if TourSandboxWindows.contains(wid) {
                let ok = MainActor.assumeIsolated {
                    TourSandboxWindows.shared.setCGFrame(target.frame, for: wid)
                }
                results[wid] = ok
                continue
            }
            guard WindowAccess.canControl(pid: target.window.ownerPID), AppResponsiveness.isResponding(target.window.ownerPID),
                  let axWindow = target.axWindow ?? getAXWindow(for: target.window),
                  axWindowID(of: axWindow).map({ $0 == wid }) ?? true else {
                debugLog("AccessibilityService", "❌ batchSetWindowFrames could not find AXWindow for '\(target.window.title)' windowID=\(wid)")
                results[wid] = false
                continue
            }
            let current = initialCGFrames[wid] ?? WindowFrameWriter.frame(of: axWindow)
            if let current, batchFrameMatches(current, target: target, initial: current, preflight: true) {
                debugLog("AccessibilityService", "🎯 batchSetWindowFrames '\(target.window.title)' windowID=\(wid) already in place")
                results[wid] = true
                continue
            }
            pending.append(PendingMove(target: target, element: axWindow, current: current))
        }

        guard !pending.isEmpty else { return results }
        onWillMove?()

        func applyBatch(_ items: [PendingMove], retry: Bool = false) {
            guard !items.isEmpty else { return }
            let buckets = Self.groupTargetsByPID(items.enumerated().map { ($0.offset, $0.element.pid) })
            DispatchQueue.concurrentPerform(iterations: buckets.count) { bucket in
                let indices = buckets[bucket]
                guard let first = indices.first else { return }
                WindowFrameWriter.withoutAnimations(pid: items[first].pid) {
                    for index in indices {
                        let item = items[index]
                        if item.target.stayOnDisplay {
                            // AX lookup, earlier windows of the same app, and retry delays can
                            // all outlive the snapshot that chose this display.
                            let live = WindowManager.liveFrame(of: item.id, visibleOwner: item.pid)
                            guard item.target.canPlace(at: live) else {
                                item.departed = true
                                continue
                            }
                            item.current = live
                        }
                        let frame = item.target.placementFrame
                        // A missing measurement skips this window, so count actual retries per window.
                        let retryShrink = retry && !item.retriedShrink && item.target.isGapChange
                            && item.current.map { $0.width >= frame.width + 1 || $0.height >= frame.height + 1 } == true
                        if retryShrink || item.retryBounds != nil { item.retriedShrink = true }
                        let result = WindowFrameWriter.write(
                            item.element, from: item.current, to: frame,
                            retryingGapChange: retryShrink, retryBounds: item.retryBounds
                        )
                        item.retryBounds = nil
                        item.accepted = result.position && result.size
                    }
                }
            }
        }

        applyBatch(pending)
        for attempt in 1...3 {
            usleep(20_000) // One shared settle window for the whole batch
            let liveFrames = onScreenCGFramesByWindowID()
            var retry: [PendingMove] = []
            for item in pending {
                let wid = item.id
                let actual = liveFrames[wid] ?? WindowFrameWriter.frame(of: item.element)
                guard !item.departed, item.target.canPlace(at: actual) else {
                    results[wid] = false
                    continue
                }
                if let actual, batchFrameMatches(
                    actual, target: item.target, initial: item.initial,
                    previous: item.accepted && attempt == 3 ? item.current : nil,
                    onPinnedEdge: { if !item.retriedShrink { item.retryBounds = $0 } }
                ) {
                    results[wid] = true
                } else if attempt == 3 {
                    results[wid] = false
                    debugLog("AccessibilityService", "Batch mismatch windowID=\(wid) actual=\(String(describing: actual)) target=\(item.target.frame)")
                } else {
                    // A completed resize may only need a position correction.
                    item.current = actual
                    retry.append(item)
                }
            }
            pending = retry
            if pending.isEmpty { break }
            // An unmeasurable window may have disappeared. Read again before writing.
            applyBatch(pending.filter { $0.current != nil }, retry: true)
        }

        debugLog("AccessibilityService", "🎯 batchSetWindowFrames placed \(results.values.filter { $0 }.count)/\(targets.count) window(s)")
        return results
    }

    /// Small gap edits can be narrower than the normal placement tolerance.
    /// Always try the requested edges, even if a previous placement recorded a minimum.
    func batchFrameMatches(
        _ actual: CGRect, target: BatchFrameTarget, initial: CGRect?, previous: CGRect? = nil,
        preflight: Bool = false, onPinnedEdge: (CGRect) -> Void = { _ in }
    ) -> Bool {
        let frame = target.placementFrame
        let id = target.window.windowID
        guard target.isGapChange else {
            // AppKit can leave the window at the smaller display's full height.
            // Check before accepting the normal tolerance or learning a minimum.
            let expected = expectedFrame(frame, windowID: id)
            if let bounds = target.displayBounds, let pinned = WindowFrameWriter.pinnedDisplayBounds(
                initial: initial, actual: actual, target: frame, expected: expected, displayBounds: { bounds }
            ) {
                if !preflight { onPinnedEdge(pinned) }
                return false
            }
            if preflight { return Self.framesMatch(actual, expected) }
            return verifiedPlacement(actual, target: frame, windowID: id, previous: previous)
        }

        guard abs(actual.minX - frame.minX) < 1, abs(actual.minY - frame.minY) < 1 else { return false }
        let widthFits = abs(actual.maxX - frame.maxX) < 1
        let heightFits = abs(actual.maxY - frame.maxY) < 1
        var minimum = minimumSizes[id] ?? .zero
        // An explicit change can disprove a minimum on one axis while the other is still constrained.
        if widthFits && actual.width < minimum.width { minimum.width = 0 }
        if heightFits && actual.height < minimum.height { minimum.height = 0 }
        minimumSizes[id] = minimum == .zero ? nil : minimum
        if widthFits && heightFits { return true }

        // A successful write can leave one dimension completely unchanged. Only a
        // stable partial shrink on that same axis is evidence of a minimum.
        guard let previous, let initial, Self.framesMatch(previous, actual, tolerance: 0.99) else { return false }
        if !widthFits {
            guard actual.width > frame.width,
                  actual.width < initial.width - 0.99 || actual.width == minimum.width else { return false }
            minimum.width = actual.width
        }
        if !heightFits {
            guard actual.height > frame.height,
                  actual.height < initial.height - 0.99 || actual.height == minimum.height else { return false }
            minimum.height = actual.height
        }
        minimumSizes[id] = minimum
        return true
    }

    private func onScreenCGFramesByWindowID() -> [CGWindowID: CGRect] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var frames: [CGWindowID: CGRect] = [:]
        frames.reserveCapacity(list.count)
        for info in list {
            guard let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"],
                  let w = bounds["Width"], let h = bounds["Height"] else { continue }
            frames[wid] = CGRect(x: x, y: y, width: w, height: h)
        }
        return frames
    }

    /// Read the dragged window's live bounds. Its stored frame is from mouse down.
    /// Only the first drop has a cached element. Retries look up the same ID again.
    func applySlotDrop(
        _ window: WindowInfo, frame: CGRect, cached: AXUIElement? = nil, learnMinimum: Bool = false
    ) {
        guard allowsWindowControl else { return }
        let id = window.windowID
        if TourSandboxWindows.contains(id) {
            setWindowFrame(window, frame: frame)
            return
        }
        guard WindowAccess.canControl(pid: window.ownerPID), AppResponsiveness.isResponding(window.ownerPID),
              let element = cached ?? getAXWindow(for: window),
              axWindowID(of: element).map({ $0 == id }) ?? true,
              let current = getWindowFrameFromCGWindowList(for: id) else { return }
        debugLog("AccessibilityService", "Drop windowID=\(id) from=\(current) target=\(frame)")
        let written = WindowFrameWriter.withoutAnimations(pid: window.ownerPID) {
            WindowFrameWriter.write(element, from: current, to: frame)
        }
        // Observe the next frames without restarting the motion. Only WindowSwapService
        // can decide to write again after rechecking the desktop, slots and gesture.
        _ = verifyFrameAfterWrite(
            frame, windowID: id, writesSucceeded: written.position && written.size, learnMinimum: learnMinimum,
            measure: {
                usleep(20_000)
                return getWindowFrameFromCGWindowList(for: id)
            }, retry: { _ in }
        )
    }

    /// Set window frame using a pre-cached AXUIElement reference
    /// Use this when moving multiple windows to avoid position matching issues.
    @discardableResult
    func setWindowFrame(
        axWindow: AXUIElement, frame: CGRect, windowTitle: String = "",
        windowID: CGWindowID
    ) -> Bool {
        guard allowsWindowControl else { return false }
        var pid: pid_t = 0
        guard AXUIElementGetPid(axWindow, &pid) == .success, pid > 0,
              WindowAccess.canControl(pid: pid), AppResponsiveness.isResponding(pid),
              axWindowID(of: axWindow).map({ $0 == windowID }) ?? true else { return false }
        let expected = expectedFrame(frame, windowID: windowID)
        let initial = getWindowFrameFromCGWindowList(for: windowID) ?? WindowFrameWriter.frame(of: axWindow)
        if let initial, Self.framesMatch(initial, expected, tolerance: 0.99) { return true }
        var current = initial
        debugLog("AccessibilityService", "setWindowFrame windowID=\(windowID) from=\(String(describing: current)) target=\(frame)")

        func write(retryBounds: CGRect? = nil) -> Bool {
            let result = WindowFrameWriter.withoutAnimations(pid: pid) {
                WindowFrameWriter.write(axWindow, from: current, to: frame, retryBounds: retryBounds)
            }
            return result.position && result.size
        }
        var accepted = write()
        lazy var displayBounds = Self.displayBounds(containing: CGPoint(x: frame.midX, y: frame.midY))
        return verifyFrameAfterWrite(
            frame, windowID: windowID, windowTitle: windowTitle, writesSucceeded: accepted,
            initial: initial, displayBounds: { displayBounds },
            measure: {
                usleep(20_000)
                current = getWindowFrameFromCGWindowList(for: windowID) ?? WindowFrameWriter.frame(of: axWindow)
                return current
            },
            retry: { accepted = write(retryBounds: $0) }
        )
    }

    private static func displayBounds(containing point: CGPoint) -> CGRect? {
        var display = CGDirectDisplayID()
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count == 1 else { return nil }
        return CGDisplayBounds(display)
    }

    /// Single and batch moves use the same criteria. Only a stable, larger frame
    /// at the requested origin can establish a new minimum size.
    private func verifiedPlacement(
        _ actual: CGRect, target frame: CGRect, windowID: CGWindowID, previous: CGRect?
    ) -> Bool {
        if Self.framesMatch(actual, frame, tolerance: 10) {
            if let minimum = minimumSizes[windowID],
               frame.width < minimum.width - 10 || frame.height < minimum.height - 10 {
                minimumSizes.removeValue(forKey: windowID)
            }
            return true
        }
        let expected = expectedFrame(frame, windowID: windowID)
        if expected != frame && Self.framesMatch(actual, expected, tolerance: 10) { return true }
        guard let previous, Self.framesMatch(previous, actual),
              abs(actual.minX - frame.minX) < 10, abs(actual.minY - frame.minY) < 10,
              actual.width > frame.width + 1 || actual.height > frame.height + 1,
              actual.width > frame.width - 10, actual.height > frame.height - 10 else { return false }
        let known = minimumSizes[windowID] ?? .zero
        minimumSizes[windowID] = CGSize(
            width: actual.width > frame.width + 1 ? max(known.width, actual.width) : known.width,
            height: actual.height > frame.height + 1 ? max(known.height, actual.height) : known.height
        )
        debugLog("AccessibilityService", "Window \(windowID) reached its minimum size \(actual.size)")
        return true
    }

    /// A successful AX write only means the request was accepted. An observed mismatch
    /// takes precedence even if the window disappears from the next on-screen list.
    func verifyFrameAfterWrite(
        _ frame: CGRect, windowID: CGWindowID, windowTitle: String = "", writesSucceeded: @autoclosure () -> Bool,
        learnMinimum: Bool = true, initial: CGRect? = nil, displayBounds: () -> CGRect? = { nil },
        measure: () -> CGRect?, retry: (CGRect?) -> Void
    ) -> Bool {
        var lastMismatch: CGRect?
        var retriedEdge = false
        for attempt in 1...3 {
            guard let actual = measure() else { continue }
            // A missed 4 pt gap on each edge fits the usual 10 pt tolerance.
            // A pinned edge is also insufficient evidence of an app minimum.
            let pinned = WindowFrameWriter.pinnedDisplayBounds(
                initial: initial, actual: actual, target: frame, expected: expectedFrame(frame, windowID: windowID),
                displayBounds: displayBounds
            )
            if pinned == nil, verifiedPlacement(
                actual, target: frame, windowID: windowID,
                previous: learnMinimum && writesSucceeded() && attempt == 3 ? lastMismatch : nil
            ) {
                debugLog("AccessibilityService", "✅ VERIFIED '\(windowTitle)' windowID=\(windowID) (attempt \(attempt))")
                return true
            }
            lastMismatch = actual
            if attempt < 3 {
                debugLog("AccessibilityService", "Mismatch \(attempt) windowID=\(windowID) actual=\(actual) target=\(frame)")
                retry(retriedEdge ? nil : pinned)
                if pinned != nil { retriedEdge = true }
            }
        }
        if let lastMismatch {
            debugLog("AccessibilityService", "FAILED windowID=\(windowID) actual=\(lastMismatch) target=\(frame)")
            return false
        }
        // Off-screen windows may never appear in the CG list.
        return writesSucceeded()
    }

    @discardableResult
    func raiseWindow(axWindow: AXUIElement) -> Bool {
        guard allowsWindowControl, WindowAccess.canControl(element: axWindow) else { return false }
        let result = AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        let success = result == .success
        if success {
            logger.debug("✅ AXRaiseAction succeeded (cached)")
        } else {
            logger.warning("❌ AXRaiseAction failed (cached): \(result.rawValue)")
        }
        return success
    }
    
    /// Presses the window's close button, as if the user clicked it. The app may ask
    /// to save changes first.
    @discardableResult
    func closeWindow(_ window: WindowInfo) -> Bool {
        guard allowsWindowControl else { return false }
        guard let axWindow = getAXWindow(for: window) else { return false }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWindow, kAXCloseButtonAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        let button = value as! AXUIElement
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }
    
    /// Moves and resizes a window, looking its AXWindow up once for both
    @discardableResult
    func setWindowFrame(_ window: WindowInfo, frame: CGRect) -> Bool {
        guard allowsWindowControl else { return false }
        if TourSandboxWindows.contains(window.windowID) {
            return MainActor.assumeIsolated {
                TourSandboxWindows.shared.setCGFrame(frame, for: window.windowID)
            }
        }
        // MARK: - Workaround: Single AXWindow lookup for position+size
        // Cause: After setWindowPosition the window moves, but window.frame stays stale.
        //        Looking the AXWindow up again (for setWindowSize) then fails to match by position.
        // Context: Xcode and other apps with several AX windows weren't resized when switching to Auto Tiling.
        
        guard let axWindow = getAXWindow(for: window) else {
            debugLog("AccessibilityService", "❌ setWindowFrame could not find AXWindow for '\(window.title)' windowID=\(window.windowID)")
            return false
        }
        
        return setWindowFrame(axWindow: axWindow, frame: frame, windowTitle: window.title, windowID: window.windowID)
    }
    
    /// - Returns: The current frame in CG coordinates, or nil if failed
    func getWindowFrame(_ window: WindowInfo) -> CGRect? {
        if TourSandboxWindows.contains(window.windowID) {
            return MainActor.assumeIsolated {
                TourSandboxWindows.shared.cgFrame(for: window.windowID)
            }
        }
        guard let axWindow = getAXWindow(for: window) else {
            return nil
        }
        
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        
        let posResult = AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &positionRef)
        let sizeResult = AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef)
        
        guard posResult == .success, sizeResult == .success,
              let posValue = positionRef,
              let sizeValue = sizeRef else {
            return nil
        }
        
        var position = CGPoint.zero
        var size = CGSize.zero
        
        guard AXValueGetValue(posValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else {
            return nil
        }
        
        return CGRect(origin: position, size: size)
    }
    
    // MARK: - Workaround:
    // Cause: In macOS 27 Mission Control reports the frames of the shrunken window thumbnails
    //        through CGWindowList, while AX reports the real ones. Slots updated from such frames shrink.
    // Context: Trust a CGWindowList frame only if it matches the AX frame.
    /// Whether the window's CGWindowList frame is its real frame, not a scaled Mission Control thumbnail
    func isShownAtRealFrame(_ window: WindowInfo) -> Bool {
        guard let axFrame = getWindowFrame(window) else { return false }
        let tolerance: CGFloat = 4
        return abs(axFrame.minX - window.frame.minX) <= tolerance
            && abs(axFrame.minY - window.frame.minY) <= tolerance
            && abs(axFrame.width - window.frame.width) <= tolerance
            && abs(axFrame.height - window.frame.height) <= tolerance
    }
    
    /// - Returns: The current frame in CG coordinates, or nil if failed
    func getWindowFrame(axWindow: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        
        let posResult = AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &positionRef)
        let sizeResult = AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef)
        
        guard posResult == .success, sizeResult == .success,
              let posValue = positionRef,
              let sizeValue = sizeRef else {
            return nil
        }
        
        var position = CGPoint.zero
        var size = CGSize.zero
        
        guard AXValueGetValue(posValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else {
            return nil
        }
        
        return CGRect(origin: position, size: size)
    }
    
    /// Get window frame from CGWindowList by CGWindowID (most reliable)
    private func getWindowFrameFromCGWindowList(for windowID: CGWindowID) -> CGRect? {
        let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        
        for info in windowList {
            guard let currentWindowID = info[kCGWindowNumber as String] as? CGWindowID,
                  currentWindowID == windowID,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat] else {
                continue
            }
            
            return CGRect(
                x: bounds["X"] ?? 0,
                y: bounds["Y"] ?? 0,
                width: bounds["Width"] ?? 0,
                height: bounds["Height"] ?? 0
            )
        }
        
        return nil
    }
    
    // MARK: - Window Minimize Methods
    
    @discardableResult
    func minimizeWindow(_ window: WindowInfo) -> Bool {
        guard allowsWindowControl else { return false }
        logger.info("Minimizing window \(window.windowID)")
        
        guard let axWindow = getAXWindow(for: window) else {
            logger.error("Could not find AXWindow for window \(window.windowID)")
            return false
        }
        
        let result = AXUIElementSetAttributeValue(
            axWindow,
            kAXMinimizedAttribute as CFString,
            kCFBooleanTrue
        )
        
        if result != .success {
            logger.warning("Failed to minimize window \(window.windowID): \(result.rawValue)")
        }
        
        return result == .success
    }
    
    func isWindowMinimized(_ window: WindowInfo) -> Bool {
        guard let axWindow = getAXWindow(for: window) else {
            return false
        }
        
        var minimizedRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            axWindow,
            kAXMinimizedAttribute as CFString,
            &minimizedRef
        )
        
        if result == .success, let isMinimized = minimizedRef as? Bool {
            return isMinimized
        }
        
        return false
    }

    /// Whether a window is in macOS full screen. Falls back to its frame covering a whole display,
    /// since some apps don't answer for a full screen window.
    func isWindowFullScreen(_ window: WindowInfo) -> Bool {
        if let axWindow = getAXWindow(for: window) {
            var fullScreenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axWindow, "AXFullScreen" as CFString, &fullScreenRef) == .success,
               let isFullScreen = fullScreenRef as? Bool, isFullScreen {
                return true
            }
        }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSScreen.screens.contains { screen in
            let cgFrame = CGRect(x: screen.frame.minX, y: primaryHeight - screen.frame.maxY,
                                 width: screen.frame.width, height: screen.frame.height)
            return window.frame.integral == cgFrame.integral
        }
    }
    
    // MARK: - Window Raise Methods
    
    /// Raise a window to the front and activate its application
    @discardableResult
    func raiseWindow(_ window: WindowInfo) -> Bool {
        raiseWindow(window, activateApp: true)
    }

    /// Raise a window via `kAXRaiseAction` without activating its application or stealing keyboard focus.
    @discardableResult
    func raiseWindowSilently(_ window: WindowInfo) -> Bool {
        raiseWindow(window, activateApp: false)
    }

    private func raiseWindow(_ window: WindowInfo, activateApp: Bool) -> Bool {
        guard allowsWindowControl else { return false }
        if TourSandboxWindows.contains(window.windowID) {
            return MainActor.assumeIsolated {
                TourSandboxWindows.shared.raise(windowID: window.windowID)
            }
        }
        debugLog("AccessibilityService", "raiseWindow(activateApp: \(activateApp)) called for '\(window.title)' (windowID: \(window.windowID), PID: \(window.ownerPID))")
        
        guard let axWindow = getAXWindow(for: window) else {
            debugLog("AccessibilityService", "❌ Could not find AXWindow for '\(window.title)' (windowID: \(window.windowID))")
            return false
        }

        guard activateApp else {
            return raiseWindow(axWindow: axWindow)
        }
        
        let raiseResult = AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        
        if raiseResult != .success {
            debugLog("AccessibilityService", "⚠️ AXRaiseAction failed with: \(raiseResult.rawValue)")
        } else {
            debugLog("AccessibilityService", "✅ AXRaiseAction succeeded for '\(window.title)'")
        }
        
        let app = AXUIElementCreateApplication(window.ownerPID)
        let activateResult = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        
        if activateResult != .success {
            debugLog("AccessibilityService", "⚠️ Failed to set frontmost for PID \(window.ownerPID)")
        }
        
        return raiseResult == .success || activateResult == .success
    }
    
    /// Raise a non-frontmost window from the same app that's at the same position
    /// Used for cycling through same-app windows in a group where getAXWindow fails
    /// because multiple windows have the same position and empty titles
    /// - Parameters:
    ///   - window: The WindowInfo of the window to raise (used for PID and position)
    ///   - skipCount: Number of matching windows to skip (0 = first match, 1 = second match, etc.)
    @discardableResult
    func raiseNonFrontmostWindowAtPosition(_ window: WindowInfo, skipCount: Int = 1) -> Bool {
        guard allowsWindowControl else { return false }
        debugLog("AccessibilityService", "raiseNonFrontmostWindowAtPosition: target windowID=\(window.windowID), title='\(window.title)', skipCount=\(skipCount)")
        
        guard WindowAccess.canControl(pid: window.ownerPID), AppResponsiveness.isResponding(window.ownerPID) else { return false }
        let app = AXUIElementCreateApplication(window.ownerPID)
        
        var windowsRef: CFTypeRef?
        let result = AppResponsiveness.shared.ask(window.ownerPID) {
            AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef)
        }
        
        guard result == .success,
              let windows = windowsRef as? [AXUIElement] else {
            debugLog("AccessibilityService", "❌ Failed to get windows for PID \(window.ownerPID)")
            return false
        }
        
        debugLog("AccessibilityService", "Total AX windows for PID \(window.ownerPID): \(windows.count)")
        
        var matchingWindows: [(axWindow: AXUIElement, windowID: CGWindowID?, title: String)] = []
        let tolerance: CGFloat = 50
        
        for (index, axWindow) in windows.enumerated() {
            var positionRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &positionRef) == .success,
                  let posValue = positionRef else {
                continue
            }
            
            var position = CGPoint.zero
            guard AXValueGetValue(posValue as! AXValue, .cgPoint, &position) else {
                continue
            }
            
            var axWindowID: CGWindowID? = nil
            var axWindowIDRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axWindow, "_AXWindowID" as CFString, &axWindowIDRef) == .success,
               let num = axWindowIDRef as? NSNumber {
                axWindowID = CGWindowID(num.uint32Value)
            }
            
            var title = ""
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef) == .success,
               let t = titleRef as? String {
                title = t
            }
            
            debugLog("AccessibilityService", "  AX window[\(index)]: ID=\(axWindowID.map { String($0) } ?? "nil"), title='\(title)', pos=(\(position.x), \(position.y))")
            
            let positionMatches = abs(position.x - window.frame.origin.x) < tolerance &&
                                 abs(position.y - window.frame.origin.y) < tolerance
            
            if positionMatches {
                matchingWindows.append((axWindow, axWindowID, title))
            }
        }
        
        debugLog("AccessibilityService", "Found \(matchingWindows.count) windows at position (\(window.frame.origin.x), \(window.frame.origin.y))")
        
        guard matchingWindows.count > skipCount else {
            debugLog("AccessibilityService", "⚠️ Not enough windows at position to skip \(skipCount), found only \(matchingWindows.count)")
            if let firstMatch = matchingWindows.first {
                debugLog("AccessibilityService", "Fallback: raising first match ID=\(firstMatch.windowID.map { String($0) } ?? "nil")")
                let raiseResult = AXUIElementPerformAction(firstMatch.axWindow, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                return raiseResult == .success
            }
            return false
        }
        
        // AX windows list is typically in z-order (front to back)
        // So skipCount=1 means we want the second window (the one behind the frontmost)
        let target = matchingWindows[skipCount]
        debugLog("AccessibilityService", "Raising window at z-index \(skipCount): ID=\(target.windowID.map { String($0) } ?? "nil"), title='\(target.title)'")
        
        let raiseResult = AXUIElementPerformAction(target.axWindow, kAXRaiseAction as CFString)
        
        if raiseResult != .success {
            debugLog("AccessibilityService", "⚠️ AXRaiseAction failed: \(raiseResult.rawValue)")
        } else {
            debugLog("AccessibilityService", "✅ AXRaiseAction succeeded")
        }
        
        let activateResult = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        
        if activateResult != .success {
            debugLog("AccessibilityService", "⚠️ Failed to set frontmost")
        }
        
        return raiseResult == .success || activateResult == .success
    }
    
    /// Reads the `CGWindowID` of an `AXUIElement` via `_AXUIElementGetWindow` (works for Electron apps)
    /// with fallback to the `_AXWindowID` attribute.
    func axWindowID(of axWindow: AXUIElement) -> CGWindowID? {
        var wid: CGWindowID = 0
        if AccessibilityAXGetWindow(axWindow, &wid) == .success, wid != 0 {
            return wid
        }
        var axWindowIDRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axWindow, "_AXWindowID" as CFString, &axWindowIDRef) == .success,
           let num = axWindowIDRef as? NSNumber {
            let id = CGWindowID(num.uint32Value)
            if id != 0 {
                return id
            }
        }
        return nil
    }

    /// Front-to-back place of a window among the windows (in z-order) whose origin is near `origin`.
    /// Windows elsewhere on the screen don't count: AX windows are matched by position too.
    nonisolated static func zIndex(of windowID: CGWindowID, among windows: [(id: CGWindowID, origin: CGPoint)], near origin: CGPoint, tolerance: CGFloat) -> Int? {
        let colocated = windows.filter { abs($0.origin.x - origin.x) < tolerance && abs($0.origin.y - origin.y) < tolerance }
        return colocated.firstIndex { $0.id == windowID }
    }

    /// Selects the index inside `axWindowIDs` corresponding to `targetWindowID`:
    /// prefers an exact `_AXUIElementGetWindow`/`_AXWindowID` match, and otherwise maps
    /// `targetWindowID`'s front-to-back z-order among colocated CG windows onto `colocatedAXIndices`.
    nonisolated static func selectAXWindowIndexForZOrder(
        targetWindowID: CGWindowID,
        axWindowIDs: [CGWindowID?],
        cgWindows: [(id: CGWindowID, origin: CGPoint)],
        targetOrigin: CGPoint,
        tolerance: CGFloat,
        colocatedAXIndices: [Int]
    ) -> Int? {
        if let exactIndex = axWindowIDs.firstIndex(where: { $0 == targetWindowID }) {
            return exactIndex
        }
        guard !colocatedAXIndices.isEmpty,
              let targetZIndex = zIndex(of: targetWindowID, among: cgWindows, near: targetOrigin, tolerance: tolerance) else {
            return nil
        }
        let clamped = min(targetZIndex, colocatedAXIndices.count - 1)
        return colocatedAXIndices[clamped]
    }
    
    /// Raise a specific window by its CGWindowID using exact ID matching (`_AXUIElementGetWindow` /
    /// `_AXWindowID`) with a minimized-safe z-order fallback for apps that omit window IDs.
    @discardableResult
    func raiseWindowByZOrder(_ window: WindowInfo) -> Bool {
        guard allowsWindowControl else { return false }
        if TourSandboxWindows.contains(window.windowID) {
            return MainActor.assumeIsolated {
                TourSandboxWindows.shared.raise(windowID: window.windowID)
            }
        }
        debugLog("AccessibilityService", "raiseWindowByZOrder called for windowID: \(window.windowID), PID: \(window.ownerPID)")
        
        guard WindowAccess.canControl(pid: window.ownerPID), AppResponsiveness.isResponding(window.ownerPID) else { return false }
        let app = AXUIElementCreateApplication(window.ownerPID)
        
        var windowsRef: CFTypeRef?
        let result = AppResponsiveness.shared.ask(window.ownerPID) {
            AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef)
        }
        
        guard result == .success,
              let axWindows = windowsRef as? [AXUIElement] else {
            debugLog("AccessibilityService", "❌ Failed to get AX windows for PID \(window.ownerPID)")
            return false
        }
        
        let axWindowIDs = axWindows.map { axWindowID(of: $0) }
        if let exactIndex = axWindowIDs.firstIndex(where: { $0 == window.windowID }) {
            let targetAXWindow = axWindows[exactIndex]
            let raiseResult = AXUIElementPerformAction(targetAXWindow, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            debugLog("AccessibilityService", "Raised window \(window.windowID) by window ID: \(raiseResult == .success)")
            return raiseResult == .success
        }

        let cgWindowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let appCGWindows = cgWindowList.filter { dict in
            guard let pid = dict[kCGWindowOwnerPID as String] as? Int32,
                  let layer = dict[kCGWindowLayer as String] as? Int,
                  layer == 0 else { return false }
            return pid == window.ownerPID
        }
        
        debugLog("AccessibilityService", "Found \(axWindows.count) AX windows, \(appCGWindows.count) CG windows for PID \(window.ownerPID)")
        
        let cgWindows: [(id: CGWindowID, origin: CGPoint)] = appCGWindows.compactMap { dict in
            guard let windowID = dict[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = dict[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else { return nil }
            return (windowID, bounds.origin)
        }
        let targetOrigin = cgWindows.first { $0.id == window.windowID }?.origin ?? window.frame.origin
        let tolerance: CGFloat = 50
        
        var colocatedAXIndices: [Int] = []
        for (index, axWindow) in axWindows.enumerated() {
            // Skip minimized AX windows so indices align with `.optionOnScreenOnly` CG z-order.
            var minimizedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axWindow, kAXMinimizedAttribute as CFString, &minimizedRef) == .success,
               let minimized = minimizedRef as? Bool,
               minimized {
                continue
            }
            var positionRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &positionRef) == .success,
                  let posValue = positionRef else {
                continue
            }
            var position = CGPoint.zero
            guard AXValueGetValue(posValue as! AXValue, .cgPoint, &position) else {
                continue
            }
            if abs(position.x - targetOrigin.x) < tolerance && abs(position.y - targetOrigin.y) < tolerance {
                colocatedAXIndices.append(index)
            }
        }
        
        debugLog("AccessibilityService", "Found \(colocatedAXIndices.count) non-minimized AX windows at position")
        
        guard let selectedIndex = Self.selectAXWindowIndexForZOrder(
            targetWindowID: window.windowID,
            axWindowIDs: axWindowIDs,
            cgWindows: cgWindows,
            targetOrigin: targetOrigin,
            tolerance: tolerance,
            colocatedAXIndices: colocatedAXIndices
        ) else {
            debugLog("AccessibilityService", "⚠️ Could not match window \(window.windowID) by z-order, using standard raise")
            return raiseWindow(window)
        }
        
        let targetAXWindow = axWindows[selectedIndex]
        debugLog("AccessibilityService", "Raising AX window[\(selectedIndex)] for target \(window.windowID)")
        
        let raiseResult = AXUIElementPerformAction(targetAXWindow, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        
        if raiseResult == .success {
            debugLog("AccessibilityService", "✅ Successfully raised window by z-order")
        } else {
            debugLog("AccessibilityService", "⚠️ AXRaiseAction failed: \(raiseResult.rawValue)")
        }
        
        return raiseResult == .success
    }
}
