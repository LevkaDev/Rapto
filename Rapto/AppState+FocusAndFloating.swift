//
//  AppState+FocusAndFloating.swift
//  Rapto
//
//  Focus mode zone, focus mode and floating windows.
//

import SwiftUI
import Combine
import Carbon
import os.log
import UserNotifications
extension AppState {
    // MARK: - Focus Mode Zone
    
    func saveFocusModeZone() {
        if let zone = focusModeZone {
            let dict: [String: CGFloat] = [
                "x": zone.origin.x,
                "y": zone.origin.y,
                "width": zone.width,
                "height": zone.height
            ]
            UserDefaults.standard.set(dict, forKey: "focusModeZone")
        } else {
            UserDefaults.standard.removeObject(forKey: "focusModeZone")
        }
    }
    
    func loadFocusModeZone() {
        if let dict = UserDefaults.standard.dictionary(forKey: "focusModeZone"),
           let x = dict["x"] as? CGFloat,
           let y = dict["y"] as? CGFloat,
           let width = dict["width"] as? CGFloat,
           let height = dict["height"] as? CGFloat {
            focusModeZone = CGRect(x: x, y: y, width: width, height: height)
        }
    }
    
    func loadFocusModeDoubleTapModifier() {
        let defaults = UserDefaults.standard
        if let enabled = defaults.object(forKey: "focusModeEnabled") as? Bool {
            focusModeEnabled = enabled
        }
        if let enabled = defaults.object(forKey: "focusModeDoubleTapEnabled") as? Bool {
            focusModeDoubleTapEnabled = enabled
        }
        minimizeOthersOnApply = defaults.bool(forKey: "minimizeOthersOnApply")
        if let rawValue = UserDefaults.standard.string(forKey: "focusModeDoubleTapModifier"),
           let modifier = FocusModeModifierKey(rawValue: rawValue) {
            focusModeDoubleTapModifier = modifier
        }
    }
    
    func loadFloatingDoubleTapSettings() {
        floatingDoubleTapEnabled = UserDefaults.standard.bool(forKey: "floatingDoubleTapEnabled")
        if let rawValue = UserDefaults.standard.string(forKey: "floatingDoubleTapModifier"),
           let modifier = FloatingModifierKey(rawValue: rawValue) {
            floatingDoubleTapModifier = modifier
        }
    }
    
    /// Clear focus zone (revert to full screen)
    func clearFocusZone() {
        focusModeZone = nil
        debugLog("AppState", "Focus zone cleared, reverting to full screen")
    }
    
    func startFocusZoneCreation() {
        isCreatingFocusZone = true
        isSelectingFocusZone = false
        tempZones = []
    }
    
    func cancelFocusZoneSelection() {
        isSelectingFocusZone = false
        isCreatingFocusZone = false
        tempZones = []
    }
    
    /// Save the first temp zone as focus zone (used in creation mode)
    func saveFocusZoneFromTemp(editedZone: Zone? = nil) {
        if let editedZone { updateTempZone(editedZone) }
        guard let firstZone = tempZones.first else {
            debugLog("AppState", "No temp zone to save as focus zone")
            return
        }
        focusModeZone = firstZone.relativeFrame
        isCreatingFocusZone = false
        tempZones = []
        debugLog("AppState", "Focus zone saved from temp: \(firstZone.relativeFrame)")
    }

    // MARK: - Focus Mode Setup

    func setupFocusMode() {
        bindFocusModeServiceIfNeeded()
        syncFocusModeServiceState()
    }

