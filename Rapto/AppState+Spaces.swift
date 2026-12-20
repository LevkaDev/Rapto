//
//  AppState+Spaces.swift
//  Rapto
//
//  Desktop (Space) changes and windows moved from the Desktops Bar.
//

import SwiftUI
import Combine
import Carbon
import os.log
import UserNotifications

private let logger = Logger(subsystem: "app.rapto.mac", category: "AppState")
extension AppState {
    // MARK: - Space Change Handling

    func setupSpaceChangeHandler() {
        previousSpaceID = spaceManager.currentSpaceID
        
        for displayID in spaceManager.allDisplayIDs {
            if let spaceID = spaceManager.currentSpaceID(forDisplayID: displayID) {
                previousDisplaySpaceIDs[displayID] = spaceID
            }
            if let info = spaceManager.displaySpaces[displayID] {
                autoRearrangeSpacesDetector.seedBaseline(displayID: displayID, regularSpaceIDs: info.spaceIDs)
            }
        }
        
        spaceManager.onSpaceChanged = { [weak self] newSpaceID in
            self?.handleSpaceChanged(to: newSpaceID)
        }
        
        spaceManager.onDisplaySpaceChanged = { [weak self] displayID, newSpaceID, fromFullScreen in
            self?.handleDisplaySpaceChanged(displayID: displayID, to: newSpaceID, fromFullScreen: fromFullScreen)
        }

        spaceManager.onRegularSpacesOrderUpdated = { [weak self] displayID, regularSpaceIDs in
            Task { @MainActor in
                self?.handleRegularSpacesOrderUpdated(displayID: displayID, regularSpaceIDs: regularSpaceIDs)
            }
        }
    }

    func handleRegularSpacesOrderUpdated(displayID: String, regularSpaceIDs: [String]) {
        let reordered = autoRearrangeSpacesDetector.observeReorder(
            displayID: displayID,
            regularSpaceIDs: regularSpaceIDs,
            isAutoRearrangeEnabled: MacOSAutoRearrangeSpaces.isEnabled(),
            isMissionControlOpen: MissionControlWatcher.shared.isOpen,
            lastMissionControlClosedAt: MissionControlWatcher.shared.lastClosedAt,
            isUserSessionActive: UserSession.isActive
        )
        guard reordered, !isPaused, autoRearrangeSpacesDetector.canPresentPopup() else { return }
        guard let screen = screenManager.screen(forDisplayID: displayID) ?? NSScreen.main ?? NSScreen.screens.first else {
            return
        }

        debugLog("AppState", "Detected macOS auto-rearrange Spaces reorder on display \(displayID); showing notice")
        autoRearrangeSpacesDetector.recordPopupShown()
        spacesNotice.show(
            title: MacOSAutoRearrangeSpaces.popupTitle,
            detail: MacOSAutoRearrangeSpaces.popupDetail,
            below: spaceBarController.barAnchor(on: screen),
            on: screen,
            onOpenSettings: {
                MacOSAutoRearrangeSpaces.openSettings()
            },
            onDontShowAgain: {
                MacOSAutoRearrangeSpaces.setDismissed(true)
            }
        )
    }

    func checkSeparateSpacesWarningIfNeeded() {
        guard !isPaused, hasCompletedOnboarding else { return }
        guard separateSpacesNoticePolicy.canPresentPopup(
            displayCount: NSScreen.screens.count,
            screensHaveSeparateSpaces: NSScreen.screensHaveSeparateSpaces,
            isUserSessionActive: UserSession.isActive
        ) else {
            return
        }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }

