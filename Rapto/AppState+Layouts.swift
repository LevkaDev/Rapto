//
//  AppState+Layouts.swift
//  Rapto
//
//  Applying, restoring and editing layouts; the overlay's actions; gaps.
//

import SwiftUI
import Combine
import Carbon
import os.log
import UserNotifications

private let logger = Logger(subsystem: "app.rapto.mac", category: "AppState")
/// Readiness state of the Custom Layout editor's Save button, explaining why saving is unavailable.
nonisolated enum CustomLayoutSaveRequirement: Equatable, Sendable {
    case needsZones
    case needsName
    case ready(trimmedName: String)

    static func evaluate(zoneCount: Int, layoutName: String) -> CustomLayoutSaveRequirement {
        guard zoneCount > 0 else { return .needsZones }
        let trimmed = layoutName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .needsName }
        return .ready(trimmedName: trimmed)
    }

    var statusText: String? {
        switch self {
        case .needsZones:
            return "Click + inside the frame to add Zone 1"
        case .needsName:
            return "Name your layout on the left to save"
        case .ready:
            return nil
        }
    }

    var statusIcon: String? {
        switch self {
        case .needsZones:
            return "plus.circle"
        case .needsName:
            return "character.cursor.ibeam"
        case .ready:
            return nil
        }
    }
}

/// Pure per-zone window selection model for the Manual Layout Overlay.
/// Each zone holds its primary window first followed by any auto-grouped windows of the same app.
struct OverlayZoneSelection: Equatable {
    private(set) var zoneWindows: [[WindowInfo]] = []

    var primaryWindows: [WindowInfo] {
        zoneWindows.compactMap(\.first)
    }

    var allWindows: [WindowInfo] {
        zoneWindows.flatMap { $0 }
    }

    var allWindowIDs: Set<CGWindowID> {
        Set(allWindows.map(\.windowID))
    }

    var filledZoneCount: Int {
        zoneWindows.count
    }

    func zoneIndex(for windowID: CGWindowID) -> Int? {
        zoneWindows.firstIndex { group in
            group.contains { $0.windowID == windowID }
        }
    }

    func pendingGroupsByZoneID(for template: GridTemplate) -> [UUID: [WindowInfo]] {
        let sortedZones = template.zones.sorted { $0.fillOrder < $1.fillOrder }
        var groups: [UUID: [WindowInfo]] = [:]
        for (index, windows) in zoneWindows.enumerated() where index < sortedZones.count && windows.count > 1 {
            groups[sortedZones[index].id] = windows
        }
        return groups
    }

    struct ResolvedSlot: Equatable {
        let zoneIndex: Int
        let zone: Zone
        let windows: [WindowInfo]
    }

    func resolvedSlots(for template: GridTemplate) -> [ResolvedSlot] {
        let sortedZones = template.zones.sorted { $0.fillOrder < $1.fillOrder }
        return zip(sortedZones.indices, zip(sortedZones, zoneWindows)).map { index, pair in
            ResolvedSlot(zoneIndex: index, zone: pair.0, windows: pair.1)
        }
    }

    nonisolated enum ToggleResult: Equatable, Sendable {
        case unselected(zoneIndex: Int)
        case grouped(zoneIndex: Int, groupSize: Int)
        case assigned(zoneIndex: Int, filledZoneCount: Int, isComplete: Bool)
        case ignored
    }

    mutating func reset() {
        zoneWindows = []
    }

    @discardableResult
    mutating func toggle(
        _ window: WindowInfo,
        zoneCount: Int,
        autoGroupSameApp: Bool
    ) -> ToggleResult {
        guard zoneCount > 0 else { return .ignored }

        if let zoneIndex = zoneIndex(for: window.windowID) {
            zoneWindows[zoneIndex].removeAll { $0.windowID == window.windowID }
            if zoneWindows[zoneIndex].isEmpty {
                zoneWindows.remove(at: zoneIndex)
            }
            return .unselected(zoneIndex: zoneIndex)
        }

        if autoGroupSameApp,
           let groupZoneIndex = zoneWindows.firstIndex(where: { group in
               group.contains { $0.ownerPID == window.ownerPID }
           }) {
            zoneWindows[groupZoneIndex].append(window)
            return .grouped(zoneIndex: groupZoneIndex, groupSize: zoneWindows[groupZoneIndex].count)
        }

        guard zoneWindows.count < zoneCount else { return .ignored }
        let assignedIndex = zoneWindows.count
        zoneWindows.append([window])
        return .assigned(
            zoneIndex: assignedIndex,
            filledZoneCount: zoneWindows.count,
            isComplete: zoneWindows.count == zoneCount
        )
    }

    func windowsToMinimize(among screenWindows: [WindowInfo]) -> [WindowInfo] {
        let selectedIDs = allWindowIDs
        return screenWindows.filter { !selectedIDs.contains($0.windowID) }
    }
}

/// Complete, unified plan built before applying a Manual overlay selection so every primary
/// and grouped window is positioned, protected from minimization, raised, and committed together.
/// Any floating window explicitly chosen by the user is marked in `windowsToUnfloat`, while
/// unselected floating windows stay floating and are never minimized by "Minimize Others".
struct OverlayApplyPlan: Equatable {
    let slots: [OverlayZoneSelection.ResolvedSlot]
    let primaryWindows: [WindowInfo]
    let allWindows: [WindowInfo]
    let allWindowIDs: Set<CGWindowID>
    let windowsToUnfloat: [WindowInfo]
    let windowsToMinimize: [WindowInfo]

    static func build(
        selection: OverlayZoneSelection,
        template: GridTemplate,
        screenWindows: [WindowInfo],
        minimizeOthers: Bool,
        floatingWindowIDs: Set<CGWindowID> = []
    ) -> OverlayApplyPlan {
        let slots = selection.resolvedSlots(for: template)
        let primaryWindows = slots.compactMap { $0.windows.first }
        let allWindows = slots.flatMap(\.windows)
        let allWindowIDs = Set(allWindows.map(\.windowID))
        let windowsToUnfloat = floatingWindowIDs.isEmpty
            ? []
            : allWindows.filter { floatingWindowIDs.contains($0.windowID) }
        let windowsToMinimize = minimizeOthers
            ? screenWindows.filter { !allWindowIDs.contains($0.windowID) && !floatingWindowIDs.contains($0.windowID) }
            : []
        return OverlayApplyPlan(
            slots: slots,
            primaryWindows: primaryWindows,
            allWindows: allWindows,
            allWindowIDs: allWindowIDs,
            windowsToUnfloat: windowsToUnfloat,
            windowsToMinimize: windowsToMinimize
        )
    }

