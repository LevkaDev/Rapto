//
//  AppState+Modes.swift
//  Rapto
//
//  Switching between Manual, Auto Tiling, Drag to Snap and None.
//

import SwiftUI
import Combine
import Carbon
import os.log
import UserNotifications

private let logger = Logger(subsystem: "app.rapto.mac", category: "AppState")
extension AppState {
    // MARK: - Mode Management
    
    /// Does nothing. Mode changes are handled per screen through setupSpaceChangeHandler and handleModeChange.
    func setupModeObservation() {
    }
    
    // MARK: - Pause / Resume Coordination

    nonisolated struct ReadyResumeScreen: Equatable, Sendable {
        let screenID: String
        let displayID: String
        let spaceID: String
    }

    nonisolated struct PauseResumePlan: Equatable, Sendable {
        let syncResult: SpaceManager.SyncResult
        let readyScreens: [ReadyResumeScreen]
        let deferredScreenIDs: Set<String>

        var shouldDeferAll: Bool {
            syncResult == .unavailable || (readyScreens.isEmpty && !deferredScreenIDs.isEmpty)
        }
    }

    /// Pure decision rule for resuming from Pause:
    /// - When macOS Spaces are `.unavailable`, defer every screen so stale cached Space IDs never
    ///   overwrite or tile the wrong desktop.
    /// - When a snapshot is partial, resume only displays with an authoritative Space ID and defer the rest.
    nonisolated static func planPauseResume(
        syncResult: SpaceManager.SyncResult,
        screens: [(screenID: String, displayID: String)],
        authoritativeSpaceID: (String) -> String?,
        waitingForRelease: (String, String) -> Bool = { _, _ in false }
    ) -> PauseResumePlan {
        guard syncResult != .unavailable else {
            return PauseResumePlan(
                syncResult: syncResult,
                readyScreens: [],
                deferredScreenIDs: Set(screens.map(\.screenID))
            )
        }
        var ready: [ReadyResumeScreen] = []
        var deferred: Set<String> = []
        for entry in screens {
            if let authSpaceID = authoritativeSpaceID(entry.displayID),
               !waitingForRelease(entry.screenID, authSpaceID) {
                ready.append(ReadyResumeScreen(screenID: entry.screenID, displayID: entry.displayID, spaceID: authSpaceID))
            } else {
                deferred.insert(entry.screenID)
            }
        }
        return PauseResumePlan(syncResult: syncResult, readyScreens: ready, deferredScreenIDs: deferred)
    }

    /// Pure decision rule determining whether a `handleDisplaySpaceChanged` notification should be
    /// deferred to the pause-resume coordinator. Only displays currently owned by the coordinator
    /// (in `resumingScreenIDs` or `pendingResumeScreenIDs`) are deferred; already-resumed displays
    /// process their Space transitions immediately even while another display awaits Spaces sync.
    nonisolated static func shouldDeferDisplaySpaceChange(
        screenID: String?,
        resumingScreenIDs: Set<String>,
        pendingResumeScreenIDs: Set<String>,
        pendingResumeAfterSpaceSync: Bool
    ) -> Bool {
        if let screenID {
            return resumingScreenIDs.contains(screenID) || pendingResumeScreenIDs.contains(screenID)
        }
        return pendingResumeAfterSpaceSync && pendingResumeScreenIDs.isEmpty
    }

    struct PauseResumeScreenEntry {
        let screenID: String
        let displayID: String
        let visibleFrame: CGRect
        let screen: NSScreen?
    }

    /// Injectable actions invoked by `performResumeFromPause`, letting unit tests exercise the
    /// exact production resume pipeline without touching live screens, windows, or UserDefaults.
    struct PauseResumeActions {
        var syncSpaces: () -> SpaceManager.SyncResult
        var screens: () -> [PauseResumeScreenEntry]
        var authoritativeSpaceID: (String) -> String?
        var modeForScreen: (PauseResumeScreenEntry, String) -> TilingMode
        var applyModeForScreen: (PauseResumeScreenEntry, String, TilingMode) -> Void
        var reapplyManualGaps: (String, String) -> Void
        var deferAutoTilingGaps: (String, String, ScreenManager.GapSettings) -> Void
        var reapplyDragSnapGaps: (String) -> Void
        var flushDragSnapVisibleAreaRescale: (String, CGRect, CGRect) -> Void
        var evictIgnoredApp: (String, Set<String>) -> Void
        var promoteGroupedWindowsOnManualScreen: (String, String) -> Void
        var reconcileFocusModeState: () -> Void
        var reconcileFloatingAndFocus: () -> Void
        var handleScreensChanged: () -> Void
        var setupGlobalServices: () -> Void
        var finalizeResume: () -> Void
        var realignResizedGroupWindows: ((String) -> Void)? = nil
    }

    /// Suspends or resumes all active window-management services without altering saved modes or layouts.
    func handlePauseStateChanged() {
        if isPaused {
            pauseGeneration &+= 1
            clearAccessGuidance()
            didRunGlobalResumeSetupForCurrentCycle = false
            pendingSlotCycles.removeAll()
            // Capture connected screens at Pause so displays unplugged while paused (even Auto Tiling
            // or Drag to Snap screens whose active state is cleared on Pause) are marked lost on Resume.
            let connectedAtPause = Set(
                pauseResumeActionsOverride?.screens().map(\.screenID)
                    ?? screenManager.allScreens().map { screenManager.identifier(for: $0) }
            )
            screenIDsConnectedAtPause.formUnion(connectedAtPause)
            // Capture non-None desktops active at Pause BEFORE stopping services so gap changes made
            // during Pause still apply to those desktops even if Resume occurs on a different desktop.
            for screen in screenManager.allScreens() {
                let screenID = screenManager.identifier(for: screen)
                let currentSpaceID = spaceID(for: screen)
                let stateSpaceID = layoutManager.state(forScreenID: screenID).spaceID ?? ""
                let resolvedSpaceID = currentSpaceID.isEmpty ? stateSpaceID : currentSpaceID
                let resolvedMode: TilingMode
                if autoTilingService?.isActive(forScreenID: screenID) == true {
                    resolvedMode = .autoTiling
                } else if dragSnapService?.isActive(forScreenID: screenID) == true {
                    resolvedMode = .dragSnap
                } else if layoutManager.state(forScreenID: screenID).isActive {
                    resolvedMode = .manualAssignment
                } else {
                    resolvedMode = mode(for: screen)
                }
                if resolvedMode != .none,
                   !resolvedSpaceID.isEmpty,
                   !desktopsActiveAtPause.contains(where: { $0.screenID == screenID && $0.spaceID == resolvedSpaceID }) {
                    desktopsActiveAtPause.append((screenID: screenID, spaceID: resolvedSpaceID, mode: resolvedMode))
                }
            }
            // Preserve any unconsumed per-desktop Auto Tiling pre-pause gaps before stopping services
            // so a second Pause prior to delayed restore or after switching desktops never loses them.
            if let pendingAutoGaps = autoTilingService?.allPendingSavedGaps() {
                for (key, gaps) in pendingAutoGaps where pendingAutoTilingGapsByDesktop[key] == nil {
                    pendingAutoTilingGapsByDesktop[key] = gaps
                }
            }
            pendingResumeAfterSpaceSync = false
            pendingResumeScreenIDs.removeAll()
            resumingScreenIDs.removeAll()
            resumeSpaceSyncTask?.cancel()
            resumeSpaceSyncTask = nil
            cancelPendingWorkspaceOpen(reason: "paused")
        }
        spaceBarController.setPaused(isPaused)
        floatingWindowService?.setPaused(isPaused)
        doubleClickGuard.setPaused(isPaused)
        if isPaused {
            focusModeService?.setPaused(true)
            if isOverlayVisible {
                dismissOverlay()
            }
            if didCreateWindowFlow {
                windowFlow.dismissIfOpen()
            }
            if didCreateWindowSwitcher {
                windowSwitcher.close()
            }
            screenLossCheck?.cancel()
            screenLossCheck = nil
            newWindowCheckWorkItem?.cancel()
            newWindowCheckWorkItem = nil
            indicatorUpdateWorkItem?.cancel()
            indicatorUpdateWorkItem = nil
            integrationCheckWorkItem?.cancel()
            integrationCheckWorkItem = nil
            spaceBarPendingPlacements.removeAll()
            windowsToPlaceAfterUnlock.removeAll()
            // Keep the earliest pre-pause ignored-apps snapshot if a previous Resume never finished.
            if ignoredAppsBeforePause == nil {
                ignoredAppsBeforePause = ignoredApps
            }
            groupIndicatorManager?.hideAll()
            // Cancel in-flight neighbor resize writes BEFORE snapshotting live slot frames,
            // and save active layouts (including Auto Tiling) BEFORE autoTilingService.stop() clears them.
            let abortedResizeScreenID = windowResizeService?.stop()
            if startsServices || layoutManager.storageDefaults !== UserDefaults.standard {
                snapshotActiveLayoutsForPause(abortedResizeScreenID: abortedResizeScreenID)
            }
            autoTilingService?.stop()
            snapBackService?.stop()
            removeManualModeGroupingObservers()
            if startsServices {
                dragSnapService?.stop()
                windowSwapService?.stop()
                windowHighlightService?.stop()
            }
            if shouldManageHotkeys {
                checkPassthroughState()
            }
            logger.info("Rapto paused: window management and shortcuts suspended")
            debugLog("AppState", " Rapto paused")
            return
        }
        guard startsServices || pauseResumeActionsOverride != nil else {
            syncSnapBackForMonitorCount()
            reconcileFocusModeStateOnResume()
            if shouldManageHotkeys {
                updateGroupCyclingHotkey()
                updateMultiMonitorHotkeys()
                checkPassthroughState()
            }
            syncGroupingObservers()
            applyDeferredGapChangesIfNeeded()
            if let beforePause = ignoredAppsBeforePause {
                deferredIgnoredBundleIDsForSavedDesktops.formUnion(ignoredApps.subtracting(beforePause))
                ignoredAppsBeforePause = nil
            }
            screenIDsConnectedAtPause.removeAll()
            desktopsActiveAtPause.removeAll()
            return
        }
        let actions = pauseResumeActionsOverride ?? makeLivePauseResumeActions()
        performResumeFromPause(actions: actions)
        logger.info("Rapto resumed: window management and shortcuts active")
        debugLog("AppState", " Rapto resumed")
    }

