//
//  AppState+Hotkeys.swift
//  Rapto
//
//  Global shortcuts, layout shortcuts and shortcut presets.
//

import SwiftUI
import Combine
import Carbon
import os.log
import UserNotifications

private let logger = Logger(subsystem: "app.rapto.mac", category: "AppState")
extension AppState {
    // MARK: - Hotkey Setup
    
    /// Does nothing. The overlay and window-move hotkeys are registered by applyHotkeyPreset from the preset bindings.
    func setupHotkey() {
    }
    
    func setupGroupCyclingHotkeys() {
        debugLog("AppState"," setupGroupCyclingHotkeys: isGroupingEnabled=\(isGroupingEnabled)")
        updateGroupCyclingHotkey()
    }

    private var shortcutStorage: HotkeyPresetStorage {
        HotkeyPresetStorage(userDefaults: layoutManager.storageDefaults)
    }

    var shortcutEditorState: HotkeyPresetState {
        shortcutRecoveryState ?? shortcutStorage.loadState()
    }

    var settingsRecoveryMessage: String? {
        profileRecoveryNotice ?? (shortcutRecoveryState == nil ? nil : ShortcutMessages.recovery)
    }

    var profileRecoveryNotice: String? {
        if profileRecoveryRequired { return ProfilePatch.recoveryMessage }
        return nil
    }

    var canEditShortcuts: Bool {
        shortcutRecoveryState == nil && settingsImportState == .idle
    }

    func retryShortcut(_ action: HotkeyAction, key: HotkeyBinding) {
        guard canEditShortcuts, !isPaused, !isRecordingShortcut, !hotkeyManager.isSuspended else { return }
        guard !profileApplyInProgress, !profileRecoveryRequired else { return }
        let saved = shortcutStorage.loadState(repair: false)
        guard saved.type == activeHotkeyPreset, saved.bindings[action] == key else { return }
        hotkeyManager.directional.retry(action, key: key, register: hotkeyManager.registerDirection)
    }

    func saveShortcutEdit(_ next: HotkeyPresetState, replacing previous: HotkeyPresetState) -> HotkeyPresetState {
        if let shortcutRecoveryState { return shortcutRecoveryState }
        // The import panel can run the event loop, and a CLI import leaves
        // a short interval before the outgoing application exits.
        guard settingsImportState == .idle, next != previous else { return previous }
        switch shortcutStorage.save(next, replacing: previous) {
        case .saved:
            if shouldManageHotkeys { applyHotkeyPreset(next.type) }
            else { activeHotkeyPreset = next.type }
            return next
        case .stale:
            return shortcutStorage.loadState(repair: false)
        case .recoveryRequired:
            shortcutRecoveryState = previous
            return previous
        }
    }

    func currentHotkeyPreset() -> HotkeyPreset {
        if let override = hotkeyPresetOverride {
            return override
        }
        if let shortcutRecoveryState { return shortcutRecoveryState.preset }
        return activeHotkeyPreset == .custom
            ? shortcutStorage.loadCustomPreset()
            : HotkeyPreset.preset(for: activeHotkeyPreset)
    }

    func updateFocusModeHotkey(using preset: HotkeyPreset? = nil) {
        guard focusModeEnabled,
              let fullscreen = (preset ?? currentHotkeyPreset()).bindings[.toggleFullscreen] else {
            hotkeyManager.unregisterFullscreenHotkey()
            return
        }
        hotkeyManager.registerFullscreenHotkey(
            keyCode: fullscreen.keyCode,
            modifiers: fullscreen.modifiers
        ) { [weak self] in
            Task { @MainActor in
                self?.toggleFullscreen()
            }
        }
    }

    func updateGroupCyclingHotkey(using preset: HotkeyPreset? = nil) {
        guard isGroupingEnabled,
              let forward = (preset ?? currentHotkeyPreset()).bindings[.cycleGroupForward] else {
            hotkeyManager.unregisterGroupCyclingHotkeys()
            return
        }
        hotkeyManager.registerGroupCyclingHotkey(
            keyCode: forward.keyCode,
            modifiers: forward.modifiers
        ) { [weak self] in
            Task { @MainActor in
                self?.cycleActiveWindowGroup(direction: .forward)
            }
        }
    }

    func updateMultiMonitorHotkeys(using preset: HotkeyPreset? = nil) {
        guard screenManager.isMultiMonitor else {
            hotkeyManager.unregisterWindowMoveHotkeys()
            return
        }
        let resolvedPreset = preset ?? currentHotkeyPreset()
        var moveToScreenBindings: [(keyCode: UInt32, modifiers: UInt32, direction: HotkeyManager.MoveToScreenDirection)] = []
        if let moveLeft = resolvedPreset.bindings[.moveToScreenLeft] {
            moveToScreenBindings.append((moveLeft.keyCode, moveLeft.modifiers, .left))
        }
        if let moveRight = resolvedPreset.bindings[.moveToScreenRight] {
            moveToScreenBindings.append((moveRight.keyCode, moveRight.modifiers, .right))
        }
        if moveToScreenBindings.isEmpty {
            hotkeyManager.unregisterWindowMoveHotkeys()
        } else {
            hotkeyManager.registerWindowMoveHotkeysWithBindings(moveToScreenBindings) { [weak self] direction in
                Task { @MainActor in
                    self?.moveWindowToScreen(direction: direction)
                }
            }
        }
    }
    
    private func toggleGroupForFrontmostWindow() {
        guard !isPaused, isGroupingEnabled else { return }
        let windows = activeWindowsProvider?() ?? windowManager.enumerateWindows()
        guard let focusedWindow = resolveFocusedWindowForAction(in: windows) else {
            logger.warning("toggleGroup: no window found for frontmost app")
            return
        }
        
        let windowScreen = screenManager.screen(for: focusedWindow)
        let screenID = screenManager.identifier(for: windowScreen)
        
        guard let result = layoutManager.toggleGroupSameApp(
            frontmostWindowID: focusedWindow.windowID,
            forScreenID: screenID
        ) else {
            logger.warning("toggleGroup: toggle operation failed")
            return
        }
        
        if !result.didPerformAction {
            logger.debug("toggleGroup: no action needed (only 1 window)")
            return
        }
        
        logger.info("toggleGroup: \(result.wasGrouping ? "GROUPED" : "UNGROUPED") windows, logical count: \(result.logicalWindowCount)")
        
        for (slotIndex, window) in result.windowsToReposition {
            let screenState = layoutManager.state(forScreenID: screenID)
            guard slotIndex < screenState.slots.count else { continue }
            
            let slot = screenState.slots[slotIndex]
            _ = accessibilityService.setWindowFrame(window, frame: slot.frame)
            logger.debug("Repositioned window \(window.windowID) to slot \(slotIndex + 1)")
        }
        
        if result.wasGrouping {
            // The template is not changed on group; the user or the next redistribution changes it
        } else {
            // The windows are already positioned; the template changes on the next window event
        }
        
        groupIndicatorManager?.updateIndicators()
    }
    
    func toggleGroupIndicatorsVisibility() {
        groupIndicatorsHidden.toggle()
        debugLog("AppState", "Group indicators \(groupIndicatorsHidden ? "hidden" : "visible")")
    }
    
    private func directionLabel(_ direction: HotkeyManager.SwapDirection) -> String {
        switch direction {
        case .left: return "left"
        case .right: return "right"
        case .up: return "above"
        case .down: return "below"
        }
    }

    private func raiseWindowForAction(_ window: WindowInfo, useZOrder: Bool) -> Bool {
        if let actionRaiseWindowHandler {
            return actionRaiseWindowHandler(window, useZOrder)
        }
        return useZOrder
            ? accessibilityService.raiseWindowByZOrder(window)
            : accessibilityService.raiseWindow(window)
    }