    /// Binds Focus Mode callbacks and `$focusedWindows` observation at most once per service instance.
    func bindFocusModeServiceIfNeeded() {
        guard let focusModeService else {
            focusModeCancellable = nil
            boundFocusModeServiceID = nil
            return
        }
        focusModeService.onWindowExpanded = { [weak self] windowID, targetFrame, screen in
            self?.didExpandFocusModeWindow(windowID: windowID, targetFrame: targetFrame, on: screen)
        }
        let serviceID = ObjectIdentifier(focusModeService)
        guard boundFocusModeServiceID != serviceID else { return }
        boundFocusModeServiceID = serviceID
        focusModeCancellable = focusModeService.$focusedWindows
            .map { Set($0.keys) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] ids in
                if ids.isEmpty {
                    self?.oneTimeHints.hideIfShowing(.focusMode)
                }
                self?.groupIndicatorManager?.updateIndicators()
            }
    }

    func syncFocusModeServiceState() {
        guard !isPaused else { return }
        if focusModeEnabled {
            bindFocusModeServiceIfNeeded()
            focusModeService?.doubleTapEnabled = focusModeDoubleTapEnabled
            focusModeService?.doubleTapModifier = focusModeDoubleTapModifier
            focusModeService?.customZone = focusModeZone
            focusModeService?.start()
        } else {
            focusModeService?.stop()
        }
        if shouldUpdateHotkeysOnPreferenceChange {
            updateFocusModeHotkey()
        }
    }

    // MARK: - Floating Window Restore & Filtering Policies

    /// Pure decision for how an unfloated (or Dock/fullscreen-returning) window should be restored.
    nonisolated enum FloatingRestoreAction: Equatable, Sendable {
        /// Screen is currently in Auto Tiling — retile it so the unfloated window joins cleanly.
        case retileAutoTiling(screenID: String, preserveFloatedLayout: Bool)
        /// Original Manual slot on the same screen, desktop, and template is empty — assign directly.
        case assignToEmptySlot(screenID: String, slotIndex: Int)
        /// Original Manual slot on the same screen, desktop, and template is occupied — join as a group
        /// without overwriting existing slot occupants.
        case joinOccupiedSlot(screenID: String, slotIndex: Int)
        /// Original Manual slot is occupied (when solo before floating) or template changed on the same
        /// screen/desktop — take an available empty slot instead of overwriting or stacking unnecessarily.
        case assignToAlternateEmptySlot(screenID: String, slotIndex: Int)
        /// Restore the window's pre-float CG frame without mutating any active layout slots.
        case restoreOriginalFrame
        /// Original monitor is disconnected — keep the window where macOS placed it.
        case keepCurrentFrame
    }

    /// Pure decision for which screen an unfloated window should evaluate.
    /// Uses `origin.screenID` only while that display is connected and still showing `origin.spaceID`;
    /// otherwise falls back to the screen the window physically occupies (`currentScreenID`) so an
    /// unrelated desktop Space on another monitor is never touched.
    nonisolated static func floatingRestoreTargetScreen(
        originScreenID: String?,
        originSpaceID: String?,
        originScreenConnected: Bool,
        originScreenLiveSpaceID: String?,
        currentScreenID: String,
        currentScreenLiveSpaceID: String?
    ) -> (targetScreenID: String, originContextMatches: Bool) {
        if let originScreenID {
            guard originScreenConnected,
                  let originScreenLiveSpaceID,
                  originSpaceID == nil || originSpaceID == originScreenLiveSpaceID else {
                return (currentScreenID, false)
            }
            return (originScreenID, true)
        }
        guard let currentScreenLiveSpaceID else {
            return (currentScreenID, originSpaceID == nil)
        }
        let spaceMatches = originSpaceID == nil || originSpaceID == currentScreenLiveSpaceID
        return (currentScreenID, spaceMatches)
    }

    /// Evaluates how to restore a floating window without ever overwriting another window in a slot
    /// or mutating a layout that belongs to a different desktop, mode, or template.
    nonisolated static func floatingRestoreAction(
        origin: FloatingWindowOrigin,
        originContextMatches: Bool,
        hasAuthoritativeSpaceState: Bool = true,
        targetScreenID: String,
        targetScreenMode: TilingMode,
        currentSpaceID: String,
        isLayoutActive: Bool,
        layoutBelongsToCurrentSpace: Bool,
        currentTemplateID: UUID?,
        slotWindowCounts: [Int],
        isGroupingEnabled: Bool
    ) -> FloatingRestoreAction {
        // When macOS Spaces state could not be read reliably, never act on cached screen mode
        // or stale slot state — keep the window right where it sits.
        guard hasAuthoritativeSpaceState else {
            return .keepCurrentFrame
        }

        let spaceMatches = originContextMatches && (origin.spaceID == nil || origin.spaceID == currentSpaceID)

        if targetScreenMode == .autoTiling {
            return .retileAutoTiling(
                screenID: targetScreenID,
                preserveFloatedLayout: spaceMatches
            )
        }

        // When the origin display was disconnected or switched to a different desktop Space,
        // keep the window where it sits on its current screen instead of moving it to stale
        // coordinates from another display or desktop.
        guard spaceMatches else {
            return .keepCurrentFrame
        }

        guard let slotIndex = origin.slotIndex else {
            return .restoreOriginalFrame
        }

        guard targetScreenMode == .manualAssignment,
              isLayoutActive,
              layoutBelongsToCurrentSpace,
              !slotWindowCounts.isEmpty else {
            return .restoreOriginalFrame
        }

        let templateMatches: Bool
        if let originTemplateID = origin.templateID {
            if let currentTemplateID {
                templateMatches = PredefinedTemplates.canonicalID(for: currentTemplateID)
                    == PredefinedTemplates.canonicalID(for: originTemplateID)
            } else {
                templateMatches = false
            }
        } else {
            templateMatches = true
        }

        if templateMatches, slotWindowCounts.indices.contains(slotIndex) {
            if slotWindowCounts[slotIndex] == 0 {
                return .assignToEmptySlot(screenID: targetScreenID, slotIndex: slotIndex)
            }
            if origin.wasGrouped {
                if isGroupingEnabled {
                    return .joinOccupiedSlot(screenID: targetScreenID, slotIndex: slotIndex)
                }
                if let emptySlot = slotWindowCounts.firstIndex(of: 0) {
                    return .assignToAlternateEmptySlot(screenID: targetScreenID, slotIndex: emptySlot)
                }
                return .restoreOriginalFrame
            }
            // Window was solo in `slotIndex`, and another window has since taken that slot.
            // Never overwrite the current occupant: prefer an empty slot if one exists, else
            // join `slotIndex` as a group (when grouping is enabled), else fall back to original frame.
            if let emptySlot = slotWindowCounts.firstIndex(of: 0) {
                return .assignToAlternateEmptySlot(screenID: targetScreenID, slotIndex: emptySlot)
            }
            if isGroupingEnabled {
                return .joinOccupiedSlot(screenID: targetScreenID, slotIndex: slotIndex)
            }
            return .restoreOriginalFrame
        }

        // Template changed (or original slot no longer exists) on the same Manual desktop:
        // take an empty slot if available, otherwise restore the original frame without disturbing slots.
        if let emptySlot = slotWindowCounts.firstIndex(of: 0) {
            return .assignToAlternateEmptySlot(screenID: targetScreenID, slotIndex: emptySlot)
        }
        return .restoreOriginalFrame
    }

    /// Centralized candidate filter for automatic Manual layout assignment and restoration.
    /// Floating windows stay independent unless the user explicitly selects them in the Manual overlay.
    nonisolated static func manualCandidateWindows(
        _ windows: [WindowInfo],
        floatingWindowIDs: Set<CGWindowID>,
        prioritizedWindows: [WindowInfo] = []
    ) -> [WindowInfo] {
        let nonFloating = floatingWindowIDs.isEmpty
            ? windows
            : windows.filter { !floatingWindowIDs.contains($0.windowID) }
        guard !prioritizedWindows.isEmpty else { return nonFloating }

        let nonFloatingByID = Dictionary(
            nonFloating.map { ($0.windowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var seen = Set<CGWindowID>()
        var ordered: [WindowInfo] = []
        ordered.reserveCapacity(nonFloating.count)

        for window in prioritizedWindows {
            if let fresh = nonFloatingByID[window.windowID], seen.insert(fresh.windowID).inserted {
                ordered.append(fresh)
            }
        }
        for window in nonFloating where seen.insert(window.windowID).inserted {
            ordered.append(window)
        }
        return ordered
    }

    /// Excludes currently floating windows (and hidden floating windows awaiting `returnPendingWindows()`)
    /// from automatic layout placement and restoration.
    func excludingFloatingWindows(_ windows: [WindowInfo], prioritizedWindows: [WindowInfo] = []) -> [WindowInfo] {
        Self.manualCandidateWindows(
            windows,
            floatingWindowIDs: floatingWindowService?.getFloatingAndPendingReturnWindowIDs() ?? [],
            prioritizedWindows: prioritizedWindows
        )
    }

    /// Explicitly clears floating state and any pending Dock/fullscreen return when the user places
    /// a window into a layout (for example, by picking it in the Manual overlay or running `rapto move slot`).
    @discardableResult
    func unfloatWindowWithoutRestoring(_ windowID: CGWindowID) -> Bool {
        let cleared = floatingWindowService?.unfloatWithoutRestoring(windowID: windowID) ?? false
        if cleared {
            autoTilingService?.forgetFloatedLayout(for: windowID)
            autoTilingService?.forgetWindow(windowID)
        }
        return cleared
    }

    // MARK: - Floating Window Setup
    
    /// Wires FloatingWindowService callbacks without starting global event monitors.
    func wireFloatingWindowCallbacks() {
        floatingWindowService?.onFloatStateChanging = { [weak self] windowID in
            self?.focusModeService?.forgetWindow(windowID)
        }
        floatingWindowService?.isWindowLocked = { [weak self] windowID in
            self?.focusModeService?.isFocusedWindow(windowID) == true
        }
        floatingWindowService?.yieldsDoubleTap = { [weak self] flags in
            self?.focusModeService?.isDoubleTapModifierHeld(flags) == true
        }
        focusModeService?.isWindowFloating = { [weak self] windowID in
            self?.floatingWindowService?.isFloating(windowID: windowID) == true
        }

        floatingWindowService?.onRestoreWindow = { [weak self] window, origin in
            guard let self else { return false }
            return self.restoreFloatingWindow(window, origin: origin)
        }
        floatingWindowService?.onDoubleTap = { [weak self] window in
            self?.toggleFloating(window)
        }
    }

    /// Wires the floating window callbacks and double-tap monitoring.
    /// The floating hotkey itself is registered by applyHotkeyPreset() from the preset bindings.
    func setupFloatingWindowHotkey() {
        wireFloatingWindowCallbacks()
        
        floatingWindowService?.doubleTapEnabled = floatingDoubleTapEnabled
        floatingWindowService?.doubleTapModifier = floatingDoubleTapModifier
        floatingWindowService?.updateDoubleTapMonitoring()

        doubleClickGuard.ownsDoubleClick = { [weak self] flags in
            guard let self, !self.isPaused else { return false }
            return self.floatingWindowService?.isDoubleTapModifierHeld(flags) == true
                || self.focusModeService?.isDoubleTapModifierHeld(flags) == true
        }
        doubleClickGuard.onHiddenClick = { [weak self] event in
            self?.focusModeService?.handleHiddenClick(event)
            self?.floatingWindowService?.handleHiddenClick(event)
        }
        doubleClickGuard.start()
        SettingsWindowDetector.shared.start()
    }
    
    @discardableResult
    func toggleFloatingWindow() -> RaptoActionResult {
        guard !isPaused else {
            return .failed(RaptoCommandExecutor.pausedErrorMessage)
        }
        guard floatingWindowService != nil else {
            return .failed("Floating window service is unavailable.")
        }
        guard let frontPID = frontmostAppPIDProvider?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            debugLog("AppState"," No frontmost application")
            return .failed("No active window found to float.")
        }
        
        let windows = activeWindowsProvider?() ?? windowManager.enumerateWindows()
        let frontWindow: WindowInfo?
        if let frontID = spaceBarController.frontmostWindowID(),
           let exact = windows.first(where: { $0.windowID == frontID && $0.ownerPID == frontPID }) {
            frontWindow = exact
        } else {
            frontWindow = windows.first(where: { $0.ownerPID == frontPID })
        }
        guard let frontWindow else {
            debugLog("AppState"," No window found for frontmost app")
            return .failed("No active window found to float.")
        }
        return toggleFloating(frontWindow)
    }
    
    @discardableResult
    func toggleFloating(_ frontWindow: WindowInfo) -> RaptoActionResult {
        guard !isPaused else {
            return .failed(RaptoCommandExecutor.pausedErrorMessage)
        }
        guard let floatingWindowService else {
            return .failed("Floating window service is unavailable.")
        }
        if floatingWindowService.isFloating(windowID: frontWindow.windowID) {
            floatingWindowService.unfloat(window: frontWindow)
            return .performed("Unfloated \(frontWindow.ownerName)")
        }
        
        let windowScreen = screenManager.screen(for: frontWindow)
        let detectedScreenID = screenManager.identifier(for: windowScreen)
        let tracked = layoutManager.state(forScreenID: detectedScreenID).slotIndex(for: frontWindow.windowID)
            .map { (screenID: detectedScreenID, slotIndex: $0) }
            ?? layoutManager.findWindowAcrossScreens(frontWindow.windowID)

        let screenID = tracked?.screenID ?? detectedScreenID
        let originScreen = screenManager.screen(for: screenID) ?? windowScreen
        let currentSpaceID = spaceID(for: originScreen)
        
        let screenState = layoutManager.state(forScreenID: screenID)
        let slotIndex = tracked?.slotIndex
        var wasGrouped = false
        let originTemplateID: UUID? = slotIndex != nil ? screenState.template?.id : nil
        let originSpaceID: String? = slotIndex != nil ? (screenState.spaceID ?? currentSpaceID) : currentSpaceID
        
        let isAutoTiling = isAutoTilingScreen(screenID)
        if let slotIndex = slotIndex {
            let slot = screenState.slots[slotIndex]
            wasGrouped = slot.hasGroup
            if isAutoTiling {
                autoTilingService?.rememberLayout(beforeFloating: frontWindow.windowID, forScreenID: screenID)
            }
            
            layoutManager.removeWindow(frontWindow.windowID, forScreenID: screenID)
            if !isAutoTiling && mode(for: originScreen) == .manualAssignment {
                layoutManager.saveLayoutInfo(forSpaceID: currentSpaceID, screenID: screenID)
            }
            debugLog("AppState"," Removed window from slot \(slotIndex) on screen \(screenID) before floating")
            
            groupIndicatorManager?.updateIndicators()
        }
        
        floatingWindowService.float(
            window: frontWindow,
            slotIndex: slotIndex,
            wasGrouped: wasGrouped,
            screenID: screenID,
            spaceID: originSpaceID,
            templateID: originTemplateID
        )
        if isAutoTiling, slotIndex != nil {
            autoTilingService?.retileAfterFloating(frontWindow.windowID, forScreenID: screenID)
        } else {
            autoTilingService?.forgetWindow(frontWindow.windowID)
        }
        return .performed("Floated \(frontWindow.ownerName)")
    }
    
    /// Safely restores an unfloated window (or one returning from Dock/fullscreen) based on live
    /// screen, desktop, mode, template, and slot occupancy. Returns `true` if restoration was handled
    /// (or intentionally kept at the current frame), or `false` to restore `origin.frame`.
    @discardableResult
    func restoreFloatingWindow(_ window: WindowInfo, origin: FloatingWindowOrigin) -> Bool {
        let syncResult = startsServices ? spaceManager.syncSpacesResult() : .unchanged
        let windowScreen = screenManager.screen(for: window)
        let currentScreenID = screenManager.identifier(for: windowScreen)
        let connectedOriginScreen = origin.screenID.flatMap { screenManager.screen(for: $0) }

        let currentScreenLiveSpaceID: String?
        let originScreenLiveSpaceID: String?
        if syncResult == .unavailable {
            currentScreenLiveSpaceID = nil
            originScreenLiveSpaceID = nil
        } else if startsServices {
            currentScreenLiveSpaceID = spaceManager.authoritativeSpaceID(
                forDisplayID: screenManager.displayIdentifier(for: windowScreen)
            )
            originScreenLiveSpaceID = connectedOriginScreen.flatMap {
                spaceManager.authoritativeSpaceID(forDisplayID: screenManager.displayIdentifier(for: $0))
            }
        } else {
            currentScreenLiveSpaceID = spaceID(for: windowScreen)
            originScreenLiveSpaceID = connectedOriginScreen.map { spaceID(for: $0) }
        }

        let targetSelection = Self.floatingRestoreTargetScreen(
            originScreenID: origin.screenID,
            originSpaceID: origin.spaceID,
            originScreenConnected: connectedOriginScreen != nil,
            originScreenLiveSpaceID: originScreenLiveSpaceID,
            currentScreenID: currentScreenID,
            currentScreenLiveSpaceID: currentScreenLiveSpaceID
        )
        let targetScreenID = targetSelection.targetScreenID
        let originContextMatches = targetSelection.originContextMatches
        let targetScreen = screenManager.screen(for: targetScreenID) ?? windowScreen

        let targetLiveSpaceID = (targetScreenID == currentScreenID ? currentScreenLiveSpaceID : originScreenLiveSpaceID)
        let hasAuthoritativeSpaceState = syncResult != .unavailable && targetLiveSpaceID != nil
        let currentSpaceID = targetLiveSpaceID ?? spaceID(for: targetScreen)
        let targetScreenMode: TilingMode = isAutoTilingScreen(targetScreenID)
            ? .autoTiling
            : mode(for: targetScreen)
        let screenState = layoutManager.state(forScreenID: targetScreenID)
        let slotWindowCounts = screenState.slots.map { slot in
            slot.windows.filter { $0.windowID != window.windowID }.count
        }

        let action = Self.floatingRestoreAction(
            origin: origin,
            originContextMatches: originContextMatches,
            hasAuthoritativeSpaceState: hasAuthoritativeSpaceState,
            targetScreenID: targetScreenID,
            targetScreenMode: targetScreenMode,
            currentSpaceID: currentSpaceID,
            isLayoutActive: screenState.isActive,
            layoutBelongsToCurrentSpace: screenState.belongsTo(spaceID: currentSpaceID),
            currentTemplateID: screenState.template?.id,
            slotWindowCounts: slotWindowCounts,
            isGroupingEnabled: isGroupingEnabled
        )

        switch action {
        case .retileAutoTiling(let screenID, let preserveFloatedLayout):
            debugLog("AppState", " '\(window.title)' stops floating, Auto Tiling retiles screen \(screenID) (preserveLayout=\(preserveFloatedLayout))")
            if !preserveFloatedLayout {
                autoTilingService?.forgetFloatedLayout(for: window.windowID)
            }
            // Only move back to `origin.frame` when the origin screen & Space still match;
            // never pull a window across displays onto a different desktop Space.
            if startsServices, originContextMatches, (origin.slotIndex == nil || currentScreenID != screenID) {
                _ = accessibilityService.setWindowFrame(window, frame: origin.frame)
            }
            autoTilingService?.retileAfterUnfloating(window.windowID, forScreenID: screenID)
            return true

        case .assignToEmptySlot(let screenID, let slotIndex),
             .assignToAlternateEmptySlot(let screenID, let slotIndex):
            layoutManager.assignWindow(window, to: slotIndex, forScreenID: screenID)
            if startsServices {
                positionWindowInZone(window, zoneIndex: slotIndex, forScreenID: screenID)
                setupAXObserver(for: window.ownerPID)
            }
            layoutManager.saveLayoutInfo(forSpaceID: currentSpaceID, screenID: screenID)
            windowResizeService?.setManagedLayout(windows: layoutManager.state(forScreenID: screenID).allWindows)
            groupIndicatorManager?.updateIndicators()
            windowHighlightService?.refresh()
            debugLog("AppState"," Restored '\(window.title)' to empty slot \(slotIndex) on screen \(screenID)")
            return true

        case .joinOccupiedSlot(let screenID, let slotIndex):
            layoutManager.addWindowToSlot(window, slotIndex: slotIndex, forScreenID: screenID)
            layoutManager.setActiveWindow(window.windowID, in: slotIndex, forScreenID: screenID)
            if startsServices {
                positionWindowInZone(window, zoneIndex: slotIndex, forScreenID: screenID)
                setupAXObserver(for: window.ownerPID)
            }
            layoutManager.saveLayoutInfo(forSpaceID: currentSpaceID, screenID: screenID)
            windowResizeService?.setManagedLayout(windows: layoutManager.state(forScreenID: screenID).allWindows)
            groupIndicatorManager?.updateIndicators()
            windowHighlightService?.refresh()
            debugLog("AppState"," Joined '\(window.title)' into occupied slot \(slotIndex) on screen \(screenID) without overwriting existing windows")
            return true

        case .restoreOriginalFrame:
            debugLog("AppState"," Restoring '\(window.title)' to original frame (layout/mode changed or slot unavailable)")
            return false

        case .keepCurrentFrame:
            debugLog("AppState"," Origin display or desktop changed for '\(window.title)'; keeping current frame")
            return true
        }
    }
    
    func isWindowFloating(windowID: CGWindowID) -> Bool {
        floatingWindowService?.isFloating(windowID: windowID) ?? false
    }

    func hasPendingFloatingReturn(windowID: CGWindowID) -> Bool {
        floatingWindowService?.hasPendingReturn(windowID: windowID) == true
    }

    func isWindowFloatingOrPendingReturn(windowID: CGWindowID) -> Bool {
        isWindowFloating(windowID: windowID) || hasPendingFloatingReturn(windowID: windowID)
    }
}