        debugLog("AppState", "Detected 2+ displays with 'Displays have separate Spaces' turned off; showing notice")
        separateSpacesNoticePolicy.recordPopupShown()
        spacesNotice.show(
            title: MacOSSeparateSpaces.headline,
            detail: MacOSSeparateSpaces.detail(needsRelogin: MacOSSeparateSpaces.needsReloginToApply()),
            below: spaceBarController.barAnchor(on: screen),
            on: screen,
            onOpenSettings: {
                MacOSSeparateSpaces.openSettings()
            },
            onDontShowAgain: {
                MacOSSeparateSpaces.setDismissed(true)
            }
        )
    }
    
    /// Handle when user switches to a different Space on the PRIMARY display
    /// This only handles global work (highlight, overlay). Per-screen work is handled
    /// by handleDisplaySpaceChanged which fires for ALL displays including primary.
    func handleSpaceChanged(to newSpaceID: String) {
        guard UserSession.isActive else { return }
        let oldSpaceID = previousSpaceID
        previousSpaceID = newSpaceID
        
        debugLog("AppState"," Space changed (primary): '\(oldSpaceID)' -> '\(newSpaceID)' (per-screen work delegated to handleDisplaySpaceChanged)")
        
        // Recreate highlight window on new Space (stationary windows stay on their original Space)
        if !isPaused {
            windowHighlightService?.recreateForNewSpace()
        }
        
        if isOverlayVisible {
            isOverlayVisible = false
        }
        
        // All per-screen work (saving layout, loading config, mode changes, restoring layouts)
        // happens only in handleDisplaySpaceChanged, whose callback fires for every display,
        // the primary one included.
        
        objectWillChange.send()
    }
    
    func handleDisplaySpaceChanged(displayID: String, to newSpaceID: String, fromFullScreen: Bool = false) {
        // The login window's desktop shows up here during a user switch; the return is reconciled in resyncWindowsAfterSessionReturn
        guard UserSession.isActive else { return }
        let screenForDisplay = screenManager.screen(forDisplayID: displayID)
        let screenIDForDisplay = screenForDisplay.map { screenManager.identifier(for: $0) }

        if Self.shouldDeferDisplaySpaceChange(
            screenID: screenIDForDisplay,
            resumingScreenIDs: resumingScreenIDs,
            pendingResumeScreenIDs: pendingResumeScreenIDs,
            pendingResumeAfterSpaceSync: pendingResumeAfterSpaceSync
        ) {
            debugLog("AppState", " Display \(displayID) Space change deferred to resume coordinator")
            return
        }

        let oldSpaceID = previousDisplaySpaceIDs[displayID] ?? ""
        guard oldSpaceID != newSpaceID else { return }
        if let screenIDForDisplay {
            // A direct restore can finish without ever asking Auto Tiling to redistribute.
            autoTilingService?.invalidateDesktopWork(forScreenID: screenIDForDisplay)
        }
        // Keep the dragged window excluded while saving the previous desktop's slot frames.
        defer { windowSwapService?.cancelPendingMove(forScreenID: screenIDForDisplay) }
        previousDisplaySpaceIDs[displayID] = newSpaceID

        if let pending = pendingWorkspaceOpen,
           WorkspaceOpenGuard.shouldCancel(pending: pending, onDisplaySpaceChange: displayID, newSpaceID: newSpaceID) {
            cancelPendingWorkspaceOpen(reason: "desktop changed on \(displayID) (\(oldSpaceID) -> \(newSpaceID))")
        }

        guard startsServices else { return }

        guard !isPaused else {
            debugLog("AppState", " Display Space changed while paused: skipping restore")
            return
        }
        
        // Find the screen for this display (displayID is a CGS UUID, not our screenID)
        guard let screen = screenForDisplay else {
            debugLog("AppState", " handleDisplaySpaceChanged: Screen not found for displayID=\(displayID)")
            return
        }
        
        let screenID = screenManager.identifier(for: screen)
        let screenName = screenManager.displayName(for: screen)
        
        debugLog("AppState", " Display Space changed: display=\(displayID) screen=\(screenName) space='\(oldSpaceID)' -> '\(newSpaceID)'")
        if !oldSpaceID.isEmpty {
            let screenState = layoutManager.state(forScreenID: screenID)
            if screenState.isActive && screenState.belongsTo(spaceID: oldSpaceID) {
                updateSlotFramesFromWindows(forScreenID: screenID)
                layoutManager.saveLayoutInfo(forSpaceID: oldSpaceID, screenID: screenID)
            }
        }
        
        let screenConfig = configuration(forSpaceID: newSpaceID, screenID: screenID)
        
        // An empty oldSpaceID means a newly detected display. Treat it as a restore, not as a
        // mode change, which would clear the layout.
        let oldScreenConfig = configuration(forSpaceID: oldSpaceID, screenID: screenID)
        let isNewDisplay = oldSpaceID.isEmpty
        let modeChanged = !isNewDisplay && screenConfig.mode != oldScreenConfig.mode
        
        // An imported desktop may have no matching history. Take the startup path
        // so it can also restore a kept Manual layout or apply the imported choice.
        let needsImportedLayout = screenConfig.mode == .manualAssignment
            && layoutManager.importedManualTemplateID(forSpaceID: newSpaceID, screenID: screenID) != nil
        if modeChanged || needsImportedLayout {
            debugLog("AppState", " Display \(displayID): Applying \(screenConfig.mode.displayName) on desktop \(newSpaceID)")
            handleModeChange(to: screenConfig.mode, for: screen, inheritAutoTilingLayout: false)
            if fromFullScreen, screenConfig.mode == .autoTiling {
                // handleModeChange restarts the service before its delayed restore.
                autoTilingService?.beginFullScreenReturn(forScreenID: screenID, spaceID: newSpaceID)
            }
        } else if isNewDisplay {
            debugLog("AppState", " Display \(displayID): New display detected, mode=\(screenConfig.mode.displayName) - starting services without clearing layout")
            startServicesForScreen(screenID: screenID, mode: screenConfig.mode, screen: screen)
        } else {
            debugLog("AppState", " Display \(displayID): Same mode (\(screenConfig.mode.displayName)) - restoring layout")
            
            switch screenConfig.mode {
            case .none:
                // Nothing to restore here; other screens may still have groups
                break
                
            case .manualAssignment:
                restoreLayoutForDisplaySpace(spaceID: newSpaceID, screenID: screenID, screen: screen)
                watchForFirstManualWindow(on: screenID, config: screenConfig)
                
            case .autoTiling:
                if autoTilingService?.isActive(forScreenID: screenID) ?? false {
                    // Restore saved layout with custom frames if user had resized windows
                    restoreAutoTilingLayoutOnSpaceReturn(spaceID: newSpaceID, screenID: screenID, screen: screen, fromFullScreen: fromFullScreen)
                }
                groupIndicatorManager?.updateIndicators()
                
            case .dragSnap:
                if !(dragSnapService?.isActive(forScreenID: screenID) ?? false) {
                    dragSnapService?.start(forScreenID: screenID)
                }
                dragSnapService?.applyPendingRescales(forScreenID: screenID)
                let dragKey = AutoTilingService.desktopGapKey(screenID: screenID, spaceID: newSpaceID)
                if let pendingDragGaps = pendingDragSnapGapsByDesktop.removeValue(forKey: dragKey),
                   pendingDragGaps != screenManager.currentGaps {
                    dragSnapService?.reapplyGaps(forScreenID: screenID)
                }
                markVisibleAreaSynced(spaceID: newSpaceID, screenID: screenID)
            }
            
            updateHighlightForCurrentMode()
        }
        
        // Trigger a delayed refresh to avoid transient windows during Space transitions
        scheduleGroupIndicatorRefreshAfterSpaceChange()

        let capturedPauseGen = pauseGeneration

        // Runs after the restore above, so a moved window is not matched to a slot by its old frame.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.isPaused, self.pauseGeneration == capturedPauseGen else { return }
            self.placeSpaceBarMovedWindows(onSpaceKey: newSpaceID, displayID: displayID)
        }

        // Entering and leaving full screen end with a desktop change; wait for the animation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, !self.isPaused, self.pauseGeneration == capturedPauseGen else { return }
            let visibleWindowIDs = Set(self.windowManager.enumerateWindows().map(\.windowID))
            self.focusModeService?.endIfFocusedWindowHidden(visibleWindowIDs: visibleWindowIDs)
            self.floatingWindowService?.endForHiddenWindows()
            self.focusModeService?.returnPendingWindows()
            self.floatingWindowService?.returnPendingWindows()
            self.groupIndicatorManager?.updateIndicators()
            if let settledScreen = self.screenManager.screen(forDisplayID: displayID) {
                self.maybeShowSecondDesktopHint(on: settledScreen)
                self.maybeShowWindowFlowOrWorkspacesHint(on: settledScreen)
            }
        }
    }

    // MARK: - Windows moved from the desktops bar

    /// A direct move does not necessarily visit either desktop. Commit only after
    /// WindowServer confirms the destination, before any optional follow switch.
    func spaceBarDidTransferWindow(_ window: WindowInfo, from source: String, to target: String, displayID: String) {
        guard !isPaused, let screen = screenManager.screen(forDisplayID: displayID) else { return }
        let screenID = screenManager.identifier(for: screen)
        guard !isScreenPendingResume(screenID) else { return }
        let id = window.windowID
        // The source will not receive a desktop-change notification to end Focus Mode.
        // A pending restore must not snap the window back to its old frame on the new desktop.
        focusModeService?.forgetWindow(id)
        let current = spaceManager.authoritativeSpaceID(forDisplayID: displayID)
        if configuration(forSpaceID: source, screenID: screenID).mode == .manualAssignment {
            spaceBarWillMoveWindow(id, fromSpaceKey: source, displayID: displayID, original: window)
        }
        guard let current, current == source || current == target else { return }
        if current == source {
            lastKnownWindowIDs.remove(id)
            windowIDsAtLayoutApply.remove(id)
        }
        switch configuration(forSpaceID: current, screenID: screenID).mode {
        case .manualAssignment:
            if current == target {
                // Placement is queued by spaceBarDidMoveWindow. Don't let Follow App to Monitor
                // move this window to another display while that queue waits for layout restore.
                lastKnownWindowIDs.insert(id)
                return
            }
            guard layoutManager.screenStates[screenID]?.belongsTo(spaceID: source) == true,
                  layoutManager.removeWindow(id, forScreenID: screenID) != nil else { return }
            layoutManager.saveLayoutInfo(forSpaceID: source, screenID: screenID)
            groupIndicatorManager?.updateIndicators()
        case .autoTiling:
            if current == target {
                // This was an explicit placement. Follow App to Monitor must not redirect it.
                autoTilingService?.markWindowKnown(id, onScreenID: screenID)
            }
            autoTilingService?.scheduleRedistribution(forScreenID: screenID)
        case .dragSnap, .none:
            groupIndicatorManager?.updateIndicators()
        }
    }

    /// Remember the Manual slot a window is leaving, so moving it back puts it there again.
    func spaceBarWillMoveWindow(
        _ windowID: CGWindowID, fromSpaceKey spaceKey: String, displayID: String, original: WindowInfo? = nil
    ) {
        guard !isPaused else { return }
        guard let screen = screenManager.screen(forDisplayID: displayID) else { return }
        let screenID = screenManager.identifier(for: screen)
        guard configuration(forSpaceID: spaceKey, screenID: screenID).mode == .manualAssignment else { return }

        var slotIndex: Int?
        var window: WindowInfo?
        if spaceID(for: screen) == spaceKey, let state = layoutManager.screenStates[screenID],
           state.belongsTo(spaceID: spaceKey) {
            slotIndex = state.slotIndex(for: windowID)
            window = slotIndex.flatMap { index in state.slots[index].windows.first { $0.windowID == windowID } }
        }
        // Hidden windows are absent from the onscreen list. Prefer the exact saved window
        // over another document belonging to the same process.
        if slotIndex == nil,
           let info = original ?? windowManager.refreshWindowInfo(for: windowID),
           let saved = layoutManager.loadSavedLayoutInfo(forSpaceID: spaceKey, screenID: screenID) {
            slotIndex = saved.orderedMembers(in: [info]).first { !$0.value.isEmpty }?.key
            if slotIndex == nil, original == nil || !saved.slots.contains(where: { $0.groupWindowIDs != nil }) {
                slotIndex = AppState.savedSlotIndex(pid: info.ownerPID, bundleID: info.bundleIdentifier, in: saved.slots)
            }
            window = info
        }
        guard let slotIndex, let window else {
            logger.info("Desktops bar: no slot to remember for window \(windowID) leaving '\(spaceKey, privacy: .public)'")
            return
        }
        logger.info("Desktops bar: '\(window.ownerName, privacy: .public)' leaves slot \(slotIndex + 1) of '\(spaceKey, privacy: .public)'")
        let layoutKey = ConfigurationKey.make(spaceID: spaceKey, screenID: screenID)
        spaceBarSlotMemory[windowID, default: [:]][layoutKey] = slotIndex
        var saved = layoutManager.storageDefaults.dictionary(forKey: Self.spaceBarSlotMemoryKey) as? [String: Int] ?? [:]
        saved[Self.spaceBarSlotKey(for: window, spaceKey: spaceKey, screenID: screenID)] = slotIndex
        layoutManager.storageDefaults.set(saved, forKey: Self.spaceBarSlotMemoryKey)
    }

    /// The slot of a saved layout that held a window of this app: by process first, then by app.
    nonisolated static func savedSlotIndex(pid: pid_t, bundleID: String?, in slots: [SavedLayoutInfo.SavedSlotInfo]) -> Int? {
        if let slot = slots.first(where: { $0.groupPIDs?.contains(pid) == true }) {
            return slot.index
        }
        guard let bundleID else { return nil }
        let match = slots.first { $0.groupBundleIDs?.contains(bundleID) == true } ?? slots.first { $0.bundleIdentifier == bundleID }
        return match?.index
    }

    private static let spaceBarSlotMemoryKey = "spaceBarSlotMemory"

    /// Window ids change when an app restarts, so the stored slot is per app.
    private static func spaceBarSlotKey(for window: WindowInfo, spaceKey: String, screenID: String) -> String {
        "\(spaceKey)|\(screenID)|\(window.bundleIdentifier ?? window.ownerName)"
    }

    /// `isFromThisSession`: this very window left that slot since Rapto was started. Otherwise
    /// the slot is what was stored for its app some time ago, maybe days.
    private func rememberedSpaceBarSlot(for window: WindowInfo, spaceKey: String, screenID: String) -> (slot: Int, isFromThisSession: Bool)? {
        let layoutKey = ConfigurationKey.make(spaceID: spaceKey, screenID: screenID)
        if let slot = spaceBarSlotMemory[window.windowID]?[layoutKey] {
            return (slot, true)
        }
        let saved = layoutManager.storageDefaults.dictionary(forKey: Self.spaceBarSlotMemoryKey) as? [String: Int]
        return saved?[Self.spaceBarSlotKey(for: window, spaceKey: spaceKey, screenID: screenID)].map { ($0, false) }
    }

    /// The slot for a window that has a remembered one. A window that left it in this session
    /// goes back there whatever is in it now. A slot remembered from an earlier run is taken
    /// only while it is free: nobody recalls an old place, and joining other windows there
    /// while a slot is empty looks random. When every slot is occupied, keep `current` (the
    /// slot whose frame the window already sits over) instead of yanking it into another occupied slot.
    nonisolated static func slotForRememberedWindow(
        remembered: Int,
        isFromThisSession: Bool,
        otherWindowCounts: [Int],
        current: Int? = nil
    ) -> Int {
        guard !isFromThisSession, otherWindowCounts.indices.contains(remembered), otherWindowCounts[remembered] > 0 else {
            return remembered
        }
        if let empty = otherWindowCounts.firstIndex(of: 0) {
            return empty
        }
        if let current, otherWindowCounts.indices.contains(current) {
            return current
        }
        return remembered
    }

    /// A window moved onto a Manual desktop gets a slot there as soon as that desktop is on screen.
    func spaceBarDidMoveWindow(_ windowID: CGWindowID, toSpaceKey spaceKey: String, displayID: String) {
        guard !isPaused else { return }
        for key in spaceBarPendingPlacements.keys {
            spaceBarPendingPlacements[key]?.remove(windowID)
        }
        guard let screen = screenManager.screen(forDisplayID: displayID) else { return }
        let screenID = screenManager.identifier(for: screen)
        guard configuration(forSpaceID: spaceKey, screenID: screenID).mode == .manualAssignment else { return }
        let layoutKey = ConfigurationKey.make(spaceID: spaceKey, screenID: screenID)
        spaceBarPendingPlacements[layoutKey, default: []].insert(windowID)
        let capturedPauseGen = pauseGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.isPaused, self.pauseGeneration == capturedPauseGen else { return }
            self.placeSpaceBarMovedWindows(onSpaceKey: spaceKey, displayID: displayID)
        }
    }

    private func placeSpaceBarMovedWindows(onSpaceKey spaceKey: String, displayID: String) {
        guard !isPaused else { return }
        guard let screen = screenManager.screen(forDisplayID: displayID) else { return }
        let screenID = screenManager.identifier(for: screen)
        let layoutKey = ConfigurationKey.make(spaceID: spaceKey, screenID: screenID)
        guard var pending = spaceBarPendingPlacements[layoutKey], !pending.isEmpty,
              spaceID(for: screen) == spaceKey else { return }
        guard configuration(forSpaceID: spaceKey, screenID: screenID).mode == .manualAssignment else {
            spaceBarPendingPlacements[layoutKey] = nil
            return
        }
        let windows = windowManager.enumerateWindows()
        syncManualScreenSlots(forScreenID: screenID, visibleWindowIDs: Set(windows.map(\.windowID)))
        for windowID in pending {
            // Floating windows (and hidden floating windows awaiting return) stay independent even when moved via Desktops Bar.
            if isWindowFloatingOrPendingReturn(windowID: windowID) {
                pending.remove(windowID)
                continue
            }
            // Only windows on the current desktop are listed. Others wait for the next visit.
            guard let window = windows.first(where: { $0.windowID == windowID }) else { continue }
            pending.remove(windowID)
            placeSpaceBarMovedWindow(window, spaceKey: spaceKey, screenID: screenID)
        }
        spaceBarPendingPlacements[layoutKey] = pending.isEmpty ? nil : pending
        layoutManager.saveLayoutInfo(forSpaceID: spaceKey, screenID: screenID)
        groupIndicatorManager?.updateIndicators()
    }

    /// Back into the slot it had on this desktop if that slot is free, otherwise
    /// the usual rules for a new window: first empty slot, then grouping.
    /// Other windows are never moved out of their slots.
    private func placeSpaceBarMovedWindow(_ window: WindowInfo, spaceKey: String, screenID: String) {
        let state = layoutManager.state(forScreenID: screenID)
        let current = state.slotIndex(for: window.windowID)
        let memory = rememberedSpaceBarSlot(for: window, spaceKey: spaceKey, screenID: screenID)
            .flatMap { $0.slot < state.slots.count ? $0 : nil }
        let remembered = memory.map { memory in
            AppState.slotForRememberedWindow(
                remembered: memory.slot, isFromThisSession: memory.isFromThisSession,
                otherWindowCounts: state.slots.map { slot in slot.windows.filter { $0.windowID != window.windowID }.count },
                current: current
            )
        }
        logger.info("Desktops bar: placing '\(window.ownerName, privacy: .public)', current slot \(current.map { $0 + 1 } ?? 0), remembered slot \(memory.map { $0.slot + 1 } ?? 0) \(memory?.isFromThisSession == true ? "from this session" : "stored", privacy: .public), goes to \(remembered.map { $0 + 1 } ?? 0)")

        guard state.isActive, let remembered else {
            if let current {
                // The restore put it into this slot because the frame it brought from the other
                // desktop overlaps it. Sharing a slot while another one is empty is not what a
                // new window gets, so it takes the empty one.
                if state.isActive,
                   let empty = AppState.emptySlotInsteadOfShared(current: current, windowCounts: state.slots.map { $0.windows.count }) {
                    logger.info("Desktops bar: '\(window.ownerName, privacy: .public)' takes empty slot \(empty + 1) instead of sharing slot \(current + 1)")
                    layoutManager.moveWindowToEmptySlot(windowID: window.windowID, slotIndex: empty, forScreenID: screenID)
                    positionWindowInZone(window, zoneIndex: empty, forScreenID: screenID)
                    return
                }
                positionWindowInZone(window, zoneIndex: current, forScreenID: screenID)
                return
            }
            // The window existed before the layout was applied, which would make it skipped as old.
            windowIDsAtLayoutApply.remove(window.windowID)
            tryAutoGroupWindow(window, forScreenID: screenID)
            return
        }

        // The restore may have put the window in another slot by frame overlap.
        // The remembered slot wins.
        if current != remembered {
            let others = state.slots[remembered].windows.filter { $0.windowID != window.windowID }
            if !others.isEmpty {
                // It shared this slot before it left. Rejoin that group. The others stay put.
                layoutManager.addWindowToSlot(window, slotIndex: remembered, forScreenID: screenID)
                layoutManager.setActiveWindow(window.windowID, in: remembered, forScreenID: screenID)
            } else if current != nil {
                layoutManager.moveWindowToEmptySlot(windowID: window.windowID, slotIndex: remembered, forScreenID: screenID)
            } else {
                layoutManager.assignWindow(window, to: remembered, forScreenID: screenID)
            }
        }
        positionWindowInZone(window, zoneIndex: remembered, forScreenID: screenID)
        setupAXObserver(for: window.ownerPID)
    }

    /// The first empty slot, for a window that shares its slot with others. Nil when it has its
    /// slot to itself or no slot is empty: then it stays where it is.
    nonisolated static func emptySlotInsteadOfShared(current: Int, windowCounts: [Int]) -> Int? {
        guard windowCounts.indices.contains(current), windowCounts[current] > 1 else { return nil }
        return windowCounts.firstIndex(of: 0)
    }

    /// Perform a delayed indicator refresh after Space changes to clear transient artifacts
    private func scheduleGroupIndicatorRefreshAfterSpaceChange() {
        let capturedPauseGen = pauseGeneration
        // While Mission Control is open this hides the indicators; they return when it closes
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, !self.isPaused, self.pauseGeneration == capturedPauseGen else { return }
            self.groupIndicatorManager?.updateIndicators()
        }
    }

    func observeMissionControl() {
        // AppState is created before the app finishes launching, too early to create windows
        Task { @MainActor in
            MissionControlWatcher.shared.start()
        }

        NotificationCenter.default.publisher(for: .missionControlDidOpen)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.groupIndicatorManager?.hideAll()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .missionControlDidClose)
            // Windows fly back from their thumbnails for a moment after Mission Control closes
            .delay(for: .seconds(0.8), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.groupIndicatorManager?.updateIndicators()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .dragSnapGroupsDidChange)
            // The window server reports the new frames a moment later
            .delay(for: .seconds(0.15), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.groupIndicatorManager?.updateIndicators()
            }
            .store(in: &cancellables)
    }
    
    /// Attempts to restore a Manual screen's saved layout into `layoutManager` for `spaceID`.
    /// When no saved layout exists, its template was deleted, or no windows match, clears only
    /// `screenID`'s stale active layout so an empty desktop never inherits or saves the prior desktop.
    @discardableResult
    func restoreManualLayoutState(
        spaceID: String,
        screenID: String,
        screen: NSScreen,
        windowsOnScreen: [WindowInfo],
        allowIdentityFallbackWithoutOverlap: Bool = false,
        fromGaps: ScreenManager.GapSettings? = nil
    ) -> Bool {
        guard let loaded = layoutManager.loadSavedLayout(forSpaceID: spaceID, screenID: screenID, fromGaps: fromGaps) else {
            debugLog("AppState", " No saved layout for space '\(spaceID)' screen '\(screenID)' - clearing stale layout state")
            layoutManager.clearLayout(forScreenID: screenID)
            snapBackService?.stop(forScreenID: screenID)
            return false
        }
        guard let template = allTemplates.first(where: { $0.id == loaded.info.templateID }) else {
            debugLog("AppState", " Template not found for saved layout: \(loaded.info.templateID) - clearing stale layout state")
            layoutManager.clearLayout(forScreenID: screenID)
            snapBackService?.stop(forScreenID: screenID)
            return false
        }
        let nonFloatingWindows = excludingFloatingWindows(windowsOnScreen)
        let restored = layoutManager.restoreLayout(
            from: loaded.info,
            template: template,
            currentWindows: nonFloatingWindows,
            forScreenID: screenID,
            spaceID: spaceID,
            allowIdentityFallbackWithoutOverlap: allowIdentityFallbackWithoutOverlap
        )
        if !restored {
            debugLog("AppState", " Layout restore failed for space '\(spaceID)' screen '\(screenID)' - clearing stale layout state")
            layoutManager.clearLayout(forScreenID: screenID)
            snapBackService?.stop(forScreenID: screenID)
        }
        return restored
    }

    private func restoreLayoutForDisplaySpace(spaceID: String, screenID: String, screen: NSScreen) {
        debugLog("AppState", " Restoring layout for display space='\(spaceID)', screen='\(screenID)'...")

        let gapKey = AutoTilingService.desktopGapKey(screenID: screenID, spaceID: spaceID)
        let pendingManualGaps = pendingManualGapsByDesktop[gapKey]
        guard let loaded = layoutManager.loadSavedLayout(
            forSpaceID: spaceID,
            screenID: screenID,
            fromGaps: pendingManualGaps
        ) else {
            debugLog("AppState", " No saved layout for space '\(spaceID)' screen '\(screenID)' - clearing stale layout state")
            pendingManualGapsByDesktop.removeValue(forKey: gapKey)
            layoutManager.clearLayout(forScreenID: screenID)
            snapBackService?.stop(forScreenID: screenID)
            // Still update indicators in case there are groups on other screens
            groupIndicatorManager?.updateIndicators()
            return
        }
        let savedInfo = loaded.info
        let needsResync = needsVisibleAreaResync(
            spaceID: spaceID,
            screenID: screenID,
            savedLayoutWasRescaled: loaded.wasRescaled
        )
        
        guard allTemplates.contains(where: { $0.id == savedInfo.templateID }) else {
            debugLog("AppState", " Template not found for saved layout: \(savedInfo.templateID) - clearing stale layout state")
            layoutManager.clearLayout(forScreenID: screenID)
            snapBackService?.stop(forScreenID: screenID)
            groupIndicatorManager?.updateIndicators()
            return
        }
        
        // Clear the AXUIElement cache before restoring: after being away from a Space,
        // cached elements may be invalid (apps restarted, windows reopened with new IDs)
        accessibilityService.clearAllAXCache()
        
        let currentWindows = windowManager.enumerateWindows()
        let windowsOnScreen = excludingFloatingWindows(filterWindowsOnScreen(currentWindows, screen: screen))
        debugLog("AppState", " Found \(windowsOnScreen.count) windows on screen for restore (resync=\(needsResync))")
        
        if restoreManualLayoutState(
            spaceID: spaceID,
            screenID: screenID,
            screen: screen,
            windowsOnScreen: windowsOnScreen,
            allowIdentityFallbackWithoutOverlap: needsResync,
            fromGaps: pendingManualGaps
        ) {
            debugLog("AppState", " ✅ Layout state restored for space '\(spaceID)' screen '\(screenID)'")
            pendingManualGapsByDesktop.removeValue(forKey: gapKey)
            
            if snapBackEnabled {
                snapBackService?.start(forScreenID: screenID)
            }
            
            let restoredWindows = layoutManager.state(forScreenID: screenID).allWindows
            processUnassignedWindowsAfterRestore(
                allWindowsOnScreen: windowsOnScreen,
                restoredWindows: restoredWindows,
                forScreenID: screenID,
                repositionMoved: !needsResync
            )
            let needsAbortedResizeRealign = windowResizeService?.consumeNeedsRealignAfterAbort(
                forScreenID: screenID,
                spaceID: spaceID
            ) == true
            let needsFullReposition = needsResync || needsAbortedResizeRealign
            _ = promoteDeferredIgnoredWindowsIfNeeded(
                savedInfo: savedInfo,
                spaceID: spaceID,
                screenID: screenID,
                visibleWindowIDs: Set(currentWindows.map(\.windowID)),
                positionWindow: needsFullReposition ? { _, _, _ in } : nil
            )
            if needsFullReposition {
                repositionRestoredSlots(forScreenID: screenID, isGapChange: loaded.gapsChanged)
                layoutManager.saveLayoutInfo(forSpaceID: spaceID, screenID: screenID)
            }
            let managedWindows = layoutManager.state(forScreenID: screenID).allWindows
            if !managedWindows.isEmpty {
                windowResizeService?.setManagedLayout(windows: managedWindows)
            }
            fitWindowsOnAllDesktops(windowsOnScreen, forScreenID: screenID)
            markVisibleAreaSynced(spaceID: spaceID, screenID: screenID)
        }
        
        groupIndicatorManager?.updateIndicators()
    }
    
    /// Restore auto-tiling layout on Space return, preserving manual resize modifications
    /// Only repositions windows if user had resized and window count matches
    func restoreAutoTilingLayoutOnSpaceReturn(spaceID: String, screenID: String, screen: NSScreen, fromFullScreen: Bool = false) {
        debugLog("AppState", " restoreAutoTilingLayoutOnSpaceReturn: space='\(spaceID)', screen='\(screenID)'")
        
        // Clear the AXUIElement cache before restoring: after being away from a Space,
        // cached elements may be invalid
        accessibilityService.clearAllAXCache()

        let pendingGaps = autoTilingService?.pendingSavedGaps(forScreenID: screenID, spaceID: spaceID)
        guard let loaded = layoutManager.loadSavedLayout(
            forSpaceID: spaceID,
            screenID: screenID,
            fromGaps: pendingGaps
        ) else {
            // The first visit may have ended before the initial delayed layout ran.
            let state = layoutManager.state(forScreenID: screenID)
            if !state.isActive || state.spaceID != spaceID
                || needsVisibleAreaResync(spaceID: spaceID, screenID: screenID, savedLayoutWasRescaled: false) {
                autoTilingService?.redistributeWindows(forScreenID: screenID, savedSpaceID: spaceID)
                markVisibleAreaSynced(spaceID: spaceID, screenID: screenID)
            } else {
                _ = autoTilingService?.consumePendingSavedGaps(forScreenID: screenID, spaceID: spaceID)
                autoTilingService?.updateKnownWindowsWithoutRedistribute()
            }
            return
        }
        if fromFullScreen, let service = autoTilingService {
            // Use the same guarded restore as a mode change, even if a temporary
            // video window makes the visible count look right during the animation.
            service.beginFullScreenReturn(forScreenID: screenID, spaceID: spaceID)
            service.redistributeWindows(forScreenID: screenID, savedSpaceID: spaceID)
            markVisibleAreaSynced(spaceID: spaceID, screenID: screenID)
            return
        }
        let savedInfo = loaded.info
        let needsResync = needsVisibleAreaResync(
            spaceID: spaceID,
            screenID: screenID,
            savedLayoutWasRescaled: loaded.wasRescaled
        )
        
        guard let template = allTemplates.first(where: { $0.id == savedInfo.templateID }) else {
            debugLog("AppState", " Template not found for saved layout")
            autoTilingService?.updateKnownWindowsWithoutRedistribute()
            return
        }
        
        let currentWindows = windowManager.enumerateWindows()
        let windowsOnScreen = filterWindowsOnScreen(currentWindows, screen: screen)
        let eligibleWindows = windowsOnScreen.filter { window in
            guard window.frame.width >= WindowManager.minimumTilableSize,
                  window.frame.height >= WindowManager.minimumTilableSize,
                  !isWindowFloating(windowID: window.windowID) else {
                return false
            }
            if accessibilityService.isWindowAccessible(window) && WindowClassifier.shared.isTilable(window) {
                return true
            }
            return AutoTilingService.shouldPreserveUnresponsiveWindow(
                window,
                isResponding: AppResponsiveness.isResponding(window.ownerPID),
                knownWindowIDs: [],
                savedLayout: savedInfo
            )
        }
        
        // Count windows in saved layout (non-empty slots)
        let savedWindowCount = savedInfo.slots.filter { $0.ownerName != nil || $0.bundleIdentifier != nil }.count
        let currentWindowCount = eligibleWindows.count
        
        debugLog("AppState", " Saved windows: \(savedWindowCount), current windows: \(currentWindowCount), resync=\(needsResync)")
        
        if currentWindowCount != savedWindowCount {
            debugLog("AppState", " Window count changed - triggering redistribute")
            layoutManager.clearManualModifications(forScreenID: screenID)
            autoTilingService?.redistributeWindows(forScreenID: screenID, savedSpaceID: spaceID)
            markVisibleAreaSynced(spaceID: spaceID, screenID: screenID)
            return
        }
        
        debugLog("AppState", " Restoring layout with saved frames (preserving resize)")
        
        if layoutManager.restoreLayout(
            from: savedInfo,
            template: template,
            currentWindows: eligibleWindows,
            forScreenID: screenID,
            spaceID: spaceID,
            allowIdentityFallbackWithoutOverlap: needsResync
        ) {
            let screenState = layoutManager.state(forScreenID: screenID)
            let matchedCount = screenState.slots.flatMap(\.windows).count
            if needsResync && matchedCount < eligibleWindows.count {
                debugLog("AppState", " Resolution resync matched \(matchedCount)/\(eligibleWindows.count) auto-tiling windows - falling back to redistribute")
                layoutManager.clearManualModifications(forScreenID: screenID)
                autoTilingService?.redistributeWindows(forScreenID: screenID, savedSpaceID: spaceID)
                markVisibleAreaSynced(spaceID: spaceID, screenID: screenID)
                autoTilingService?.updateKnownWindowsWithoutRedistribute()
                return
            }

            debugLog("AppState", " ✅ Layout state restored for auto-tiling space '\(spaceID)'")
            _ = autoTilingService?.consumePendingSavedGaps(forScreenID: screenID, spaceID: spaceID)
            _ = windowResizeService?.consumeNeedsRealignAfterAbort(forScreenID: screenID, spaceID: spaceID)
            repositionRestoredSlots(forScreenID: screenID)
            if needsResync || pendingGaps != nil {
                layoutManager.saveLayoutInfo(forSpaceID: spaceID, screenID: screenID)
            }
            markVisibleAreaSynced(spaceID: spaceID, screenID: screenID)
        } else {
            debugLog("AppState", " Layout restore failed - falling back to redistribute")
            layoutManager.clearManualModifications(forScreenID: screenID)
            autoTilingService?.redistributeWindows(forScreenID: screenID, savedSpaceID: spaceID)
            markVisibleAreaSynced(spaceID: spaceID, screenID: screenID)
        }
        
        autoTilingService?.updateKnownWindowsWithoutRedistribute()
    }
    
    func updateSlotFramesFromWindows(
        forScreenID screenID: String,
        currentWindows overrideWindows: [WindowInfo]? = nil,
        screenFrame overrideScreenFrame: CGRect? = nil,
        isShownAtRealFrame: ((WindowInfo) -> Bool)? = nil
    ) {
        let screenState = layoutManager.state(forScreenID: screenID)
        guard screenState.isActive else { return }
        
        let screenFrame: CGRect
        if let overrideScreenFrame {
            screenFrame = overrideScreenFrame
        } else if let screen = screenManager.screen(for: screenID) {
            screenFrame = screenManager.visibleFrame(for: screen)
        } else {
            return
        }
        
        let currentWindows = overrideWindows ?? windowManager.enumerateWindows()
        let shownAtRealFrame = isShownAtRealFrame ?? { self.accessibilityService.isShownAtRealFrame($0) }
        
        for (index, slot) in screenState.slots.enumerated() {
            guard let primaryWindow = slot.primaryWindow,
                  let currentWindow = currentWindows.first(where: { $0.windowID == primaryWindow.windowID }) else {
                continue
            }

            if focusModeService?.isFocusedWindow(primaryWindow.windowID) == true
                || focusModeService?.hasPendingReturn(windowID: primaryWindow.windowID) == true
                || isWindowFloatingOrPendingReturn(windowID: primaryWindow.windowID) {
                continue
            }
            
            guard shownAtRealFrame(currentWindow) else { continue }

            // MARK: - Workaround: A window held by a desktop move is not where its slot is
            // Cause: The Desktops Bar holds the window by its title bar while the desktop
            //        switches, and the real mouse still drags it: it is off its place by however
            //        far the hand moved. Taken as the slot's frame, that shift was saved with
            //        the layout and every later window in that slot was put there.
            if primaryWindow.windowID == SpaceBarController.movingWindowID
                || primaryWindow.windowID == windowSwapService?.pendingMoveWindowID { continue }

            let windowFrame = currentWindow.frame
            let slotFrame = slot.frame

            // An app can be wider than its slot at its minimum size. Keeping that
            // extra width as a divider adjustment would overlap the neighboring slot.
            let expected = accessibilityService.expectedFrame(slotFrame, windowID: primaryWindow.windowID)
            if expected != slotFrame && AccessibilityService.framesMatch(windowFrame, expected) { continue }

            // Skip update if window is likely maximized or has unreasonable size
            let screenCoverage = (windowFrame.width * windowFrame.height) / (screenFrame.width * screenFrame.height)
            if screenCoverage > 0.85 {
                continue
            }
            
            let slotArea = slotFrame.width * slotFrame.height
            let windowArea = windowFrame.width * windowFrame.height
            if slotArea > 0 && windowArea / slotArea > 1.5 {
                continue
            }
            
            let intersection = slotFrame.intersection(windowFrame)
            let overlapRatio = intersection.isEmpty ? 0 : (intersection.width * intersection.height) / slotArea
            if overlapRatio < 0.2 {
                continue
            }
            
            layoutManager.updateSlotFrame(index, frame: windowFrame, forScreenID: screenID)
        }
    }
}