    /// Filters out any floating or pending-return window whose AX repositioning failed so failed moves
    /// preserve floating / pending-return state and never enter `layoutManager` half-tracked.
    /// If NO selected window could be positioned at all, returns an empty plan so the existing layout
    /// is never wiped out and Minimize Others is skipped. Every surviving window keeps its exact `zoneIndex`.
    func committing(
        positionedWindowIDs: Set<CGWindowID>,
        protectedFloatingIDs: Set<CGWindowID>
    ) -> OverlayApplyPlan {
        if !allWindows.isEmpty && positionedWindowIDs.isEmpty {
            return OverlayApplyPlan(
                slots: [],
                primaryWindows: [],
                allWindows: [],
                allWindowIDs: [],
                windowsToUnfloat: [],
                windowsToMinimize: []
            )
        }
        guard !protectedFloatingIDs.isEmpty else { return self }
        let committedSlots: [OverlayZoneSelection.ResolvedSlot] = slots.compactMap { slot in
            let kept = slot.windows.filter { window in
                !protectedFloatingIDs.contains(window.windowID) || positionedWindowIDs.contains(window.windowID)
            }
            guard !kept.isEmpty else { return nil }
            return OverlayZoneSelection.ResolvedSlot(zoneIndex: slot.zoneIndex, zone: slot.zone, windows: kept)
        }
        let committedPrimaries = committedSlots.compactMap { $0.windows.first }
        let committedAll = committedSlots.flatMap(\.windows)
        let committedIDs = Set(committedAll.map(\.windowID))
        let committedUnfloat = windowsToUnfloat.filter { committedIDs.contains($0.windowID) }
        return OverlayApplyPlan(
            slots: committedSlots,
            primaryWindows: committedPrimaries,
            allWindows: committedAll,
            allWindowIDs: committedIDs,
            windowsToUnfloat: committedUnfloat,
            windowsToMinimize: windowsToMinimize
        )
    }
}

extension AppState {
    // MARK: - Restore Layout
    
    /// Rebuild layout state for restore using the saved snapshot and current open windows.
    /// This repairs corrupted slot assignments before windows are repositioned.
    func rebuildLayoutStateForRestore(
        savedInfo: SavedLayoutInfo,
        template: GridTemplate,
        currentWindows: [WindowInfo],
        screenID: String
    ) -> Bool {
        let nonFloatingWindows = excludingFloatingWindows(currentWindows)
        let targetSpaceID = screenManager.screen(for: screenID).map { spaceID(for: $0) }
        guard layoutManager.restoreLayout(
            from: savedInfo,
            template: template,
            currentWindows: nonFloatingWindows,
            forScreenID: screenID,
            spaceID: targetSpaceID
        ) else {
            return false
        }
        
        let restoredWindows = layoutManager.state(forScreenID: screenID).allWindows
        processUnassignedWindowsAfterRestore(
            allWindowsOnScreen: nonFloatingWindows,
            restoredWindows: restoredWindows,
            forScreenID: screenID
        )
        
        return true
    }
    
    /// Restore all windows to their original template positions
    /// This recalculates zone frames from the template and repositions all windows,
    /// undoing any manual moves or resizes the user has made
    /// Only affects the screen where the focused window is located
    @discardableResult
    func restoreLayoutToOriginal(on target: NSScreen? = nil) -> RaptoActionResult {
        guard !isPaused else {
            debugLog("AppState", " restoreLayoutToOriginal ignored while paused")
            return .failed(RaptoCommandExecutor.pausedErrorMessage)
        }
        let windows = activeWindowsProvider?() ?? windowManager.enumerateWindows()
        let screen: NSScreen
        if let target {
            screen = target
        } else if let focusedWindow = resolveFocusedWindowForAction(in: windows) {
            screen = screenManager.screen(for: focusedWindow)
        } else {
            screen = screenForAction()
        }
        let screenID = screenManager.identifier(for: screen)
        let screenSpaceID = spaceID(for: screen)
        let screenState = layoutManager.state(forScreenID: screenID)
        guard screenState.isActive, screenState.belongsTo(spaceID: screenSpaceID) else {
            logger.warning("No active layout on screen \(screenID) to restore")
            debugLog("AppState", " restoreLayoutToOriginal: No active layout on screen \(screenID)")
            return .failed("No active layout on \(screen.localizedName) to restore.")
        }
        
        guard let template = screenState.template else {
            logger.warning("No template in active layout on screen \(screenID)")
            debugLog("AppState", " restoreLayoutToOriginal: No template on screen \(screenID)")
            return .failed("No active layout on \(screen.localizedName) to restore.")
        }
        
        let windowsOnScreen = excludingFloatingWindows(filterWindowsOnScreen(windows, screen: screen))
        var layoutStateToRestore = screenState
        
        if let savedInfo = layoutManager.loadSavedLayoutInfo(forSpaceID: screenSpaceID, screenID: screenID) {
            // Clear stale AX handles before rebuilding slot assignments from live windows.
            accessibilityService.clearAllAXCache()
            
            if rebuildLayoutStateForRestore(
                savedInfo: savedInfo,
                template: template,
                currentWindows: windowsOnScreen,
                screenID: screenID
            ) {
                layoutStateToRestore = layoutManager.state(forScreenID: screenID)
                debugLog("AppState", " restoreLayoutToOriginal: Rebuilt slot assignments from saved layout for screen \(screenID)")
            } else {
                debugLog("AppState", " restoreLayoutToOriginal: Saved layout rebuild failed, using current slot assignments for screen \(screenID)")
            }
        } else {
            debugLog("AppState", " restoreLayoutToOriginal: No saved layout snapshot for screen \(screenID), using current slot assignments")
        }
        
        debugLog("AppState", " restoreLayoutToOriginal: Restoring windows on screen \(screenID) to template '\(template.name)'")
        
        let screenFrame = screenManager.visibleFrame(for: screen)
        let sortedZones = template.zones.sorted { $0.fillOrder < $1.fillOrder }
        
        var originalFrames: [CGRect] = []
        for zone in sortedZones {
            let absoluteFrame = screenManager.calculateAbsoluteFrame(
                relativeFrame: zone.relativeFrame,
                in: screenFrame
            )
            let cgFrame = screenManager.convertToCGCoordinates(frame: absoluteFrame, for: screen)
            originalFrames.append(cgFrame)
        }
        
        let allWindowsToRestore = layoutStateToRestore.slots.enumerated().flatMap { slotIndex, slot in
            slotIndex < originalFrames.count ? excludingFloatingWindows(slot.windows) : []
        }
        guard !allWindowsToRestore.isEmpty else {
            return .failed("No windows to restore in '\(template.name)' on \(screen.localizedName).")
        }

        let axCache: [CGWindowID: AXUIElement] = actionSetWindowFramesHandler == nil
            ? accessibilityService.batchGetAXWindows(for: allWindowsToRestore)
            : [:]
        var batchTargets: [AccessibilityService.BatchFrameTarget] = []
        batchTargets.reserveCapacity(allWindowsToRestore.count)

        for (slotIndex, slot) in layoutStateToRestore.slots.enumerated() {
            guard slotIndex < originalFrames.count else { continue }
            let originalFrame = originalFrames[slotIndex]

            layoutManager.updateSlotFrame(slotIndex, frame: originalFrame, forScreenID: screenID)

            for window in slot.windows.reversed() where !isWindowFloating(windowID: window.windowID) {
                batchTargets.append(
                    AccessibilityService.BatchFrameTarget(
                        window: window,
                        axWindow: axCache[window.windowID],
                        frame: originalFrame
                    )
                )
            }
        }

        guard !batchTargets.isEmpty else {
            return .failed("No windows to restore in '\(template.name)' on \(screen.localizedName).")
        }

        var startedTransition = false
        let results: [CGWindowID: Bool]
        if let actionSetWindowFramesHandler {
            results = actionSetWindowFramesHandler(batchTargets)
        } else {
            results = accessibilityService.batchSetWindowFrames(batchTargets) { [weak self] in
                startedTransition = true
                self?.windowHighlightService?.beginLayoutTransition()
                self?.groupIndicatorManager?.hideAll()
            }
        }
        for slot in layoutStateToRestore.slots where slot.windows.count >= 2 {
            if let primary = slot.primaryWindow,
               !isWindowFloating(windowID: primary.windowID),
               let axWin = axCache[primary.windowID] {
                _ = accessibilityService.raiseWindow(axWindow: axWin)
            }
        }
        let restoredCount = results.values.filter { $0 }.count

        groupIndicatorManager?.updateIndicators()
        if startedTransition {
            windowHighlightService?.endLayoutTransition()
        }
        
        guard restoredCount > 0 else {
            return .failed("Could not restore any windows in '\(template.name)' on \(screen.localizedName).")
        }

        let updatedScreenState = layoutManager.state(forScreenID: screenID)
        let managedIDs = updatedScreenState.managedWindowIDs
        let freshWindows = activeWindowsProvider?() ?? windowManager.enumerateWindows()
        let managedWindows = freshWindows.filter { managedIDs.contains($0.windowID) }
        windowResizeService?.setManagedLayout(windows: managedWindows)
        
        layoutManager.saveLayoutInfo(forSpaceID: screenSpaceID, screenID: screenID)
        
        logger.info("Restored \(restoredCount) windows on screen \(screenID) to original template positions")
        debugLog("AppState", " restoreLayoutToOriginal: Restored \(restoredCount) windows on screen \(screenID)")
        return .performed("Restored layout '\(template.name)'")
    }

