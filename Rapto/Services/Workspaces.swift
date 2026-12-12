//
//  Workspaces.swift
//  Rapto
//
//  A workspace remembers the apps of one desktop, on every display, and where
//  each one goes. Opening it brings those apps back into the same places,
//  launching the ones that are not running.
//

import AppKit

// MARK: - Model

struct Workspace: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var screens: [Screen]

    struct Screen: Codable, Equatable {
        var screenID: String
        /// Stays the same when the display is reconnected, unlike `screenID`.
        var displayUUID: String?
        var displayName: String?
        /// The layout the windows were in. Nil when they were placed freely.
        var templateID: UUID?
        var slots: [Slot]
    }

    struct Slot: Codable, Equatable {
        /// Relative to the screen's visible frame, with the origin at the top left.
        var frame: CGRect
        /// The front window's app first, then the rest of the group.
        var apps: [App]
    }

    struct App: Codable, Equatable, Hashable {
        var bundleID: String?
        var name: String

        var key: String { bundleID ?? name }
    }

    var appCount: Int {
        screens.reduce(0) { $0 + $1.slots.reduce(0) { $0 + $1.apps.count } }
    }
}

nonisolated struct WorkspaceOpenTarget: Equatable, Sendable {
    let screenID: String
    let displayID: String
    var spaceID: String
    let expectsManualMode: Bool
    var expectedMode: TilingMode? = nil
    /// Locked after `placeWorkspace` so switching layouts inside Manual cancels the 1.0s settle reapply.
    var expectedTemplateID: UUID? = nil
}

nonisolated struct PendingWorkspaceOpen: Equatable, Sendable {
    let generation: UInt64
    let workspaceID: UUID
    var targets: [WorkspaceOpenTarget]
    /// Displays currently being switched or created by Workspace preparation itself.
    /// Desktop or mode changes on any targeted display outside this set cancel the open immediately.
    var preparingDisplayIDs: Set<String> = []
    /// True when macOS "Displays have separate Spaces" is turned off so all displays share one desktop.
    var sharesSingleDesktop: Bool = false
}

@MainActor
enum WorkspaceOpenGuard {
    nonisolated struct LiveScreenState: Equatable, Sendable {
        let screenID: String
        let displayID: String
        /// Authoritative Space ID for this specific display (`nil` if Spaces query omitted this display).
        let spaceID: String?
        let mode: TilingMode
        /// Currently active Manual/Auto layout template ID on this screen, when available.
        let activeTemplateID: UUID?

        init(
            screenID: String,
            displayID: String,
            spaceID: String?,
            mode: TilingMode,
            activeTemplateID: UUID? = nil
        ) {
            self.screenID = screenID
            self.displayID = displayID
            self.spaceID = spaceID
            self.mode = mode
            self.activeTemplateID = activeTemplateID
        }
    }

    nonisolated enum Decision: Equatable, Sendable {
        case proceed
        case cancel(reason: String)
    }

    static func evaluate(
        generation: UInt64,
        currentGeneration: UInt64,
        isPaused: Bool,
        isUserSessionActive: Bool,
        syncResult: SpaceManager.SyncResult = .unchanged,
        targets: [WorkspaceOpenTarget],
        liveScreens: [LiveScreenState],
        preparingDisplayIDs: Set<String> = []
    ) -> Decision {
        guard generation == currentGeneration else {
            return .cancel(reason: "superseded")
        }
        guard !isPaused else {
            return .cancel(reason: "paused")
        }
        guard isUserSessionActive else {
            return .cancel(reason: "session inactive")
        }
        guard syncResult != .unavailable else {
            return .cancel(reason: "desktop state unavailable")
        }
        guard !targets.isEmpty else {
            return .cancel(reason: "no targets")
        }
        for target in targets {
            guard let live = liveScreens.first(where: { $0.screenID == target.screenID }) else {
                return .cancel(reason: "display \(target.screenID) disconnected")
            }
            if preparingDisplayIDs.contains(target.displayID) {
                continue
            }
            guard let liveSpaceID = live.spaceID else {
                return .cancel(reason: "desktop unavailable for \(target.screenID)")
            }
            guard liveSpaceID == target.spaceID else {
                return .cancel(reason: "desktop changed on \(target.screenID) (\(target.spaceID) -> \(liveSpaceID))")
            }
            if let expectedMode = target.expectedMode {
                guard live.mode == expectedMode else {
                    return .cancel(reason: "mode changed on \(target.screenID) (\(expectedMode.rawValue) -> \(live.mode.rawValue))")
                }
            }
            if let expectedTemplateID = target.expectedTemplateID {
                guard live.activeTemplateID == expectedTemplateID else {
                    return .cancel(reason: "layout changed on \(target.screenID)")
                }
            }
        }
        return .proceed
    }

    /// Validates that non-switched target screens captured before a Desktops Bar menu switch
    /// stayed connected on the same authoritative desktop and mode once the switch completed.
    static func validateLockedTargets(
        _ lockedTargets: [WorkspaceOpenTarget],
        liveScreens: [LiveScreenState]
    ) -> Bool {
        for target in lockedTargets {
            guard let live = liveScreens.first(where: { $0.screenID == target.screenID }),
                  let liveSpaceID = live.spaceID,
                  liveSpaceID == target.spaceID else {
                return false
            }
            if let expectedMode = target.expectedMode, live.mode != expectedMode {
                return false
            }
        }
        return true
    }

    /// Rebinds only displays that just completed preparation (`switchedDisplayIDs`) to their
    /// confirmed authoritative `spaceID` (verifying `expectedLandedSpaceKey` when known) and locks
    /// their live mode, while verifying every non-switched target stayed on its original screen,
    /// desktop, and mode.
    static func rebindPreparedTargets(
        _ targets: [WorkspaceOpenTarget],
        switchedDisplayIDs: Set<String>,
        expectedLandedSpaceKey: String? = nil,
        liveScreens: [LiveScreenState]
    ) -> [WorkspaceOpenTarget]? {
        var updated: [WorkspaceOpenTarget] = []
        updated.reserveCapacity(targets.count)
        for target in targets {
            guard let live = liveScreens.first(where: { $0.screenID == target.screenID }),
                  let liveSpaceID = live.spaceID else {
                return nil
            }
            var rebound = target
            if switchedDisplayIDs.contains(target.displayID) {
                if let expectedLandedSpaceKey, liveSpaceID != expectedLandedSpaceKey {
                    return nil
                }
                rebound.spaceID = liveSpaceID
                rebound.expectedMode = live.mode
            } else {
                guard liveSpaceID == target.spaceID else { return nil }
                if let expectedMode = target.expectedMode, live.mode != expectedMode {
                    return nil
                }
            }
            updated.append(rebound)
        }
        return updated
    }

    static func shouldCancel(
        pending: PendingWorkspaceOpen,
        onDisplaySpaceChange displayID: String,
        newSpaceID: String
    ) -> Bool {
        if pending.sharesSingleDesktop {
            guard pending.preparingDisplayIDs.isEmpty else { return false }
            return pending.targets.contains { $0.spaceID != newSpaceID }
        }
        return pending.targets.contains {
            $0.displayID == displayID
                && !pending.preparingDisplayIDs.contains(displayID)
                && $0.spaceID != newSpaceID
        }
    }

    static func shouldCancel(
        pending: PendingWorkspaceOpen,
        onModeChangeForScreenID screenID: String,
        newMode: TilingMode
    ) -> Bool {
        pending.targets.contains { target in
            guard target.screenID == screenID,
                  !pending.preparingDisplayIDs.contains(target.displayID) else {
                return false
            }
            if let expectedMode = target.expectedMode {
                return expectedMode != newMode
            }
            return false
        }
    }

    /// Restricts polling candidates so an unrelated app window revealed on a non-target display
    /// during preparation or polling is never pulled onto a target display or recorded in `WorkspaceSession.windowIDs`.
    static func eligibleWindowsForPlacement(
        _ windows: [WindowInfo],
        targetScreenIDs: Set<String>,
        initialMatchedWindowIDs: Set<CGWindowID>,
        initialVisibleWindowIDs: Set<CGWindowID>,
        launchedAppKeys: Set<String>,
        screenIDForWindow: (WindowInfo) -> String,
        appKeyForWindow: (WindowInfo) -> String
    ) -> [WindowInfo] {
        windows.filter { window in
            if targetScreenIDs.contains(screenIDForWindow(window)) {
                return true
            }
            if initialMatchedWindowIDs.contains(window.windowID) {
                return true
            }
            return launchedAppKeys.contains(appKeyForWindow(window))
                && !initialVisibleWindowIDs.contains(window.windowID)
        }
    }