    func resolveFocusedWindowForAction(in windows: [WindowInfo]) -> WindowInfo? {
        guard let focusedPID = frontmostAppPIDProvider?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            return nil
        }
        if startsServices || spaceBarController.focusedWindowIDProvider != nil,
           let frontID = spaceBarController.frontmostWindowID(),
           let exact = windows.first(where: { $0.windowID == frontID && $0.ownerPID == focusedPID }) {
            return exact
        }
        // Some apps report a focused position but no window ID. The first
        // window in stacking order can be on a different display.
        let candidates = windows.filter { $0.ownerPID == focusedPID }
        guard candidates.count > 1,
              let position = focusedWindowPositionProvider?(focusedPID)
                ?? (startsServices ? accessibilityService.getFocusedWindowPosition(for: focusedPID) : nil)
        else { return candidates.first }
        return candidates.min {
            hypot($0.frame.minX - position.x, $0.frame.minY - position.y)
                < hypot($1.frame.minX - position.x, $1.frame.minY - position.y)
        }
    }

    /// The group member that has the keyboard. A slot can hold several windows of one app at the
    /// same position, so only the window ID tells them apart. The first one is used if the app
    /// doesn't report it.
    func focusedMember(of windows: [WindowInfo], pid: pid_t) -> WindowInfo? {
        let members = windows.filter { $0.ownerPID == pid }
        guard members.count > 1,
              startsServices || spaceBarController.focusedWindowIDProvider != nil,
              let focusedID = spaceBarController.keyboardFocusID(for: pid)
        else { return members.first }
        return members.first { $0.windowID == focusedID } ?? members.first
    }

    @discardableResult
    func cycleActiveWindowGroup(direction: CycleDirection) -> RaptoActionResult {
        guard !isPaused else {
            return .failed(RaptoCommandExecutor.pausedErrorMessage)
        }
        guard isGroupingEnabled else {
            return .failed("Window grouping is turned off in Settings.")
        }
        let windows = activeWindowsProvider?() ?? windowManager.enumerateWindows()
        guard let focusedWindow = resolveFocusedWindowForAction(in: windows) else {
            logger.warning("Cannot cycle - no window found for frontmost app")
            return .failed("No active window found to cycle.")
        }
        
        let windowScreen = screenManager.screen(for: focusedWindow)
        let screenID = screenManager.identifier(for: windowScreen)
        let currentSpaceID = spaceID(for: windowScreen)
        removeClosedManualGroupMembers(on: screenID, visibleWindows: windows)
        let screenState = layoutManager.state(forScreenID: screenID)
        
        guard mode(for: windowScreen) != .dragSnap,
              screenState.isActive,
              screenState.belongsTo(spaceID: currentSpaceID),
              let slotIndex = screenState.slotIndex(for: focusedWindow.windowID) else {
            let snapResult = cycleSnapGroup(of: focusedWindow, windows: windows, direction: direction)
            if !snapResult.isPerformed {
                logger.debug("No slot or snap group found for focused window on screen \(screenID)")
            }
            return snapResult
        }
        
        let slot = screenState.slots[slotIndex]
        guard slot.hasGroup else {
            logger.debug("Slot has no group to cycle")
            return .failed("The active window is not in a group.")
        }
        
        let visibleWindowIDs = Set(windows.map { $0.windowID })
        
        let visibleInSlot = slot.windows.filter { visibleWindowIDs.contains($0.windowID) }
        guard visibleInSlot.count > 1 else {
            debugLog("AppState", " Only \(visibleInSlot.count) visible window(s) in slot, cannot cycle")
            return .failed("Only one visible window is in this group.")
        }

        let now = Date()
        let cycleKey = "\(screenID)|\(slotIndex)"
        let anchorWindowID: CGWindowID
        if let pending = pendingSlotCycles[cycleKey],
           now.timeIntervalSince(pending.date) < DragSnapService.pendingCycleLifetime,
           visibleWindowIDs.contains(pending.toWindowID),
           focusedWindow.windowID == pending.fromWindowID {
            anchorWindowID = pending.toWindowID
        } else {
            anchorWindowID = focusedWindow.windowID
        }
        
        guard let newActiveWindow = layoutManager.cycleWindowsSkippingMinimized(
            in: slotIndex,
            direction: direction,
            visibleWindowIDs: visibleWindowIDs,
            forScreenID: screenID,
            currentWindowID: anchorWindowID
        ) else {
            return .failed("Could not cycle windows in this group.")
        }

        pendingSlotCycles[cycleKey] = (fromWindowID: focusedWindow.windowID, toWindowID: newActiveWindow.windowID, date: now)

        let updatedScreenState = layoutManager.state(forScreenID: screenID)
        let windowToRaise = activeWindowsProvider == nil
            ? (windowManager.refreshWindowInfo(for: newActiveWindow.windowID) ?? newActiveWindow)
            : newActiveWindow

        // Check if there are OTHER windows in the slot from the SAME app.
        // If so, raiseWindowByZOrder matches by _AXUIElementGetWindow / _AXWindowID or z-order
        // instead of position alone.
        let allSlotWindows = updatedScreenState.slots[slotIndex].windows
        let sameAppWindowsInSlot = allSlotWindows.filter { $0.ownerPID == newActiveWindow.ownerPID }
        let hasSameAppSiblings = sameAppWindowsInSlot.count > 1

        debugLog("AppState", " Raising window \(windowToRaise.windowID) (\(windowToRaise.ownerName)), direction=\(direction), hasSameAppSiblings=\(hasSameAppSiblings)")
        
        let raised = raiseWindowForAction(windowToRaise, useZOrder: hasSameAppSiblings)
        groupIndicatorManager?.updateIndicators()
        guard raised else {
            return .failed("Could not raise \(windowToRaise.ownerName).")
        }
        // MARK: - Workaround: delayed window order within one app
        // Cause: WindowServer can still report the old order after a raise.
        // Context: The app stays active, so no activation will refresh the highlight.
        if focusedWindow.ownerPID == windowToRaise.ownerPID && !groupIndicatorsHidden {
            debounceIndicatorUpdate()
        }
        return .performed("Switched to \(windowToRaise.ownerName)")
    }
    
    /// Cycles through windows stacked in a Drag to Snap group in `direction` using a stable ring order.
    /// - Parameter windows: visible windows, front to back
    private func cycleSnapGroup(
        of focusedWindow: WindowInfo,
        windows: [WindowInfo],
        direction: CycleDirection
    ) -> RaptoActionResult {
        guard let dragSnapService else {
            return .failed("The active window is not in a group.")
        }
        let frames = Dictionary(windows.map { ($0.windowID, $0.frame) }, uniquingKeysWith: { first, _ in first })
        let activeGroups = dragSnapService.snapGroups(windowFrames: frames)
        dragSnapService.pruneSnapGroupCycleOrders(activeKeys: Set(activeGroups.map(\.key)))
        guard let group = activeGroups.first(where: { $0.windowIDs.contains(focusedWindow.windowID) }) else {
            return .failed("The active window is not in a group.")
        }
        let members = windows.filter { group.windowIDs.contains($0.windowID) }
        guard members.count > 1 else {
            return .failed("Only one visible window is in this group.")
        }
        guard let nextID = dragSnapService.nextWindowInSnapGroup(
            groupKey: group.key,
            memberIDsInZOrder: members.map(\.windowID),
            currentWindowID: focusedWindow.windowID,
            direction: direction
        ), let next = members.first(where: { $0.windowID == nextID }) else {
            return .failed("Could not cycle windows in this group.")
        }
        
        let hasSameAppSiblings = members.contains { $0.windowID != next.windowID && $0.ownerPID == next.ownerPID }
        debugLog("AppState", " Cycling snap group \(group.key) (\(direction)): raising \(next.windowID) (\(next.ownerName)), hasSameAppSiblings=\(hasSameAppSiblings)")
        let raised = raiseWindowForAction(next, useZOrder: hasSameAppSiblings)
        groupIndicatorManager?.updateIndicators()
        let capturedPauseGen = pauseGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.isPaused, self.pauseGeneration == capturedPauseGen else { return }
            self.groupIndicatorManager?.updateIndicators()
        }
        guard raised else {
            return .failed("Could not raise \(next.ownerName).")
        }
        return .performed("Switched to \(next.ownerName)")
    }
    
    /// Setup swap and move-to-slot hotkeys using the current preset
    func setupSwapHotkeys() {
        guard !isPaused else { return }
        // For auto-tiling mode, don't require isActive - layout activates dynamically
        // For manual mode, require isActive
        // Check ANY screen has active layout, not just the default "state"
        let anyScreenHasActiveLayout = layoutManager.screensWithActiveLayouts.count > 0
        let shouldRegister = currentMode == .autoTiling || anyScreenHasActiveLayout || layoutManager.state.isActive
        
        debugLog("AppState"," setupSwapHotkeys: currentMode=\(currentMode.displayName), anyScreenHasActiveLayout=\(anyScreenHasActiveLayout), state.isActive=\(layoutManager.state.isActive), shouldRegister=\(shouldRegister)")
        
        guard shouldRegister else {
            debugLog("AppState"," Layout not active and not in auto-tiling mode, not registering swap hotkeys")
            return
        }
        
        let preset = currentHotkeyPreset()
        
        debugLog("AppState"," Registering swap and move hotkeys from preset: \(preset.type.rawValue)")
        
        registerDirections(.swap, from: preset)
        registerDirections(.move, from: preset)
    }
    
    @discardableResult
    func swapWithAdjacentSlot(direction: HotkeyManager.SwapDirection) -> RaptoActionResult {
        guard !isPaused else {
            return .failed(RaptoCommandExecutor.pausedErrorMessage)
        }
        guard let focusedPID = frontmostAppPIDProvider?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            debugLog("AppState"," Swap ignored - no frontmost application")
            return .failed("No active window found to swap.")
        }
        
        // Use AX API to get the REAL focused window position
        // CGWindowList data may be stale after a swap, but AX API always returns current position
        let focusedPos = focusedWindowPositionProvider?(focusedPID)
            ?? accessibilityService.getFocusedWindowPosition(for: focusedPID)
        guard let focusedPos else {
            debugLog("AppState"," Swap ignored - could not get focused window position from AX")
            return .failed("Could not determine the active window's position.")
        }
        
        debugLog("AppState"," Focused window AX position: \(focusedPos)")
        
        let focusedScreen = screenManager.screen(at: focusedPos) ?? screenForAction()
        let screenID = screenManager.identifier(for: focusedScreen)
        let currentSpaceID = spaceID(for: focusedScreen)
        
        let screenState = layoutManager.state(forScreenID: screenID)
        guard screenState.isActive, screenState.belongsTo(spaceID: currentSpaceID) else {
            debugLog("AppState"," Swap ignored - no active layout on screen \(screenID)")
            return .failed("No active layout on \(focusedScreen.localizedName).")
        }
        
        debugLog("AppState"," 📊 BEFORE swap - slots on \(screenID):")
        for (i, slot) in screenState.slots.enumerated() {
            let windowIDs = slot.windows.map { $0.windowID }
            let frames = slot.windows.map { "(\(Int($0.frame.origin.x)),\(Int($0.frame.origin.y)))" }
            debugLog("AppState","   slot[\(i)]: \(windowIDs) frames: \(frames)")
        }
        
        // Find the slot that contains the focused position
        // This uses layoutManager.screenStates which is always up-to-date after swaps,
        // unlike CGWindowList which may have stale frame data
        // The nearest slot, so that two windows of one app side by side are told apart
        let sourceSlotIndex = screenState.findSlotIndex(forPID: focusedPID, windowOrigin: focusedPos)
        let focusedWindow = sourceSlotIndex.flatMap { index in
            focusedMember(of: screenState.slots[index].windows, pid: focusedPID)
        }
        
        guard let sourceSlotIndex = sourceSlotIndex, focusedWindow != nil else {
            debugLog("AppState"," Swap ignored - focused window not found in any slot on screen \(screenID)")
            return .failed("The active window is not in a layout slot.")
        }
        
        guard let targetSlotIndex = screenState.adjacentSlotIndex(from: sourceSlotIndex, direction: direction, forFocus: false) else {
            debugLog("AppState"," Swap ignored - no adjacent slot found in direction \(direction)")
            return .failed("No adjacent slot \(directionLabel(direction)) of Slot \(sourceSlotIndex + 1).")
        }
        
        debugLog("AppState"," Swapping active window from slot \(sourceSlotIndex) with slot \(targetSlotIndex) on screen \(screenID) (direction: \(direction))")
        return swapSlots(sourceSlotIndex, targetSlotIndex, on: focusedScreen, sourceWindowID: focusedWindow?.windowID)
    }

    /// Swaps the active (primary) windows of two slots on `screen` in one parallel frame batch.
    @discardableResult
    func swapSlots(
        _ sourceSlotIndex: Int, _ targetSlotIndex: Int, on screen: NSScreen, sourceWindowID: CGWindowID? = nil
    ) -> RaptoActionResult {
        guard !isPaused else {
            return .failed(RaptoCommandExecutor.pausedErrorMessage)
        }
        let screenID = screenManager.identifier(for: screen)
        let currentSpaceID = spaceID(for: screen)
        let preSwapState = layoutManager.state(forScreenID: screenID)
        guard preSwapState.isActive, preSwapState.belongsTo(spaceID: currentSpaceID) else {
            return .failed("No active layout on \(screen.localizedName).")
        }
        guard preSwapState.slots.indices.contains(sourceSlotIndex),
              preSwapState.slots.indices.contains(targetSlotIndex) else {
            return .failed("Slot number out of range (available: 1–\(preSwapState.slots.count)).")
        }
        guard sourceSlotIndex != targetSlotIndex else {
            return .performed("Slot \(sourceSlotIndex + 1) is already in place")
        }

        let sourceSlot = preSwapState.slots[sourceSlotIndex]
        let window1: WindowInfo?
        if let sourceWindowID {
            guard let selected = sourceSlot.windows.first(where: { $0.windowID == sourceWindowID }) else {
                return .failed("The selected window is no longer in the source slot.")
            }
            window1 = selected
        } else {
            window1 = sourceSlot.primaryWindow
        }
        let window2 = preSwapState.slots[targetSlotIndex].primaryWindow
        guard window1 != nil || window2 != nil else {
            return .failed("Both Slot \(sourceSlotIndex + 1) and Slot \(targetSlotIndex + 1) are empty.")
        }

        guard windowSwapService?.hasPendingMove(forScreenID: screenID) != true else {
            return .failed("A window is still moving. Try again in a moment.")
        }
        for window in [window1, window2].compactMap({ $0 }) {
            if let error = WindowAccess.explicitActionError(pid: window.ownerPID) { return .failed(error) }
            if focusModeService?.isFocusedWindow(window.windowID) == true
                || focusModeService?.hasPendingReturn(windowID: window.windowID) == true {
                return .failed("Wait for the window to return from Focus Mode before swapping.")
            }
        }
        let targetFrame = preSwapState.slots[targetSlotIndex].frame
        let sourceFrame = sourceSlot.frame
        let swapped = accessibilityService.swapWindowFrames(
            source: window1, target: window2, sourceFrame: sourceFrame, targetFrame: targetFrame,
            transition: { [weak self] moving in
                if moving {
                    self?.windowHighlightService?.beginLayoutTransition()
                } else {
                    self?.windowHighlightService?.endLayoutTransition()
                }
            },
            apply: actionSetWindowFramesHandler
        )
        guard swapped else {
            return .failed("Could not swap Slot \(sourceSlotIndex + 1) and Slot \(targetSlotIndex + 1).")
        }

        // Do not reorder a group until every participant has landed.
        if let sourceWindowID, sourceWindowID != sourceSlot.primaryWindow?.windowID {
            layoutManager.setActiveWindow(sourceWindowID, in: sourceSlotIndex, forScreenID: screenID)
        }
        _ = layoutManager.swapActiveWindowsOnly(slot1Index: sourceSlotIndex, slot2Index: targetSlotIndex, forScreenID: screenID)
        if let window1 {
            layoutManager.updateWindowFrame(window1.windowID, newFrame: targetFrame, forScreenID: screenID)
        }
        if let window2 {
            layoutManager.updateWindowFrame(window2.windowID, newFrame: sourceFrame, forScreenID: screenID)
        }

        let afterState = layoutManager.state(forScreenID: screenID)
        debugLog("AppState"," 📊 AFTER swap - slots on \(screenID):")
        for (i, slot) in afterState.slots.enumerated() {
            let windowIDs = slot.windows.map { $0.windowID }
            let frames = slot.windows.map { "(\(Int($0.frame.origin.x)),\(Int($0.frame.origin.y)))" }
            debugLog("AppState","   slot[\(i)]: \(windowIDs) frames: \(frames)")
        }

        let screenSpaceID = spaceID(for: screen)
        layoutManager.saveLayoutInfo(forSpaceID: screenSpaceID, screenID: screenID)

        groupIndicatorManager?.updateIndicators()

        debugLog("AppState"," ✅ Swap complete")
        return .performed("Swapped Slot \(sourceSlotIndex + 1) and Slot \(targetSlotIndex + 1)")
    }
    
    /// Move the focused window to an adjacent slot without swapping (Option+Shift+Arrows in the default preset)
    @discardableResult
    func moveToAdjacentSlot(direction: HotkeyManager.SwapDirection) -> RaptoActionResult {
        guard !isPaused else {
            return .failed(RaptoCommandExecutor.pausedErrorMessage)
        }
        guard let focusedPID = frontmostAppPIDProvider?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            debugLog("AppState"," Move ignored - no frontmost application")
            return .failed("No active window found to move.")
        }
        
        // Use AX API to get the REAL focused window position
        // CGWindowList data may be stale after a move, but AX API always returns current position
        let focusedPos = focusedWindowPositionProvider?(focusedPID)
            ?? accessibilityService.getFocusedWindowPosition(for: focusedPID)
        guard let focusedPos else {
            debugLog("AppState"," Move ignored - could not get focused window position from AX")
            return .failed("Could not determine the active window's position.")
        }
        
        let focusedScreen = screenManager.screen(at: focusedPos) ?? screenForAction()
        let screenID = screenManager.identifier(for: focusedScreen)
        let currentSpaceID = spaceID(for: focusedScreen)
        
        let screenState = layoutManager.state(forScreenID: screenID)
        guard screenState.isActive, screenState.belongsTo(spaceID: currentSpaceID) else {
            debugLog("AppState"," Move ignored - no active layout on screen \(screenID)")
            return .failed("No active layout on \(focusedScreen.localizedName).")
        }
        
        // Find the slot that contains the focused position
        // This uses layoutManager.screenStates which is always up-to-date,
        // unlike CGWindowList which may have stale frame data
        // The nearest slot, so that two windows of one app side by side are told apart
        let sourceSlotIndex = screenState.findSlotIndex(forPID: focusedPID, windowOrigin: focusedPos)
        let focusedWindow = sourceSlotIndex.flatMap { index in
            focusedMember(of: screenState.slots[index].windows, pid: focusedPID)
        }
        
        guard let sourceSlotIndex = sourceSlotIndex, let focusedWindow = focusedWindow else {
            debugLog("AppState"," Move ignored - focused window not found in any slot on screen \(screenID)")
            return .failed("The active window is not in a layout slot.")
        }
        
        guard let targetSlotIndex = screenState.adjacentSlotIndex(from: sourceSlotIndex, direction: direction, forFocus: false) else {
            debugLog("AppState"," Move ignored - no adjacent slot found in direction \(direction)")
            return .failed("No adjacent slot \(directionLabel(direction)) of Slot \(sourceSlotIndex + 1).")
        }
        
        debugLog("AppState"," Moving window from slot \(sourceSlotIndex) to slot \(targetSlotIndex) on screen \(screenID) (direction: \(direction))")

        let placed = positionForExplicitMove(focusedWindow, slotIndex: targetSlotIndex, screenID: screenID)
        guard placed.isPerformed else { return placed }
        layoutManager.addWindowToSlot(focusedWindow, slotIndex: targetSlotIndex, forScreenID: screenID)
        // Returning focus to the group should select the window that just moved to the front.
        layoutManager.setActiveWindow(focusedWindow.windowID, in: targetSlotIndex, forScreenID: screenID)

        let screenSpaceID = spaceID(for: focusedScreen)
        layoutManager.saveLayoutInfo(forSpaceID: screenSpaceID, screenID: screenID)
        
        groupIndicatorManager?.updateIndicators()
        
        debugLog("AppState"," Move complete - window now in slot \(targetSlotIndex)")
        return .performed("Moved \(focusedWindow.ownerName) to Slot \(targetSlotIndex + 1)")
    }
    
    /// A shortcut or command must know the window landed before changing slots.
    /// Automatic placement of newly opened windows has its own delayed retries.
    func positionForExplicitMove(_ window: WindowInfo, slotIndex: Int, screenID: String) -> RaptoActionResult {
        guard !isPaused else { return .failed(RaptoCommandExecutor.pausedErrorMessage) }
        guard windowSwapService?.hasPendingMove(forScreenID: screenID) != true else {
            return .failed("A window is still moving. Try again in a moment.")
        }
        guard let slot = layoutManager.state(forScreenID: screenID).slot(at: slotIndex) else {
            return .failed("Slot \(slotIndex + 1) is unavailable.")
        }
        let placed: Bool
        if let actionPositionWindowHandler {
            placed = actionPositionWindowHandler(window, slotIndex, screenID)
        } else {
            guard AXIsProcessTrusted() else { return .failed(Self.accessibilityOffMessage) }
            windowHighlightService?.beginLayoutTransition()
            defer { windowHighlightService?.endLayoutTransition() }
            placed = accessibilityService.setWindowFrame(window, frame: slot.frame)
        }
        guard placed else {
            return .failed("Could not move \(window.ownerName) to Slot \(slotIndex + 1).")
        }
        pendingSlotPlacementWindowIDs.remove(window.windowID)
        windowsToPlaceAfterUnlock.removeValue(forKey: window.windowID)
        return .performed()
    }

    /// Refreshes WindowInfo before raising to ensure current position is used
    func raiseWindowViaAccessibility(_ window: WindowInfo) {
        let windowToRaise = windowManager.refreshWindowInfo(for: window.windowID) ?? window
        accessibilityService.raiseWindow(windowToRaise)
    }

    // MARK: - Template Hotkeys
    
    func loadAndRegisterTemplateHotkeys() {
        // A shortcut of a layout that no longer exists has no row in Settings, so it could never be cleared
        let existing = Set(allTemplates.map(\.id))
        templateHotkeys = templateHotkeys.filter { existing.contains($0.templateID) }
        
        for hotkey in templateHotkeys {
            hotkeyManager.registerTemplateHotkey(
                templateID: hotkey.templateID,
                keyCode: hotkey.keyCode,
                modifiers: hotkey.modifiers
            ) { [weak self] in
                Task { @MainActor in
                    self?.applyTemplateDirectly(templateID: hotkey.templateID)
                }
            }
        }
        
        if !templateHotkeys.isEmpty {
            logger.info("Registered \(self.templateHotkeys.count) template hotkeys")
        }
    }
    
    func removeHotkey(from template: GridTemplate) {
        guard canEditShortcuts else { return }
        templateHotkeys = templateHotkeyStorage.removeHotkey(forTemplateID: template.id, from: templateHotkeys)
        hotkeyManager.unregisterTemplateHotkey(templateID: template.id)
        
        logger.info("Removed hotkey from template '\(template.name)'")
    }
    
    func assignCustomHotkey(to template: GridTemplate, binding: HotkeyBinding) {
        guard canEditShortcuts else { return }
        let hotkey = TemplateHotkey(
            templateID: template.id,
            templateName: template.name,
            keyCode: binding.keyCode,
            modifiers: binding.modifiers
        )
        
        templateHotkeys = templateHotkeyStorage.setHotkey(hotkey, in: templateHotkeys)
        
        hotkeyManager.registerTemplateHotkey(
            templateID: template.id,
            keyCode: binding.keyCode,
            modifiers: binding.modifiers
        ) { [weak self] in
            Task { @MainActor in
                self?.applyTemplateDirectly(templateID: template.id)
            }
        }
        
        logger.info("Assigned custom hotkey to template '\(template.name)'")
    }
    
    func hotkey(for template: GridTemplate) -> TemplateHotkey? {
        return templateHotkeyStorage.hotkey(forTemplateID: template.id, in: templateHotkeys)
    }
    
    /// Apply a template directly to current windows (without overlay)
    /// Groups windows intelligently: same-app windows together, excess windows in last slot
    func applyTemplateDirectly(templateID: UUID) {
        guard !isPaused else { return }
        guard let template = template(withID: templateID) else {
            logger.warning("Template not found for ID: \(templateID)")
            return
        }
        guard template.hasValidZones else {
            logger.warning("Refusing to apply template '\(template.name)' with no valid zones")
            return
        }
        let activeScreen = screenForAction()
        if switchManualTemplate(to: template, screen: activeScreen) { return }
        
        if !accessibilityService.checkPermission() {
            logger.error("Accessibility permission not granted!")
            accessibilityService.requestPermission()
            return
        }
        
        let screenID = screenManager.identifier(for: activeScreen)
        let zoneCount = template.zones.count
        debugLog("AppState"," applyTemplateDirectly: template='\(template.name)' (\(zoneCount) zones) on screen '\(screenID)', groupingEnabled=\(isGroupingEnabled)")
        
        let screenState = layoutManager.state(forScreenID: screenID)
        let prioritizedWindows = screenState.isActive ? screenState.allWindows : []
        if !prioritizedWindows.isEmpty {
            debugLog("AppState"," Prioritizing \(prioritizedWindows.count) windows from current layout")
        }
        
        // Get fresh windows on this display, excluding floating windows; other displays keep their windows
        let allFreshWindows = windowManager.enumerateWindows()
        let freshOnScreen = allFreshWindows.filter { window in
            screenManager.identifier(for: screenManager.screen(for: window)) == screenID
        }
        let candidates = excludingFloatingWindows(freshOnScreen, prioritizedWindows: prioritizedWindows)
        guard let allWindows = WindowAccess.permittedAssignments([candidates])?.first else { return }
        
        debugLog("AppState"," Total windows to distribute: \(allWindows.count)")
        
        guard !allWindows.isEmpty else {
            if mode(for: activeScreen) == .manualAssignment {
                applyEmptyLayout(template, on: activeScreen)
            }
            return
        }
        
        var slotAssignments: [[WindowInfo]] = Array(repeating: [], count: zoneCount)
        var assignedWindowIDs: Set<CGWindowID> = []
        
        if isGroupingEnabled && allWindows.count > zoneCount {
            debugLog("AppState"," \(allWindows.count) windows > \(zoneCount) zones - grouping required")
            
            var windowsByApp: [String: [WindowInfo]] = [:]
            for window in allWindows {
                let appKey = window.bundleIdentifier ?? window.ownerName
                windowsByApp[appKey, default: []].append(window)
            }
            
            debugLog("AppState"," Windows grouped into \(windowsByApp.count) apps")
            
            // Sort app groups by size (largest first) to prioritize same-app grouping
            let sortedAppGroups = windowsByApp.sorted { $0.value.count > $1.value.count }
            
            var currentSlot = 0
            
            for (appKey, appWindows) in sortedAppGroups {
                if currentSlot >= zoneCount {
                    for window in appWindows where !assignedWindowIDs.contains(window.windowID) {
                        slotAssignments[zoneCount - 1].append(window)
                        assignedWindowIDs.insert(window.windowID)
                        debugLog("AppState"," Overflow: '\(window.title)' -> last slot")
                    }
                    continue
                }
                
                // First window of this app gets its own slot (or shares if already assigned)
                var appSlotIndex: Int? = nil
                
                for window in appWindows {
                    if assignedWindowIDs.contains(window.windowID) { continue }
                    
                    if appSlotIndex == nil {
                        if currentSlot < zoneCount {
                            appSlotIndex = currentSlot
                            slotAssignments[currentSlot].append(window)
                            assignedWindowIDs.insert(window.windowID)
                            debugLog("AppState"," Primary: '\(window.title)' (\(appKey)) -> slot \(currentSlot)")
                            currentSlot += 1
                        } else {
                            appSlotIndex = zoneCount - 1
                            slotAssignments[zoneCount - 1].append(window)
                            assignedWindowIDs.insert(window.windowID)
                            debugLog("AppState"," Overflow primary: '\(window.title)' -> last slot")
                        }
                    } else {
                        slotAssignments[appSlotIndex!].append(window)
                        assignedWindowIDs.insert(window.windowID)
                        debugLog("AppState"," Grouped: '\(window.title)' (\(appKey)) -> slot \(appSlotIndex!)")
                    }
                }
            }
        } else {
            for (index, window) in allWindows.enumerated() {
                let slotIndex = min(index, zoneCount - 1)
                slotAssignments[slotIndex].append(window)
                assignedWindowIDs.insert(window.windowID)
                debugLog("AppState"," Simple: '\(window.title)' -> slot \(slotIndex)")
            }
        }
        
        let screenFrame = screenManager.visibleFrame(for: activeScreen)
        let sortedZones = template.zones.sorted { $0.fillOrder < $1.fillOrder }
        
        var primaryWindows: [WindowInfo] = []
        
        for (slotIndex, windows) in slotAssignments.enumerated() {
            guard slotIndex < sortedZones.count, !windows.isEmpty else { continue }
            
            let zone = sortedZones[slotIndex]
            let absoluteFrame = screenManager.calculateAbsoluteFrame(
                relativeFrame: zone.relativeFrame,
                in: screenFrame
            )
            let cgFrame = screenManager.convertToCGCoordinates(frame: absoluteFrame, for: activeScreen)
            
            // Position all windows in this slot. setWindowFrame looks up the AX window once per window,
            // which matters for apps such as Xcode that expose several AX windows.
            for (windowIndex, window) in windows.enumerated() {
                _ = accessibilityService.setWindowFrame(window, frame: cgFrame)
                
                if windowIndex == 0 {
                    primaryWindows.append(window)
                    debugLog("AppState"," Positioned primary '\(window.title)' in zone \(slotIndex + 1)")
                } else {
                    debugLog("AppState"," Positioned grouped '\(window.title)' in zone \(slotIndex + 1)")
                }
            }
        }
        
        for window in primaryWindows.reversed() {
            accessibilityService.raiseWindow(window)
        }
        
        let currentSpaceID = spaceID(for: activeScreen)
        layoutManager.setLayout(template: template, windows: primaryWindows, forScreenID: screenID, spaceID: currentSpaceID)
        
        if isGroupingEnabled {
            let slotCount = layoutManager.state(forScreenID: screenID).slots.count
            for (slotIndex, windows) in slotAssignments.enumerated() {
                guard slotIndex < slotCount else { continue }
                
                for window in windows.dropFirst() {
                    layoutManager.addWindowToSlot(window, slotIndex: slotIndex, forScreenID: screenID)
                    debugLog("AppState"," Added grouped '\(window.title)' to slot \(slotIndex)")
                }
            }
        }
        
        groupIndicatorManager?.updateIndicators()
        
        layoutManager.saveLayoutInfo(forSpaceID: currentSpaceID, screenID: screenID)
        
        var screenConfig = configuration(forSpaceID: currentSpaceID, screenID: screenID)
        screenConfig.templateID = template.id
        setConfiguration(screenConfig, forSpaceID: currentSpaceID, screenID: screenID)
        
        // Also update legacy SpaceConfiguration for backward compatibility
        var legacyConfig = spaceConfigurations[currentSpaceID] ?? .default
        legacyConfig.templateID = template.id
        spaceConfigurations[currentSpaceID] = legacyConfig
        SpaceConfigurationStorage.save(spaceConfigurations, to: layoutManager.storageDefaults)
        
        windowIDsAtLayoutApply = Set(allFreshWindows.map { $0.windowID })
        
        let capturedPauseGen = pauseGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, !self.isPaused, self.pauseGeneration == capturedPauseGen else { return }
            let updatedWindows = self.windowManager.enumerateWindows().filter { window in
                assignedWindowIDs.contains(window.windowID)
            }
            self.windowResizeService?.setManagedLayout(windows: updatedWindows)
            
            if self.isGroupingEnabled && self.autoGroupSameApp,
               let screen = self.screenManager.screen(for: screenID), self.mode(for: screen) == .manualAssignment {
                self.setupManualModeGroupingObservers(forScreenID: screenID)
            }
            
            self.setupSwapHotkeys()
        }
        
        let groupedSlots = slotAssignments.filter { $0.count > 1 }.count
        logger.info("Template '\(template.name)' applied: \(allWindows.count) windows in \(zoneCount) zones (\(groupedSlots) slots with groups)")
    }
    
    private func applyEmptyLayout(_ template: GridTemplate, on screen: NSScreen) {
        let screenID = screenManager.identifier(for: screen)
        logger.info("No windows on screen \(screenID) to tile - initializing empty layout")
        // An explicit choice replaces the old grid and starts watching for the first window.
        layoutManager.setLayout(template: template, windows: [], forScreenID: screenID, spaceID: spaceID(for: screen))
        finishTemplateApply(template: template, screen: screen)
    }

    func applyTemplateToScreen(template: GridTemplate, screen: NSScreen) {
        guard !isPaused else { return }
        guard template.hasValidZones else {
            logger.warning("Refusing to apply template '\(template.name)' with no valid zones")
            return
        }
        if switchManualTemplate(to: template, screen: screen) { return }
        let screenID = screenManager.identifier(for: screen)
        let screenFrame = screenManager.visibleFrame(for: screen)
        let zoneCount = template.zones.count
        
        debugLog("AppState", " applyTemplateToScreen: template='\(template.name)' to screen '\(screenID)'")
        
        let allWindows = excludingFloatingWindows(activeWindowsProvider?() ?? windowManager.enumerateWindows())
        let candidates = allWindows.filter { window in
            let windowScreen = screenManager.screen(for: window)
            return screenManager.identifier(for: windowScreen) == screenID
        }
        guard let windowsOnScreen = WindowAccess.permittedAssignments([candidates])?.first else { return }

        guard !windowsOnScreen.isEmpty else {
            applyEmptyLayout(template, on: screen)
            return
        }
        
        debugLog("AppState", " Found \(windowsOnScreen.count) windows on screen \(screenID)")
        
        var slotAssignments: [[WindowInfo]] = Array(repeating: [], count: zoneCount)
        var assignedWindowIDs: Set<CGWindowID> = []
        
        if isGroupingEnabled && windowsOnScreen.count > zoneCount {
            var windowsByApp: [String: [WindowInfo]] = [:]
            for window in windowsOnScreen {
                let appKey = window.bundleIdentifier ?? window.ownerName
                windowsByApp[appKey, default: []].append(window)
            }
            
            let sortedAppGroups = windowsByApp.sorted { $0.value.count > $1.value.count }
            var currentSlot = 0
            
            for (_, appWindows) in sortedAppGroups {
                var appSlotIndex: Int? = nil
                
                for window in appWindows {
                    if assignedWindowIDs.contains(window.windowID) { continue }
                    
                    if appSlotIndex == nil {
                        if currentSlot < zoneCount {
                            appSlotIndex = currentSlot
                            slotAssignments[currentSlot].append(window)
                            assignedWindowIDs.insert(window.windowID)
                            currentSlot += 1
                        } else {
                            appSlotIndex = zoneCount - 1
                            slotAssignments[zoneCount - 1].append(window)
                            assignedWindowIDs.insert(window.windowID)
                        }
                    } else {
                        slotAssignments[appSlotIndex!].append(window)
                        assignedWindowIDs.insert(window.windowID)
                    }
                }
            }
        } else {
            for (index, window) in windowsOnScreen.enumerated() {
                let slotIndex = min(index, zoneCount - 1)
                slotAssignments[slotIndex].append(window)
                assignedWindowIDs.insert(window.windowID)
            }
        }
        
        let sortedZones = template.zones.sorted { $0.fillOrder < $1.fillOrder }
        var primaryWindows: [WindowInfo] = []
        
        for (slotIndex, windows) in slotAssignments.enumerated() {
            guard slotIndex < sortedZones.count, !windows.isEmpty else { continue }
            
            let zone = sortedZones[slotIndex]
            let absoluteFrame = screenManager.calculateAbsoluteFrame(
                relativeFrame: zone.relativeFrame,
                in: screenFrame
            )
            let cgFrame = screenManager.convertToCGCoordinates(frame: absoluteFrame, for: screen)
            
            // setWindowFrame looks up the AX window once per window, which matters for apps
            // such as Xcode that expose several AX windows
            for (windowIndex, window) in windows.enumerated() {
                _ = accessibilityService.setWindowFrame(window, frame: cgFrame)
                
                if windowIndex == 0 {
                    primaryWindows.append(window)
                }
            }
        }
        
        for window in primaryWindows.reversed() {
            accessibilityService.raiseWindow(window)
        }
        
        layoutManager.setLayout(template: template, windows: primaryWindows, forScreenID: screenID, spaceID: spaceID(for: screen))
        
        if isGroupingEnabled {
            let screenState = layoutManager.state(forScreenID: screenID)
            for (slotIndex, windows) in slotAssignments.enumerated() {
                guard slotIndex < screenState.slots.count else { continue }
                for window in windows.dropFirst() {
                    layoutManager.addWindowToSlot(window, slotIndex: slotIndex, forScreenID: screenID)
                }
            }
        }
        
        finishTemplateApply(template: template, screen: screen)
        logger.info("Template '\(template.name)' applied to screen \(screenID): \(windowsOnScreen.count) windows")
    }
    
    /// Put the given windows into the slots of a template on one screen. Slot `i` gets
    /// `slotAssignments[i]` (first window in front, the rest grouped) and, when given,
    /// the frame `slotFrames[i]` in CG coordinates instead of the template's zone.
    func placeWindows(_ slotAssignments: [[WindowInfo]], in template: GridTemplate, on screen: NSScreen, slotFrames: [CGRect?]) {
        guard !isPaused else { return }
        guard template.hasValidZones else {
            logger.warning("Refusing to place windows into template '\(template.name)' with no valid zones")
            return
        }
        let screenID = screenManager.identifier(for: screen)
        let screenFrame = screenManager.visibleFrame(for: screen)
        let sortedZones = template.zones.sorted { $0.fillOrder < $1.fillOrder }
        guard let permitted = WindowAccess.permittedAssignments(slotAssignments) else { return }

        layoutManager.setLayout(template: template, windows: [], forScreenID: screenID, spaceID: spaceID(for: screen))
        
        var primaryWindows: [WindowInfo] = []
        for (slotIndex, zone) in sortedZones.enumerated() {
            let zoneFrame = screenManager.convertToCGCoordinates(
                frame: screenManager.calculateAbsoluteFrame(relativeFrame: zone.relativeFrame, in: screenFrame),
                for: screen
            )
            let frame = slotFrames.indices.contains(slotIndex) ? (slotFrames[slotIndex] ?? zoneFrame) : zoneFrame
            layoutManager.updateSlotFrame(slotIndex, frame: frame, forScreenID: screenID)
            
            let windows = permitted.indices.contains(slotIndex)
                ? excludingFloatingWindows(permitted[slotIndex])
                : []
            for (windowIndex, window) in windows.enumerated() {
                _ = accessibilityService.setWindowFrame(window, frame: frame)
                if windowIndex == 0 {
                    primaryWindows.append(window)
                    layoutManager.assignWindow(window, to: slotIndex, forScreenID: screenID)
                } else if isGroupingEnabled {
                    layoutManager.addWindowToSlot(window, slotIndex: slotIndex, forScreenID: screenID)
                }
            }
        }
        
        for window in primaryWindows.reversed() {
            accessibilityService.raiseWindow(window)
        }
        
        finishTemplateApply(template: template, screen: screen)
        logger.info("Placed \(primaryWindows.count) windows into '\(template.name)' on screen \(screenID)")
    }
    
    func finishTemplateApply(template: GridTemplate, screen: NSScreen) {
        let screenID = screenManager.identifier(for: screen)
        oneTimeHints.hideIfShowing(.manualNeedsLayout)
        
        saveTemplateConfig(template: template, forScreen: screen)
        
        groupIndicatorManager?.updateIndicators()
        
        if mode(for: screen) == .manualAssignment && snapBackEnabled {
            snapBackService?.start(forScreenID: screenID)
        }
        
        if isGroupingEnabled && autoGroupSameApp {
            setupManualModeGroupingObservers()
        }
    }
    
    private func saveTemplateConfig(template: GridTemplate, forScreen screen: NSScreen) {
        let screenID = screenManager.identifier(for: screen)
        let screenSpaceID = spaceID(for: screen)
        recordLayoutChoice(template, spaceID: screenSpaceID, screenID: screenID)
        
        debugLog("AppState", " saveTemplateConfig: screen=\(screenID), spaceID=\(screenSpaceID), templateID=\(template.id)")
        
        layoutManager.saveLayoutInfo(forSpaceID: screenSpaceID, screenID: screenID)
    }

    // MARK: - Hotkey Preset Integration

    func applyHotkeyPreset(_ presetType: HotkeyPresetType) {
        guard shortcutRecoveryState == nil else { return }
        activeHotkeyPreset = presetType
        let preset = currentHotkeyPreset()
        
        debugLog("AppState", " Applying hotkey preset: \(presetType.rawValue)")
        
        // A new style can use a previous screen, group, overlay or floating
        // shortcut for focus. Release them before registering any direction.
        let floatingID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        hotkeyManager.unregisterTemplateHotkey(templateID: floatingID)
        hotkeyManager.unregisterWindowMoveHotkeys()
        hotkeyManager.unregisterGroupCyclingHotkeys()
        hotkeyManager.unregisterMainHotkey()
        hotkeyManager.unregisterResizeHotkeys()
        hotkeyManager.directional.reset()
        hotkeyManager.unregisterModeCycleHotkey()
        hotkeyManager.unregisterFullscreenHotkey()
        hotkeyManager.unregisterRestoreLayoutHotkey()
        hotkeyManager.unregisterGenericHotkeys()
        hotkeyManager.unregisterAllActionHotkeys()
        
        var resizeBindings: [(keyCode: UInt32, modifiers: UInt32, direction: HotkeyManager.ResizeDirection)] = []
        if let shrinkWidth = preset.bindings[.resizeShrinkWidth] {
            resizeBindings.append((shrinkWidth.keyCode, shrinkWidth.modifiers, .shrinkWidth))
        }
        if let growWidth = preset.bindings[.resizeGrowWidth] {
            resizeBindings.append((growWidth.keyCode, growWidth.modifiers, .growWidth))
        }
        if let shrinkHeight = preset.bindings[.resizeShrinkHeight] {
            resizeBindings.append((shrinkHeight.keyCode, shrinkHeight.modifiers, .shrinkHeight))
        }
        if let growHeight = preset.bindings[.resizeGrowHeight] {
            resizeBindings.append((growHeight.keyCode, growHeight.modifiers, .growHeight))
        }
        
        if !resizeBindings.isEmpty {
            hotkeyManager.registerResizeHotkeys(bindings: resizeBindings) { [weak self] direction in
                Task { @MainActor in
                    self?.resizeActiveSlot(direction: direction)
                }
            }
        }
        
        registerDirections(.focus, from: preset)

        if let cycleLayout = preset.bindings[.cycleLayout] {
            hotkeyManager.registerModeCycleHotkey(
                keyCode: cycleLayout.keyCode,
                modifiers: cycleLayout.modifiers
            ) { [weak self] in
                Task { @MainActor in
                    self?.cycleMode()
                }
            }
        }
        
        var modeHandlers: [HotkeyAction: () -> Void] = [:]
        modeHandlers[.switchToManual] = { [weak self] in
            Task { @MainActor in self?.switchToManualMode() }
        }
        modeHandlers[.switchToAuto] = { [weak self] in
            Task { @MainActor in self?.switchToAutoMode() }
        }
        modeHandlers[.switchToDragSnap] = { [weak self] in
            Task { @MainActor in self?.switchToDragSnapMode() }
        }
        
        for (action, handler) in modeHandlers {
            if let binding = preset.bindings[action] {
                hotkeyManager.registerFromPreset(
                    HotkeyPreset(type: presetType, bindings: [action: binding]),
                    handlers: [action: handler]
                )
            }
        }
        
        if let toggleFloat = preset.bindings[.toggleFloat] {
            hotkeyManager.registerTemplateHotkey(
                templateID: floatingID,
                keyCode: toggleFloat.keyCode,
                modifiers: toggleFloat.modifiers
            ) { [weak self] in
                Task { @MainActor in
                    self?.toggleFloatingWindow()
                }
            }
        }
        
        updateFocusModeHotkey(using: preset)
        
        if let restoreLayout = preset.bindings[.restoreLayout] {
            hotkeyManager.registerRestoreLayoutHotkey(
                keyCode: restoreLayout.keyCode,
                modifiers: restoreLayout.modifiers
            ) { [weak self] in
                Task { @MainActor in
                    self?.restoreLayoutToOriginal()
                }
            }
        }
        
        if let openSwitcher = preset.bindings[.openWindowSwitcher] {
            hotkeyManager.registerAdditionalHotkeyWithID(
                keyCode: openSwitcher.keyCode,
                modifiers: openSwitcher.modifiers
            ) { [weak self] in
                Task { @MainActor in
                    guard let self, !self.isPaused else { return }
                    self.windowSwitcher.toggle()
                }
            }
        }

        activeWindowFlowBinding = preset.bindings[.openWindowFlow]
        spaceBarController.windowFlowShortcut = activeWindowFlowBinding?.displayString
        if let openFlow = preset.bindings[.openWindowFlow] {
            hotkeyManager.registerAdditionalHotkeyWithID(
                keyCode: openFlow.keyCode,
                modifiers: openFlow.modifiers
            ) { [weak self] in
                Task { @MainActor in
                    guard let self, !self.isPaused else { return }
                    self.windowFlow.toggle()
                }
            }
        }
        
        var desktopMoves: [(action: HotkeyAction, target: SpaceBarMoveTarget)] = [
            (.moveToPreviousDesktop, .previous),
            (.moveToNextDesktop, .next)
        ]
        for (index, action) in HotkeyAction.moveToDesktopNumbered.enumerated() {
            desktopMoves.append((action, .number(index + 1)))
        }
        for move in desktopMoves {
            guard let binding = preset.bindings[move.action] else { continue }
            let target = move.target
            hotkeyManager.registerAdditionalHotkeyWithID(
                keyCode: binding.keyCode,
                modifiers: binding.modifiers
            ) { [weak self] in
                Task { @MainActor in
                    self?.spaceBarController.moveFrontWindow(to: target)
                }
            }
        }
        
        registerDirections(.swap, from: preset)
        registerDirections(.move, from: preset)
        
        updateGroupCyclingHotkey(using: preset)
        
        if let toggleIndicators = preset.bindings[.toggleGroupIndicators] {
            hotkeyManager.registerAdditionalHotkeyWithID(
                keyCode: toggleIndicators.keyCode,
                modifiers: toggleIndicators.modifiers
            ) { [weak self] in
                Task { @MainActor in
                    self?.toggleGroupIndicatorsVisibility()
                }
            }
        }
        
        if let toggleGroup = preset.bindings[.toggleGroupWindows] {
            hotkeyManager.registerAdditionalHotkeyWithID(
                keyCode: toggleGroup.keyCode,
                modifiers: toggleGroup.modifiers
            ) { [weak self] in
                Task { @MainActor in
                    self?.toggleGroupForFrontmostWindow()
                }
            }
        }
        
        if let openOverlay = preset.bindings[.openOverlay] {
            hotkeyManager.registerHotkey(
                keyCode: openOverlay.keyCode,
                modifiers: openOverlay.modifiers
            ) { [weak self] in
                Task { @MainActor in
                    self?.toggleOverlay()
                }
            }
        }
        
        updateMultiMonitorHotkeys(using: preset)
        
        let slotActions: [HotkeyAction] = [
            .focusSlot1, .focusSlot2, .focusSlot3, .focusSlot4, .focusSlot5,
            .focusSlot6, .focusSlot7, .focusSlot8, .focusSlot9
        ]
        for (index, action) in slotActions.enumerated() {
            if let binding = preset.bindings[action] {
                let slotIndex = index  // 0-based
                hotkeyManager.registerAdditionalHotkeyWithID(
                    keyCode: binding.keyCode,
                    modifiers: binding.modifiers
                ) { [weak self] in
                    Task { @MainActor in
                        self?.focusWindowInSlot(slotIndex)
                    }
                }
            }
        }
        
        logger.info("Applied hotkey preset: \(presetType.rawValue)")
    }
    
    /// Retain the callback even if the user cleared all four directions.
    func registerDirections(_ family: DirectionalHotkeys.Family, from preset: HotkeyPreset) {
        hotkeyManager.directional.set(family, from: preset, suspended: hotkeyManager.isSuspended,
                                       register: hotkeyManager.registerDirection) { [weak self] direction in
            Task { @MainActor in
                guard let self else { return }
                switch family {
                case .focus: self.focusWindowInDirection(direction)
                case .swap: self.swapWithAdjacentSlot(direction: direction)
                case .move: self.moveToAdjacentSlot(direction: direction)
                }
            }
        }
    }

    private func resizeActiveSlot(direction: HotkeyManager.ResizeDirection) {
        guard !isPaused else { return }
        let windows = activeWindowsProvider?() ?? windowManager.enumerateWindows()
        guard let focusedWindow = resolveFocusedWindowForAction(in: windows) else {
            debugLog("AppState", " Resize ignored - no window found for frontmost app")
            return
        }
        
        let windowScreen = screenManager.screen(for: focusedWindow)
        let screenID = screenManager.identifier(for: windowScreen)
        
        let screenState = layoutManager.state(forScreenID: screenID)
        guard screenState.isActive else {
            debugLog("AppState", " Resize ignored - no active layout on screen \(screenID)")
            return
        }
        
        // An app can have windows on several displays and in several slots.
        let pid = focusedWindow.ownerPID
        let slotAtFocus = screenState.slotIndex(for: focusedWindow.windowID)
            ?? accessibilityService.getFocusedWindowPosition(for: pid).flatMap {
                screenState.findSlotIndex(forPID: pid, windowOrigin: $0)
            }
        guard let slotIndex = slotAtFocus ?? screenState.findSlotIndex(forPID: pid) else {
            debugLog("AppState", " Resize ignored - focused window not in layout on screen \(screenID)")
            return
        }
        
        // The resize service moves the border the slot shares with its neighbours and saves the layout
        let step: CGFloat = 50 // points per keystroke
        guard windowResizeService?.resizeSlot(slotIndex, direction: direction, step: step, onScreen: screenID) == true else {
            debugLog("AppState", " Resize ignored - slot \(slotIndex) on screen \(screenID) can't be resized \(direction)")
            NSSound.beep()
            return
        }

        debugLog("AppState", " Resized slot \(slotIndex) on screen \(screenID) \(direction)")
    }
    
    private func focusWindow(in slot: Slot, visibleWindows: [WindowInfo], slotNumber: Int? = nil) -> RaptoActionResult {
        // The group keeps its cycling order when a window leaves. The frontmost
        // remaining member can be anywhere in that order.
        let visible = visibleWindows.first { candidate in
            slot.windows.contains { $0.windowID == candidate.windowID && $0.ownerPID == candidate.ownerPID }
        }
        guard let window = visible ?? slot.primaryWindow else {
            return .failed("Slot \(slot.index + 1) is empty.")
        }
        if let error = WindowAccess.explicitActionError(pid: window.ownerPID) { return .failed(error) }
        let sameAppSiblings = slot.windows.contains {
            $0.ownerPID == window.ownerPID && $0.windowID != window.windowID
        }
        let location = slotNumber.map { " in Slot \($0)" } ?? ""
        guard raiseWindowForAction(window, useZOrder: sameAppSiblings) else {
            return .failed("Could not focus \(window.ownerName)\(location).")
        }
        return .performed("Focused \(window.ownerName)\(location)")
    }

    @discardableResult
    func focusWindowInDirection(_ direction: HotkeyManager.SwapDirection) -> RaptoActionResult {
        guard !isPaused else {
            return .failed(RaptoCommandExecutor.pausedErrorMessage)
        }
        let windows = activeWindowsProvider?() ?? windowManager.enumerateWindows()
        guard let focusedWindow = resolveFocusedWindowForAction(in: windows) else {
            debugLog("AppState", " Focus ignored - no window found for frontmost app")
            return .failed("No active window found to navigate from.")
        }
        
        let windowScreen = screenManager.screen(for: focusedWindow)
        let screenID = screenManager.identifier(for: windowScreen)
        let currentSpaceID = spaceID(for: windowScreen)
        removeClosedManualGroupMembers(on: screenID, visibleWindows: windows)
        
        let screenState = layoutManager.state(forScreenID: screenID)
        guard screenState.isActive, screenState.belongsTo(spaceID: currentSpaceID) else {
            debugLog("AppState", " Focus ignored - no active layout on screen \(screenID)")
            return .failed("No active layout on \(windowScreen.localizedName).")
        }

        let currentSlotIndex = screenState.slotIndex(for: focusedWindow.windowID)
            ?? screenState.findSlotIndex(forPID: focusedWindow.ownerPID)
        guard let currentSlotIndex else {
            guard let firstSlot = screenState.slots.first(where: { !$0.isEmpty }) else {
                return .failed("No windows in the active layout on \(windowScreen.localizedName).")
            }
            return focusWindow(in: firstSlot, visibleWindows: windows)
        }
        
        guard let adjacentSlotIndex = screenState.adjacentSlotIndex(from: currentSlotIndex, direction: direction, forFocus: true) else {
            debugLog("AppState", " No adjacent slot in direction \(direction) on screen \(screenID)")
            return .failed("No occupied slot \(directionLabel(direction)) of Slot \(currentSlotIndex + 1).")
        }
        
        guard let slot = screenState.slot(at: adjacentSlotIndex), !slot.isEmpty else {
            return .failed("No occupied slot \(directionLabel(direction)) of Slot \(currentSlotIndex + 1).")
        }
        let result = focusWindow(in: slot, visibleWindows: windows, slotNumber: adjacentSlotIndex + 1)
        if result.isPerformed {
            debugLog("AppState", " Focused window in slot \(adjacentSlotIndex) on screen \(screenID)")
        }
        return result
    }
    
    /// Focus the window in a specific slot by index (0-based)
    /// Used by Focus Slot 1-9 hotkeys
    @discardableResult
    func focusWindowInSlot(_ slotIndex: Int) -> RaptoActionResult {
        guard !isPaused else {
            return .failed(RaptoCommandExecutor.pausedErrorMessage)
        }
        let activeScreen = screenForAction()
        let screenID = screenManager.identifier(for: activeScreen)
        let currentSpaceID = spaceID(for: activeScreen)
        let windows = activeWindowsProvider?() ?? windowManager.enumerateWindows()
        removeClosedManualGroupMembers(on: screenID, visibleWindows: windows)
        let screenState = layoutManager.state(forScreenID: screenID)
        
        guard screenState.isActive, screenState.belongsTo(spaceID: currentSpaceID), !screenState.slots.isEmpty else {
            debugLog("AppState", " Focus slot ignored - no active layout on screen \(screenID)")
            return .failed("No active layout on \(activeScreen.localizedName).")
        }
        
        let slots = screenState.slots
        guard slotIndex >= 0 && slotIndex < slots.count else {
            debugLog("AppState", " Focus slot ignored - slot \(slotIndex) out of range (have \(slots.count) slots)")
            return .failed("Slot \(slotIndex + 1) does not exist on this desktop (available: 1–\(slots.count)).")
        }
        
        let result = focusWindow(in: slots[slotIndex], visibleWindows: windows, slotNumber: slotIndex + 1)
        if result.isPerformed {
            debugLog("AppState", " Focused window in slot \(slotIndex + 1) on screen \(screenID)")
        }
        return result
    }
    
    /// Cycle through tiling modes (None → Manual → Auto → Drag → None)
    func cycleMode(on target: NSScreen? = nil) {
        guard !isPaused else { return }
        let screen = target ?? screenForAction()
        let current = mode(for: screen)
        
        let nextMode: TilingMode
        switch current {
        case .none:
            nextMode = .manualAssignment
        case .manualAssignment:
            nextMode = .autoTiling
        case .autoTiling:
            nextMode = .dragSnap
        case .dragSnap:
            nextMode = .none
        }
        
        setMode(nextMode, for: screen)
        debugLog("AppState", " Cycled mode: \(current.displayName) → \(nextMode.displayName)")
    }
    
    func switchToManualMode() {
        guard !isPaused else { return }
        let screen = screenForAction()
        setMode(.manualAssignment, for: screen)
        debugLog("AppState", " Switched to Manual mode")
    }
    
    func switchToAutoMode() {
        guard !isPaused else { return }
        let screen = screenForAction()
        setMode(.autoTiling, for: screen)
        debugLog("AppState", " Switched to Auto-tiling mode")
    }
    
    func switchToDragSnapMode() {
        guard !isPaused else { return }
        let screen = screenForAction()
        setMode(.dragSnap, for: screen)
        debugLog("AppState", " Switched to Drag-to-Snap mode")
    }
    
    @discardableResult
    func toggleFullscreen() -> RaptoActionResult {
        guard !isPaused else {
            return .failed(RaptoCommandExecutor.pausedErrorMessage)
        }
        guard focusModeEnabled, let focusModeService else {
            return .failed("Focus Mode is turned off in Settings.")
        }
        return focusModeService.toggleFocusMode()
    }
    
    /// Load and apply the saved hotkey preset on startup
    func loadSavedHotkeyPreset() {
        applyHotkeyPreset(shortcutStorage.loadPresetType())
    }
}