    // MARK: - Permission Methods

    nonisolated static let accessibilityOffMessage =
        WindowAccess.usesScopedPermissions ? WindowAccessScope.denied.explanation :
        "Rapto can't move windows: Accessibility is turned off. Turn on Rapto in System Settings → Privacy & Security → Accessibility."

    nonisolated static let autoTilingOverlayNotice =
        "Auto-tiling arranges this desktop automatically. Switch to Manual to pick a layout."

    nonisolated enum OverlayToggleDecision: Equatable, Sendable {
        case toggleVisibility
        case showAutoTilingNotice(String)
    }

    nonisolated static func overlayToggleDecision(
        isOverlayVisible: Bool,
        screenMode: TilingMode
    ) -> OverlayToggleDecision {
        if !isOverlayVisible && screenMode == .autoTiling {
            return .showAutoTilingNotice(autoTilingOverlayNotice)
        }
        return .toggleVisibility
    }

    func checkAccessibilityPermission() {
        refreshAccessibilityPermission(reapplyModesOnGrant: false)
    }

    /// Adding an app or changing Ask First can leave the general trust flag unchanged.
    func refreshAccessibilityPermission(reapplyModesOnGrant: Bool = true) {
        let previous = windowAccessScope
        let next = windowAccessReader()
        if next != previous {
            windowAccessScope = next
            accessibilityService.clearAllAXCache()
        }
        guard startsServices else { return }
        updateAccessibilityPollTask()
        guard !isPaused else { return }
        if WindowAccess.usesScopedPermissions,
           next == .limited || next != previous || (next == .full && !restrictedWindowPIDs.isEmpty) {
            refreshRestrictedWindows(scope: next, integrate: reapplyModesOnGrant && previous != .denied)
        }
        if next != .denied && previous == .denied && reapplyModesOnGrant {
            applyInitialModesToAllScreens()
        }
    }