    func snapshotActiveLayoutsForPause(abortedResizeScreenID: String? = nil) {
        for screen in screenManager.allScreens() {
            let screenID = screenManager.identifier(for: screen)
            let currentSpaceID = spaceID(for: screen)
            let state = layoutManager.state(forScreenID: screenID)
            guard state.isActive && state.belongsTo(spaceID: currentSpaceID) else { continue }
            let hasUnrealignedResizeAbort = screenID == abortedResizeScreenID
                || windowResizeService?.needsRealignAfterAbort(forScreenID: screenID, spaceID: currentSpaceID) == true
            if hasUnrealignedResizeAbort {
                // Skip reading live window frames after an aborted neighbor resize (including on a
                // second Pause after an unavailable Resume) so half-written intermediate frames never
                // overwrite clean slot geometry; keep this desktop marked for realignment.
                windowResizeService?.markDesktopNeedsRealignAfterAbort(screenID: screenID, spaceID: currentSpaceID)
            } else if !needsVisibleAreaResync(spaceID: currentSpaceID, screenID: screenID, savedLayoutWasRescaled: false) {
                if startsServices || pauseSnapshotWindowsProvider != nil {
                    updateSlotFramesFromWindows(
                        forScreenID: screenID,
                        currentWindows: pauseSnapshotWindowsProvider?(),
                        isShownAtRealFrame: pauseSnapshotShownAtRealFrame ?? (startsServices ? nil : { _ in true })
                    )
                }
            }
            layoutManager.saveLayoutInfo(forSpaceID: currentSpaceID, screenID: screenID)
        }
    }

    func makeLivePauseResumeActions() -> PauseResumeActions {
        PauseResumeActions(
            syncSpaces: { [weak self] in
                self?.spaceManager.syncSpacesResult() ?? .unavailable
            },
            screens: { [weak self] in
                guard let self else { return [] }
                return self.screenManager.allScreens().map { screen in
                    PauseResumeScreenEntry(
                        screenID: self.screenManager.identifier(for: screen),
                        displayID: self.screenManager.displayIdentifier(for: screen),
                        visibleFrame: self.screenManager.visibleCGFrame(for: screen),
                        screen: screen
                    )
                }
            },
            authoritativeSpaceID: { [weak self] displayID in
                self?.spaceManager.authoritativeSpaceID(forDisplayID: displayID)
            },
            modeForScreen: { [weak self] entry, spaceID in
                self?.configuration(forSpaceID: spaceID, screenID: entry.screenID).mode ?? .none
            },
            applyModeForScreen: { [weak self] entry, _, mode in
                guard let self, let screen = entry.screen else { return }
                self.handleModeChange(to: mode, for: screen, inheritAutoTilingLayout: false)
            },
            reapplyManualGaps: { [weak self] screenID, spaceID in
                guard let self, let snapBackService = self.snapBackService, snapBackService.hasActiveLayout else { return }
                snapBackService.reapplyLayout(forScreenIDs: [screenID])
                if self.layoutManager.state(forScreenID: screenID).isActive {
                    self.layoutManager.saveLayoutInfo(forSpaceID: spaceID, screenID: screenID)
                }
            },
            deferAutoTilingGaps: { [weak self] screenID, spaceID, previousGaps in
                self?.autoTilingService?.setPendingSavedGaps(previousGaps, forScreenID: screenID, spaceID: spaceID)
            },
            reapplyDragSnapGaps: { [weak self] screenID in
                self?.dragSnapService?.reapplyGaps(forScreenID: screenID)
            },
            flushDragSnapVisibleAreaRescale: { [weak self] screenID, old, new in
                self?.dragSnapService?.rescaleSnappedWindows(forScreenID: screenID, from: old, to: new)
                self?.dragSnapService?.applyPendingRescales(forScreenID: screenID)
            },
            evictIgnoredApp: { [weak self] bundleID, screenIDs in
                self?.evictIgnoredAppFromLayouts(bundleID, screenIDs: screenIDs, redistributeAutoTiling: false)
            },
            promoteGroupedWindowsOnManualScreen: { [weak self] screenID, spaceID in
                guard let self, self.isGroupingEnabled else { return }
                let visibleIDs = Set(self.windowManager.enumerateWindows().map(\.windowID))
                self.promoteGroupedWindowsIntoEmptySlots(on: screenID, visibleWindowIDs: visibleIDs)
                if self.layoutManager.state(forScreenID: screenID).isActive {
                    self.layoutManager.saveLayoutInfo(forSpaceID: spaceID, screenID: screenID)
                    self.windowResizeService?.setManagedLayout(windows: self.layoutManager.allWindows)
                }
            },
            reconcileFocusModeState: { [weak self] in
                self?.reconcileFocusModeStateOnResume()
            },
            reconcileFloatingAndFocus: { [weak self] in
                self?.reconcileFloatingAndFocusAfterResume()
            },
            handleScreensChanged: { [weak self] in
                self?.handleScreensChanged()
            },
            setupGlobalServices: { [weak self] in
                guard let self else { return }
                self.syncSnapBackForMonitorCount()
                if self.shouldManageHotkeys {
                    self.updateFocusModeHotkey()
                    self.updateGroupCyclingHotkey()
                    self.updateMultiMonitorHotkeys()
                }
                self.checkPassthroughState()
                self.syncGroupingObservers()
            },
            finalizeResume: { [weak self] in
                guard let self else { return }
                self.syncGroupingObservers()
                self.setupSwapHotkeys()
                self.updateHighlightForCurrentMode()
                self.groupIndicatorManager?.updateIndicators()
            },
            realignResizedGroupWindows: { [weak self] screenID in
                self?.repositionRestoredSlots(forScreenID: screenID)
            }
        )
    }

    func reconcileFocusModeStateOnResume() {
        if focusModeEnabled {
            bindFocusModeServiceIfNeeded()
            focusModeService?.doubleTapEnabled = focusModeDoubleTapEnabled
            focusModeService?.doubleTapModifier = focusModeDoubleTapModifier
            focusModeService?.customZone = focusModeZone
            focusModeService?.setPaused(false)
            focusModeService?.start()
        } else {
            focusModeService?.stop()
            focusModeService?.setPaused(false)
        }
        if shouldManageHotkeys {
            updateFocusModeHotkey()
        }
    }

    func reconcileFloatingAndFocusAfterResume(
        visibleWindowIDs: Set<CGWindowID>? = nil,
        excludingScreenIDs: Set<String>? = nil,
        screenIDForWindow: ((WindowInfo) -> String)? = nil
    ) {
        guard !isPaused else { return }
        let excluded = excludingScreenIDs ?? pendingResumeScreenIDs
        let visibleIDs = visibleWindowIDs ?? Set(windowManager.enumerateWindows().map(\.windowID))
        syncFloatingDockObservers()
        _ = floatingWindowService?.cleanupClosedWindows()
        _ = focusModeService?.endIfFocusedWindowClosed()
        focusModeService?.endIfFocusedWindowHidden(visibleWindowIDs: visibleIDs, excludingScreenIDs: excluded)
        _ = floatingWindowService?.endForHiddenWindows()
        focusModeService?.returnPendingWindows(excludingScreenIDs: excluded, screenIDForWindow: screenIDForWindow)
        floatingWindowService?.returnPendingWindows(excludingScreenIDs: excluded, screenIDForWindow: screenIDForWindow)
    }