extension LayoutState {
    /// Focus needs a window. Move and swap can also target an empty slot.
    func adjacentSlotIndex(from index: Int, direction: HotkeyManager.SwapDirection, forFocus: Bool) -> Int? {
        func frame(of slot: Slot) -> CGRect? {
            if slot.frame.width > 0 && slot.frame.height > 0 { return slot.frame }
            // A window can still receive focus before the slot has a usable placement frame.
            guard forFocus, let frame = slot.primaryWindow?.frame, !frame.isEmpty else { return nil }
            return frame
        }

        guard slots.indices.contains(index), let source = frame(of: slots[index]) else { return nil }
        let horizontal = direction == .left || direction == .right
        var best: (index: Int, aligned: Bool, distance: CGFloat)?

        for (i, slot) in slots.enumerated() where i != index {
            if forFocus && slot.isEmpty { continue }
            guard let target = frame(of: slot) else { continue }
            let dx = target.midX - source.midX
            let dy = target.midY - source.midY
            let advance: CGFloat
            switch direction {
            case .left: advance = -dx
            case .right: advance = dx
            case .up: advance = -dy
            case .down: advance = dy
            }

            // Saved frames can mix fractional layout coordinates and rounded window
            // coordinates. A one-point difference alone does not define a direction.
            guard advance > 1 else { continue }
            let overlap = horizontal
                ? min(source.maxY, target.maxY) - max(source.minY, target.minY)
                : min(source.maxX, target.maxX) - max(source.minX, target.minX)
            let aligned = overlap > 1
            let distance = advance + (horizontal ? abs(dy) : abs(dx)) * 0.5

            // Prefer a neighbour in the same row or column. Keep diagonal navigation
            // for sparse layouts and preserve fill order when distances tie.
            if let best {
                if best.aligned && !aligned { continue }
                if best.aligned == aligned && best.distance <= distance { continue }
            }
            best = (i, aligned, distance)
        }
        return best?.index
    }
}