    /// Observes app activation and runs a rare recovery poll while permission is off so revoked or
    /// newly granted Accessibility permission is reflected without restarting Rapto.
    func startAccessibilityMonitoring() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }

        let appActive = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAccessibilityPermission()
            }
        }

        let workspaceActive = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAccessibilityPermission()
            }
        }

        accessibilityObservers = [appActive, workspaceActive]
        updateAccessibilityPollTask()
    }

    private func updateAccessibilityPollTask() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        if windowAccessScope == .full && !WindowAccess.usesScopedPermissions {
            accessibilityPollTask?.cancel()
            accessibilityPollTask = nil
        } else if accessibilityPollTask == nil {
            accessibilityPollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(3))
                    guard let self, !Task.isCancelled else { return }
                    self.refreshAccessibilityPermission()
                }
            }
        }
    }

    // MARK: - Public Methods
    
    /// Keep the window list on the display where the panel opened.
    func loadOverlayWindows() {
        guard let screenID = overlayScreenID, overlayScreen != nil else { return }
        let all = activeWindowsProvider?() ?? windowManager.enumerateWindows()
        let isHere = { (window: WindowInfo) in
            self.screenManager.identifier(for: self.screenManager.screen(for: window)) == screenID
        }
        windows = all.filter(isHere)
        windowsOnOtherDisplays = all.filter { !isHere($0) }
    }
    
    @discardableResult
    func toggleOverlay(on target: NSScreen? = nil) -> RaptoActionResult {
        if isOverlayVisible {
            dismissOverlay()
            return .performed("Closed layout overlay")
        }
        guard !isPaused else {
            debugLog("AppState", " Not opening the overlay while paused")
            return .failed(RaptoCommandExecutor.pausedErrorMessage)
        }
        if startsServices { refreshAccessibilityPermission() }
        let screen = target ?? screenForAction()
        switch Self.overlayToggleDecision(isOverlayVisible: isOverlayVisible, screenMode: mode(for: screen)) {
        case .showAutoTilingNotice(let message):
            debugLog("AppState", " Not opening the overlay: Auto-tiling picks the layout on this screen")
            spaceBarController.showNotice(message, on: screen)
            return .failed(message)
        case .toggleVisibility:
            overlayScreenID = screenManager.identifier(for: screen)
            isOverlayVisible = true
            return .performed("Opened layout overlay")
        }
    }
    
    private func syncOverlaySelectionState(for template: GridTemplate?) {
        assignedWindows = overlaySelection.primaryWindows
        currentZoneIndex = overlaySelection.filledZoneCount
        pendingGroups = template.map { overlaySelection.pendingGroupsByZoneID(for: $0) } ?? [:]
    }

    /// Select a grid template and enter zone assignment mode
    func selectTemplate(_ template: GridTemplate) {
        guard template.hasValidZones else {
            logger.warning("Refusing to select template '\(template.name)' with no valid zones")
            return
        }
        selectedTemplate = template
        overlaySelection.reset()
        syncOverlaySelectionState(for: template)
    }
    
    /// Assign a window to the next available zone, group it with its app's zone, or unassign if already selected.
    /// Every selected window (primary or grouped) lives in the unified `overlaySelection` model.
    func assignWindow(_ window: WindowInfo) {
        debugLog("AppState"," ========== assignWindow CALLED ==========")
        debugLog("AppState"," Window: \(window.title), Owner: \(window.ownerName), PID: \(window.ownerPID)")
        
        guard let template = selectedTemplate else {
            logger.warning("assignWindow called but no template selected")
            return
        }

        let result = overlaySelection.toggle(
            window,
            zoneCount: template.zones.count,
            autoGroupSameApp: isGroupingEnabled && autoGroupSameApp
        )
        syncOverlaySelectionState(for: template)

        switch result {
        case .unselected(let zoneIndex):
            debugLog("AppState", " Unassigned '\(window.title)' from zone \(zoneIndex + 1)")
            logger.info("Unassigned window \(window.windowID)")
        case .grouped(let zoneIndex, let groupSize):
            debugLog("AppState"," ✅ Added '\(window.title)' to pending group in zone \(zoneIndex + 1) (now \(groupSize) windows)")
            logger.info("Added window \(window.windowID) to pending group in zone \(zoneIndex + 1)")
        case .assigned(let zoneIndex, let filledZoneCount, let isComplete):
            logger.info("Assigned window \(window.windowID) (PID: \(window.ownerPID)) to zone \(zoneIndex + 1) (\(filledZoneCount) of \(template.zones.count))")
            if isComplete {
                logger.info("All zones filled, applying layout...")
                applyLayout()
            }
        case .ignored:
            break
        }
    }

    func applyLayout() {
        guard !isPaused, let activeScreen = overlayScreen else {
            isOverlayVisible = false
            reset()
            return
        }
        debugLog("AppState"," ===== APPLYLAYOUT v3 (slot-based) =====")
        let windowCount = overlaySelection.allWindows.count
        debugLog("AppState"," applyLayout: \(windowCount) windows across \(overlaySelection.filledZoneCount) zones, groupingEnabled=\(isGroupingEnabled)")
        logger.info("applyLayout called with \(windowCount) windows")
        
        guard let template = selectedTemplate, template.hasValidZones else {
            logger.warning("No valid template selected, dismissing overlay")
            isOverlayVisible = false
            reset()
            return
        }
        
        if !accessibilityService.checkPermission() {
            logger.error("Accessibility permission not granted!")
            accessibilityService.requestPermission()
            isOverlayVisible = false
            reset()
            return
        }

        let floatingIDs = floatingWindowService?.getFloatingWindowIDs() ?? []
        let plan = OverlayApplyPlan.build(
            selection: overlaySelection,
            template: template,
            screenWindows: windows,
            minimizeOthers: minimizeOthersOnApply,
            floatingWindowIDs: floatingIDs
        )
        
        // Finish the permission check before moving the first window. Keep
        // the selection intact if the user still needs to confirm access.
        for pid in Set(plan.allWindows.map(\.ownerPID)) {
            if let error = WindowAccess.explicitActionError(pid: pid) {
                spaceBarController.showNotice(error, on: activeScreen)
                return
            }
        }

        // One screen for placing the windows and for the layout that records them
        let activeScreenID = screenManager.identifier(for: activeScreen)
        
        let screenFrame = screenManager.visibleFrame(for: activeScreen)
        logger.info("Screen frame: origin=(\(screenFrame.origin.x), \(screenFrame.origin.y)), size=(\(screenFrame.width) x \(screenFrame.height))")
        
        var positionedWindowIDs = Set<CGWindowID>()
        for slot in plan.slots {
            // Calculate absolute frame from relative zone frame (in AppKit coordinates)
            let absoluteFrame = screenManager.calculateAbsoluteFrame(
                relativeFrame: slot.zone.relativeFrame,
                in: screenFrame
            )
            let cgFrame = screenManager.convertToCGCoordinates(frame: absoluteFrame, for: activeScreen)
            
            // Position EVERY window in the zone (both primary and grouped siblings) into its slot frame
            for window in slot.windows {
                debugLog("AppState"," Positioning window for zone \(slot.zoneIndex + 1): \(window.title)")
                let success = accessibilityService.setWindowFrame(window, frame: cgFrame)
                if !success {
                    logger.error("Failed to set frame for window \(window.windowID) (PID: \(window.ownerPID))")
                } else {
                    positionedWindowIDs.insert(window.windowID)
                    logger.debug("Successfully positioned window \(window.windowID) to zone \(slot.zoneIndex + 1)")
                }
            }
        }

        // Only unfloat/clear and commit floating or pending-return windows whose AX positioning succeeded,
        // and abort completely when none of the selected windows could be positioned.
        let protectedFloatingIDs = floatingWindowService?.getFloatingAndPendingReturnWindowIDs() ?? []
        let committedPlan = plan.committing(
            positionedWindowIDs: positionedWindowIDs,
            protectedFloatingIDs: protectedFloatingIDs
        )
        if !plan.allWindows.isEmpty && committedPlan.allWindows.isEmpty {
            logger.warning("No selected windows could be positioned; keeping existing layout and floating state unchanged")
            isOverlayVisible = false
            reset()
            return
        }

        // Clear floating state (and any pending Dock/fullscreen floating return) for all committed windows
        // without restoring their previous slots.
        for window in committedPlan.allWindows {
            unfloatWindowWithoutRestoring(window.windowID)
        }

        // Frames are from when the overlay opened, so this is where each window came from
        let takenFromOtherDisplays = committedPlan.allWindows.filter { window in
            screenManager.identifier(for: screenManager.screen(for: window)) != activeScreenID
        }
        
        // Raise secondary grouped windows first, then primary windows in reverse order so each slot's
        // primary window ends up on top of its group and zone 1 stays in front.
        for slot in committedPlan.slots.reversed() {
            for window in slot.windows.dropFirst().reversed() {
                accessibilityService.raiseWindow(window)
            }
        }
        for window in committedPlan.primaryWindows.reversed() {
            accessibilityService.raiseWindow(window)
        }
        
        if minimizeOthersOnApply {
            minimizeNonAssignedWindows(committedPlan.windowsToMinimize)
        }
        
        var sourceScreens: [String: NSScreen] = [:]
        for window in takenFromOtherDisplays {
            let source = screenManager.screen(for: window)
            sourceScreens[screenManager.identifier(for: source)] = source
            layoutManager.removeWindowFromAllScreens(window.windowID)
        }
        for (sourceID, source) in sourceScreens {
            layoutManager.saveLayoutInfo(forSpaceID: spaceID(for: source), screenID: sourceID)
            debugLog("AppState", " The overlay took windows from screen \(sourceID) to \(activeScreenID)")
        }
        
        let currentSpaceID = spaceID(for: activeScreen)
        layoutManager.setLayout(template: template, windows: [], forScreenID: activeScreenID, spaceID: currentSpaceID)

        for slot in committedPlan.slots {
            guard let primary = slot.windows.first else { continue }
            layoutManager.assignWindow(primary, to: slot.zoneIndex, forScreenID: activeScreenID)
            if isGroupingEnabled && slot.windows.count > 1 {
                for window in slot.windows.dropFirst() {
                    layoutManager.addWindowToSlot(window, slotIndex: slot.zoneIndex, forScreenID: activeScreenID)
                    debugLog("AppState"," Committed grouped window '\(window.title)' to slot \(slot.zoneIndex)")
                }
                if let primaryWindow = layoutManager.state(forScreenID: activeScreenID).slots[slot.zoneIndex].primaryWindow {
                    raiseWindowViaAccessibility(primaryWindow)
                }
            }
        }
        
        enterManualKeepingLayout(on: activeScreen)
        
        layoutManager.saveLayoutInfo(forSpaceID: currentSpaceID, screenID: activeScreenID)
        debugLog("AppState"," Saved layout for space '\(currentSpaceID)' screen '\(activeScreenID)'")
        
        var config = spaceConfigurations[currentSpaceID] ?? .default
        config.templateID = template.id
        spaceConfigurations[currentSpaceID] = config
        if startsServices {
            SpaceConfigurationStorage.save(spaceConfigurations, to: layoutManager.storageDefaults)
        }
        debugLog("AppState"," Updated space config with templateID=\(template.id)")
        
        // Capture ALL committed window IDs (primaries + grouped) before reset clears overlaySelection
        let assignedWindowIDs = committedPlan.allWindowIDs
        
        // Save ALL visible window IDs at layout apply time
        // Windows that existed but weren't assigned should NOT be auto-grouped later
        let allCurrentWindows = windowManager.enumerateWindows()
        windowIDsAtLayoutApply = Set(allCurrentWindows.map { $0.windowID })
        debugLog("AppState"," Saved \(windowIDsAtLayoutApply.count) window IDs at layout apply")
        
        isOverlayVisible = false
        reset()
        
        // Set up resize service to track these windows for adjacent resize
        // after a short delay that lets the windows settle
        let capturedPauseGen = pauseGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 sec
            guard let self, !self.isPaused, self.pauseGeneration == capturedPauseGen else { return }
            let updatedWindows = self.windowManager.enumerateWindows().filter { window in
                assignedWindowIDs.contains(window.windowID)
            }
            logger.info("Setting up resize tracking for \(updatedWindows.count) windows")
            self.windowResizeService?.setManagedLayout(windows: updatedWindows)
            
            if self.isGroupingEnabled && self.autoGroupSameApp,
               let screen = self.screenManager.screen(for: activeScreenID), self.mode(for: screen) == .manualAssignment {
                self.setupManualModeGroupingObservers(forScreenID: activeScreenID)
            }

            self.setupSwapHotkeys()
        }
    }
    
    private func minimizeNonAssignedWindows(_ targets: [WindowInfo]) {
        for window in targets {
            let success = accessibilityService.minimizeWindow(window)
            if success {
                logger.debug("Minimized window \(window.windowID)")
            } else {
                logger.warning("Failed to minimize window \(window.windowID)")
            }
        }
    }
    
    /// Close the overlay (ESC or its close button), cancelling a grid or focus zone being drawn
    func dismissOverlay() {
        if isCreatingCustomGrid {
            cancelCustomGridCreation()
        } else if isSelectingFocusZone || isCreatingFocusZone {
            cancelFocusZoneSelection()
        }
        isOverlayVisible = false
        reset()
    }
    
    func reset() {
        selectedTemplate = nil
        overlaySelection.reset()
        syncOverlaySelectionState(for: nil)
    }

    // MARK: - Profile recovery

    func isLockedForRecovery(_ setting: PartialKeyPath<AppState>) -> Bool {
#if DEBUG
        profileRecoveryRequired && unconfirmedProfileSettings.contains(setting)
#else
        false
#endif
    }

    // A menu or binding can outlive the enabled state it was created with.
    func editSetting<Value>(_ setting: ReferenceWritableKeyPath<AppState, Value>, _ value: Value) {
        guard !isLockedForRecovery(setting) else { return }
        self[keyPath: setting] = value
    }

    func settingsBinding<Value>(_ setting: ReferenceWritableKeyPath<AppState, Value>) -> Binding<Value> {
        Binding(get: { self[keyPath: setting] }, set: { self.editSetting(setting, $0) })
    }

    // MARK: - Gap Settings Methods

    var canSetBothGaps: Bool {
        !isLockedForRecovery(\.windowGap) && !isLockedForRecovery(\.screenEdgeGap)
    }

    func setWindowGap(_ gap: CGFloat) {
        guard !isLockedForRecovery(\.windowGap) else { return }
        let previousGaps = screenManager.currentGaps
        windowGap = gap
        screenManager.windowGap = gap
        if startsServices {
            UserDefaults.standard.set(gap, forKey: "windowGap")
        }
        logger.info("Window gap set to \(gap)px")

        if isPaused {
            if pendingGapsBeforePause == nil {
                pendingGapsBeforePause = previousGaps
            }
            return
        }

        reapplyLayoutWithNewGaps(previousGaps: previousGaps)
    }
    
    func setScreenEdgeGap(_ gap: CGFloat) {
        guard !isLockedForRecovery(\.screenEdgeGap) else { return }
        let previousGaps = screenManager.currentGaps
        screenEdgeGap = gap
        screenManager.screenEdgeGap = gap
        if startsServices {
            UserDefaults.standard.set(gap, forKey: "screenEdgeGap")
        }
        logger.info("Screen edge gap set to \(gap)px")

        if isPaused {
            if pendingGapsBeforePause == nil {
                pendingGapsBeforePause = previousGaps
            }
            return
        }

        reapplyLayoutWithNewGaps(previousGaps: previousGaps)
    }