    /// Executes post-pause restoration using authoritative Spaces state, pre-restore visible-area
    /// reconciliation, per-screen deferred gap handling, Ignored Apps diff reconciliation, and
    /// Focus/Floating state synchronization.
    @discardableResult
    func performResumeFromPause(
        onlyScreenIDs: Set<String>? = nil,
        alreadySyncedResult: SpaceManager.SyncResult? = nil,
        fromRetryTask: Bool = false,
        callHandleScreensChanged: Bool = true,
        actions: PauseResumeActions
    ) -> PauseResumePlan {
        let allEntries = actions.screens()
        let connectedScreenIDs = Set(allEntries.map(\.screenID))

        // Reconcile pending and pause-era displays against currently connected monitors so a
        // display unplugged during Pause or while pending never gets stranded or missed on reconnect.
        let disconnectedPending = pendingResumeScreenIDs.subtracting(connectedScreenIDs)
        if !disconnectedPending.isEmpty {
            pendingResumeScreenIDs.subtract(disconnectedPending)
            lostScreenIDs.formUnion(disconnectedPending)
        }
        let disconnectedDuringPause = screenIDsConnectedAtPause.subtracting(connectedScreenIDs)
        if !disconnectedDuringPause.isEmpty {
            lostScreenIDs.formUnion(disconnectedDuringPause)
            screenIDsConnectedAtPause.subtract(disconnectedDuringPause)
        }

        if let pendingGaps = pendingGapsBeforePause {
            let gapTargetScreenIDs = connectedScreenIDs.union(disconnectedDuringPause)
            for screenID in gapTargetScreenIDs where pendingGapsBeforePauseByScreen[screenID] == nil {
                pendingGapsBeforePauseByScreen[screenID] = pendingGaps
            }
            if pendingGaps != screenManager.currentGaps {
                for desktop in desktopsActiveAtPause {
                    let key = AutoTilingService.desktopGapKey(screenID: desktop.screenID, spaceID: desktop.spaceID)
                    switch desktop.mode {
                    case .autoTiling:
                        if pendingAutoTilingGapsByDesktop[key] == nil {
                            pendingAutoTilingGapsByDesktop[key] = pendingGaps
                        }
                    case .manualAssignment:
                        if pendingManualGapsByDesktop[key] == nil {
                            pendingManualGapsByDesktop[key] = pendingGaps
                        }
                    case .dragSnap:
                        if pendingDragSnapGapsByDesktop[key] == nil {
                            pendingDragSnapGapsByDesktop[key] = pendingGaps
                        }
                    case .none:
                        break
                    }
                }
            }
            pendingGapsBeforePause = nil
        }

        let targetEntries: [PauseResumeScreenEntry]
        if let onlyScreenIDs {
            targetEntries = allEntries.filter { onlyScreenIDs.contains($0.screenID) }
        } else {
            targetEntries = allEntries
        }

        let syncResult: SpaceManager.SyncResult
        if let alreadySyncedResult {
            syncResult = alreadySyncedResult
        } else {
            resumingScreenIDs = Set(targetEntries.map(\.screenID))
            isSyncingSpacesForResume = true
            syncResult = actions.syncSpaces()
            isSyncingSpacesForResume = false
            resumingScreenIDs.removeAll()
        }

        let plan = Self.planPauseResume(
            syncResult: syncResult,
            screens: targetEntries.map { ($0.screenID, $0.displayID) },
            authoritativeSpaceID: actions.authoritativeSpaceID,
            waitingForRelease: { screenID, spaceID in
                // AppKit still owns a held divider. Retry just this desktop after
                // release so the last drag event cannot undo the restored layout.
                guard let resize = self.windowResizeService else { return false }
                return resize.needsRealignAfterAbort(forScreenID: screenID, spaceID: spaceID)
                    && resize.isLeftMouseButtonDown()
            }
        )

        if onlyScreenIDs == nil {
            pendingResumeScreenIDs = plan.deferredScreenIDs
        } else {
            pendingResumeScreenIDs.subtract(plan.readyScreens.map(\.screenID))
            pendingResumeScreenIDs.formUnion(plan.deferredScreenIDs)
            pendingResumeScreenIDs.formIntersection(connectedScreenIDs)
        }
        pendingResumeAfterSpaceSync = (plan.syncResult == .unavailable && !connectedScreenIDs.isEmpty)
            || !pendingResumeScreenIDs.isEmpty

        if plan.shouldDeferAll {
            debugLog("AppState", " Resume waiting for Spaces or resize release (result=\(plan.syncResult), deferred=\(plan.deferredScreenIDs.count))")
            if startsServices && !fromRetryTask {
                schedulePendingResumeRetryIfNeeded()
            }
            return plan
        }

        if targetEntries.isEmpty {
            if !pendingResumeAfterSpaceSync {
                if let beforePause = ignoredAppsBeforePause {
                    deferredIgnoredBundleIDsForSavedDesktops.formUnion(ignoredApps.subtracting(beforePause))
                    ignoredAppsBeforePause = nil
                }
                if !fromRetryTask {
                    resumeSpaceSyncTask?.cancel()
                    resumeSpaceSyncTask = nil
                }
                actions.reconcileFloatingAndFocus()
            }
            return plan
        }

        if !pendingAutoTilingGapsByDesktop.isEmpty {
            autoTilingService?.restorePendingSavedGaps(pendingAutoTilingGapsByDesktop)
            pendingAutoTilingGapsByDesktop.removeAll()
        }

        if startsServices && !plan.deferredScreenIDs.isEmpty {
            // Clear stale pre-pause layouts on displays still awaiting authoritative Spaces so
            // global services starting for ready displays never act on unconfirmed screens.
            for deferredScreenID in plan.deferredScreenIDs {
                layoutManager.clearLayout(forScreenID: deferredScreenID)
            }
        }

        let entriesByScreenID = Dictionary(targetEntries.map { ($0.screenID, $0) }, uniquingKeysWith: { first, _ in first })
        let readyPairs: [(ready: ReadyResumeScreen, entry: PauseResumeScreenEntry)] = plan.readyScreens.compactMap { ready in
            guard let entry = entriesByScreenID[ready.screenID] else { return nil }
            return (ready, entry)
        }

        if let firstReady = readyPairs.first {
            previousSpaceID = spaceManager.currentSpaceID.isEmpty ? firstReady.ready.spaceID : spaceManager.currentSpaceID
        }
        for (ready, _) in readyPairs {
            previousDisplaySpaceIDs[ready.displayID] = ready.spaceID
            // Clear any stale lost-screen marker so the subsequent handleScreensChanged()
            // does not double-initialize a display we are restoring right now.
            lostScreenIDs.remove(ready.screenID)
        }

        // Reconcile visible-area changes BEFORE restoring modes so Manual restores once via
        // fitted(...) and subsequent handleScreensChanged() never double-scales slot frames,
        // while Drag to Snap retains any pending rescale until flush below.
        for (ready, entry) in readyPairs {
            if let oldVisible = knownVisibleFrames[ready.screenID], oldVisible != entry.visibleFrame {
                screenVisibleAreaGeneration[ready.screenID] = (screenVisibleAreaGeneration[ready.screenID] ?? 0) + 1
                recordPendingDragSnapVisibleAreaRescale(forScreenID: ready.screenID, from: oldVisible, to: entry.visibleFrame)
            }
            knownVisibleFrames[ready.screenID] = entry.visibleFrame
        }

        // Snapshot which ready Manual desktops had saved/active slots belonging to still-unhandled
        // newly-ignored apps BEFORE mode restore filters those windows out via `windowManager.enumerateWindows()`.
        let newlyIgnored = ignoredAppsBeforePause.map { ignoredApps.subtracting($0) } ?? []
        if !newlyIgnored.isEmpty {
            deferredIgnoredBundleIDsForSavedDesktops.formUnion(newlyIgnored)
        }
        var manualPendingIgnoredByScreen: [String: Set<String>] = [:]
        if !newlyIgnored.isEmpty {
            for (ready, entry) in readyPairs where actions.modeForScreen(entry, ready.spaceID) == .manualAssignment {
                let key = Self.deferredIgnoredDesktopKey(spaceID: ready.spaceID, screenID: ready.screenID)
                let pendingForDesktop = newlyIgnored.subtracting(handledDeferredIgnoredByDesktop[key] ?? [])
                if !pendingForDesktop.isEmpty,
                   savedOrActiveLayoutReferencesAnyBundle(pendingForDesktop, spaceID: ready.spaceID, screenID: ready.screenID) {
                    manualPendingIgnoredByScreen[ready.screenID] = pendingForDesktop
                }
            }
        }

        if !didRunGlobalResumeSetupForCurrentCycle {
            didRunGlobalResumeSetupForCurrentCycle = true
            actions.setupGlobalServices()
            actions.reconcileFocusModeState()
        }

        var modeByReadyScreen: [String: TilingMode] = [:]
        var authoritativeManualGapsBeforeApply: [String: ScreenManager.GapSettings] = [:]
        var authoritativeDragGapsBeforeApply: [String: ScreenManager.GapSettings] = [:]
        for (ready, entry) in readyPairs {
            let screenMode = actions.modeForScreen(entry, ready.spaceID)
            modeByReadyScreen[ready.screenID] = screenMode
            let readyGapKey = AutoTilingService.desktopGapKey(screenID: ready.screenID, spaceID: ready.spaceID)
            let screenPendingGaps = pendingGapsBeforePauseByScreen[ready.screenID]
            if let desktopManualGaps = pendingManualGapsByDesktop[readyGapKey] {
                if desktopManualGaps == screenManager.currentGaps {
                    // Desktop's own saved gaps already match current gaps (e.g. 8 -> 24 -> 8):
                    // drop the pending entry and suppress screen-level reapply so custom proportions stay intact.
                    pendingManualGapsByDesktop.removeValue(forKey: readyGapKey)
                    authoritativeManualGapsBeforeApply[ready.screenID] = desktopManualGaps
                } else if desktopManualGaps == screenPendingGaps {
                    // Same pause cycle: clear duplicate per-desktop entry so the gap loop runs once cleanly.
                    pendingManualGapsByDesktop.removeValue(forKey: readyGapKey)
                } else {
                    // Earlier pause cycle's gaps take precedence over screenPendingGaps; keep for applyModeForScreen.
                    authoritativeManualGapsBeforeApply[ready.screenID] = desktopManualGaps
                }
            }
            if let desktopDragGaps = pendingDragSnapGapsByDesktop[readyGapKey] {
                if desktopDragGaps == screenManager.currentGaps {
                    pendingDragSnapGapsByDesktop.removeValue(forKey: readyGapKey)
                    authoritativeDragGapsBeforeApply[ready.screenID] = desktopDragGaps
                } else if desktopDragGaps == screenPendingGaps {
                    pendingDragSnapGapsByDesktop.removeValue(forKey: readyGapKey)
                } else {
                    authoritativeDragGapsBeforeApply[ready.screenID] = desktopDragGaps
                }
            }
            actions.applyModeForScreen(entry, ready.spaceID, screenMode)
            if windowResizeService?.consumeNeedsRealignAfterAbort(forScreenID: ready.screenID, spaceID: ready.spaceID) == true {
                actions.realignResizedGroupWindows?(ready.screenID)
            }
            if let pendingRescale = pendingDragSnapVisibleAreaRescales.removeValue(forKey: ready.screenID) {
                actions.flushDragSnapVisibleAreaRescale(ready.screenID, pendingRescale.old, pendingRescale.new)
            }
        }

        // Apply deferred gap changes per ready screen so deferred displays retain their pre-pause
        // gaps and Auto Tiling receives per-desktop pending saved gaps for its delayed restore.
        for (ready, _) in readyPairs {
            let screenPending = pendingGapsBeforePauseByScreen.removeValue(forKey: ready.screenID)
            guard let screenMode = modeByReadyScreen[ready.screenID] else {
                continue
            }
            let readyGapKey = AutoTilingService.desktopGapKey(screenID: ready.screenID, spaceID: ready.spaceID)
            switch screenMode {
            case .manualAssignment:
                if authoritativeManualGapsBeforeApply[ready.screenID] != nil {
                    // Per-desktop gaps take precedence over screenPending from another desktop:
                    // only invoke reapplyManualGaps if applyModeForScreen did not already consume & rescale them.
                    if let remaining = pendingManualGapsByDesktop.removeValue(forKey: readyGapKey),
                       remaining != screenManager.currentGaps {
                        actions.reapplyManualGaps(ready.screenID, ready.spaceID)
                    }
                } else if let screenPending, screenPending != screenManager.currentGaps {
                    actions.reapplyManualGaps(ready.screenID, ready.spaceID)
                }
            case .autoTiling:
                if let screenPending, screenPending != screenManager.currentGaps {
                    actions.deferAutoTilingGaps(ready.screenID, ready.spaceID, screenPending)
                }
            case .dragSnap:
                if authoritativeDragGapsBeforeApply[ready.screenID] != nil {
                    if let remaining = pendingDragSnapGapsByDesktop.removeValue(forKey: readyGapKey),
                       remaining != screenManager.currentGaps {
                        actions.reapplyDragSnapGaps(ready.screenID)
                    }
                } else if let screenPending, screenPending != screenManager.currentGaps {
                    actions.reapplyDragSnapGaps(ready.screenID)
                }
            case .none:
                break
            }
        }

        if !newlyIgnored.isEmpty {
            let readyScreenIDs = Set(readyPairs.map { $0.ready.screenID })
            for bundleID in newlyIgnored {
                actions.evictIgnoredApp(bundleID, readyScreenIDs)
            }
            for (ready, _) in readyPairs {
                guard let pendingForDesktop = manualPendingIgnoredByScreen[ready.screenID] else { continue }
                let key = Self.deferredIgnoredDesktopKey(spaceID: ready.spaceID, screenID: ready.screenID)
                let remaining = pendingForDesktop.subtracting(handledDeferredIgnoredByDesktop[key] ?? [])
                if !remaining.isEmpty {
                    handledDeferredIgnoredByDesktop[key, default: []].formUnion(remaining)
                    actions.promoteGroupedWindowsOnManualScreen(ready.screenID, ready.spaceID)
                }
            }
        }

        for (ready, _) in readyPairs {
            screenIDsConnectedAtPause.remove(ready.screenID)
        }

        if !pendingResumeAfterSpaceSync {
            ignoredAppsBeforePause = nil
            screenIDsConnectedAtPause.removeAll()
            desktopsActiveAtPause.removeAll()
            if !fromRetryTask {
                resumeSpaceSyncTask?.cancel()
                resumeSpaceSyncTask = nil
            }
        }

        actions.reconcileFloatingAndFocus()
        if callHandleScreensChanged {
            actions.handleScreensChanged()
        }
        actions.finalizeResume()

        if pendingResumeAfterSpaceSync && startsServices && !fromRetryTask {
            schedulePendingResumeRetryIfNeeded()
        }

        return plan
    }