    /// Restricts the 1s post-launch settle pass to fresh windows that are still alive on the
    /// same target display where they were placed (never yanking back a window the user dragged away).
    static func eligibleWindowsForPostLaunchSettle(
        _ placedFresh: [(window: WindowInfo, frame: CGRect, screenID: String)],
        liveWindows: [WindowInfo],
        screenIDForWindow: (WindowInfo) -> String
    ) -> [(window: WindowInfo, frame: CGRect, screenID: String)] {
        let liveByID = Dictionary(liveWindows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        return placedFresh.filter { item in
            guard let live = liveByID[item.window.windowID] else { return false }
            return screenIDForWindow(live) == item.screenID
        }
    }

    /// Matches windows to workspace slots, preserving initially matched window IDs per slot so a second
    /// window of the same app appearing during polling cannot replace the original.
    static func matchWindowsBySlot(
        parts: [Workspace.Screen],
        targets: [WorkspaceOpenTarget],
        windows: [WindowInfo],
        pinnedWindowIDs: [[[CGWindowID?]]]? = nil,
        screenIDForWindow: (WindowInfo) -> String,
        appKeyForWindow: (WindowInfo) -> String
    ) -> [[[WindowInfo?]]] {
        let windowsByID = Dictionary(windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        var used = Set<CGWindowID>()
        var resolved: [[[WindowInfo?]]] = parts.map { part in
            part.slots.map { slot in Array(repeating: nil, count: slot.apps.count) }
        }

        // Pass 1: reserve still-alive pinned windows in their original slots first.
        if let pinnedWindowIDs {
            for (targetIndex, part) in parts.enumerated()
            where targetIndex < targets.count && targetIndex < pinnedWindowIDs.count {
                for (slotIndex, slot) in part.slots.enumerated()
                where slotIndex < pinnedWindowIDs[targetIndex].count {
                    for (appIndex, app) in slot.apps.enumerated()
                    where appIndex < pinnedWindowIDs[targetIndex][slotIndex].count {
                        guard let pinnedID = pinnedWindowIDs[targetIndex][slotIndex][appIndex],
                              !used.contains(pinnedID),
                              let window = windowsByID[pinnedID],
                              appKeyForWindow(window) == app.key else { continue }
                        used.insert(pinnedID)
                        resolved[targetIndex][slotIndex][appIndex] = window
                    }
                }
            }
        }

        // Pass 2: fill only slots that were NOT already pinned to a concrete window (a pinned window
        // that disappeared — e.g. minimized or closed during polling — is never replaced by another window).
        for (targetIndex, (part, target)) in zip(parts, targets).enumerated() {
            for (slotIndex, slot) in part.slots.enumerated() {
                for (appIndex, app) in slot.apps.enumerated() where resolved[targetIndex][slotIndex][appIndex] == nil {
                    if let pinnedWindowIDs,
                       targetIndex < pinnedWindowIDs.count,
                       slotIndex < pinnedWindowIDs[targetIndex].count,
                       appIndex < pinnedWindowIDs[targetIndex][slotIndex].count,
                       pinnedWindowIDs[targetIndex][slotIndex][appIndex] != nil {
                        continue
                    }
                    let candidates = windows.filter { !used.contains($0.windowID) && appKeyForWindow($0) == app.key }
                    let window = candidates.first { screenIDForWindow($0) == target.screenID }
                        ?? candidates.first
                    if let window {
                        used.insert(window.windowID)
                        resolved[targetIndex][slotIndex][appIndex] = window
                    }
                }
            }
        }

        return resolved
    }

    /// Matches windows to workspace slots, preferring windows already on each target's display.
    static func matchWindows(
        parts: [Workspace.Screen],
        targets: [WorkspaceOpenTarget],
        windows: [WindowInfo],
        pinnedWindowIDs: [[[CGWindowID?]]]? = nil,
        screenIDForWindow: (WindowInfo) -> String,
        appKeyForWindow: (WindowInfo) -> String
    ) -> [[[WindowInfo]]] {
        matchWindowsBySlot(
            parts: parts,
            targets: targets,
            windows: windows,
            pinnedWindowIDs: pinnedWindowIDs,
            screenIDForWindow: screenIDForWindow,
            appKeyForWindow: appKeyForWindow
        ).map { targetSlots in
            targetSlots.map { slotMatches in slotMatches.compactMap { $0 } }
        }
    }
}

@MainActor
struct WorkspaceOpenEnvironment {
    var currentGeneration: () -> UInt64
    var bumpGeneration: () -> Void
    var getPending: () -> PendingWorkspaceOpen?
    var setPending: (PendingWorkspaceOpen?) -> Void
    var allocateNavigationHandle: () -> SpaceBarNavigationHandle
    var getNavigationHandle: () -> SpaceBarNavigationHandle?
    var setNavigationHandle: (SpaceBarNavigationHandle?) -> Void
    var cancelDesktopNavigation: (SpaceBarNavigationHandle) -> Void
    var isPaused: () -> Bool
    var isUserSessionActive: () -> Bool
    var syncSpaces: () -> SpaceManager.SyncResult
    var liveScreens: () -> [WorkspaceOpenGuard.LiveScreenState]
    var switchDisplayToDesktop: (
        _ displayID: String,
        _ emptyDesktop: UInt64?,
        _ handle: SpaceBarNavigationHandle,
        _ completion: @escaping (SpaceBarNavigationOutcome) -> Void
    ) -> Void
    var setModeToManual: (_ screenID: String) -> Bool
    var enumerateWindows: () -> [WindowInfo]
    var isWindowFloating: (CGWindowID) -> Bool = { _ in false }
    var screenIDForWindow: (WindowInfo) -> String
    var appKeyForWindow: (WindowInfo) -> String
    var launchMissingApps: (_ targets: [WorkspaceOpenTarget], _ parts: [Workspace.Screen], _ matched: [[[WindowInfo]]]) -> Set<String>
    var placeWorkspace: (_ targets: [WorkspaceOpenTarget], _ parts: [Workspace.Screen], _ matched: [[[WindowInfo]]]) -> [(window: WindowInfo, frame: CGRect, screenID: String)]
    var recordSessionWindowIDs: (_ workspaceID: UUID, _ windowIDs: Set<CGWindowID>) -> Void
    var reapplyWindowFrame: (_ window: WindowInfo, _ frame: CGRect) -> Void
    var schedule: (_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> Void
    var now: () -> Date
}

@MainActor
enum WorkspaceOpenCoordinator {

    static func run(
        workspace: Workspace,
        parts: [Workspace.Screen],
        initialTargets: [WorkspaceOpenTarget],
        separatelyOn displays: [(displayID: String, emptyDesktop: UInt64?)],
        sharesSingleDesktop: Bool = false,
        baselineWindows: [WindowInfo]? = nil,
        generation: UInt64,
        env: WorkspaceOpenEnvironment
    ) {
        guard parts.count == initialTargets.count, !initialTargets.isEmpty else { return }
        let targetScreenIDs = Set(initialTargets.map(\.screenID))
        let prePrepWindows = baselineWindows ?? env.enumerateWindows()
        let prePrepVisibleWindowIDs = Set(prePrepWindows.map(\.windowID))
        let allowedNonTargetWindowIDs = Set(
            prePrepWindows
                .filter { !targetScreenIDs.contains(env.screenIDForWindow($0)) }
                .map(\.windowID)
        )
        prepareDisplays(
            workspace: workspace,
            parts: parts,
            targets: initialTargets,
            remainingDisplays: displays,
            sharesSingleDesktop: sharesSingleDesktop,
            prePrepVisibleWindowIDs: prePrepVisibleWindowIDs,
            allowedNonTargetWindowIDs: allowedNonTargetWindowIDs,
            generation: generation,
            env: env
        )
    }

    private static func abort(generation: UInt64, workspaceName: String, reason: String, env: WorkspaceOpenEnvironment) {
        debugLog("Workspaces", "Aborted opening '\(workspaceName)' (gen=\(generation)): \(reason)")
        if env.getPending()?.generation == generation {
            env.setPending(nil)
        }
        if env.currentGeneration() == generation {
            env.bumpGeneration()
            if let handle = env.getNavigationHandle() {
                env.setNavigationHandle(nil)
                env.cancelDesktopNavigation(handle)
            }
        }
    }

    private static func prepareDisplays(
        workspace: Workspace,
        parts: [Workspace.Screen],
        targets: [WorkspaceOpenTarget],
        remainingDisplays: [(displayID: String, emptyDesktop: UInt64?)],
        sharesSingleDesktop: Bool,
        prePrepVisibleWindowIDs: Set<CGWindowID>,
        allowedNonTargetWindowIDs: Set<CGWindowID>,
        generation: UInt64,
        env: WorkspaceOpenEnvironment
    ) {
        let activePreparingIDs: Set<String>
        if let nextDisplay = remainingDisplays.first {
            activePreparingIDs = sharesSingleDesktop
                ? Set(targets.map(\.displayID))
                : [nextDisplay.displayID]
        } else {
            activePreparingIDs = []
        }

        if env.currentGeneration() == generation {
            env.setPending(
                PendingWorkspaceOpen(
                    generation: generation,
                    workspaceID: workspace.id,
                    targets: targets,
                    preparingDisplayIDs: activePreparingIDs,
                    sharesSingleDesktop: sharesSingleDesktop
                )
            )
        }

        let syncResult = env.syncSpaces()
        let decision = WorkspaceOpenGuard.evaluate(
            generation: generation,
            currentGeneration: env.currentGeneration(),
            isPaused: env.isPaused(),
            isUserSessionActive: env.isUserSessionActive(),
            syncResult: syncResult,
            targets: targets,
            liveScreens: env.liveScreens(),
            preparingDisplayIDs: activePreparingIDs
        )
        if case .cancel(let reason) = decision {
            abort(generation: generation, workspaceName: workspace.name, reason: reason, env: env)
            return
        }

        guard let (displayID, emptyDesktop) = remainingDisplays.first else {
            startPlacement(
                workspace: workspace,
                parts: parts,
                targets: targets,
                sharesSingleDesktop: sharesSingleDesktop,
                prePrepVisibleWindowIDs: prePrepVisibleWindowIDs,
                allowedNonTargetWindowIDs: allowedNonTargetWindowIDs,
                generation: generation,
                env: env
            )
            return
        }

        let rest = Array(remainingDisplays.dropFirst())
        let handle = env.allocateNavigationHandle()
        env.setNavigationHandle(handle)
        env.switchDisplayToDesktop(displayID, emptyDesktop, handle) { outcome in
            if env.getNavigationHandle() == handle {
                env.setNavigationHandle(nil)
            }
            guard generation == env.currentGeneration() else { return }
            switch outcome {
            case .failed(let reason):
                abort(generation: generation, workspaceName: workspace.name, reason: "desktop preparation failed: \(reason)", env: env)
            case .cancelled:
                abort(generation: generation, workspaceName: workspace.name, reason: "desktop preparation cancelled", env: env)
            case .completed(let landedSpaceKey):
                let postSync = env.syncSpaces()
                guard generation == env.currentGeneration(),
                      !env.isPaused(),
                      env.isUserSessionActive(),
                      postSync != .unavailable else {
                    abort(generation: generation, workspaceName: workspace.name, reason: "invalid state after desktop preparation", env: env)
                    return
                }
                guard let reboundTargets = WorkspaceOpenGuard.rebindPreparedTargets(
                    targets,
                    switchedDisplayIDs: activePreparingIDs,
                    expectedLandedSpaceKey: landedSpaceKey,
                    liveScreens: env.liveScreens()
                ) else {
                    abort(generation: generation, workspaceName: workspace.name, reason: "target display or desktop changed during preparation", env: env)
                    return
                }
                prepareDisplays(
                    workspace: workspace,
                    parts: parts,
                    targets: reboundTargets,
                    remainingDisplays: rest,
                    sharesSingleDesktop: sharesSingleDesktop,
                    prePrepVisibleWindowIDs: prePrepVisibleWindowIDs,
                    allowedNonTargetWindowIDs: allowedNonTargetWindowIDs,
                    generation: generation,
                    env: env
                )
            }
        }
    }

    private static func startPlacement(
        workspace: Workspace,
        parts: [Workspace.Screen],
        targets initialTargets: [WorkspaceOpenTarget],
        sharesSingleDesktop: Bool,
        prePrepVisibleWindowIDs: Set<CGWindowID>,
        allowedNonTargetWindowIDs: Set<CGWindowID>,
        generation: UInt64,
        env: WorkspaceOpenEnvironment
    ) {
        let syncResult = env.syncSpaces()
        let preModeDecision = WorkspaceOpenGuard.evaluate(
            generation: generation,
            currentGeneration: env.currentGeneration(),
            isPaused: env.isPaused(),
            isUserSessionActive: env.isUserSessionActive(),
            syncResult: syncResult,
            targets: initialTargets,
            liveScreens: env.liveScreens()
        )
        if case .cancel(let reason) = preModeDecision {
            abort(generation: generation, workspaceName: workspace.name, reason: reason, env: env)
            return
        }

        var targets = initialTargets
        let liveBeforeMode = env.liveScreens()
        var modeChanged = false
        for target in targets where target.expectsManualMode {
            if let live = liveBeforeMode.first(where: { $0.screenID == target.screenID }),
               live.mode != .manualAssignment {
                if env.setModeToManual(target.screenID) {
                    modeChanged = true
                }
            }
        }

        guard generation == env.currentGeneration(),
              !env.isPaused(),
              env.isUserSessionActive() else {
            abort(generation: generation, workspaceName: workspace.name, reason: "cancelled during mode setup", env: env)
            return
        }

        let liveAfterMode = env.liveScreens()
        for index in targets.indices {
            guard let live = liveAfterMode.first(where: { $0.screenID == targets[index].screenID }),
                  let liveSpaceID = live.spaceID,
                  liveSpaceID == targets[index].spaceID else {
                abort(generation: generation, workspaceName: workspace.name, reason: "target changed during mode setup", env: env)
                return
            }
            if targets[index].expectsManualMode && live.mode != .manualAssignment {
                abort(generation: generation, workspaceName: workspace.name, reason: "target did not enter Manual mode", env: env)
                return
            }
            targets[index].expectedMode = live.mode
        }

        env.setPending(
            PendingWorkspaceOpen(
                generation: generation,
                workspaceID: workspace.id,
                targets: targets,
                preparingDisplayIDs: [],
                sharesSingleDesktop: sharesSingleDesktop
            )
        )

        let targetScreenIDs = Set(targets.map(\.screenID))
        let initialWindows = env.enumerateWindows()
        let baselineVisibleWindowIDs = prePrepVisibleWindowIDs.union(initialWindows.map(\.windowID))
        let initialEligibleWindows = initialWindows.filter { window in
            !env.isWindowFloating(window.windowID)
                && (targetScreenIDs.contains(env.screenIDForWindow(window))
                    || allowedNonTargetWindowIDs.contains(window.windowID))
        }
        let initialSlotMatches = WorkspaceOpenGuard.matchWindowsBySlot(
            parts: parts,
            targets: targets,
            windows: initialEligibleWindows,
            pinnedWindowIDs: nil,
            screenIDForWindow: env.screenIDForWindow,
            appKeyForWindow: env.appKeyForWindow
        )
        let initialMatched: [[[WindowInfo]]] = initialSlotMatches.map { targetSlots in
            targetSlots.map { slotMatches in slotMatches.compactMap { $0 } }
        }
        let pinnedWindowIDs: [[[CGWindowID?]]] = initialSlotMatches.map { targetSlots in
            targetSlots.map { slotMatches in slotMatches.map { $0?.windowID } }
        }
        let initialMatchedWindowIDs = Set(initialMatched.joined().joined().map(\.windowID))
        let launched = env.launchMissingApps(targets, parts, initialMatched)
        debugLog("Workspaces", "Opening '\(workspace.name)': \(targets.count) screens, launching \(launched.count) apps (gen=\(generation))")

        let firstTry: TimeInterval = modeChanged || !launched.isEmpty ? 0.5 : 0
        let deadline = env.now().addingTimeInterval(10)
        env.schedule(firstTry) {
            placeWhenReady(
                workspace: workspace,
                parts: parts,
                targets: targets,
                pinnedWindowIDs: pinnedWindowIDs,
                initialMatchedWindowIDs: initialMatchedWindowIDs,
                initialVisibleWindowIDs: baselineVisibleWindowIDs,
                launched: launched,
                deadline: deadline,
                generation: generation,
                env: env
            )
        }
    }

    private static func placeWhenReady(
        workspace: Workspace,
        parts: [Workspace.Screen],
        targets: [WorkspaceOpenTarget],
        pinnedWindowIDs: [[[CGWindowID?]]],
        initialMatchedWindowIDs: Set<CGWindowID>,
        initialVisibleWindowIDs: Set<CGWindowID>,
        launched: Set<String>,
        deadline: Date,
        generation: UInt64,
        env: WorkspaceOpenEnvironment
    ) {
        let syncResult = env.syncSpaces()
        let decision = WorkspaceOpenGuard.evaluate(
            generation: generation,
            currentGeneration: env.currentGeneration(),
            isPaused: env.isPaused(),
            isUserSessionActive: env.isUserSessionActive(),
            syncResult: syncResult,
            targets: targets,
            liveScreens: env.liveScreens()
        )
        if case .cancel(let reason) = decision {
            abort(generation: generation, workspaceName: workspace.name, reason: reason, env: env)
            return
        }

        let targetScreenIDs = Set(targets.map(\.screenID))
        let nonFloatingWindows = env.enumerateWindows().filter { !env.isWindowFloating($0.windowID) }
        let eligibleWindows = WorkspaceOpenGuard.eligibleWindowsForPlacement(
            nonFloatingWindows,
            targetScreenIDs: targetScreenIDs,
            initialMatchedWindowIDs: initialMatchedWindowIDs,
            initialVisibleWindowIDs: initialVisibleWindowIDs,
            launchedAppKeys: launched,
            screenIDForWindow: env.screenIDForWindow,
            appKeyForWindow: env.appKeyForWindow
        )
        let slotMatches = WorkspaceOpenGuard.matchWindowsBySlot(
            parts: parts,
            targets: targets,
            windows: eligibleWindows,
            pinnedWindowIDs: pinnedWindowIDs,
            screenIDForWindow: env.screenIDForWindow,
            appKeyForWindow: env.appKeyForWindow
        )
        let matched: [[[WindowInfo]]] = slotMatches.map { targetSlots in
            targetSlots.map { slotMatches in slotMatches.compactMap { $0 } }
        }
        var nextPinnedWindowIDs = pinnedWindowIDs
        for targetIndex in slotMatches.indices where targetIndex < nextPinnedWindowIDs.count {
            for slotIndex in slotMatches[targetIndex].indices where slotIndex < nextPinnedWindowIDs[targetIndex].count {
                for appIndex in slotMatches[targetIndex][slotIndex].indices where appIndex < nextPinnedWindowIDs[targetIndex][slotIndex].count {
                    if nextPinnedWindowIDs[targetIndex][slotIndex][appIndex] == nil,
                       let found = slotMatches[targetIndex][slotIndex][appIndex] {
                        nextPinnedWindowIDs[targetIndex][slotIndex][appIndex] = found.windowID
                    }
                }
            }
        }
        let foundKeys = Set(matched.joined().joined().map(env.appKeyForWindow))
        if !launched.isSubset(of: foundKeys), env.now() < deadline {
            env.schedule(0.4) {
                placeWhenReady(
                    workspace: workspace,
                    parts: parts,
                    targets: targets,
                    pinnedWindowIDs: nextPinnedWindowIDs,
                    initialMatchedWindowIDs: initialMatchedWindowIDs,
                    initialVisibleWindowIDs: initialVisibleWindowIDs,
                    launched: launched,
                    deadline: deadline,
                    generation: generation,
                    env: env
                )
            }
            return
        }

        let placed = env.placeWorkspace(targets, parts, matched)
        env.recordSessionWindowIDs(workspace.id, Set(placed.map(\.window.windowID)))
        let fresh = placed.filter { launched.contains(env.appKeyForWindow($0.window)) }
        if !fresh.isEmpty {
            let liveAfterPlace = env.liveScreens()
            var postPlaceTargets = targets
            for index in postPlaceTargets.indices {
                if let live = liveAfterPlace.first(where: { $0.screenID == postPlaceTargets[index].screenID }) {
                    postPlaceTargets[index].expectedTemplateID = live.activeTemplateID
                }
            }
            env.schedule(1.0) {
                let retrySync = env.syncSpaces()
                let retryDecision = WorkspaceOpenGuard.evaluate(
                    generation: generation,
                    currentGeneration: env.currentGeneration(),
                    isPaused: env.isPaused(),
                    isUserSessionActive: env.isUserSessionActive(),
                    syncResult: retrySync,
                    targets: postPlaceTargets,
                    liveScreens: env.liveScreens()
                )
                if case .cancel(let reason) = retryDecision {
                    abort(generation: generation, workspaceName: workspace.name, reason: "post-launch settle: \(reason)", env: env)
                    return
                }
                let liveWindows = env.enumerateWindows().filter { !env.isWindowFloating($0.windowID) }
                let stillEligible = WorkspaceOpenGuard.eligibleWindowsForPostLaunchSettle(
                    fresh,
                    liveWindows: liveWindows,
                    screenIDForWindow: env.screenIDForWindow
                )
                for item in stillEligible {
                    env.reapplyWindowFrame(item.window, item.frame)
                }
                if env.getPending()?.generation == generation {
                    env.setPending(nil)
                }
            }
        } else if env.getPending()?.generation == generation {
            env.setPending(nil)
        }
        debugLog("Workspaces", "Opened '\(workspace.name)': placed \(placed.count) windows (gen=\(generation))")
    }
}

/// Windows each workspace placed, so closing a workspace closes those windows and
/// not other windows of the same apps. Kept across Rapto restarts; window ids stay
/// valid while their app runs.
@MainActor
enum WorkspaceSession {
    private static let key = "workspaces.windows.v1"
    private static let bootKey = "workspaces.windows.boot"

    enum CloseSelection {
        /// Recorded window IDs from this boot session: never falls back to unrelated windows.
        case recorded([WindowSwitcherEntry])
        /// No recorded session (e.g. after a Mac restart): concrete candidates requiring user choice.
        case unrecordedCandidates([WindowSwitcherEntry])

        var entries: [WindowSwitcherEntry] {
            switch self {
            case .recorded(let list), .unrecordedCandidates(let list):
                return list
            }
        }

        var requiresWindowSelection: Bool {
            if case .unrecordedCandidates = self { return true }
            return false
        }
    }

    static var windowIDs: [UUID: Set<CGWindowID>] = load() {
        didSet {
            guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
            save(windowIDs)
        }
    }

    /// Expected window count per app key inside `workspace`.
    static func wantedAppCounts(for workspace: Workspace) -> [String: Int] {
        var wanted: [String: Int] = [:]
        for app in workspace.screens.flatMap(\.slots).flatMap(\.apps) {
            wanted[app.key, default: 0] += 1
        }
        return wanted
    }

    /// Resolves each PID's bundle identifier once per snapshot instead of querying NSRunningApplication repeatedly.
    static func makeAppKeyLookup(for entries: [WindowSwitcherEntry]) -> (WindowSwitcherEntry) -> String {
        var bundleIDByPID: [pid_t: String] = [:]
        for entry in entries where bundleIDByPID[entry.window.pid] == nil {
            if let bundleID = NSRunningApplication(processIdentifier: entry.window.pid)?.bundleIdentifier {
                bundleIDByPID[entry.window.pid] = bundleID
            }
        }
        return { entry in
            bundleIDByPID[entry.window.pid] ?? entry.appName
        }
    }

    /// The recorded windows that still belong to one of the workspace's apps. Window ids start
    /// over in a new login session, so an id alone can point at another app's window.
    static func recordedWindows(
        in entries: [WindowSwitcherEntry],
        recorded: Set<CGWindowID>,
        appKeys: Set<String>,
        appKey: (WindowSwitcherEntry) -> String
    ) -> [WindowSwitcherEntry] {
        entries.filter { recorded.contains($0.window.windowID) && appKeys.contains(appKey($0)) }
    }

    /// Determines which windows may be closed for `workspace`.
    /// When `recorded` is non-nil (even empty, e.g. after all recorded windows were closed or minimized),
    /// only those exact recorded windows are returned — never substituting unrelated windows of the same app.
    /// When `recorded` is nil (legacy/post-restart session), returns matching-app candidates on the best desktop
    /// so the user can choose specific windows before anything is closed.
    static func closeSelection(
        for workspace: Workspace,
        in entries: [WindowSwitcherEntry],
        recorded: Set<CGWindowID>?,
        appKey: (WindowSwitcherEntry) -> String
    ) -> CloseSelection {
        let wanted = wantedAppCounts(for: workspace)
        let appKeys = Set(wanted.keys)
        if let recorded {
            return .recorded(recordedWindows(in: entries, recorded: recorded, appKeys: appKeys, appKey: appKey))
        }

        var bestScore = 0
        var bestIsCurrent = false
        var bestEntries: [WindowSwitcherEntry] = []

        for spaceID in Set(entries.map(\.spaceID)) {
            let matchingOnSpace = entries.filter { $0.spaceID == spaceID && appKeys.contains(appKey($0)) }
            guard !matchingOnSpace.isEmpty else { continue }
            var remaining = wanted
            var score = 0
            for entry in matchingOnSpace {
                let key = appKey(entry)
                if let left = remaining[key], left > 0 {
                    remaining[key] = left - 1
                    score += 1
                }
            }
            let isCurrent = matchingOnSpace.first?.isOnCurrentDesktop == true
            if score > bestScore || (score == bestScore && isCurrent && !bestIsCurrent) {
                bestScore = score
                bestIsCurrent = isCurrent
                bestEntries = matchingOnSpace
            }
        }
        return .unrecordedCandidates(bestEntries)
    }

    /// Pre-checks unambiguous matches (no more open windows of an app than the workspace saved)
    /// and leaves ambiguous multi-window apps unchecked so the user deliberately picks the right window.
    static func defaultCheckedWindowIDs(
        for workspace: Workspace,
        candidates: [WindowSwitcherEntry],
        appKey: (WindowSwitcherEntry) -> String
    ) -> Set<CGWindowID> {
        let wanted = wantedAppCounts(for: workspace)
        var counts: [String: Int] = [:]
        for entry in candidates {
            counts[appKey(entry), default: 0] += 1
        }
        return Set(candidates.compactMap { entry in
            let key = appKey(entry)
            guard let expected = wanted[key], (counts[key] ?? 0) <= expected else { return nil }
            return entry.window.windowID
        })
    }

    /// Keeps recorded IDs for windows that failed to close or stayed open (e.g. cancelled save dialog),
    /// while preserving an empty Set once all recorded windows have closed.
    static func remainingAfterClose(
        recorded: Set<CGWindowID>,
        attempted: Set<CGWindowID>,
        stillOpen: Set<CGWindowID>
    ) -> Set<CGWindowID> {
        let actuallyClosed = attempted.subtracting(stillOpen)
        return recorded.subtracting(actuallyClosed)
    }

    /// Human-readable label for a window in Close Workspace confirmation and picker dialogs.
    static func windowDisplayLabel(for entry: WindowSwitcherEntry, resolvedTitle: String? = nil) -> String {
        let rawTitle = (resolvedTitle ?? (entry.lacksListedTitle ? nil : entry.window.title))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title: String? = (rawTitle?.isEmpty == false && rawTitle != entry.appName) ? rawTitle : nil
        let base = title.map { "\(entry.appName) — \($0)" } ?? entry.appName
        guard !entry.isOnCurrentDesktop else { return base }
        let desktop = entry.desktopNumber > 0 ? "Desktop \(entry.desktopNumber)" : "Other Desktop"
        return "\(base) (\(desktop))"
    }

    static func load(
        from defaults: UserDefaults = .standard,
        currentBootTime: Int? = nil
    ) -> [UUID: Set<CGWindowID>] {
        let effectiveBootTime = currentBootTime ?? bootTime
        guard defaults.integer(forKey: bootKey) == effectiveBootTime else {
            debugLog("Workspaces", "Mac restarted since the workspace windows were recorded, dropping them")
            return [:]
        }
        guard let stored = defaults.dictionary(forKey: key) as? [String: [UInt32]] else { return [:] }
        var result: [UUID: Set<CGWindowID>] = [:]
        for (id, windows) in stored {
            if let uuid = UUID(uuidString: id) { result[uuid] = Set(windows) }
        }
        return result
    }

    static func save(
        _ ids: [UUID: Set<CGWindowID>],
        to defaults: UserDefaults = .standard,
        currentBootTime: Int? = nil
    ) {
        let effectiveBootTime = currentBootTime ?? bootTime
        let stored = Dictionary(uniqueKeysWithValues: ids.map { ($0.key.uuidString, Array($0.value)) })
        defaults.set(stored, forKey: key)
        defaults.set(effectiveBootTime, forKey: bootKey)
    }

    private static let bootTime: Int = {
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        return sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0 ? Int(time.tv_sec) : 0
    }()
}

enum WorkspaceStorage {
    private static let key = "workspaces.v1"

    static func load(from store: UserDefaults = .standard) -> [Workspace] {
        guard let data = store.data(forKey: key),
              let workspaces = try? JSONDecoder().decode([Workspace].self, from: data) else { return [] }
        return workspaces.map { normalized($0) }
    }

    static func normalized(_ workspace: Workspace) -> Workspace {
        var copy = workspace
        for index in copy.screens.indices {
            copy.screens[index].templateID = PredefinedTemplates.canonicalOptionalID(for: copy.screens[index].templateID)
        }
        return copy
    }

    static func save(_ workspaces: [Workspace]) {
        guard let data = try? JSONEncoder().encode(workspaces) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

// MARK: - Saving and opening

extension AppState {

    /// Asks for a name and saves the windows on screen now as a workspace.
    /// A workspace with the same name is replaced.
    func saveWorkspaceFromScreen() {
        guard let captured = captureWorkspaceWithWindowIDs(named: "") else {
            NSSound.beep()
            showInfoAlert(
                title: "Nothing to Save",
                message: "Open the apps you want in this workspace and arrange them first"
            )
            return
        }
        guard let name = askName(
            title: "Save as Workspace",
            message: "Saves the apps on this desktop and where they are. Open it from the desktops bar or the Rapto menu to bring them back",
            button: "Save",
            initial: nextWorkspaceName()
        ) else { return }
        var workspace = captured.workspace
        workspace.name = name
        if let index = workspaces.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            workspace.id = workspaces[index].id
            workspaces[index] = workspace
        } else {
            workspaces.append(workspace)
        }
        WorkspaceSession.windowIDs[workspace.id] = captured.windowIDs
        debugLog("Workspaces", "Saved '\(name)': \(workspace.screens.count) screens, \(workspace.appCount) apps, \(captured.windowIDs.count) recorded windows")
    }

    func renameWorkspace(_ workspace: Workspace) {
        guard let name = askName(
            title: "Rename “\(workspace.name)”",
            message: "Only the name changes. The apps and their places stay as saved",
            button: "Rename",
            initial: workspace.name
        ), name != workspace.name else { return }
        if workspaces.contains(where: { $0.id != workspace.id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            NSSound.beep()
            showInfoAlert(title: "“\(name)” Already Exists", message: "Choose another name, or delete the other workspace first")
            return
        }
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }
        workspaces[index].name = name
    }

    func hasWindowsToClose(_ workspace: Workspace) -> Bool {
        let entries = spaceBarController.switcherWindows()
        let appKey = WorkspaceSession.makeAppKeyLookup(for: entries)
        return hasWindowsToClose(workspace, in: entries, appKey: appKey)
    }

    func hasWindowsToClose(
        _ workspace: Workspace,
        in entries: [WindowSwitcherEntry],
        appKey: (WindowSwitcherEntry) -> String
    ) -> Bool {
        !WorkspaceSession.closeSelection(
            for: workspace,
            in: entries,
            recorded: WorkspaceSession.windowIDs[workspace.id],
            appKey: appKey
        ).entries.isEmpty
    }

    private func resolveWindowTitles(for entries: [WindowSwitcherEntry]) -> [CGWindowID: String] {
        var byPID: [pid_t: Set<CGWindowID>] = [:]
        for entry in entries where entry.lacksListedTitle {
            byPID[entry.window.pid, default: []].insert(entry.window.windowID)
        }
        guard !byPID.isEmpty else { return [:] }
        return WindowTitleResolver.titles(for: byPID)
    }

    // MARK: - Workaround:
    // Cause: A window on a hidden desktop can't be reached through Accessibility, so it can't be closed from here.
    // Context: Rapto visits each desktop that has windows of the workspace, closes them
    //          and returns every display to the desktop it was showing before.
    /// Closes the workspace's windows wherever they are. Apps are not quit, and ask
    /// to save changes as usual.
    func closeWorkspace(_ workspace: Workspace) {
        guard !isPaused else { return }
        let capturedPauseGeneration = pauseGeneration
        let allEntries = spaceBarController.switcherWindows()
        let appKey = WorkspaceSession.makeAppKeyLookup(for: allEntries)
        let selection = WorkspaceSession.closeSelection(
            for: workspace,
            in: allEntries,
            recorded: WorkspaceSession.windowIDs[workspace.id],
            appKey: appKey
        )
        let candidates = selection.entries
        guard !candidates.isEmpty else {
            NSSound.beep()
            return
        }

        let resolvedTitles = resolveWindowTitles(for: candidates)
        let chosenEntries: [WindowSwitcherEntry]

        NSApp.activate(ignoringOtherApps: true)
        switch selection {
        case .recorded(let tracked):
            guard confirmClosingRecordedWindows(tracked, for: workspace, resolvedTitles: resolvedTitles) else { return }
            chosenEntries = tracked
        case .unrecordedCandidates(let unrecorded):
            let defaultChecked = WorkspaceSession.defaultCheckedWindowIDs(
                for: workspace,
                candidates: unrecorded,
                appKey: appKey
            )
            guard let picked = askUserToPickWindowsToClose(
                unrecorded,
                defaultChecked: defaultChecked,
                for: workspace,
                resolvedTitles: resolvedTitles
            ), !picked.isEmpty else { return }
            chosenEntries = picked
        }

        guard !isPaused, pauseGeneration == capturedPauseGeneration else { return }

        var groups: [(spaceID: UInt64, displayID: String, windowIDs: Set<CGWindowID>)] = []
        for entry in chosenEntries.sorted(by: { $0.isOnCurrentDesktop && !$1.isOnCurrentDesktop }) {
            if let index = groups.firstIndex(where: { $0.spaceID == entry.spaceID }) {
                groups[index].windowIDs.insert(entry.window.windowID)
            } else {
                groups.append((entry.spaceID, entry.displayID, [entry.window.windowID]))
            }
        }
        var homes: [String: UInt64] = [:]
        for group in groups where homes[group.displayID] == nil {
            homes[group.displayID] = spaceBarController.currentDesktopID(on: group.displayID)
        }
        debugLog("Workspaces", "Closing '\(workspace.name)': \(chosenEntries.count) windows on \(groups.count) desktops")
        closeWindows(in: groups, workspace: workspace, homes: homes, pauseGen: capturedPauseGeneration)
    }

    private func confirmClosingRecordedWindows(
        _ entries: [WindowSwitcherEntry],
        for workspace: Workspace,
        resolvedTitles: [CGWindowID: String]
    ) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Close “\(workspace.name)”?"
        let count = entries.count == 1 ? "1 window" : "\(entries.count) windows"
        let elsewhere = entries.contains { !$0.isOnCurrentDesktop }
            ? " Rapto switches to their desktop for a moment and brings you back."
            : ""
        let labels = entries.map {
            "• " + WorkspaceSession.windowDisplayLabel(for: $0, resolvedTitle: resolvedTitles[$0.window.windowID])
        }
        let maxListed = 8
        var listLines = Array(labels.prefix(maxListed))
        if labels.count > maxListed {
            listLines.append("• and \(labels.count - maxListed) more")
        }
        alert.informativeText = "Closes \(count):\(elsewhere)\n\n" + listLines.joined(separator: "\n")
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func askUserToPickWindowsToClose(
        _ candidates: [WindowSwitcherEntry],
        defaultChecked: Set<CGWindowID>,
        for workspace: Workspace,
        resolvedTitles: [CGWindowID: String]
    ) -> [WindowSwitcherEntry]? {
        let alert = NSAlert()
        alert.messageText = "Choose Windows to Close"
        let elsewhere = candidates.contains { !$0.isOnCurrentDesktop }
            ? " Rapto switches to their desktop for a moment and brings you back."
            : ""
        alert.informativeText = "Rapto does not have a record of which exact windows belonged to “\(workspace.name)”. Choose which windows to close:\(elsewhere)"
        let closeButton = alert.addButton(withTitle: "Close Selected")
        alert.addButton(withTitle: "Cancel")

        final class CheckboxCoordinator: NSObject {
            var checkboxes: [(entry: WindowSwitcherEntry, button: NSButton)] = []
            weak var closeButton: NSButton?

            @objc func selectionChanged() {
                closeButton?.isEnabled = checkboxes.contains { $0.button.state == .on }
            }
        }

        let coordinator = CheckboxCoordinator()
        coordinator.closeButton = closeButton

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        for entry in candidates {
            let label = WorkspaceSession.windowDisplayLabel(for: entry, resolvedTitle: resolvedTitles[entry.window.windowID])
            let button = NSButton(checkboxWithTitle: label, target: coordinator, action: #selector(CheckboxCoordinator.selectionChanged))
            button.state = defaultChecked.contains(entry.window.windowID) ? .on : .off
            button.lineBreakMode = .byTruncatingMiddle
            stack.addArrangedSubview(button)
            coordinator.checkboxes.append((entry, button))
        }
        coordinator.selectionChanged()

        let width: CGFloat = 340
        let contentHeight = CGFloat(candidates.count) * 24 + 8
        let containerHeight = min(max(contentHeight, 32), 220)

        final class FlippedView: NSView {
            override var isFlipped: Bool { true }
        }

        let documentView = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: max(contentHeight, containerHeight)))
        documentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -4),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: width - 8)
        ])

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: containerHeight))
        scrollView.documentView = documentView
        scrollView.hasVerticalScroller = contentHeight > containerHeight
        scrollView.drawsBackground = false
        scrollView.borderType = contentHeight > containerHeight ? .bezelBorder : .noBorder

        alert.accessoryView = scrollView
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return coordinator.checkboxes.compactMap { $0.button.state == .on ? $0.entry : nil }
    }

    private func closeWindows(
        in groups: [(spaceID: UInt64, displayID: String, windowIDs: Set<CGWindowID>)],
        workspace: Workspace, homes: [String: UInt64],
        pauseGen: UInt64
    ) {
        guard !isPaused, pauseGeneration == pauseGen else { return }
        guard let group = groups.first else {
            returnHome(Array(homes), pauseGen: pauseGen)
            return
        }
        let rest = Array(groups.dropFirst())
        spaceBarController.perform(on: group.spaceID, displayID: group.displayID) { [weak self] in
            guard let self, !self.isPaused, self.pauseGeneration == pauseGen else { return }
            let windows = self.windowManager.enumerateWindows().filter { group.windowIDs.contains($0.windowID) }
            let attemptedClosedIDs = Set(windows.filter { self.accessibilityService.closeWindow($0) }.map(\.windowID))
            debugLog("Workspaces", "Requested close for \(attemptedClosedIDs.count) of \(group.windowIDs.count) windows on desktop \(group.spaceID)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self else { return }
                if let recorded = WorkspaceSession.windowIDs[workspace.id] {
                    let stillOpen = Set(attemptedClosedIDs.filter { self.windowManager.windowExists($0) })
                    WorkspaceSession.windowIDs[workspace.id] = WorkspaceSession.remainingAfterClose(
                        recorded: recorded,
                        attempted: attemptedClosedIDs,
                        stillOpen: stillOpen
                    )
                }
                guard !self.isPaused, self.pauseGeneration == pauseGen else { return }
                self.closeWindows(in: rest, workspace: workspace, homes: homes, pauseGen: pauseGen)
            }
        }
    }

    /// One display at a time: a new switch cancels the one still in progress
    private func returnHome(_ homes: [(key: String, value: UInt64)], pauseGen: UInt64) {
        guard !isPaused, pauseGeneration == pauseGen, let (displayID, home) = homes.first else { return }
        let rest = Array(homes.dropFirst())
        spaceBarController.perform(on: home, displayID: displayID) { [weak self] in
            self?.returnHome(rest, pauseGen: pauseGen)
        }
    }

    func deleteWorkspace(_ workspace: Workspace) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Delete “\(workspace.name)”?"
        alert.informativeText = "Your apps and windows stay open"
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        workspaces.removeAll { $0.id == workspace.id }
        WorkspaceSession.windowIDs.removeValue(forKey: workspace.id)
    }

    /// Opens a workspace on a specific Desktops Bar desktop, capturing the pre-switch window
    /// baseline and locking any other targeted displays before `SpaceBarController.perform` runs
    /// so changes on another display during the switch cancel cleanly and never hijack windows.
    func requestOpenWorkspaceOnDesktop(_ workspace: Workspace, space: SpaceBarSpace, displayID: String) {
        guard !isPaused, UserSession.isActive else { return }
        let generation = beginWorkspaceOpenSession()
        guard spaceManager.syncSpacesResult() != .unavailable else {
            debugLog("Workspaces", "Aborted opening '\(workspace.name)': desktop state unavailable")
            return
        }

        let preSwitchWindows = windowManager.enumerateWindows()
        let sharesSingleDesktop = !NSScreen.screensHaveSeparateSpaces
        let preResolution = workspaceTargets(for: workspace)
        guard let preTargets = preResolution.targets else {
            debugLog("Workspaces", "Aborted opening '\(workspace.name)': authoritative desktop missing before desktop switch")
            return
        }
        let liveBeforeSwitch = liveWorkspaceScreenStates()
        let preparingDisplayIDs: Set<String> = sharesSingleDesktop
            ? Set(preTargets.map(\.displayID) + [displayID])
            : [displayID]

        var preOpenTargets: [WorkspaceOpenTarget] = []
        var lockedOtherTargets: [WorkspaceOpenTarget] = []
        for target in preTargets {
            guard let live = liveBeforeSwitch.first(where: { $0.screenID == target.screenID }) else { return }
            var openTarget = target.openTarget
            openTarget.expectedMode = live.mode
            preOpenTargets.append(openTarget)
            if !preparingDisplayIDs.contains(target.displayID) {
                lockedOtherTargets.append(openTarget)
            }
        }

        if !preOpenTargets.isEmpty {
            pendingWorkspaceOpen = PendingWorkspaceOpen(
                generation: generation,
                workspaceID: workspace.id,
                targets: preOpenTargets,
                preparingDisplayIDs: preparingDisplayIDs,
                sharesSingleDesktop: sharesSingleDesktop
            )
        }

        let handle = spaceBarController.allocateNavigationHandle()
        workspaceOpenNavigationHandle = handle
        spaceBarController.perform(on: space.id, displayID: displayID, handle: handle) { [weak self] outcome in
            guard let self else { return }
            if self.workspaceOpenNavigationHandle == handle {
                self.workspaceOpenNavigationHandle = nil
            }
            guard self.workspaceOpenGeneration == generation else { return }
            guard case .completed(let landedSpaceKey) = outcome else {
                self.cancelPendingWorkspaceOpen(reason: "desktop switch did not complete")
                return
            }
            self.requestOpenWorkspace(
                workspace,
                displayID: displayID,
                expectedSpaceKey: landedSpaceKey ?? space.key,
                baselineWindows: preSwitchWindows,
                lockedTargetsBeforeSwitch: lockedOtherTargets,
                generation: generation
            )
        }
    }

    /// Opens the workspace on the desktops on screen now. Each display whose desktop
    /// already holds windows that are not part of the workspace asks on its own whether
    /// its part goes to a new desktop there, so two workspaces do not end up mixed.
    /// With `inNewDesktop` the display `displayID` gets a new desktop without asking.
    func requestOpenWorkspace(
        _ workspace: Workspace,
        displayID: String? = nil,
        inNewDesktop: Bool = false,
        expectedSpaceKey: String? = nil,
        baselineWindows providedBaselineWindows: [WindowInfo]? = nil,
        lockedTargetsBeforeSwitch: [WorkspaceOpenTarget] = [],
        generation providedGeneration: UInt64? = nil
    ) {
        guard !isPaused, UserSession.isActive else { return }
        let generation: UInt64
        if let providedGeneration {
            guard providedGeneration == workspaceOpenGeneration else { return }
            generation = providedGeneration
        } else {
            generation = beginWorkspaceOpenSession()
        }

        var startedCoordinator = false
        defer {
            if !startedCoordinator, pendingWorkspaceOpen?.generation == generation {
                cancelPendingWorkspaceOpen(reason: "workspace open did not start")
            }
        }

        guard spaceManager.syncSpacesResult() != .unavailable else {
            debugLog("Workspaces", "Aborted opening '\(workspace.name)': desktop state unavailable")
            return
        }

        let initialActiveScreen = screenManager.activeScreen()
        let initialActiveScreenID = screenManager.identifier(for: initialActiveScreen)
        let initialActiveDisplayID = screenManager.displayIdentifier(for: initialActiveScreen)
        let initialActiveSpaceID = spaceManager.authoritativeSpaceID(forDisplayID: initialActiveDisplayID)

        if let expectedSpaceKey {
            let requestedDisplayID = displayID ?? initialActiveDisplayID
            guard spaceManager.authoritativeSpaceID(forDisplayID: requestedDisplayID) == expectedSpaceKey else {
                debugLog("Workspaces", "Aborted opening '\(workspace.name)': display \(requestedDisplayID) did not land on requested desktop \(expectedSpaceKey)")
                return
            }
        }

        if !lockedTargetsBeforeSwitch.isEmpty,
           !WorkspaceOpenGuard.validateLockedTargets(lockedTargetsBeforeSwitch, liveScreens: liveWorkspaceScreenStates()) {
            debugLog("Workspaces", "Aborted opening '\(workspace.name)': another target display changed during initial desktop switch")
            return
        }

        let initialResolution = workspaceTargets(for: workspace)
        guard let initialTargets = initialResolution.targets else {
            debugLog("Workspaces", "Aborted opening '\(workspace.name)': authoritative desktop missing for target display")
            return
        }
        let unplaced = initialResolution.unplaced

        var includeUnplaced = false
        if !unplaced.isEmpty {
            guard let choice = askAboutMissingDisplays(workspace, unplaced: unplaced) else { return }
            includeUnplaced = choice
            guard generation == workspaceOpenGeneration,
                  !isPaused,
                  UserSession.isActive,
                  spaceManager.syncSpacesResult() != .unavailable else { return }
        }

        var targets = initialTargets
        if includeUnplaced {
            guard let liveActive = screenManager.screen(for: initialActiveScreenID),
                  let capturedActiveSpaceID = initialActiveSpaceID,
                  spaceManager.authoritativeSpaceID(forDisplayID: initialActiveDisplayID) == capturedActiveSpaceID else {
                debugLog("Workspaces", "Aborted opening '\(workspace.name)': active display changed during dialog")
                return
            }
            for part in unplaced {
                var loose = part
                loose.templateID = nil
                guard let looseTarget = makeWorkspaceTarget(part: loose, screen: liveActive) else { return }
                targets.append(looseTarget)
            }
        }
        guard !targets.isEmpty else { return }

        let currentWindows = windowManager.enumerateWindows()
        let baselineWindows = providedBaselineWindows ?? currentWindows
        let primary = displayID ?? initialActiveDisplayID
        var busy = displaysWithOtherWindows(targets, windows: excludingFloatingWindows(currentWindows))
        let sharesSingleDesktop = !NSScreen.screensHaveSeparateSpaces
        var isMultiDisplay = Set(targets.map(\.displayID)).count > 1
        // Without separate Spaces all displays share one desktop, so it is one question and one new desktop.
        if sharesSingleDesktop {
            busy = busy.isEmpty ? [] : [(primary, busy[0].screen)]
            isMultiDisplay = false
        }

        var separate: [(displayID: String, emptyDesktop: UInt64?)] = inNewDesktop ? [(primary, nil)] : []
        let ordered = busy.filter { $0.id == primary } + busy.filter { $0.id != primary }
        for display in ordered where !separate.contains(where: { $0.displayID == display.id }) {
            let empty = spaceBarController.emptyDesktop(on: display.id)
            guard let choice = askAboutOtherWindows(
                workspace, on: display.screen, naming: isMultiDisplay, emptyDesktopNumber: empty?.number
            ) else { return }
            guard generation == workspaceOpenGeneration,
                  !isPaused,
                  UserSession.isActive,
                  spaceManager.syncSpacesResult() != .unavailable else { return }
            switch choice {
            case .emptyDesktop: separate.append((display.id, empty?.id))
            case .newDesktop: separate.append((display.id, nil))
            case .here: break
            }
        }

        let separateDisplayIDs: Set<String> = sharesSingleDesktop && !separate.isEmpty
            ? Set(targets.map(\.displayID))
            : Set(separate.map(\.displayID))
        let liveNow = liveWorkspaceScreenStates()
        var openTargets: [WorkspaceOpenTarget] = []
        openTargets.reserveCapacity(targets.count)
        for target in targets {
            guard let live = liveNow.first(where: { $0.screenID == target.screenID }) else {
                debugLog("Workspaces", "Aborted opening '\(workspace.name)': display disconnected during confirmation")
                return
            }
            var openTarget = target.openTarget
            if !separateDisplayIDs.contains(target.displayID) {
                guard live.spaceID == target.spaceID else {
                    debugLog("Workspaces", "Aborted opening '\(workspace.name)': desktop changed during confirmation")
                    return
                }
            }
            openTarget.expectedMode = live.mode
            openTargets.append(openTarget)
        }

        startedCoordinator = true
        WorkspaceOpenCoordinator.run(
            workspace: workspace,
            parts: targets.map(\.part),
            initialTargets: openTargets,
            separatelyOn: separate,
            sharesSingleDesktop: sharesSingleDesktop,
            baselineWindows: baselineWindows,
            generation: generation,
            env: makeWorkspaceOpenEnvironment()
        )
    }

    /// Opens a workspace in a new desktop on this display. Other displays of the
    /// workspace still ask if their desktops already hold other windows.
    func requestOpenWorkspaceInNewDesktop(_ workspace: Workspace, displayID: String) {
        requestOpenWorkspace(workspace, displayID: displayID, inNewDesktop: true)
    }

    /// Displays that the workspace uses and whose desktop shows windows it does not
    /// include, in the order of the workspace.
    private func displaysWithOtherWindows(_ targets: [WorkspaceTarget], windows: [WindowInfo]? = nil) -> [(id: String, screen: NSScreen)] {
        let windows = excludingFloatingWindows(windows ?? windowManager.enumerateWindows())
        let matchedIDs = Set(matchWorkspaceWindows(targets, windows: windows).joined().joined().map(\.windowID))
        var result: [(id: String, screen: NSScreen)] = []
        for target in targets {
            let id = screenManager.displayIdentifier(for: target.screen)
            guard !result.contains(where: { $0.id == id }) else { continue }
            let screenID = screenManager.identifier(for: target.screen)
            let hasOthers = windows.contains { window in
                !matchedIDs.contains(window.windowID)
                    && screenManager.identifier(for: screenManager.screen(for: window)) == screenID
            }
            if hasOthers {
                result.append((id, target.screen))
            }
        }
        return result
    }

    private enum OtherWindowsChoice {
        case emptyDesktop, newDesktop, here
    }

    /// Where this display's part goes when its desktop holds other windows; nil cancels.
    /// An empty desktop of the display is offered next to a new one. With several
    /// displays the alert names this one.
    private func askAboutOtherWindows(
        _ workspace: Workspace, on screen: NSScreen, naming: Bool, emptyDesktopNumber: Int?
    ) -> OtherWindowsChoice? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        let separate = emptyDesktopNumber.map { "on Desktop \($0), which is empty, or in a new desktop" } ?? "in a new desktop"
        if naming {
            alert.messageText = "“\(screen.localizedName)” Has Other Windows"
            alert.informativeText = "Open the part of “\(workspace.name)” for this display \(separate), or next to those windows"
        } else {
            alert.messageText = "This Desktop Has Other Windows"
            alert.informativeText = "Open “\(workspace.name)” \(separate) to keep it separate, or open it here next to them"
        }
        var choices: [OtherWindowsChoice] = []
        if let emptyDesktopNumber {
            alert.addButton(withTitle: "Open on Desktop \(emptyDesktopNumber)")
            choices.append(.emptyDesktop)
        }
        alert.addButton(withTitle: "Open in New Desktop")
        alert.addButton(withTitle: "Open Here")
        choices += [.newDesktop, .here]
        alert.addButton(withTitle: "Cancel")
        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return choices.indices.contains(index) ? choices[index] : nil
    }

    /// Starts a fresh generation for opening a Workspace, invalidating any earlier pending open
    /// and cancelling only the Desktops Bar navigation handle owned by the superseded open.
    @discardableResult
    func beginWorkspaceOpenSession() -> UInt64 {
        let previousHandle = workspaceOpenNavigationHandle
        workspaceOpenGeneration &+= 1
        pendingWorkspaceOpen = nil
        workspaceOpenNavigationHandle = nil
        if let previousHandle {
            spaceBarController.cancelDesktopNavigation(previousHandle)
        }
        return workspaceOpenGeneration
    }

    /// Cancels any in-flight Workspace open (including desktop-switch setup, app polling, and post-launch retries).
    func cancelPendingWorkspaceOpen(reason: String) {
        let previousHandle = workspaceOpenNavigationHandle
        let hadPending = pendingWorkspaceOpen != nil || previousHandle != nil
        pendingWorkspaceOpen = nil
        workspaceOpenGeneration &+= 1
        workspaceOpenNavigationHandle = nil
        if let previousHandle {
            spaceBarController.cancelDesktopNavigation(previousHandle)
        }
        if hadPending {
            debugLog("Workspaces", "Cancelled pending workspace open: \(reason)")
        }
    }

    /// Asks what to do with the apps saved for displays that are not connected.
    /// True opens them on the active display, false leaves them out, nil cancels.
    private func askAboutMissingDisplays(_ workspace: Workspace, unplaced: [Workspace.Screen]) -> Bool? {
        var seen = Set<String>()
        let apps = unplaced.flatMap(\.slots).flatMap(\.apps).filter { seen.insert($0.key).inserted }.map(\.name)
        let names = unplaced.compactMap(\.displayName)
        let display = names.count == 1 ? "“\(names[0])”" : (unplaced.count == 1 ? "a display" : "\(unplaced.count) displays")
        let thisDisplay = screenManager.activeScreen().localizedName

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = unplaced.count == 1 ? "A Display Is Not Connected" : "Some Displays Are Not Connected"
        alert.informativeText = "“\(workspace.name)” also uses \(display), with \(apps.joined(separator: ", ")). Open these apps on “\(thisDisplay)”, or open the workspace without them"
        alert.addButton(withTitle: "Open on This Display")
        alert.addButton(withTitle: "Open Without Them")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return true
        case .alertSecondButtonReturn: return false
        default: return nil
        }
    }

    /// Brings the workspace's apps onto the desktops on screen now. Windows already
    /// here move into place, apps that are not running are launched first.
    func openWorkspace(_ workspace: Workspace, includeUnplaced: Bool = false) {
        guard !isPaused, UserSession.isActive else { return }
        let generation = beginWorkspaceOpenSession()
        guard spaceManager.syncSpacesResult() != .unavailable else {
            debugLog("Workspaces", "Aborted opening '\(workspace.name)': desktop state unavailable")
            return
        }
        guard generation == workspaceOpenGeneration, !isPaused, UserSession.isActive else { return }
        guard let targets = workspaceTargets(for: workspace, includeUnplaced: includeUnplaced).targets,
              !targets.isEmpty else { return }
        let liveNow = liveWorkspaceScreenStates()
        var openTargets: [WorkspaceOpenTarget] = []
        openTargets.reserveCapacity(targets.count)
        for target in targets {
            guard let live = liveNow.first(where: { $0.screenID == target.screenID }),
                  live.spaceID == target.spaceID else {
                debugLog("Workspaces", "Aborted opening '\(workspace.name)': desktop changed before open")
                return
            }
            var openTarget = target.openTarget
            openTarget.expectedMode = live.mode
            openTargets.append(openTarget)
        }
        WorkspaceOpenCoordinator.run(
            workspace: workspace,
            parts: targets.map(\.part),
            initialTargets: openTargets,
            separatelyOn: [],
            sharesSingleDesktop: !NSScreen.screensHaveSeparateSpaces,
            generation: generation,
            env: makeWorkspaceOpenEnvironment()
        )
    }

    private func liveWorkspaceScreenStates() -> [WorkspaceOpenGuard.LiveScreenState] {
        screenManager.allScreens().map { screen in
            let screenID = screenManager.identifier(for: screen)
            let displayID = screenManager.displayIdentifier(for: screen)
            return WorkspaceOpenGuard.LiveScreenState(
                screenID: screenID,
                displayID: displayID,
                spaceID: spaceManager.authoritativeSpaceID(forDisplayID: displayID),
                mode: mode(for: screen),
                activeTemplateID: layoutManager.state(forScreenID: screenID).template?.id
            )
        }
    }

    private func makeWorkspaceOpenEnvironment() -> WorkspaceOpenEnvironment {
        WorkspaceOpenEnvironment(
            currentGeneration: { [weak self] in self?.workspaceOpenGeneration ?? 0 },
            bumpGeneration: { [weak self] in self?.workspaceOpenGeneration &+= 1 },
            getPending: { [weak self] in self?.pendingWorkspaceOpen },
            setPending: { [weak self] in self?.pendingWorkspaceOpen = $0 },
            allocateNavigationHandle: { [weak self] in
                self?.spaceBarController.allocateNavigationHandle() ?? SpaceBarNavigationHandle(id: 0)
            },
            getNavigationHandle: { [weak self] in self?.workspaceOpenNavigationHandle },
            setNavigationHandle: { [weak self] in self?.workspaceOpenNavigationHandle = $0 },
            cancelDesktopNavigation: { [weak self] handle in
                self?.spaceBarController.cancelDesktopNavigation(handle)
            },
            isPaused: { [weak self] in self?.isPaused ?? true },
            isUserSessionActive: { UserSession.isActive },
            syncSpaces: { [weak self] in self?.spaceManager.syncSpacesResult() ?? .unavailable },
            liveScreens: { [weak self] in self?.liveWorkspaceScreenStates() ?? [] },
            switchDisplayToDesktop: { [weak self] displayID, emptyDesktop, handle, completion in
                guard let self else {
                    completion(.cancelled)
                    return
                }
                if let emptyDesktop {
                    debugLog("Workspaces", "Switching display \(displayID) to empty desktop \(emptyDesktop)")
                    self.spaceBarController.perform(on: emptyDesktop, displayID: displayID, handle: handle, completion: completion)
                } else {
                    self.spaceBarController.addDesktop(displayID: displayID, handle: handle) { [weak self] outcome in
                        guard let self else {
                            completion(.cancelled)
                            return
                        }
                        switch outcome {
                        case .added(let desktop):
                            self.spaceBarController.perform(on: desktop.id, displayID: displayID, handle: handle) { switchOutcome in
                                switch switchOutcome {
                                case .completed(let key):
                                    completion(.completed(spaceKey: key ?? desktop.key))
                                case .failed, .cancelled:
                                    completion(switchOutcome)
                                }
                            }
                        case .failed(let reason):
                            completion(.failed(reason: reason))
                        case .cancelled:
                            completion(.cancelled)
                        }
                    }
                }
            },
            setModeToManual: { [weak self] screenID in
                guard let self, let screen = self.screenManager.screen(for: screenID) else { return false }
                self.isApplyingWorkspaceOpenMode = true
                defer { self.isApplyingWorkspaceOpenMode = false }
                self.setMode(.manualAssignment, for: screen, restoreManualLayout: false)
                return true
            },
            enumerateWindows: { [weak self] in self?.windowManager.enumerateWindows() ?? [] },
            isWindowFloating: { [weak self] windowID in self?.isWindowFloatingOrPendingReturn(windowID: windowID) ?? false },
            screenIDForWindow: { [weak self] window in
                guard let self else { return "" }
                return self.screenManager.identifier(for: self.screenManager.screen(for: window))
            },
            appKeyForWindow: { [weak self] window in
                self?.workspaceApp(window).key ?? (window.bundleIdentifier ?? window.ownerName)
            },
            launchMissingApps: { [weak self] _, parts, matched in
                self?.launchMissingApps(parts: parts, matched: matched) ?? []
            },
            placeWorkspace: { [weak self] targets, parts, matched in
                self?.placeWorkspace(targets: targets, parts: parts, matched: matched) ?? []
            },
            recordSessionWindowIDs: { workspaceID, windowIDs in
                WorkspaceSession.windowIDs[workspaceID, default: []].formUnion(windowIDs)
            },
            reapplyWindowFrame: { [weak self] window, frame in
                _ = self?.accessibilityService.setWindowFrame(window, frame: frame)
            },
            schedule: { delay, action in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    action()
                }
            },
            now: { Date() }
        )
    }

    // MARK: Capture

    func captureWorkspace(named name: String) -> Workspace? {
        captureWorkspaceWithWindowIDs(named: name)?.workspace
    }

    private func captureWorkspaceWithWindowIDs(named name: String) -> (workspace: Workspace, windowIDs: Set<CGWindowID>)? {
        let windows = windowManager.enumerateWindows()
        let liveIDs = Set(windows.map(\.windowID))
        var parts: [Workspace.Screen] = []
        var capturedWindowIDs = Set<CGWindowID>()

        for screen in NSScreen.screens {
            let screenID = screenManager.identifier(for: screen)
            let currentSpaceID = spaceID(for: screen)
            let visible = cgVisibleFrame(of: screen)
            let state = layoutManager.state(forScreenID: screenID)
            let screenMode = mode(for: screen)
            let onScreen = excludingFloatingWindows(windows).filter {
                screenManager.identifier(for: screenManager.screen(for: $0)) == screenID
            }
            let onScreenIDs = Set(onScreen.map(\.windowID))

            // While paused, users may have dragged windows freely across slots or displays without
            // layoutManager updating, so always capture actual live window positions on each screen.
            if !isPaused,
               [.manualAssignment, .autoTiling].contains(screenMode),
               state.isActive,
               state.belongsTo(spaceID: currentSpaceID),
               let template = state.template, allTemplates.contains(where: { $0.id == template.id }) {
                var screenWindowIDs = Set<CGWindowID>()
                let slots = state.slots.sorted { $0.index < $1.index }.map { slot -> Workspace.Slot in
                    let liveWindows = slot.windows.filter {
                        liveIDs.contains($0.windowID)
                            && onScreenIDs.contains($0.windowID)
                            && !isWindowFloating(windowID: $0.windowID)
                    }
                    screenWindowIDs.formUnion(liveWindows.map(\.windowID))
                    return Workspace.Slot(
                        frame: relative(slot.frame, in: visible),
                        apps: liveWindows.map(workspaceApp)
                    )
                }
                if slots.contains(where: { !$0.apps.isEmpty }) {
                    parts.append(workspaceScreen(screen, templateID: template.id, slots: slots))
                    capturedWindowIDs.formUnion(screenWindowIDs)
                }
                continue
            }

            guard !onScreen.isEmpty else { continue }
            capturedWindowIDs.formUnion(onScreen.map(\.windowID))
            let slots = onScreen.map { Workspace.Slot(frame: relative($0.frame, in: visible), apps: [workspaceApp($0)]) }
            parts.append(workspaceScreen(screen, templateID: nil, slots: slots))
        }

        guard !parts.isEmpty else { return nil }
        return (Workspace(name: name, screens: parts), capturedWindowIDs)
    }

    // MARK: Opening

    private struct WorkspaceTarget {
        let part: Workspace.Screen
        let screen: NSScreen
        let screenID: String
        let displayID: String
        let spaceID: String
        let expectsManualMode: Bool

        var openTarget: WorkspaceOpenTarget {
            WorkspaceOpenTarget(
                screenID: screenID,
                displayID: displayID,
                spaceID: spaceID,
                expectsManualMode: expectsManualMode
            )
        }
    }

    private func makeWorkspaceTarget(part: Workspace.Screen, screen: NSScreen) -> WorkspaceTarget? {
        let displayID = screenManager.displayIdentifier(for: screen)
        guard let authoritativeSpaceID = spaceManager.authoritativeSpaceID(forDisplayID: displayID) else {
            return nil
        }
        let expectsManual = part.templateID.flatMap { template(withID: $0) } != nil
        return WorkspaceTarget(
            part: part,
            screen: screen,
            screenID: screenManager.identifier(for: screen),
            displayID: displayID,
            spaceID: authoritativeSpaceID,
            expectsManualMode: expectsManual
        )
    }

    /// Each saved screen goes to the same display. Screens that are not connected
    /// now take a connected display the workspace does not use. The ones left over
    /// have no display; with `includeUnplaced` their windows go on top of the active
    /// display at their saved positions, without a layout.
    /// Returns `targets: nil` if any target display lacks an authoritative desktop ID.
    private func workspaceTargets(for workspace: Workspace, includeUnplaced: Bool = false)
        -> (targets: [WorkspaceTarget]?, unplaced: [Workspace.Screen]) {
        var free = NSScreen.screens
        var targets: [WorkspaceTarget] = []
        var missing: [Workspace.Screen] = []
        for part in workspace.screens {
            let index = free.firstIndex { screen in
                if let uuid = part.displayUUID, !uuid.isEmpty {
                    return screenManager.displayIdentifier(for: screen) == uuid
                }
                return screenManager.identifier(for: screen) == part.screenID
            }
            if let index {
                guard let target = makeWorkspaceTarget(part: part, screen: free.remove(at: index)) else {
                    return (nil, [])
                }
                targets.append(target)
            } else {
                missing.append(part)
            }
        }
        var unplaced: [Workspace.Screen] = []
        for part in missing {
            if free.isEmpty {
                unplaced.append(part)
            } else {
                guard let target = makeWorkspaceTarget(part: part, screen: free.removeFirst()) else {
                    return (nil, [])
                }
                targets.append(target)
            }
        }
        if includeUnplaced {
            let screen = screenManager.activeScreen()
            for part in unplaced {
                var loose = part
                loose.templateID = nil
                guard let target = makeWorkspaceTarget(part: loose, screen: screen) else {
                    return (nil, [])
                }
                targets.append(target)
            }
        }
        return (targets, unplaced)
    }

    private func workspaceScreen(_ screen: NSScreen, templateID: UUID?, slots: [Workspace.Slot]) -> Workspace.Screen {
        let uuid = screenManager.displayIdentifier(for: screen)
        return Workspace.Screen(
            screenID: screenManager.identifier(for: screen),
            displayUUID: uuid.isEmpty ? nil : uuid,
            displayName: screen.localizedName,
            templateID: templateID,
            slots: slots
        )
    }

    /// `result[target][slot]` holds the windows for that slot, in the saved order.
    /// Windows already on the target display are preferred.
    private func matchWorkspaceWindows(_ targets: [WorkspaceTarget], windows: [WindowInfo]) -> [[[WindowInfo]]] {
        WorkspaceOpenGuard.matchWindows(
            parts: targets.map(\.part),
            targets: targets.map(\.openTarget),
            windows: windows,
            screenIDForWindow: { screenManager.identifier(for: screenManager.screen(for: $0)) },
            appKeyForWindow: { workspaceApp($0).key }
        )
    }

    // MARK: - Workaround:
    // Cause: An app's window can't be brought here from another desktop without dragging,
    //        and launching such an app again switches to its desktop.
    // Context: Only apps that are closed, or open without a single window, are launched.
    /// Launches the apps that have no window for their slot. Returns their keys.
    private func launchMissingApps(parts: [Workspace.Screen], matched: [[[WindowInfo]]]) -> Set<String> {
        var missing: [Workspace.App] = []
        for (targetIndex, part) in parts.enumerated() {
            for (slotIndex, slot) in part.slots.enumerated() {
                let found = matched[targetIndex][slotIndex].map(workspaceApp)
                var remaining = found
                for app in slot.apps {
                    if let index = remaining.firstIndex(where: { $0.key == app.key }) {
                        remaining.remove(at: index)
                    } else if !missing.contains(app) {
                        missing.append(app)
                    }
                }
            }
        }
        guard !missing.isEmpty else { return [] }

        let pidsWithWindows = Set(spaceBarController.switcherWindows().map(\.window.pid))
        var launched = Set<String>()
        for app in missing {
            guard let bundleID = app.bundleID,
                  let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { continue }
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
            if let running, pidsWithWindows.contains(running.processIdentifier) {
                debugLog("Workspaces", "'\(app.name)' has windows on another desktop, leaving its slot empty")
                continue
            }
            let configuration = NSWorkspace.OpenConfiguration()
            // A running app without windows opens a new one only when it is activated.
            configuration.activates = running != nil
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            launched.insert(app.key)
        }
        return launched
    }

    private func placeWorkspace(
        targets: [WorkspaceOpenTarget],
        parts: [Workspace.Screen],
        matched: [[[WindowInfo]]]
    ) -> [(window: WindowInfo, frame: CGRect, screenID: String)] {
        var placed: [(window: WindowInfo, frame: CGRect, screenID: String)] = []
        var front: WindowInfo?
        let activeScreenID = screenManager.identifier(for: screenManager.activeScreen())

        for (targetIndex, target) in targets.enumerated() {
            guard let screen = screenManager.screen(for: target.screenID) else {
                debugLog("Workspaces", "Skipping target on '\(target.screenID)': display disconnected")
                continue
            }
            let currentMode = mode(for: screen)
            if let expectedMode = target.expectedMode, currentMode != expectedMode {
                debugLog("Workspaces", "Skipping target on '\(target.screenID)': mode changed to \(currentMode.rawValue)")
                continue
            }
            if target.expectsManualMode && currentMode != .manualAssignment {
                debugLog("Workspaces", "Skipping target on '\(target.screenID)': screen mode is no longer Manual")
                continue
            }

            let part = parts[targetIndex]
            let visible = cgVisibleFrame(of: screen)
            let frames = part.slots.map { absolute($0.frame, in: visible) }
            let assignments = matched[targetIndex].map { excludingFloatingWindows($0) }
            for (slotIndex, windows) in assignments.enumerated() {
                placed += windows.map { ($0, frames[slotIndex], target.screenID) }
            }

            if let templateID = part.templateID,
               let template = template(withID: templateID) {
                placeWindows(assignments, in: template, on: screen, slotFrames: frames)
            } else {
                for (slotIndex, windows) in assignments.enumerated() {
                    for window in windows {
                        _ = accessibilityService.setWindowFrame(window, frame: frames[slotIndex])
                    }
                }
                for window in assignments.compactMap(\.first).reversed() {
                    accessibilityService.raiseWindow(window)
                }
            }

            if front == nil || target.screenID == activeScreenID {
                front = assignments.compactMap(\.first).first ?? front
            }
        }

        if let front {
            NSRunningApplication(processIdentifier: front.ownerPID)?.activate()
            accessibilityService.raiseWindow(front)
        }
        return placed
    }

    // MARK: Helpers

    private func workspaceApp(_ window: WindowInfo) -> Workspace.App {
        Workspace.App(bundleID: window.bundleIdentifier, name: window.ownerName)
    }

    /// The visible frame in CG coordinates, the space window frames use.
    private func cgVisibleFrame(of screen: NSScreen) -> CGRect {
        screenManager.convertToCGCoordinates(frame: screen.visibleFrame, for: screen)
    }

    private func relative(_ frame: CGRect, in visible: CGRect) -> CGRect {
        CGRect(
            x: (frame.minX - visible.minX) / visible.width,
            y: (frame.minY - visible.minY) / visible.height,
            width: frame.width / visible.width,
            height: frame.height / visible.height
        )
    }

    private func absolute(_ frame: CGRect, in visible: CGRect) -> CGRect {
        CGRect(
            x: visible.minX + frame.minX * visible.width,
            y: visible.minY + frame.minY * visible.height,
            width: frame.width * visible.width,
            height: frame.height * visible.height
        ).integral
    }

    func askName(title: String, message: String, button: String, initial: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initial
        field.placeholderString = "Name"
        alert.accessoryView = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private func nextWorkspaceName() -> String {
        var number = workspaces.count + 1
        while workspaces.contains(where: { $0.name == "Workspace \(number)" }) {
            number += 1
        }
        return "Workspace \(number)"
    }

    func showInfoAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