#if DEBUG
    /// Settings reapplies immediately. A profile waits until all its values have been verified.
    @discardableResult
    func updateGapValues(windowGap: CGFloat? = nil, screenEdgeGap: CGFloat? = nil) -> ScreenManager.GapSettings {
        let previousGaps = screenManager.currentGaps
        if let windowGap { self.windowGap = windowGap }
        if let screenEdgeGap { self.screenEdgeGap = screenEdgeGap }
        return previousGaps
    }

    func reapplyProfileLayout(previousGaps: ScreenManager.GapSettings, previousPreferences: AutoTilingPreferences) {
        guard !isPaused else { return }
        if previousGaps != screenManager.currentGaps {
            // Hidden desktops miss the live reflow. Preserve their original insets
            // only after the profile write succeeded, just as on JSON restore.
            WindowLayoutManager.stampMissingGaps(previousGaps, in: layoutManager.storageDefaults)
            // Reapplying gaps already chooses the layout using the final Auto Tiling preferences.
            reapplyLayoutWithNewGaps(previousGaps: previousGaps)
            return
        }

        let current = autoTilingPreferences
        guard previousPreferences != current, let autoTilingService else { return }
        for screen in screenManager.allScreens() {
            let id = screenManager.identifier(for: screen)
            guard !isScreenPendingResume(id), autoTilingService.isActive(forScreenID: id) else { continue }
            let config = configuration(forSpaceID: spaceID(for: screen), screenID: id)
            guard config.mode == .autoTiling else { continue }

            // A local limit can mask the global limit and layouts above it.
            let maximum = AutoTilingPreferences.maxWindowsRange.upperBound
            let oldLimit = previousPreferences.effectiveWindowCount(for: maximum, maxWindows: config.autoTilingMaxWindows)
            let limit = current.effectiveWindowCount(for: maximum, maxWindows: config.autoTilingMaxWindows)
            if oldLimit != limit || (1...limit).contains(where: {
                previousPreferences.templateID(for: $0) != current.templateID(for: $0)
            }) {
                autoTilingService.redistributeNow(forScreenID: id)
            }
        }
    }