    func savedLayoutReferencesAnyBundle(
        _ savedInfo: SavedLayoutInfo,
        bundleIDs: Set<String>
    ) -> Bool {
        guard !bundleIDs.isEmpty else { return false }
        for slot in savedInfo.slots {
            if let bid = slot.bundleIdentifier, bundleIDs.contains(bid) {
                return true
            }
            if let groupIDs = slot.groupBundleIDs, !bundleIDs.isDisjoint(with: groupIDs) {
                return true
            }
        }
        return false
    }

    static func deferredIgnoredDesktopKey(spaceID: String, screenID: String) -> String {
        "\(spaceID)|\(screenID)"
    }

    @discardableResult
    func promoteDeferredIgnoredWindowsIfNeeded(
        savedInfo: SavedLayoutInfo,
        spaceID: String,
        screenID: String,
        visibleWindowIDs: Set<CGWindowID>,
        positionWindow: ((WindowInfo, Int, String) -> Void)? = nil
    ) -> Bool {
        let key = Self.deferredIgnoredDesktopKey(spaceID: spaceID, screenID: screenID)
        let pendingForDesktop = deferredIgnoredBundleIDsForSavedDesktops.subtracting(handledDeferredIgnoredByDesktop[key] ?? [])
        guard isGroupingEnabled,
              !pendingForDesktop.isEmpty,
              savedLayoutReferencesAnyBundle(savedInfo, bundleIDs: pendingForDesktop) else {
            return false
        }
        handledDeferredIgnoredByDesktop[key, default: []].formUnion(pendingForDesktop)
        promoteGroupedWindowsIntoEmptySlots(
            on: screenID,
            visibleWindowIDs: visibleWindowIDs,
            positionWindow: positionWindow
        )
        if layoutManager.state(forScreenID: screenID).isActive {
            layoutManager.saveLayoutInfo(forSpaceID: spaceID, screenID: screenID)
        }
        return true
    }

    private func savedOrActiveLayoutReferencesAnyBundle(
        _ bundleIDs: Set<String>,
        spaceID: String,
        screenID: String
    ) -> Bool {
        let activeState = layoutManager.state(forScreenID: screenID)
        if activeState.isActive && activeState.belongsTo(spaceID: spaceID) {
            for slot in activeState.slots {
                for window in slot.windows {
                    if let bid = window.bundleIdentifier, bundleIDs.contains(bid) {
                        return true
                    }
                }
            }
        }
        if let saved = layoutManager.loadSavedLayoutInfo(forSpaceID: spaceID, screenID: screenID),
           savedLayoutReferencesAnyBundle(saved, bundleIDs: bundleIDs) {
            return true
        }
        if let manual = layoutManager.loadManualLayout(forSpaceID: spaceID, screenID: screenID) {
            for slot in manual.slots where !bundleIDs.isDisjoint(with: slot.bundleIDs) {
                return true
            }
        }
        return false
    }

    func completePendingResumeIfPossible() {
        guard !isPaused, !isSyncingSpacesForResume, pendingResumeAfterSpaceSync else { return }
        guard startsServices || pauseResumeActionsOverride != nil else { return }
        let actions = pauseResumeActionsOverride ?? makeLivePauseResumeActions()
        let onlyScreens = pendingResumeScreenIDs.isEmpty ? nil : pendingResumeScreenIDs
        _ = performResumeFromPause(onlyScreenIDs: onlyScreens, alreadySyncedResult: .unchanged, actions: actions)
    }

    func schedulePendingResumeRetryIfNeeded() {
        guard resumeSpaceSyncTask == nil else { return }
        let capturedPauseGen = pauseGeneration
        resumeSpaceSyncTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.pauseGeneration == capturedPauseGen {
                    self.resumeSpaceSyncTask = nil
                }
            }
            for delayNs: UInt64 in [200_000_000, 500_000_000, 1_000_000_000] {
                try? await Task.sleep(nanoseconds: delayNs)
                guard let self,
                      !Task.isCancelled,
                      !self.isPaused,
                      self.pauseGeneration == capturedPauseGen,
                      self.pendingResumeAfterSpaceSync else {
                    return
                }
                let actions = self.pauseResumeActionsOverride ?? self.makeLivePauseResumeActions()
                let onlyScreens = self.pendingResumeScreenIDs.isEmpty ? nil : self.pendingResumeScreenIDs
                _ = self.performResumeFromPause(onlyScreenIDs: onlyScreens, fromRetryTask: true, actions: actions)
                if !self.pendingResumeAfterSpaceSync {
                    return
                }
            }
            // After the three fast retries, keep polling gently until macOS Spaces confirm
            // or Rapto is paused again so Resume never gets stranded unfinished.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self,
                      !Task.isCancelled,
                      !self.isPaused,
                      self.pauseGeneration == capturedPauseGen,
                      self.pendingResumeAfterSpaceSync else {
                    return
                }
                let actions = self.pauseResumeActionsOverride ?? self.makeLivePauseResumeActions()
                let onlyScreens = self.pendingResumeScreenIDs.isEmpty ? nil : self.pendingResumeScreenIDs
                _ = self.performResumeFromPause(onlyScreenIDs: onlyScreens, fromRetryTask: true, actions: actions)
                if !self.pendingResumeAfterSpaceSync {
                    return
                }
            }
        }
    }

    /// Apply saved tiling modes to ALL connected screens at app startup
    /// This ensures that modes selected on empty screens work when windows appear later
    func applyInitialModesToAllScreens() {
        guard !isPaused else {
            debugLog("AppState", " Skipping applyInitialModesToAllScreens while paused")
            return
        }
        debugLog("AppState", " Applying initial modes to all \(NSScreen.screens.count) screens")
        
        for screen in NSScreen.screens {
            let screenID = screenManager.identifier(for: screen)
            let screenMode = mode(for: screen)
            
            debugLog("AppState", " Screen '\(screenManager.displayName(for: screen))' (ID: \(screenID)): mode=\(screenMode.displayName)")
            
            handleModeChange(to: screenMode, for: screen)
        }
        
        updateHighlightForCurrentMode()
    }
    
    func updateHighlightForCurrentMode() {
        guard !isPaused else {
            windowHighlightService?.stop()
            return
        }
        let mode = currentMode
        debugLog("AppState", " updateHighlightForCurrentMode: highlightActiveWindow=\(highlightActiveWindow), disableInDragSnap=\(disableHighlightInDragSnapMode), currentMode=\(mode.displayName)")
        
        guard highlightActiveWindow else {
            debugLog("AppState", " → Stopping highlight (disabled)")
            windowHighlightService?.stop()
            return
        }
        
        if mode == .none {
            debugLog("AppState", " → Stopping highlight (None mode)")
            windowHighlightService?.stop()
            return
        }
        
        if disableHighlightInDragSnapMode && mode == .dragSnap {
            debugLog("AppState", " → Stopping highlight (Drag-to-Snap mode)")
            windowHighlightService?.stop()
        } else {
            debugLog("AppState", " → Starting highlight")
            windowHighlightService?.start()
        }
    }

    /// Whether the active-window border should be shown for `window`, hiding it while a newly
    /// launched window in Manual or Auto-tiling is still waiting to be placed in a slot.
    func shouldHighlightWindow(_ window: WindowInfo) -> Bool {
        let windowScreen = screenManager.screen(for: window)
        let screenID = screenManager.identifier(for: windowScreen)
        let targetSpaceID = spaceID(for: windowScreen)
        let screenConfig = configuration(forSpaceID: targetSpaceID, screenID: screenID)

        let isFloating = isWindowFloating(windowID: window.windowID)
        let isInFocusMode = focusModeService?.isFocusedWindow(window.windowID) == true
        let isPending = pendingSlotPlacementWindowIDs.contains(window.windowID)
            || windowsToPlaceAfterUnlock[window.windowID] != nil
            || deferredNewWindowRetries[window.windowID] != nil

        let screenLayout = layoutManager.state(forScreenID: screenID)
        let isAssignedToSlot = screenLayout.slots.contains { slot in
            slot.windows.contains { $0.windowID == window.windowID }
        } || layoutManager.findWindowAcrossScreens(window.windowID) != nil

        let hasActiveOrConfiguredGrid: Bool
        switch screenConfig.mode {
        case .autoTiling:
            hasActiveOrConfiguredGrid = autoTilingService?.isActive(forScreenID: screenID) == true
                || screenLayout.isActive
        case .manualAssignment:
            hasActiveOrConfiguredGrid = screenLayout.isActive
                || screenConfig.templateID != nil
                || layoutManager.loadSavedLayoutInfo(forSpaceID: targetSpaceID, screenID: screenID) != nil
        case .none, .dragSnap:
            hasActiveOrConfiguredGrid = false
        }

        let isExcludedFromAutoPlacement: Bool
        if screenConfig.mode == .manualAssignment,
           windowIDsAtLayoutApply.contains(window.windowID) {
            let appAlreadyInLayout = screenLayout.slots.contains { slot in
                slot.windows.contains { w in
                    w.ownerPID == window.ownerPID ||
                    (w.bundleIdentifier != nil && w.bundleIdentifier == window.bundleIdentifier) ||
                    w.ownerName == window.ownerName
                }
            }
            isExcludedFromAutoPlacement = !appAlreadyInLayout
        } else {
            isExcludedFromAutoPlacement = false
        }

        return WindowHighlightService.shouldAllowHighlight(
            mode: screenConfig.mode,
            isFloating: isFloating,
            isInFocusMode: isInFocusMode,
            isAutoPlacementActive: isGroupingEnabled && autoGroupSameApp,
            hasActiveOrConfiguredGrid: hasActiveOrConfiguredGrid,
            isAssignedToSlot: isAssignedToSlot,
            isPendingSlotPlacement: isPending,
            isExcludedFromAutoPlacement: isExcludedFromAutoPlacement
        )
    }
    
    /// Puts the windows back into the Manual layout kept when the desktop left Manual. Returns whether it did.
    private func bringBackManualLayout(for screen: NSScreen, screenID: String, spaceID: String) -> Bool {
        guard let snapshot = layoutManager.loadManualLayout(forSpaceID: spaceID, screenID: screenID) else { return false }
        layoutManager.removeManualLayout(forSpaceID: spaceID, screenID: screenID)
        guard let template = allTemplates.first(where: { $0.id == snapshot.templateID }) else {
            debugLog("AppState", "The kept Manual layout's template is gone, not bringing it back")
            return false
        }
        return putWindowsBack(snapshot, template: template, screen: screen, screenID: screenID, spaceID: spaceID)
    }

    /// In Manual mode, picking a template again brings back how its windows were arranged.
    /// Returns true when it handled the pick: the template is already on screen, or its arrangement came back.
    func switchManualTemplate(to template: GridTemplate, screen: NSScreen) -> Bool {
        guard mode(for: screen) == .manualAssignment else { return false }
        let screenID = screenManager.identifier(for: screen)
        let screenSpaceID = spaceID(for: screen)
        let current = layoutManager.state(forScreenID: screenID)
        let hasWindows = current.slots.contains { !$0.isEmpty }
        if hasWindows, current.template?.id == template.id {
            debugLog("AppState", "Template '\(template.name)' is already on screen \(screenID), leaving the windows as they are")
            return true
        }
        if hasWindows {
            layoutManager.saveTemplateArrangement(forSpaceID: screenSpaceID, screenID: screenID)
        }
        guard let snapshot = layoutManager.loadTemplateArrangement(template.id, forSpaceID: screenSpaceID, screenID: screenID),
              putWindowsBack(snapshot, template: template, screen: screen, screenID: screenID, spaceID: screenSpaceID) else {
            return false
        }
        finishTemplateApply(template: template, screen: screen)
        logger.info("Brought back the arrangement of '\(template.name)' on screen \(screenID)")
        return true
    }

    /// Which source Manual mode uses when entered on a screen.
    nonisolated enum ManualModeRestoreSource: Equatable, Sendable {
        case inheritAutoTiling
        case restoreManualSnapshot
        case restoreSavedLayout
        case applyTemplate
    }

    /// Pure decision rule for entering Manual mode:
    /// an active Auto-tiling grid is inherited in place (zero window moves) before falling back
    /// to a kept Manual snapshot (when returning from None / Drag-to-Snap) or a saved layout.
    nonisolated static func manualModeRestoreSource(
        hasActiveAutoTiling: Bool,
        hasManualSnapshot: Bool,
        hasSavedLayout: Bool
    ) -> ManualModeRestoreSource {
        if hasActiveAutoTiling { return .inheritAutoTiling }
        if hasManualSnapshot { return .restoreManualSnapshot }
        if hasSavedLayout { return .restoreSavedLayout }
        return .applyTemplate
    }

    /// Repositions every restored slot window on `screenID` to its current slot frame in one quiet
    /// parallel batch (skipping any Focus-mode window while updating its saved slot frame) and silently
    /// raises each multi-window slot's front window.
    func repositionRestoredSlots(forScreenID screenID: String) {
        let screenState = layoutManager.state(forScreenID: screenID)
        // Always update saved Focus Mode slot frames (including pending returns) before skipping
        // focused windows so exiting Focus Mode after a resolution change uses the rescaled slot.
        for slot in screenState.slots {
            for window in slot.windows {
                focusModeService?.updateSlotFrame(slot.frame, for: window.windowID)
            }
        }
        let allSlotWindows = screenState.slots.flatMap(\.windows).filter {
            focusModeService?.isFocusedWindow($0.windowID) != true
                && !isWindowFloating(windowID: $0.windowID)
        }
        guard !allSlotWindows.isEmpty else { return }

        let axCache = accessibilityService.batchGetAXWindows(for: allSlotWindows)
        var batchTargets: [AccessibilityService.BatchFrameTarget] = []
        batchTargets.reserveCapacity(allSlotWindows.count)

        for slot in screenState.slots {
            for window in slot.windows.reversed() {
                guard focusModeService?.isFocusedWindow(window.windowID) != true,
                      !isWindowFloating(windowID: window.windowID) else { continue }
                batchTargets.append(
                    AccessibilityService.BatchFrameTarget(
                        window: window,
                        axWindow: axCache[window.windowID],
                        frame: slot.frame
                    )
                )
            }
        }
        guard !batchTargets.isEmpty else { return }

        var startedTransition = false
        _ = accessibilityService.batchSetWindowFrames(batchTargets) { [weak self] in
            startedTransition = true
            self?.windowHighlightService?.beginLayoutTransition()
            self?.groupIndicatorManager?.hideAll()
        }

        for slot in screenState.slots where slot.windows.count >= 2 {
            if let front = slot.primaryWindow,
               focusModeService?.isFocusedWindow(front.windowID) != true,
               !isWindowFloating(windowID: front.windowID),
               let axWin = axCache[front.windowID] {
                _ = accessibilityService.raiseWindow(axWindow: axWin)
            }
        }

        if startedTransition {
            windowHighlightService?.endLayoutTransition()
        } else {
            windowHighlightService?.refresh()
        }
    }

    private func putWindowsBack(_ snapshot: ManualLayoutSnapshot, template: GridTemplate, screen: NSScreen, screenID: String, spaceID: String) -> Bool {
        let candidates = excludingFloatingWindows(
            filterWindowsOnScreen(windowManager.enumerateWindows(), screen: screen)
        )
        guard let windowsOnScreen = WindowAccess.permittedAssignments([candidates])?.first else { return false }
        guard layoutManager.restoreManualLayout(snapshot, template: template, currentWindows: windowsOnScreen, forScreenID: screenID, spaceID: spaceID) else {
            return false
        }

        // Assign any unassigned windows BEFORE moving so every window moves in one quiet batch
        let initialState = layoutManager.state(forScreenID: screenID)
        processUnassignedWindowsAfterRestore(
            allWindowsOnScreen: windowsOnScreen,
            restoredWindows: initialState.slots.flatMap(\.windows),
            forScreenID: screenID,
            repositionMoved: false
        )
        let deferredKey = Self.deferredIgnoredDesktopKey(spaceID: spaceID, screenID: screenID)
        let pendingDeferredIgnored = deferredIgnoredBundleIDsForSavedDesktops.subtracting(handledDeferredIgnoredByDesktop[deferredKey] ?? [])
        if isGroupingEnabled,
           !pendingDeferredIgnored.isEmpty,
           snapshot.slots.contains(where: { !pendingDeferredIgnored.isDisjoint(with: $0.bundleIDs) }) {
            handledDeferredIgnoredByDesktop[deferredKey, default: []].formUnion(pendingDeferredIgnored)
            promoteGroupedWindowsIntoEmptySlots(
                on: screenID,
                visibleWindowIDs: Set(windowsOnScreen.map(\.windowID)),
                positionWindow: { _, _, _ in }
            )
        }
        if let pendingManualGaps = pendingManualGapsByDesktop.removeValue(
            forKey: AutoTilingService.desktopGapKey(screenID: screenID, spaceID: spaceID)
        ), pendingManualGaps != screenManager.currentGaps {
            layoutManager.recalculateFrames(forScreenIDs: [screenID])
        }
        _ = windowResizeService?.consumeNeedsRealignAfterAbort(forScreenID: screenID, spaceID: spaceID)

        let finalState = layoutManager.state(forScreenID: screenID)
        for slot in finalState.slots {
            for window in slot.windows {
                focusModeService?.updateSlotFrame(slot.frame, for: window.windowID)
            }
        }
        let allSlotWindows = finalState.slots.flatMap(\.windows).filter {
            focusModeService?.isFocusedWindow($0.windowID) != true
        }
        let axCache = accessibilityService.batchGetAXWindows(for: allSlotWindows)

        var batchTargets: [AccessibilityService.BatchFrameTarget] = []
        batchTargets.reserveCapacity(allSlotWindows.count)
        for slot in finalState.slots {
            for window in slot.windows.reversed() {
                guard focusModeService?.isFocusedWindow(window.windowID) != true else { continue }
                batchTargets.append(
                    AccessibilityService.BatchFrameTarget(
                        window: window,
                        axWindow: axCache[window.windowID],
                        frame: slot.frame
                    )
                )
            }
        }

        var startedTransition = false
        _ = accessibilityService.batchSetWindowFrames(batchTargets) { [weak self] in
            startedTransition = true
            self?.windowHighlightService?.beginLayoutTransition()
            self?.groupIndicatorManager?.hideAll()
        }

        // Only grouped slots need their front window raised; use silent AXRaiseAction so background
        // apps never flash the menu bar or steal keyboard focus from the active window.
        for slot in finalState.slots where slot.windows.count >= 2 {
            if let front = slot.primaryWindow, let axWin = axCache[front.windowID] {
                _ = accessibilityService.raiseWindow(axWindow: axWin)
            }
        }

        layoutManager.saveLayoutInfo(forSpaceID: spaceID, screenID: screenID)
        windowResizeService?.setManagedLayout(windows: finalState.allWindows)
        if isGroupingEnabled && autoGroupSameApp {
            setupManualModeGroupingObservers(forScreenID: screenID)
        }
        setupSwapHotkeys()
        groupIndicatorManager?.updateIndicators()
        if startedTransition {
            windowHighlightService?.endLayoutTransition()
        } else {
            windowHighlightService?.refresh()
        }
        return true
    }

    /// Settings backups carry the desktop's choice, not its local window positions.
    func recordLayoutChoice(_ template: GridTemplate, spaceID: String, screenID: String, enterManual: Bool = false) {
        var config = configuration(forSpaceID: spaceID, screenID: screenID)
        if enterManual { config.mode = .manualAssignment }
        config.templateID = template.id
        let key = ConfigurationKey.make(spaceID: spaceID, screenID: screenID)
        guard screenConfigurations[key] != config else { return }
        setConfiguration(config, forSpaceID: spaceID, screenID: screenID)
    }

    func handleModeChange(to mode: TilingMode, for screen: NSScreen, inheritAutoTilingLayout: Bool = true) {
        guard !isPaused else {
            debugLog("AppState", " Skipping handleModeChange while paused")
            return
        }
        let screenID = screenManager.identifier(for: screen)
        // A mode command can arrive between Resume and mouse up. The retry
        // will apply the latest saved mode once this display is ready.
        if pendingResumeScreenIDs.contains(screenID),
           windowResizeService?.needsRealignAfterAbort(forScreenID: screenID, spaceID: spaceID(for: screen)) == true {
            return
        }
        windowSwapService?.cancelPendingMove(forScreenID: screenID)
        let screenName = screenManager.displayName(for: screen)
        logger.info("Tiling mode changed to: \(mode.displayName) for screen: \(screenName) (ID: \(screenID))")
        
        // Capture current Auto-tiling layout BEFORE stopping services
        // This allows Manual mode to inherit the current window arrangement
        let previousAutoTilingState: LayoutState?
        if inheritAutoTilingLayout, autoTilingService?.isActive(forScreenID: screenID) == true {
            previousAutoTilingState = layoutManager.state(forScreenID: screenID)
            debugLog("AppState", " Captured Auto-tiling state: \(previousAutoTilingState?.slots.count ?? 0) slots")
        } else {
            previousAutoTilingState = nil
        }
        dragSnapService?.stop(forScreenID: screenID)
        autoTilingService?.stop(forScreenID: screenID)
        snapBackService?.stop(forScreenID: screenID)
        
        // Clear layout for this screen - each mode applies its own
        layoutManager.clearLayout(forScreenID: screenID)
        
        // windowSwapService and windowResizeService are global services,
        // they don't have per-screen logic. They operate on whatever windows are managed.
        // GroupIndicators also work globally based on layoutManager state.
        
        switch mode {
        case .none:
            // None mode - no window management for this desktop
            // Don't hide ALL indicators - just update them (other screens may still have groups)
            // The updateIndicators() call at the end will handle showing/hiding per-screen
            
            let allScreenModes = NSScreen.screens.map { screen -> TilingMode in
                let sid = screenManager.identifier(for: screen)
                let screenSpaceID = self.spaceID(for: screen)
                return configuration(forSpaceID: screenSpaceID, screenID: sid).mode
            }
            let anyActiveMode = allScreenModes.contains { $0 != .none }
            if !anyActiveMode {
                windowSwapService?.stop()
                windowResizeService?.stop()
                debugLog("AppState", " All screens in None mode - stopped global services")
            }
            logger.info("None mode for screen \(screenName): all services disabled")
            
        case .manualAssignment:
            if !(windowSwapService?.isActive ?? false) {
                windowSwapService?.start()
            }
            if !(windowResizeService?.isActive ?? false) {
                windowResizeService?.start()
            }
            if snapBackEnabled {
                snapBackService?.start(forScreenID: screenID)
            }
            
            // Use correct spaceID for THIS screen (not primary display's spaceID)
            let currentSpaceID = spaceID(for: screen)
            debugLog("AppState", " handleModeChange Manual: screen=\(screenID), spaceID=\(currentSpaceID)")
            
            // PRIORITY 1: If switching from Auto-tiling, inherit its live grid right where the
            // windows already sit (zero window moves) instead of yanking them back to an older snapshot.
            if let autoState = previousAutoTilingState, autoState.isActive, let template = autoState.template {
                debugLog("AppState", " Inheriting Auto-tiling layout: \(template.name) with \(autoState.slots.count) slots")
                layoutManager.removeManualLayout(forSpaceID: currentSpaceID, screenID: screenID)
                layoutManager.setLayoutWithSlots(template: template, slots: autoState.slots, forScreenID: screenID, spaceID: currentSpaceID)
                recordLayoutChoice(template, spaceID: currentSpaceID, screenID: screenID, enterManual: true)
                layoutManager.saveLayoutInfo(forSpaceID: currentSpaceID, screenID: screenID)
                
                let managedWindows = layoutManager.state(forScreenID: screenID).allWindows
                if !managedWindows.isEmpty {
                    windowResizeService?.setManagedLayout(windows: managedWindows)
                }
                
                if isGroupingEnabled && autoGroupSameApp {
                    setupManualModeGroupingObservers(forScreenID: screenID)
                }
                setupSwapHotkeys()
                groupIndicatorManager?.updateIndicators()
                
                logger.info("Manual mode for screen \(screenName): inherited Auto-tiling layout (\(template.name)), swap=ON, resize=ON, snapBack=\(self.snapBackEnabled)")
                updateHighlightForCurrentMode()
                return
            }

            // PRIORITY 2: Returning from None or Drag-to-Snap restores the kept Manual snapshot
            if bringBackManualLayout(for: screen, screenID: screenID, spaceID: currentSpaceID) {
                markVisibleAreaSynced(spaceID: currentSpaceID, screenID: screenID)
                logger.info("Manual mode for screen \(screenName): brought back the earlier Manual layout")
                updateHighlightForCurrentMode()
                return
            }
            
            // PRIORITY 2: Try to restore saved layout (for Space switches within Manual mode)
            let manualGapKey = AutoTilingService.desktopGapKey(screenID: screenID, spaceID: currentSpaceID)
            let pendingManualGaps = pendingManualGapsByDesktop[manualGapKey]
            if let loaded = layoutManager.loadSavedLayout(
                forSpaceID: currentSpaceID,
                screenID: screenID,
                fromGaps: pendingManualGaps
            ),
               let template = allTemplates.first(where: { $0.id == loaded.info.templateID }) {
                let savedInfo = loaded.info
                let needsResync = needsVisibleAreaResync(
                    spaceID: currentSpaceID,
                    screenID: screenID,
                    savedLayoutWasRescaled: loaded.wasRescaled
                )
                if needsResync {
                    accessibilityService.clearAllAXCache()
                }
                
                let currentWindows = activeWindowsProvider?() ?? windowManager.enumerateWindows()
                let windowsOnScreen = excludingFloatingWindows(
                    filterWindowsOnScreen(currentWindows, screen: screen)
                )
                
                if layoutManager.restoreLayout(
                    from: savedInfo,
                    template: template,
                    currentWindows: windowsOnScreen,
                    forScreenID: screenID,
                    spaceID: currentSpaceID,
                    allowIdentityFallbackWithoutOverlap: needsResync
                ) {
                    debugLog("AppState", " ✅ Restored saved layout for space '\(currentSpaceID)' screen '\(screenID)' (resync=\(needsResync))")
                    pendingManualGapsByDesktop.removeValue(forKey: manualGapKey)
                    
                    let restoredWindows = layoutManager.state(forScreenID: screenID).allWindows
                    
                    if isGroupingEnabled && autoGroupSameApp {
                        setupManualModeGroupingObservers(forScreenID: screenID)
                    }
                    setupSwapHotkeys()
                    
                    // Process windows that appeared while on another Space
                    // These are windows NOT in the restored layout but visible on this screen
                    processUnassignedWindowsAfterRestore(
                        allWindowsOnScreen: windowsOnScreen,
                        restoredWindows: restoredWindows,
                        forScreenID: screenID,
                        repositionMoved: !needsResync
                    )
                    let needsAbortedResizeRealign = windowResizeService?.consumeNeedsRealignAfterAbort(
                        forScreenID: screenID,
                        spaceID: currentSpaceID
                    ) == true
                    let needsFullReposition = needsResync || needsAbortedResizeRealign
                    _ = promoteDeferredIgnoredWindowsIfNeeded(
                        savedInfo: savedInfo,
                        spaceID: currentSpaceID,
                        screenID: screenID,
                        visibleWindowIDs: Set(currentWindows.map(\.windowID)),
                        positionWindow: needsFullReposition ? { _, _, _ in } : nil
                    )
                    if needsFullReposition {
                        repositionRestoredSlots(forScreenID: screenID)
                        layoutManager.saveLayoutInfo(forSpaceID: currentSpaceID, screenID: screenID)
                    }
                    markVisibleAreaSynced(spaceID: currentSpaceID, screenID: screenID)
                    
                    let managedWindows = layoutManager.state(forScreenID: screenID).allWindows
                    if !managedWindows.isEmpty {
                        windowResizeService?.setManagedLayout(windows: managedWindows)
                    }
                    groupIndicatorManager?.updateIndicators()
                    
                    logger.info("Manual mode for screen \(screenName): restored layout, swap=ON, resize=ON, snapBack=\(self.snapBackEnabled)")
                    updateHighlightForCurrentMode()
                    return
                }
            }
            
            pendingManualGapsByDesktop.removeValue(forKey: manualGapKey)
            debugLog("AppState", " No saved layout for space '\(currentSpaceID)' screen '\(screenID)' - applying template")
            applyManualModeTemplate(for: screen)
            markVisibleAreaSynced(spaceID: currentSpaceID, screenID: screenID)
            
            logger.info("Manual mode for screen \(screenName): swap=ON, resize=ON, snapBack=\(self.snapBackEnabled)")
            
        case .dragSnap:
            dragSnapService?.start(forScreenID: screenID)
            dragSnapService?.applyPendingRescales(forScreenID: screenID)
            let dragSpaceID = spaceID(for: screen)
            let dragKey = AutoTilingService.desktopGapKey(screenID: screenID, spaceID: dragSpaceID)
            if let pendingDragGaps = pendingDragSnapGapsByDesktop.removeValue(forKey: dragKey),
               pendingDragGaps != screenManager.currentGaps {
                dragSnapService?.reapplyGaps(forScreenID: screenID)
            }
            markVisibleAreaSynced(spaceID: dragSpaceID, screenID: screenID)
            logger.info("Drag-snap mode started for screen: \(screenName)")
            
        case .autoTiling:
            if !(windowSwapService?.isActive ?? false) {
                windowSwapService?.start()
            }
            if !(windowResizeService?.isActive ?? false) {
                windowResizeService?.start()
            }
            
            // When switching to Auto-tiling (especially from another Space), CGWindowListCopyWindowInfo
            // may return incomplete window list during Space transition animation.
            // Strategy: Always delay initial redistribute to after Space animation completes.
            
            // Use correct spaceID for THIS screen (not primary display's spaceID)
            let currentSpaceID = spaceID(for: screen)
            debugLog("AppState", " handleModeChange AutoTiling: screen=\(screenID), spaceID=\(currentSpaceID)")
            
            // Check if we have a saved layout (for logging purposes)
            if let savedInfo = layoutManager.loadSavedLayoutInfo(forSpaceID: currentSpaceID, screenID: screenID) {
                debugLog("AppState", " Found saved auto-tiling layout for space '\(currentSpaceID)': \(savedInfo.slots.count) slots")
            }
            
            // Start auto-tiling but ALWAYS skip initial redistribute during Space transition
            // This prevents incorrect layout due to incomplete window enumeration
            autoTilingService?.startDynamic(forScreenID: screenID, skipInitialRedistribute: true, savedSpaceID: currentSpaceID)
            
            // Redistribute after the Space transition animation completes.
            // savedSpaceID restores the window order from the saved layout, so windows keep their slots on the first return to the Space.
            let capturedSpaceID = currentSpaceID
            let desktop = autoTilingService?.desktopGeneration(forScreenID: screenID)
            let capturedPauseGen = pauseGeneration
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 600_000_000) // 0.6 sec - after Space animation
                guard let self else { return }

                // Query macOS live space before deciding: activeSpaceDidChangeNotification can trail
                // the actual desktop switch during a Desktops Bar move by ~50–100 ms.
                self.spaceManager.catchUpWithDesktopChange()
                guard self.autoTilingService?.desktopGeneration(forScreenID: screenID) == desktop else { return }
                // The service waits for confirmation if this display is absent from the snapshot.
                let currentSpace = self.spaceManager.authoritativeSpaceID(
                    forDisplayID: self.screenManager.displayIdentifier(for: screen)
                ) ?? capturedSpaceID
                let currentMode = self.configuration(forSpaceID: currentSpace, screenID: screenID).mode
                let isActive = self.autoTilingService?.isActive(forScreenID: screenID) ?? false

                guard Self.shouldRunDelayedAutoTilingRedistribute(
                    capturedSpaceID: capturedSpaceID,
                    currentSpaceID: currentSpace,
                    currentMode: currentMode,
                    isAutoTilingActive: isActive,
                    isDrivingMouse: SpaceBarController.isDrivingMouse,
                    isPaused: self.isPaused,
                    capturedPauseGeneration: capturedPauseGen,
                    currentPauseGeneration: self.pauseGeneration
                ) else {
                    debugLog("AppState", " Skipping delayed auto-tiling redistribute (captured=\(capturedSpaceID), current=\(currentSpace), mode=\(currentMode.displayName), active=\(isActive), drivingMouse=\(SpaceBarController.isDrivingMouse))")
                    return
                }

                // Now CGWindowListCopyWindowInfo should return correct window list
                debugLog("AppState", " Space transition complete, redistributing windows for auto-tiling")
                self.autoTilingService?.redistributeWindows(forScreenID: screenID, savedSpaceID: capturedSpaceID)
                if self.windowAccessScope == .limited { self.refreshAccessibilityPermission() }
                self.markVisibleAreaSynced(spaceID: capturedSpaceID, screenID: screenID)
            }
            
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 700_000_000) // 0.7 sec
                guard let self, !self.isPaused, self.pauseGeneration == capturedPauseGen else { return }
                self.setupSwapHotkeys()
                self.groupIndicatorManager?.updateIndicators()
            }
            logger.info("Auto-tiling mode started for screen: \(screenName) (delayed redistribute)")
        }
        
        updateHighlightForCurrentMode()
        
        // Always update group indicators (handles multi-monitor - other screens may still have groups)
        groupIndicatorManager?.updateIndicators()
    }
    
    /// Whether a delayed post-space-switch Auto-tiling redistribution is still valid.
    /// Aborts if the desktop changed during the settle delay, the current desktop is no longer in
    /// Auto-tiling mode, the Desktops Bar is mid-move, Auto-tiling stopped, or Rapto was paused.
    nonisolated static func shouldRunDelayedAutoTilingRedistribute(
        capturedSpaceID: String,
        currentSpaceID: String,
        currentMode: TilingMode,
        isAutoTilingActive: Bool,
        isDrivingMouse: Bool,
        isPaused: Bool,
        capturedPauseGeneration: UInt64 = 0,
        currentPauseGeneration: UInt64 = 0
    ) -> Bool {
        guard !isPaused,
              capturedPauseGeneration == currentPauseGeneration,
              !isDrivingMouse,
              isAutoTilingActive else {
            return false
        }
        return currentSpaceID == capturedSpaceID && currentMode == .autoTiling
    }

    /// Start services for a screen WITHOUT clearing its layout
    /// Used when a new display is detected - we want to start services but preserve any existing window tracking
    func startServicesForScreen(screenID: String, mode: TilingMode, screen: NSScreen) {
        guard !isPaused else {
            debugLog("AppState", " Skipping startServicesForScreen while paused")
            return
        }
        let screenName = screenManager.displayName(for: screen)
        debugLog("AppState", " startServicesForScreen: screen=\(screenName), mode=\(mode.displayName)")
        
        switch mode {
        case .none:
            debugLog("AppState", " None mode - no services to start")
            
        case .manualAssignment:
            if !(windowSwapService?.isActive ?? false) {
                windowSwapService?.start()
            }
            if !(windowResizeService?.isActive ?? false) {
                windowResizeService?.start()
            }
            if snapBackEnabled {
                snapBackService?.start(forScreenID: screenID)
            }
            if isGroupingEnabled && autoGroupSameApp {
                setupManualModeGroupingObservers()
            }
            setupSwapHotkeys()
            debugLog("AppState", " Manual mode services started for \(screenName)")
            
        case .autoTiling:
            if !(autoTilingService?.isActive(forScreenID: screenID) ?? false) {
                let currentSpaceID = spaceID(for: screen)
                let screenConfig = configuration(forSpaceID: currentSpaceID, screenID: screenID)
                if let templateID = screenConfig.templateID,
                   let template = allTemplates.first(where: { $0.id == templateID }) {
                    autoTilingService?.start(with: template, forScreenID: screenID)
                } else if let defaultTemplate = allTemplates.first {
                    autoTilingService?.start(with: defaultTemplate, forScreenID: screenID)
                }
            }
            debugLog("AppState", " Auto-tiling started for \(screenName)")
            
        case .dragSnap:
            if !(dragSnapService?.isActive(forScreenID: screenID) ?? false) {
                dragSnapService?.start(forScreenID: screenID)
            }
            debugLog("AppState", " Drag-snap started for \(screenName)")
        }
        
        updateHighlightForCurrentMode()
        groupIndicatorManager?.updateIndicators()
    }
    
    private func applyManualModeTemplate(for screen: NSScreen) {
        // Use correct spaceID for THIS screen (not primary display's spaceID)
        let currentSpaceID = spaceID(for: screen)
        let screenID = screenManager.identifier(for: screen)
        
        let screenConfig = configuration(forSpaceID: currentSpaceID, screenID: screenID)
        let legacyConfig = spaceConfigurations[currentSpaceID] ?? .default
        
        let hasConfiguredTemplate = screenConfig.templateID != nil || legacyConfig.templateID != nil
        let template: GridTemplate
        if let templateID = screenConfig.templateID,
           let configuredTemplate = allTemplates.first(where: { $0.id == templateID }) {
            template = configuredTemplate
        } else if let templateID = legacyConfig.templateID,
           let configuredTemplate = allTemplates.first(where: { $0.id == templateID }) {
            template = configuredTemplate
        } else {
            let suggested = DisplayProfile.forScreen(screen).suggestedManualTemplate
            template = allTemplates.first(where: { $0.id == suggested.id }) ?? allTemplates.first ?? suggested
        }
        
        logger.info("Applying manual mode template: \(template.name) for screen \(self.screenManager.displayName(for: screen))")
        if hasFinishedLaunchSetup, !hasConfiguredTemplate {
            didEnterManualWithoutSavedTemplate(on: screen)
        }
        
        let currentWindows = activeWindowsProvider?() ?? windowManager.enumerateWindows()
        let eligibleWindows = filterEligibleWindowsForTiling(currentWindows)
        
        let windowsOnScreen = filterWindowsOnScreen(eligibleWindows, screen: screen)
        
        guard !windowsOnScreen.isEmpty else {
            logger.info("No eligible windows to arrange on screen \(self.screenManager.displayName(for: screen))")
            watchForFirstManualWindow(on: screenID, config: screenConfig)
            return
        }
        
        let sortedWindows: [WindowInfo]
        if let frontApp = NSWorkspace.shared.frontmostApplication {
            let frontWindows = windowsOnScreen.filter { $0.ownerPID == frontApp.processIdentifier }
            let otherWindows = windowsOnScreen.filter { $0.ownerPID != frontApp.processIdentifier }
            sortedWindows = frontWindows + otherWindows
        } else {
            sortedWindows = windowsOnScreen
        }
        
        let screenFrame = screenManager.visibleFrame(for: screen)
        let sortedZones = template.zones.sorted { $0.fillOrder < $1.fillOrder }
        
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let slotWindowAssignments = layoutManager.assignWindowsToSlots(
            windows: sortedWindows,
            slotCount: sortedZones.count,
            frontmostPID: frontmostPID
        )
        
        var newSlots: [Slot] = []
        var allAssignedWindows: [WindowInfo] = []

        for (index, zone) in sortedZones.enumerated() {
            let absoluteFrame = screenManager.calculateAbsoluteFrame(
                relativeFrame: zone.relativeFrame,
                in: screenFrame
            )
            let cgFrame = screenManager.convertToCGCoordinates(frame: absoluteFrame, for: screen)

            let slot = Slot(
                id: zone.id,
                index: index,
                frame: cgFrame,
                windows: slotWindowAssignments[index]
            )
            newSlots.append(slot)
            allAssignedWindows.append(contentsOf: slot.windows)
        }

        let axCache = accessibilityService.batchGetAXWindows(for: allAssignedWindows)
        var batchTargets: [AccessibilityService.BatchFrameTarget] = []
        batchTargets.reserveCapacity(allAssignedWindows.count)
        for slot in newSlots where !slot.isEmpty {
            for window in slot.windows.reversed() {
                batchTargets.append(
                    AccessibilityService.BatchFrameTarget(
                        window: window,
                        axWindow: axCache[window.windowID],
                        frame: slot.frame
                    )
                )
            }
        }

        var startedTransition = false
        _ = accessibilityService.batchSetWindowFrames(batchTargets) { [weak self] in
            startedTransition = true
            self?.windowHighlightService?.beginLayoutTransition()
            self?.groupIndicatorManager?.hideAll()
        }

        // Only grouped slots need their primary window raised; silent AXRaiseAction keeps focus intact.
        for slot in newSlots where slot.windows.count >= 2 {
            if let primary = slot.primaryWindow, let axWin = axCache[primary.windowID] {
                _ = accessibilityService.raiseWindow(axWindow: axWin)
            }
        }
        if startedTransition {
            windowHighlightService?.endLayoutTransition()
        } else {
            windowHighlightService?.refresh()
        }
        
        layoutManager.setLayoutWithSlots(template: template, slots: newSlots, forScreenID: screenID, spaceID: currentSpaceID)
        
        layoutManager.saveLayoutInfo(forSpaceID: currentSpaceID, screenID: screenID)
        
        windowIDsAtLayoutApply = Set(currentWindows.map { $0.windowID })
        
        let windowsForResize = allAssignedWindows
        let capturedPauseGen = pauseGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 sec
            guard let self, !self.isPaused, self.pauseGeneration == capturedPauseGen else { return }
            
            self.windowResizeService?.setManagedLayout(windows: windowsForResize)
            
            if self.isGroupingEnabled && self.autoGroupSameApp {
                self.setupManualModeGroupingObservers()
            }
            
            self.setupSwapHotkeys()
            
            self.groupIndicatorManager?.updateIndicators()
        }
        
        logger.info("Manual mode template applied for screen \(self.screenManager.displayName(for: screen)): \(allAssignedWindows.count) windows in \(template.name)")
    }
    
    func filterWindowsOnScreen(_ windows: [WindowInfo], screen: NSScreen) -> [WindowInfo] {
        let screenFrame = screen.frame
        
        return windows.filter { window in
            let windowCenter = CGPoint(
                x: window.frame.midX,
                y: window.frame.midY
            )
            
            // Convert window center from CG coordinates to AppKit coordinates
            let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
            let appKitY = primaryScreenHeight - windowCenter.y
            let appKitCenter = CGPoint(x: windowCenter.x, y: appKitY)
            
            return screenFrame.contains(appKitCenter)
        }
    }
    
    /// Filter windows that are eligible for tiling (excludes floating windows, dialogs, small windows, etc.)
    private func filterEligibleWindowsForTiling(_ windows: [WindowInfo]) -> [WindowInfo] {
        return excludingFloatingWindows(windows).filter { window in
            // Exclude small windows (likely dialogs, color pickers, popovers)
            let minSize = WindowManager.minimumTilableSize
            guard window.frame.width >= minSize && window.frame.height >= minSize else {
                logger.debug("Excluding small window \(window.windowID) (\(Int(window.frame.width))x\(Int(window.frame.height)))")
                return false
            }
            
            if !WindowClassifier.shared.isTilable(window) {
                logger.debug("Excluding non-tilable window \(window.windowID)")
                return false
            }
            
            return true
        }
    }

    // MARK: - Smart Window Assignment
    // Slot assignment helpers such as assignWindowsToSlots live in WindowLayoutManager
    
    func configuration(forSpaceID spaceID: String) -> SpaceConfiguration {
        return spaceConfigurations[spaceID] ?? .default
    }
}