#endif

    func applyDeferredGapChangesIfNeeded() {
        guard !isPaused, let previousGaps = pendingGapsBeforePause else { return }
        pendingGapsBeforePause = nil
        guard previousGaps != screenManager.currentGaps else { return }
        reapplyLayoutWithNewGaps(previousGaps: previousGaps)
    }
    
    nonisolated struct GapReapplyPlan: Equatable {
        let manualScreens: [String]
        let autoTilingScreens: [String]
        let dragSnapScreens: [String]
    }

    nonisolated static func gapReapplyPlan(screenModes: [(screenID: String, mode: TilingMode)]) -> GapReapplyPlan {
        var manual: [String] = []
        var autoTiling: [String] = []
        var dragSnap: [String] = []
        for (screenID, mode) in screenModes {
            switch mode {
            case .none:
                break
            case .manualAssignment:
                manual.append(screenID)
            case .autoTiling:
                autoTiling.append(screenID)
            case .dragSnap:
                dragSnap.append(screenID)
            }
        }
        return GapReapplyPlan(manualScreens: manual, autoTilingScreens: autoTiling, dragSnapScreens: dragSnap)
    }

    private func reapplyLayoutWithNewGaps(previousGaps: ScreenManager.GapSettings) {
        guard !isPaused else { return }
        let screenModes: [(screenID: String, mode: TilingMode)] = screenManager.allScreens().compactMap { screen in
            let screenID = screenManager.identifier(for: screen)
            if isScreenPendingResume(screenID) {
                if pendingGapsBeforePauseByScreen[screenID] == nil {
                    pendingGapsBeforePauseByScreen[screenID] = previousGaps
                }
                return nil
            }
            return (screenID: screenID, mode: mode(for: screen))
        }
        let plan = Self.gapReapplyPlan(screenModes: screenModes)

        if !plan.manualScreens.isEmpty, let snapBackService = snapBackService {
            if snapBackService.hasActiveLayout {
                logger.info("Reapplying manual layout with new gaps (snapBack=\(self.snapBackEnabled))")
                snapBackService.reapplyLayout(forScreenIDs: Set(plan.manualScreens), fromGaps: previousGaps)
                if startsServices {
                    for screenID in plan.manualScreens {
                        if layoutManager.state(forScreenID: screenID).isActive,
                           let screen = screenManager.screen(for: screenID) {
                            layoutManager.saveLayoutInfo(forSpaceID: spaceID(for: screen), screenID: screenID)
                        }
                    }
                }
            } else {
                logger.debug("No active layout to reapply in manual mode")
            }
        }

        if !plan.autoTilingScreens.isEmpty, let autoTilingService = autoTilingService {
            logger.info("Redistributing auto-tiling layout with new gaps")
            for screenID in plan.autoTilingScreens {
                autoTilingService.reapplyGaps(forScreenID: screenID, from: previousGaps)
            }
        }

        if !plan.dragSnapScreens.isEmpty, let dragSnapService = dragSnapService {
            logger.info("Reapplying drag-snap windows with new gaps")
            for screenID in plan.dragSnapScreens {
                dragSnapService.reapplyGaps(forScreenID: screenID)
            }
        }

        windowHighlightService?.refresh()
        groupIndicatorManager?.updateIndicators()
    }

    // MARK: - Custom Grid Creation Methods
    
    func startCustomGridCreation() {
        isCreatingCustomGrid = true
        tempZones = []
        customTemplateName = ""
        selectedTemplate = nil
    }
    
    func cancelCustomGridCreation() {
        isCreatingCustomGrid = false
        tempZones = []
        customTemplateName = ""
    }
    
    func addTempZone(_ zone: Zone) {
        tempZones.append(zone)
        logger.info("Added temp zone \(self.tempZones.count)")
    }
    
    func removeTempZone(_ zone: Zone) {
        tempZones.removeAll { $0.id == zone.id }
        for i in 0..<tempZones.count {
            tempZones[i] = Zone(
                id: tempZones[i].id,
                relativeFrame: tempZones[i].relativeFrame,
                fillOrder: i
            )
        }
        logger.info("Removed temp zone, \(self.tempZones.count) remaining")
    }

    /// Replace a zone's frame while drawing a layout, keeping its place in the order
    func updateTempZone(_ zone: Zone) {
        guard let index = tempZones.firstIndex(where: { $0.id == zone.id }) else { return }
        tempZones[index] = zone
        logger.info("Updated temp zone \(index + 1)")
    }

    /// Replace a placed zone with two adjacent halves, keeping fill order sequential
    func splitTempZone(_ zone: Zone, into first: Zone, and second: Zone) {
        guard let index = tempZones.firstIndex(where: { $0.id == zone.id }) else { return }
        tempZones[index] = first
        tempZones.insert(second, at: index + 1)
        for i in 0..<tempZones.count {
            tempZones[i] = Zone(
                id: tempZones[i].id,
                relativeFrame: tempZones[i].relativeFrame,
                fillOrder: i
            )
        }
        logger.info("Split temp zone \(index + 1), now \(self.tempZones.count) zones")
    }
    
    func clearTempZones() {
        tempZones = []
        logger.info("Cleared all temp zones")
    }
    
    /// Publish the new list only after the write succeeds. Tests without storage stay in memory.
    private func persistCustomTemplates(_ updated: [GridTemplate]) -> Bool {
        do {
            try customTemplateStorage?.saveTemplates(updated)
            customTemplates = updated
            return true
        } catch {
            logger.error("Failed to save custom templates: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func saveCustomTemplate(name: String, editedZone: Zone? = nil) -> Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tempZones.isEmpty, !trimmedName.isEmpty else {
            logger.warning("Cannot save empty or unnamed template")
            return false
        }
        if let editedZone { updateTempZone(editedZone) }
        
        let template = GridTemplate(
            name: trimmedName,
            icon: "square.grid.3x3",
            zones: tempZones
        )
        
        guard persistCustomTemplates(customTemplates + [template]) else { return false }
        logger.info("Saved custom template '\(trimmedName)' with \(self.tempZones.count) zones")
        
        cancelCustomGridCreation()
        return true
    }

    func canDeleteCustomTemplate(_ template: GridTemplate) -> Bool {
        // Deleting an assigned layout can also rewrite global Auto Tiling preferences.
        if isLockedForRecovery(\.autoTilingPreferences),
           autoTilingPreferences.replacingDeletedTemplate(template.id) != autoTilingPreferences {
            return false
        }
        return canEditShortcuts || hotkey(for: template) == nil
    }

    @discardableResult
    func deleteCustomTemplate(_ template: GridTemplate) -> Bool {
        // Deleting this layout also edits its shortcut. Check before writing either change.
        guard canDeleteCustomTemplate(template) else { return false }
        guard persistCustomTemplates(customTemplates.filter { $0.id != template.id }) else { return false }
        // Its shortcut would stay taken with no row in Settings to clear it
        if hotkey(for: template) != nil {
            removeHotkey(from: template)
        }
        if dragSnapPickerTemplateIDs.remove(template.id) != nil {
            saveDragSnapPickerTemplates()
        }
        if selectedTemplate?.id == template.id {
            selectedTemplate = nil
        }
        if defaultTemplateForNewSpaces == template.id {
            defaultTemplateForNewSpaces = nil
        }
        let affectedAutoScreens = autoTilingService?.handleDeletedTemplate(id: template.id) ?? []
        let cleanedAutoPrefs = autoTilingPreferences.replacingDeletedTemplate(template.id)
        if cleanedAutoPrefs != autoTilingPreferences {
            autoTilingPreferences = cleanedAutoPrefs
        } else if !isPaused && !affectedAutoScreens.isEmpty {
            for screenID in affectedAutoScreens {
                autoTilingService?.redistributeNow(forScreenID: screenID)
            }
        }
        logger.info("Deleted custom template '\(template.name)'")
        return true
    }

    @discardableResult
    func renameCustomTemplate(_ template: GridTemplate, newName: String) -> Bool {
        guard let index = customTemplates.firstIndex(where: { $0.id == template.id }) else {
            logger.warning("Template not found for rename")
            return false
        }

        var updated = customTemplates
        let current = updated[index]
        updated[index] = GridTemplate(id: current.id, name: newName, icon: current.icon, zones: current.zones)
        guard persistCustomTemplates(updated) else { return false }
        if selectedTemplate?.id == current.id {
            selectedTemplate = updated[index]
        }
        logger.info("Renamed template to '\(newName)'")
        return true
    }

    var allTemplates: [GridTemplate] {
        return PredefinedTemplates.all + customTemplates
    }

    /// Finds a layout by ID, resolving retired built-in IDs to their active replacement.
    func template(withID id: UUID) -> GridTemplate? {
        let canonical = PredefinedTemplates.canonicalID(for: id)
        return allTemplates.first { $0.id == canonical }
    }

    // MARK: - Removing Standard Layouts From the Lists
    
    static let hiddenStandardTemplatesKey = "hiddenStandardTemplateIDs"

    /// Templates offered in menus and pickers. Look templates up by id in `allTemplates` instead.
    var listedTemplates: [GridTemplate] {
        allTemplates.filter { !hiddenStandardTemplateIDs.contains($0.id) }
    }

    /// Splits listed layouts for `screen`: ultrawide screens see all layouts flat, while
    /// laptops and regular monitors tuck ultrawide layouts into a secondary group.
    func partitionedTemplates(for screen: NSScreen?) -> (primary: [GridTemplate], ultrawide: [GridTemplate]) {
        let profile = screen.map(DisplayProfile.forScreen) ?? DisplayProfile.dominant(for: screenManager.allScreens())
        guard !profile.prefersUltrawideLayouts else {
            return (listedTemplates, [])
        }
        let primary = listedTemplates.filter { !PredefinedTemplates.ultrawideIDs.contains($0.id) }
        let wide = listedTemplates.filter { PredefinedTemplates.ultrawideIDs.contains($0.id) }
        return (primary, wide)
    }
    
    func hideStandardTemplate(_ template: GridTemplate) {
        guard PredefinedTemplates.all.contains(where: { $0.id == template.id }) else { return }
        hiddenStandardTemplateIDs.insert(template.id)
        saveHiddenStandardTemplates()
    }
    
    func unhideStandardTemplate(_ template: GridTemplate) {
        hiddenStandardTemplateIDs.remove(template.id)
        saveHiddenStandardTemplates()
    }
    
    /// Standard layouts removed from the lists, in their usual order
    var hiddenStandardTemplates: [GridTemplate] {
        PredefinedTemplates.all.filter { hiddenStandardTemplateIDs.contains($0.id) }
    }
    
    private func saveHiddenStandardTemplates() {
        layoutManager.storageDefaults.set(hiddenStandardTemplateIDs.map(\.uuidString), forKey: Self.hiddenStandardTemplatesKey)
        logger.info("Standard layouts removed from the lists: \(self.hiddenStandardTemplateIDs.count)")
    }

    // MARK: - Pinning Custom Layouts to the Drag to Snap Top Bar

    nonisolated static let dragSnapPickerTemplatesKey = "dragSnapPickerTemplateIDs"

    /// Custom layouts pinned to the top Drag to Snap layout bar, in the user's custom layout order.
    var dragSnapPickerCustomLayouts: [GridTemplate] {
        customTemplates.filter { dragSnapPickerTemplateIDs.contains($0.id) }
    }

    func isInDragSnapPicker(_ template: GridTemplate) -> Bool {
        dragSnapPickerTemplateIDs.contains(template.id)
    }

    func setInDragSnapPicker(_ included: Bool, for template: GridTemplate) {
        if included {
            guard customTemplates.contains(where: { $0.id == template.id }) else { return }
            dragSnapPickerTemplateIDs.insert(template.id)
        } else {
            dragSnapPickerTemplateIDs.remove(template.id)
        }
        saveDragSnapPickerTemplates()
    }

    func toggleInDragSnapPicker(_ template: GridTemplate) {
        setInDragSnapPicker(!isInDragSnapPicker(template), for: template)
    }

    private func saveDragSnapPickerTemplates() {
        if startsServices {
            UserDefaults.standard.set(dragSnapPickerTemplateIDs.map(\.uuidString).sorted(), forKey: Self.dragSnapPickerTemplatesKey)
        }
        logger.info("Custom layouts pinned to Drag to Snap bar: \(self.dragSnapPickerTemplateIDs.count)")
    }

    // MARK: - Layout from Windows
    
    /// Save where the windows of a screen are now as a custom layout (only their places, not the windows)
    /// - Parameters:
    ///   - screen: The screen to read, the active one if nil
    @discardableResult
    func createLayoutFromWindows(name: String, on screen: NSScreen? = nil) -> Bool {
        let screen = screen ?? screenForAction()
        let currentWindows = windowsForNewLayout(on: screen)
        
        guard !currentWindows.isEmpty else {
            logger.warning("No windows to make a layout from")
            return false
        }
        
        let screenFrame = screenManager.visibleFrame(for: screen)
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        
        let zones = currentWindows.enumerated().map { index, window in
            Zone(
                relativeFrame: Self.snapshotRelativeFrame(of: window.frame, in: screenFrame, primaryScreenHeight: primaryScreenHeight),
                fillOrder: index
            )
        }
        
        let template = GridTemplate(
            name: name,
            icon: "square.grid.2x2",
            zones: zones
        )
        
        guard persistCustomTemplates(customTemplates + [template]) else { return false }
        logger.info("Created layout '\(name)' from \(zones.count) windows")
        
        return true
    }
    
    /// A window frame in CG coordinates (top-left origin of the primary display) as a zone frame
    /// (0.0-1.0, bottom-left origin) inside `visibleFrame` (AppKit coordinates), kept inside it.
    nonisolated static func snapshotRelativeFrame(of cgFrame: CGRect, in visibleFrame: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        let appKitY = primaryScreenHeight - cgFrame.origin.y - cgFrame.height
        
        let relativeX = (cgFrame.origin.x - visibleFrame.origin.x) / visibleFrame.width
        let relativeY = (appKitY - visibleFrame.origin.y) / visibleFrame.height
        let relativeWidth = cgFrame.width / visibleFrame.width
        let relativeHeight = cgFrame.height / visibleFrame.height
        
        return CGRect(
            x: max(0, min(relativeX, 1.0 - relativeWidth)),
            y: max(0, min(relativeY, 1.0 - relativeHeight)),
            width: min(relativeWidth, 1.0),
            height: min(relativeHeight, 1.0)
        )
    }
    
    /// Ask for a name, then save where the windows of a screen are as a new layout
    /// - Parameter screen: The screen to read, the active one if nil
    func createLayoutFromWindowsAskingName(on screen: NSScreen? = nil) {
        // Before the prompt: it becomes the key window and can move the active screen
        let screen = screen ?? screenForAction()
        guard !windowsForNewLayout(on: screen).isEmpty else {
            NSSound.beep()
            showInfoAlert(title: "No Windows Here", message: "Open and arrange windows on this display first")
            return
        }
        guard let name = askName(
            title: "Create Layout from Windows",
            message: "Saves where the windows on this display are as a new layout. Only their places are kept, not the apps",
            button: "Create",
            initial: newLayoutFromWindowsName()
        ) else { return }
        if !createLayoutFromWindows(name: name, on: screen) {
            showInfoAlert(title: "Couldn’t Save Layout", message: "Your windows are unchanged. Try saving again.")
        }
    }
    
    func canPopulateTempZonesFromWindows(on screen: NSScreen? = nil) -> Bool {
        let targetScreen = screen ?? screenForAction()
        return !windowsForNewLayout(on: targetScreen).isEmpty
    }

    @discardableResult
    func populateTempZonesFromOpenWindows(on screen: NSScreen? = nil) -> Int {
        let targetScreen = screen ?? screenForAction()
        let currentWindows = windowsForNewLayout(on: targetScreen)
        guard !currentWindows.isEmpty else { return 0 }

        let screenFrame = screenManager.visibleFrame(for: targetScreen)
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? targetScreen.frame.height

        tempZones = currentWindows.enumerated().map { index, window in
            Zone(
                relativeFrame: Self.snapshotRelativeFrame(
                    of: window.frame,
                    in: screenFrame,
                    primaryScreenHeight: primaryScreenHeight
                ),
                fillOrder: index
            )
        }
        logger.info("Populated \(self.tempZones.count) temp zones from open windows")
        return tempZones.count
    }

    private func windowsForNewLayout(on screen: NSScreen) -> [WindowInfo] {
        let screenID = screenManager.identifier(for: screen)
        return windowManager.enumerateWindows().filter { window in
            screenManager.identifier(for: screenManager.screen(for: window)) == screenID
        }
    }
    
    /// A default name for a layout made from windows, with the time
    func newLayoutFromWindowsName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, HH:mm"
        return "Layout \(formatter.string(from: Date()))"
    }
}
