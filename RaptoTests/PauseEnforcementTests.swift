import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import Rapto

@MainActor
@Suite("Pause enforcement and resume reconciliation", .serialized)
struct PauseEnforcementTests {

    // MARK: - Helpers

    private func makeWindow(
        id: CGWindowID,
        pid: pid_t = 4242,
        owner: String = "TestApp",
        bundleID: String? = nil,
        title: String = "Document",
        frame: CGRect = CGRect(x: 100, y: 100, width: 600, height: 500)
    ) -> WindowInfo {
        WindowInfo(
            windowID: id,
            ownerPID: pid,
            title: title,
            ownerName: owner,
            bundleIdentifier: bundleID ?? "com.example.\(owner.lowercased())",
            frame: frame
        )
    }

    private func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "app.rapto.tests.pause.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    // MARK: - 1. RaptoCommand Pause Policy

    @Test("All 31 RaptoCommand cases enforce exact Pause read-only/control policy")
    func raptoCommandPausePolicyExhaustive() {
        let allowedCommands: [RaptoCommand] = [
            .help,
            .version,
            .status(json: false),
            .status(json: true),
            .doctor(json: false),
            .listWindows(json: true),
            .listSlots(json: false),
            .listLayouts(json: true),
            .listWorkspaces(json: false),
            .pause(.pause),
            .pause(.resume),
            .pause(.toggle),
            .configExport(path: nil),
            .configExport(path: "/tmp/out.json")
        ]
        for command in allowedCommands {
            #expect(command.isAllowedWhilePaused, "Expected \(command) to stay allowed while paused")
        }

        let blockedCommands: [RaptoCommand] = [
            .setMode(.mode("autoTiling")),
            .setMode(.cycle),
            .applyLayout(query: "Halves"),
            .restoreLayout,
            .openWorkspace(query: "Work"),
            .focusWindow(123),
            .focusApp("Safari"),
            .focusDirection(.left),
            .focusSlot(1),
            .swap(.right),
            .swapSlot(slot: 1, otherSlot: 2, app: nil, windowID: nil),
            .move(.left),
            .moveToSlot(slot: 1, app: nil, windowID: nil),
            .cycleGroup(next: true),
            .toggleFloat,
            .toggleFocusMode,
            .toggleOverlay,
            .openWindowFlow,
            .toggleGroupIndicators,
            .switchSpace(.next),
            .moveWindowToSpace(target: .number(2), app: nil, windowID: nil, follow: nil),
            .configImport(path: "/tmp/in.json")
        ]
        for command in blockedCommands {
            #expect(!command.isAllowedWhilePaused, "Expected \(command) to be blocked while paused")
        }
    }

    // MARK: - 2. CLI, URL & GUI Import Enforcement

    @Test("CLI and rapto:// URLs block mutations while paused and allow inspection and resume")
    func cliAndURLCommandsBlockedWhilePausedAndInspectResumeAllowed() async {
        let appState = AppState(startServices: false)
        appState.spaceBarController.switcherWindowsProvider = { [] }
        appState.isPaused = true

        let statusResp = await RaptoCommandExecutor.handleCLI(arguments: ["status", "--json"], appState: appState)
        #expect(statusResp.ok)
        #expect(statusResp.exitCode == 0)
        #expect(statusResp.stdout.contains("\"paused\" : true"))

        for readOnlyArgs in [["version"], ["help"], ["layouts"], ["workspaces"], ["windows"], ["slots"]] {
            let response = await RaptoCommandExecutor.handleCLI(arguments: readOnlyArgs, appState: appState)
            #expect(response.ok, "Expected '\(readOnlyArgs.joined(separator: " "))' to succeed while paused")
        }

        let blockedCLI: [[String]] = [
            ["mode", "auto"],
            ["layout", "Halves"],
            ["layout", "restore"],
            ["workspace", "Work"],
            ["focus", "left"],
            ["focus", "slot", "1"],
            ["swap", "right"],
            ["move", "slot", "1"],
            ["group", "next"],
            ["float"],
            ["focus-mode"],
            ["flow"],
            ["overlay"],
            ["indicators"],
            ["space", "next"],
            ["move-to-space", "2"],
            ["config", "import", "/tmp/does-not-exist.json"]
        ]
        for args in blockedCLI {
            let response = await RaptoCommandExecutor.handleCLI(arguments: args, appState: appState)
            #expect(!response.ok, "Expected '\(args.joined(separator: " "))' to fail while paused")
            #expect(response.exitCode == 1)
            #expect(response.stderr.contains(RaptoCommandExecutor.pausedErrorMessage))
        }

        let blockedURLs = [
            "rapto://mode/auto",
            "rapto://layout/restore",
            "rapto://float",
            "rapto://flow",
            "rapto://space/2",
            "rapto://overlay",
            "rapto://focus/left"
        ]
        for raw in blockedURLs {
            let url = URL(string: raw)!
            #expect(!RaptoCommandExecutor.handleURL(url, appState: appState), "Expected \(raw) to be rejected while paused")
        }

        #expect(RaptoCommandExecutor.handleURL(URL(string: "rapto://resume")!, appState: appState))
        #expect(!appState.isPaused)

        let pauseResp = await RaptoCommandExecutor.handleCLI(arguments: ["pause"], appState: appState)
        #expect(pauseResp.ok)
        #expect(appState.isPaused)

        let toggleResp = await RaptoCommandExecutor.handleCLI(arguments: ["pause", "--toggle"], appState: appState)
        #expect(toggleResp.ok)
        #expect(!appState.isPaused)
    }

    @Test("GUI Settings Import gate blocks import while paused")
    func guiSettingsImportBlockedWhilePaused() {
        #expect(!SettingsBackupPanels.canImportSettings(isPaused: true))
        #expect(SettingsBackupPanels.canImportSettings(isPaused: false))
    }

    // MARK: - 3. AppleScript Scripting Bridge

    @Test("AppleScript bridge allows read-only queries and blocks mutations while paused")
    func appleScriptBridgeReadOnlyAllowedAndMutationsBlockedWhilePaused() async {
        let previousAppState = Scripting.appState
        defer { Scripting.appState = previousAppState }

        let appState = AppState(startServices: false)
        appState.spaceBarController.switcherWindowsProvider = { [] }
        Scripting.appState = appState

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let spaceID = appState.spaceID(for: screen)
        let key = ConfigurationKey.make(spaceID: spaceID, screenID: screenID)
        appState.screenConfigurations[key] = ScreenConfiguration(
            mode: .manualAssignment,
            templateID: PredefinedTemplates.halvesVertical.id
        )

        let workspace = Workspace(name: "Work", screens: [])
        appState.workspaces = [workspace]
        appState.isPaused = true

        #expect(Scripting.desktopJSON() != "null")
        #expect(Scripting.workspacesJSON().contains("Work"))
        let windows = await Scripting.windowsJSON(in: Scripting.appState)
        #expect(windows.hasPrefix("["))

        #expect(!Scripting.setMode(TilingMode.autoTiling.rawValue))
        #expect(appState.mode(for: screen) == .manualAssignment)
        #expect(!Scripting.applyLayout(id: PredefinedTemplates.halvesVertical.id.uuidString))
        #expect(!Scripting.openWorkspace(id: workspace.id.uuidString))
        #expect(!Scripting.focusWindow(id: 999_001))
    }

    // MARK: - 4. P1 #1 & P1 #2: Pause Mid-Move and Mid-Resize Queue Cancellation

    @Test("Desktops Bar move lifecycle handles unconfirmed probe release, post-MouseUp cursor restore, and quick second move without cancelling prior finalization")
    func spaceBarMoveLifecycleAbortsCleanlyOnPause() {
        var lifecycle = SpaceBarMoveLifecycle()

        // 1. Unconfirmed probe grab aborted by Pause must drag to safeReleasePoint outside window
        let probeToken = lifecycle.beginMove()
        #expect(lifecycle.hasActiveMove)
        #expect(lifecycle.isActiveMove(probeToken))

        let dragPoint = CGPoint(x: 420, y: 24)
        let outsidePoint = CGPoint(x: 420, y: -12)
        let cursorPoint = CGPoint(x: 180, y: 12)
        var restoredHotKey = false

        lifecycle.noteMouseDown(
            at: dragPoint,
            safeReleasePoint: outsidePoint,
            cursor: cursorPoint,
            source: nil,
            for: probeToken
        )
        lifecycle.noteHotKeyRestore({ restoredHotKey = true }, for: probeToken)

        let probeCleanup = lifecycle.abortAllForPause()
        #expect(probeCleanup != nil)
        #expect(!lifecycle.hasActiveMove)
        #expect(!lifecycle.isActiveMove(probeToken))
        #expect(!lifecycle.isPauseEpochCurrent(probeToken))
        #expect(probeCleanup?.safeDragBeforeReleasePoint == outsidePoint, "Unconfirmed probe abort must release outside window")
        #expect(probeCleanup?.releaseMousePoint == dragPoint)
        #expect(probeCleanup?.cursorRestorePoint == cursorPoint)
        #expect(probeCleanup?.shouldReassociateMouse == true)
        probeCleanup?.restoreHotKey?()
        #expect(restoredHotKey)

        // Subsequent stale move callbacks cannot mutate lifecycle after abort
        lifecycle.noteMouseDown(at: CGPoint(x: 999, y: 999), safeReleasePoint: nil, cursor: .zero, source: nil, for: probeToken)
        #expect(lifecycle.heldMousePoint == nil)
        #expect(lifecycle.abortAllForPause() == nil)

        // 2. Abort BETWEEN noteMouseUp and cursor restore (the 100ms wait after a failed probe):
        // must NOT send a second MouseUp, MUST still restore cursor and reassociate mouse.
        let waitToken = lifecycle.beginMove()
        lifecycle.noteMouseDown(at: dragPoint, safeReleasePoint: outsidePoint, cursor: cursorPoint, source: nil, for: waitToken)
        lifecycle.noteMouseUp(for: waitToken)
        let waitCleanup = lifecycle.abortAllForPause()
        #expect(waitCleanup != nil)
        #expect(waitCleanup?.releaseMousePoint == nil)
        #expect(waitCleanup?.safeDragBeforeReleasePoint == nil)
        #expect(waitCleanup?.cursorRestorePoint == cursorPoint)
        #expect(waitCleanup?.shouldReassociateMouse == true)

        // 3. Quick second move without Pause must NOT cancel move #1's post-release finalization;
        // a later Pause invalidates BOTH moves.
        let move1 = lifecycle.beginMove()
        lifecycle.noteMouseDown(at: dragPoint, safeReleasePoint: outsidePoint, cursor: cursorPoint, source: nil, for: move1)
        lifecycle.noteGrabConfirmed(for: move1)
        #expect(lifecycle.safeReleasePoint == nil)
        lifecycle.noteMouseUp(for: move1)
        lifecycle.noteCursorRestored(for: move1)
        lifecycle.finishActiveMove(move1)

        let move2 = lifecycle.beginMove()
        #expect(lifecycle.isActiveMove(move2))
        #expect(!lifecycle.isActiveMove(move1))
        #expect(lifecycle.isPauseEpochCurrent(move1), "Quick follow-up move must not cancel move #1's 300ms finalization")
        #expect(lifecycle.isPauseEpochCurrent(move2))

        _ = lifecycle.abortAllForPause()
        #expect(!lifecycle.isPauseEpochCurrent(move1))
        #expect(!lifecycle.isPauseEpochCurrent(move2))
    }

    @Test("WindowMover.cancel drops queued neighbor moves AND aborts between two AX writes of the same window")
    func windowMoverCancelDropsQueuedMovesAndRestoresEnhancedUI() {
        let mover = WindowMover()
        let slowPID: pid_t = 91_001
        let secondPID: pid_t = 91_002
        let slowElement = AXUIElementCreateApplication(slowPID)
        let secondElement = AXUIElementCreateApplication(secondPID)

        let firstWriteStarted = DispatchSemaphore(value: 0)
        let allowFirstWriteFinish = DispatchSemaphore(value: 0)
        let restoredDone = DispatchSemaphore(value: 0)

        let lock = NSLock()
        var sizeWrites: [CGWindowID] = []
        var positionWrites: [CGWindowID] = []
        var restoredPIDs: [pid_t] = []

        mover.disableEnhancedHandler = { pid in pid == slowPID }
        mover.restoreEnhancedHandler = { pid in
            lock.withLock { restoredPIDs.append(pid) }
            if pid == slowPID { restoredDone.signal() }
        }
        // Shrinking window runs setSize() first, then setPosition(). Block inside setSize(),
        // call cancel(), and verify neither setPosition() nor the queued 7002 write runs.
        mover.setSizeHandler = { windowID, _ in
            lock.withLock { sizeWrites.append(windowID) }
            if windowID == 7001 {
                firstWriteStarted.signal()
                _ = allowFirstWriteFinish.wait(timeout: .now() + 2)
            }
        }
        mover.setPositionHandler = { windowID, _ in
            lock.withLock { positionWrites.append(windowID) }
        }

        // Round 1: shrinking window 7001 starts setSize() and blocks
        mover.move(
            slowElement,
            windowID: 7001,
            app: slowPID,
            to: CGRect(x: 120, y: 40, width: 400, height: 400),
            from: CGRect(x: 0, y: 0, width: 800, height: 600)
        )
        mover.flush()
        #expect(firstWriteStarted.wait(timeout: .now() + 2) == .success)

        // Enqueue a second neighbor window that would normally run in Round 2
        mover.move(secondElement, windowID: 7002, app: secondPID, to: CGRect(x: 500, y: 0, width: 500, height: 500))
        // Cancel (triggered by WindowResizeService.stop() on Pause) between setSize and setPosition
        mover.cancel()

        // Release setSize() and wait for AXEnhancedUserInterface restore
        allowFirstWriteFinish.signal()
        #expect(restoredDone.wait(timeout: .now() + 2) == .success)

        Thread.sleep(forTimeInterval: 0.05)

        let (recordedSizes, recordedPositions, recordedRestored) = lock.withLock {
            (sizeWrites, positionWrites, restoredPIDs)
        }

        #expect(recordedSizes == [7001], "Queued move 7002 must never execute after cancel()")
        #expect(recordedPositions.isEmpty, "Second AX write (setPosition) for 7001 must abort immediately after cancel()")
        #expect(recordedRestored == [slowPID], "AXEnhancedUserInterface must still be restored for the in-flight app")
    }

    // MARK: - 5. P2 #3 & P2 #5: Fast Pause -> Resume & Stopped Highlight Guard

    @Test("Fast Pause -> Resume bumps pauseGeneration and invalidates pre-pause delayed Auto Tiling redistribute")
    func fastPauseResumeInvalidatesDelayedAutoTilingRedistribute() {
        let appState = AppState(startServices: false)
        let beforeGen = appState.pauseGeneration

        appState.isPaused = true
        let pausedGen = appState.pauseGeneration
        #expect(pausedGen == beforeGen + 1)

        // Rapid resume before delayed async callbacks complete
        appState.isPaused = false
        #expect(!appState.isPaused)
        #expect(appState.pauseGeneration == pausedGen)

        #expect(!AppState.shouldRunDelayedAutoTilingRedistribute(
            capturedSpaceID: "space-1",
            currentSpaceID: "space-1",
            currentMode: .autoTiling,
            isAutoTilingActive: true,
            isDrivingMouse: false,
            isPaused: false,
            capturedPauseGeneration: beforeGen,
            currentPauseGeneration: appState.pauseGeneration
        ))

        #expect(AppState.shouldRunDelayedAutoTilingRedistribute(
            capturedSpaceID: "space-1",
            currentSpaceID: "space-1",
            currentMode: .autoTiling,
            isAutoTilingActive: true,
            isDrivingMouse: false,
            isPaused: false,
            capturedPauseGeneration: appState.pauseGeneration,
            currentPauseGeneration: appState.pauseGeneration
        ))
    }

    @Test("WindowHighlightService.stop() prevents updateHighlight restart and cancels in-flight cornerProbeTask")
    func windowHighlightUpdateAndCornerProbeStopCleanly() async throws {
        let accessibility = AccessibilityService(configureSystemTimeout: false)
        let windowManager = WindowManager()
        let highlight = WindowHighlightService(
            windowManager: windowManager,
            accessibilityService: accessibility,
            observeSystemEvents: false
        )

        #expect(!highlight.isActive)
        highlight.updateHighlight()
        #expect(!highlight.isActive)

        var measureCalled = false
        highlight.cornerProbeDelayNanoseconds = 40_000_000
        highlight.cornerProbeMeasureHandler = { _ in
            measureCalled = true
            return WindowCornerShape.uniform(radius: 12)
        }

        highlight.start()
        #expect(highlight.isActive)
        highlight.scheduleCornerProbe(windowID: 55_100, size: CGSize(width: 600, height: 400))

        // Stop (e.g. on Pause) BEFORE the 40ms corner probe delay finishes
        highlight.stop()
        #expect(!highlight.isActive)
        highlight.updateHighlight()
        #expect(!highlight.isActive)

        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(!measureCalled, "stop() must cancel cornerProbeTask before capture begins")
    }

    // MARK: - 6. P2 #6: Onboarding & Undo Pause Blocking

    @Test("Onboarding first-run arrange and undo return false and preserve undo state while paused")
    func onboardingArrangeAndUndoBlockedWhilePaused() {
        let appState = AppState(startServices: false)
        appState.preArrangeWindowFrames = [101: CGRect(x: 10, y: 20, width: 400, height: 300)]
        appState.hasUndoableFirstArrange = true
        appState.isPaused = true

        #expect(!appState.arrangeWindowsForFirstRun(mode: .manualAssignment))
        #expect(!appState.undoFirstRunArrange())
        #expect(appState.hasUndoableFirstArrange, "Blocked undo while paused must preserve saved coordinates")
        #expect(appState.preArrangeWindowFrames.count == 1)
    }

    // MARK: - 7. P2 #7, #8, #10: Spaces Unavailable/Partial, No Manual Double-Scale, DragSnap Pending Rescale

    @Test("Resume defers all screens when Spaces are unavailable and drains automatically on authoritative sync")
    func resumeDefersOnUnavailableSpacesAndDrainsOnAuthoritativeSync() {
        let appState = AppState(startServices: false)
        var snapshot: SpaceSnapshot? = nil
        appState.spaceManager.snapshotProvider = { snapshot }

        let screenID = "screen-1"
        let displayID = "display-1"
        appState.screenConfigurations[ConfigurationKey.make(spaceID: "space-A", screenID: screenID)] = ScreenConfiguration(
            mode: .manualAssignment,
            templateID: PredefinedTemplates.halvesVertical.id
        )
        appState.screenConfigurations[ConfigurationKey.make(spaceID: "space-B", screenID: screenID)] = ScreenConfiguration(
            mode: .none,
            templateID: nil
        )

        var appliedModes: [(screenID: String, spaceID: String, mode: TilingMode)] = []
        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { appState.spaceManager.syncSpacesResult() },
            screens: {
                [AppState.PauseResumeScreenEntry(
                    screenID: screenID,
                    displayID: displayID,
                    visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
                    screen: nil
                )]
            },
            authoritativeSpaceID: { appState.spaceManager.authoritativeSpaceID(forDisplayID: $0, screensHaveSeparateSpaces: true) },
            modeForScreen: { entry, spaceID in
                appState.screenConfigurations[ConfigurationKey.make(spaceID: spaceID, screenID: entry.screenID)]?.mode ?? .none
            },
            applyModeForScreen: { entry, spaceID, mode in
                appliedModes.append((entry.screenID, spaceID, mode))
            },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )

        // Seed stale space-A before pause
        snapshot = SpaceSnapshot(
            displayOrder: [displayID],
            displaySpaces: [displayID: DisplaySpaceInfo(displayID: displayID, spaceIDs: ["space-A", "space-B"], currentSpaceID: "space-A", currentSpaceIndex: 1)]
        )
        _ = appState.spaceManager.syncSpacesResult()

        // Pause, change gap, switch to space-B while snapshot temporarily unavailable
        appState.isPaused = true
        appState.setWindowGap(20)
        snapshot = nil

        // Resume while Spaces snapshot is unavailable -> must defer EVERYTHING, never apply space-A's Manual mode
        appState.isPaused = false
        #expect(appState.pendingResumeAfterSpaceSync)
        #expect(appState.pendingResumeScreenIDs == [screenID])
        #expect(appliedModes.isEmpty, "Must not apply stale space-A mode when Spaces are unavailable")
        #expect(appState.pendingGapsBeforePauseByScreen[screenID] == ScreenManager.GapSettings(windowGap: AppState.defaultGap, screenEdgeGap: AppState.defaultGap))

        // Authoritative snapshot arrives showing space-B (.none) -> drains pending resume with space-B
        snapshot = SpaceSnapshot(
            displayOrder: [displayID],
            displaySpaces: [displayID: DisplaySpaceInfo(displayID: displayID, spaceIDs: ["space-A", "space-B"], currentSpaceID: "space-B", currentSpaceIndex: 2)]
        )
        _ = appState.spaceManager.syncSpacesResult()

        #expect(!appState.pendingResumeAfterSpaceSync)
        #expect(appState.pendingResumeScreenIDs.isEmpty)
        #expect(appliedModes.count == 1)
        #expect(appliedModes[0].spaceID == "space-B")
        #expect(appliedModes[0].mode == .none)
    }

    @Test("Partial multi-display Spaces snapshot resumes confirmed display and defers missing display with its gaps intact")
    func partialSpacesSnapshotDefersOnlyMissingDisplay() {
        let appState = AppState(startServices: false)
        var snapshot: SpaceSnapshot? = SpaceSnapshot(
            displayOrder: ["display-1"],
            displaySpaces: ["display-1": DisplaySpaceInfo(displayID: "display-1", spaceIDs: ["space-1A"], currentSpaceID: "space-1A", currentSpaceIndex: 1)]
        )
        appState.spaceManager.snapshotProvider = { snapshot }

        appState.screenConfigurations[ConfigurationKey.make(spaceID: "space-1A", screenID: "screen-1")] = ScreenConfiguration(mode: .manualAssignment)
        appState.screenConfigurations[ConfigurationKey.make(spaceID: "space-2A", screenID: "screen-2")] = ScreenConfiguration(mode: .autoTiling)

        var appliedScreens: [(String, String, TilingMode)] = []
        var manualGapScreens: [String] = []
        var autoGapScreens: [(String, ScreenManager.GapSettings)] = []

        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { appState.spaceManager.syncSpacesResult() },
            screens: {
                [
                    AppState.PauseResumeScreenEntry(screenID: "screen-1", displayID: "display-1", visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000), screen: nil),
                    AppState.PauseResumeScreenEntry(screenID: "screen-2", displayID: "display-2", visibleFrame: CGRect(x: 1600, y: 0, width: 1600, height: 1000), screen: nil)
                ]
            },
            authoritativeSpaceID: { appState.spaceManager.authoritativeSpaceID(forDisplayID: $0, screensHaveSeparateSpaces: true) },
            modeForScreen: { entry, spaceID in
                appState.screenConfigurations[ConfigurationKey.make(spaceID: spaceID, screenID: entry.screenID)]?.mode ?? .none
            },
            applyModeForScreen: { entry, spaceID, mode in
                appliedScreens.append((entry.screenID, spaceID, mode))
            },
            reapplyManualGaps: { screenID, _ in manualGapScreens.append(screenID) },
            deferAutoTilingGaps: { screenID, _, gaps in autoGapScreens.append((screenID, gaps)) },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )

        appState.isPaused = true
        appState.setWindowGap(24)

        // Resume with partial snapshot: display-1 present, display-2 missing
        appState.isPaused = false
        #expect(appliedScreens.count == 1)
        #expect(appliedScreens[0].0 == "screen-1")
        #expect(manualGapScreens == ["screen-1"])
        #expect(autoGapScreens.isEmpty)
        #expect(appState.pendingResumeAfterSpaceSync)
        #expect(appState.pendingResumeScreenIDs == ["screen-2"])
        #expect(appState.pendingGapsBeforePauseByScreen["screen-2"] != nil)

        // Later snapshot includes display-2 -> drains only screen-2 with its deferred gaps
        snapshot = SpaceSnapshot(
            displayOrder: ["display-1", "display-2"],
            displaySpaces: [
                "display-1": DisplaySpaceInfo(displayID: "display-1", spaceIDs: ["space-1A"], currentSpaceID: "space-1A", currentSpaceIndex: 1),
                "display-2": DisplaySpaceInfo(displayID: "display-2", spaceIDs: ["space-2A"], currentSpaceID: "space-2A", currentSpaceIndex: 1)
            ]
        )
        _ = appState.spaceManager.syncSpacesResult()

        #expect(!appState.pendingResumeAfterSpaceSync)
        #expect(appState.pendingResumeScreenIDs.isEmpty)
        #expect(appliedScreens.count == 2)
        #expect(appliedScreens[1].0 == "screen-2")
        #expect(appliedScreens[1].1 == "space-2A")
        #expect(autoGapScreens.count == 1)
        #expect(autoGapScreens[0].0 == "screen-2")
    }

    @Test("Manual resolution change while paused rescales layout exactly once (no double-scaling) and flushes Drag to Snap rescale")
    func manualResolutionChangeWhilePausedDoesNotDoubleScaleAndFlushesDragSnapRescale() {
        let (isolatedDefaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = isolatedDefaults
        appState.setWindowGap(0)
        appState.setScreenEdgeGap(0)

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let currentVisible = appState.screenManager.visibleCGFrame(for: screen)
        let oldVisible = CGRect(
            x: currentVisible.minX,
            y: currentVisible.minY,
            width: currentVisible.width * 1.25,
            height: currentVisible.height
        )
        let spaceID = "space-res-test"

        // Persist a Manual 2-halves layout saved at the old (wider) resolution
        let template = PredefinedTemplates.halvesVertical
        let leftOldFrame = CGRect(x: oldVisible.minX, y: oldVisible.minY, width: oldVisible.width / 2, height: oldVisible.height)
        let rightOldFrame = CGRect(x: oldVisible.minX + oldVisible.width / 2, y: oldVisible.minY, width: oldVisible.width / 2, height: oldVisible.height)
        let winLeft = makeWindow(id: 50_001, owner: "LeftApp", frame: leftOldFrame)
        let winRight = makeWindow(id: 50_002, owner: "RightApp", frame: rightOldFrame)

        let savedInfo = SavedLayoutInfo(
            templateID: template.id,
            slots: [
                SavedLayoutInfo.SavedSlotInfo(slotID: template.zones[0].id, index: 0, ownerName: winLeft.ownerName, bundleIdentifier: winLeft.bundleIdentifier, frame: leftOldFrame, groupBundleIDs: nil, groupPIDs: nil),
                SavedLayoutInfo.SavedSlotInfo(slotID: template.zones[1].id, index: 1, ownerName: winRight.ownerName, bundleIdentifier: winRight.bundleIdentifier, frame: rightOldFrame, groupBundleIDs: nil, groupPIDs: nil)
            ],
            visibleFrame: oldVisible
        )
        let encoded = try! JSONEncoder().encode(savedInfo)
        isolatedDefaults.set(encoded, forKey: WindowLayoutManager.storageKey(forSpaceID: spaceID, screenID: screenID))

        appState.knownVisibleFrames[screenID] = oldVisible
        appState.screenConfigurations[ConfigurationKey.make(spaceID: spaceID, screenID: screenID)] = ScreenConfiguration(
            mode: .manualAssignment,
            templateID: template.id
        )

        var flushedDragSnapRescales: [(String, CGRect, CGRect)] = []
        var knownVisibleAtApplyTime: CGRect?

        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { .unchanged },
            screens: {
                [AppState.PauseResumeScreenEntry(screenID: screenID, displayID: displayID, visibleFrame: currentVisible, screen: screen)]
            },
            authoritativeSpaceID: { _ in spaceID },
            modeForScreen: { _, _ in .manualAssignment },
            applyModeForScreen: { _, targetSpaceID, _ in
                knownVisibleAtApplyTime = appState.knownVisibleFrames[screenID]
                if let loaded = appState.layoutManager.loadSavedLayout(forSpaceID: targetSpaceID, screenID: screenID) {
                    _ = appState.layoutManager.restoreLayout(
                        from: loaded.info,
                        template: template,
                        currentWindows: [winLeft, winRight],
                        forScreenID: screenID,
                        spaceID: targetSpaceID,
                        allowIdentityFallbackWithoutOverlap: true
                    )
                }
            },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { sid, old, new in
                flushedDragSnapRescales.append((sid, old, new))
            },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {
                // Run the real follow-up handleScreensChanged() to verify it does NOT rescale a second time
                appState.handleScreensChanged()
            },
            setupGlobalServices: {},
            finalizeResume: {}
        )

        appState.isPaused = true
        appState.isPaused = false

        #expect(knownVisibleAtApplyTime == currentVisible, "knownVisibleFrames must be updated BEFORE restoring Manual layout")
        let restoredSlots = appState.layoutManager.state(forScreenID: screenID).slots
        #expect(restoredSlots.count == 2)
        let expectedHalfWidth = currentVisible.width / 2
        #expect(abs(restoredSlots[0].frame.width - expectedHalfWidth) < 0.5, "Slot 0 must be scaled ONCE to half width, not double-scaled")
        #expect(abs(restoredSlots[1].frame.width - expectedHalfWidth) < 0.5, "Slot 1 must be scaled ONCE to half width, not double-scaled")

        #expect(flushedDragSnapRescales.count == 1)
        #expect(flushedDragSnapRescales[0].1 == oldVisible)
        #expect(flushedDragSnapRescales[0].2 == currentVisible)
        #expect(appState.pendingDragSnapVisibleAreaRescales.isEmpty)
    }

    @Test("Drag to Snap preserves pending visible-area rescale if Pause happens before the 500ms settle delay")
    func dragSnapPendingRescaleSurvivesPauseBeforeSettleDelay() {
        let appState = AppState(startServices: false)
        let oldVisible = CGRect(x: 0, y: 0, width: 2000, height: 1000)
        let newVisible = CGRect(x: 0, y: 0, width: 1600, height: 1000)

        // Simulate followVisibleAreaChanges updating knownVisibleFrames and recording pending rescale,
        // followed by Pause before the 500ms Task fires.
        appState.knownVisibleFrames["screen-ds"] = newVisible
        appState.recordPendingDragSnapVisibleAreaRescale(forScreenID: "screen-ds", from: oldVisible, to: newVisible)
        appState.isPaused = true

        var flushed: [(String, CGRect, CGRect)] = []
        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { .unchanged },
            screens: {
                [AppState.PauseResumeScreenEntry(screenID: "screen-ds", displayID: "display-ds", visibleFrame: newVisible, screen: nil)]
            },
            authoritativeSpaceID: { _ in "space-ds" },
            modeForScreen: { _, _ in .dragSnap },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { sid, old, new in flushed.append((sid, old, new)) },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )

        appState.isPaused = false
        #expect(flushed.count == 1)
        #expect(flushed[0].0 == "screen-ds")
        #expect(flushed[0].1 == oldVisible)
        #expect(flushed[0].2 == newVisible)
        #expect(appState.pendingDragSnapVisibleAreaRescales.isEmpty)
    }

    // MARK: - 8. P2 #9: Auto Tiling Delayed Restore With Deferred Gaps

    @Test("Auto Tiling delayed restore rescales saved custom frames to deferred gaps instead of reverting them")
    func autoTilingDelayedRestoreAppliesDeferredGapsAndPreservesCustomProportions() {
        let (isolatedDefaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = isolatedDefaults

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let visible = appState.screenManager.visibleCGFrame(for: screen)
        let spaceID = "space-auto-gaps"

        // Save a custom 60/40 Auto Tiling layout at gaps (8, 8)
        let oldGaps = ScreenManager.GapSettings(windowGap: 8, screenEdgeGap: 8)
        let newGaps = ScreenManager.GapSettings(windowGap: 20, screenEdgeGap: 16)
        appState.setWindowGap(oldGaps.windowGap)
        appState.setScreenEdgeGap(oldGaps.screenEdgeGap)

        let splitX = visible.minX + visible.width * 0.6
        let leftSaved = CGRect(
            x: visible.minX + oldGaps.screenEdgeGap,
            y: visible.minY + oldGaps.screenEdgeGap,
            width: (splitX - oldGaps.windowGap / 2) - (visible.minX + oldGaps.screenEdgeGap),
            height: visible.height - 2 * oldGaps.screenEdgeGap
        )
        let rightSaved = CGRect(
            x: splitX + oldGaps.windowGap / 2,
            y: visible.minY + oldGaps.screenEdgeGap,
            width: (visible.maxX - oldGaps.screenEdgeGap) - (splitX + oldGaps.windowGap / 2),
            height: visible.height - 2 * oldGaps.screenEdgeGap
        )

        let winA = makeWindow(id: 60_001, pid: 6001, owner: "Alpha", frame: leftSaved)
        let winB = makeWindow(id: 60_002, pid: 6002, owner: "Beta", frame: rightSaved)

        let template = PredefinedTemplates.halvesVertical
        let savedInfo = SavedLayoutInfo(
            templateID: template.id,
            slots: [
                SavedLayoutInfo.SavedSlotInfo(slotID: template.zones[0].id, index: 0, ownerName: winA.ownerName, bundleIdentifier: winA.bundleIdentifier, frame: leftSaved, groupBundleIDs: nil, groupPIDs: [winA.ownerPID]),
                SavedLayoutInfo.SavedSlotInfo(slotID: template.zones[1].id, index: 1, ownerName: winB.ownerName, bundleIdentifier: winB.bundleIdentifier, frame: rightSaved, groupBundleIDs: nil, groupPIDs: [winB.ownerPID])
            ],
            visibleFrame: visible
        )
        isolatedDefaults.set(try! JSONEncoder().encode(savedInfo), forKey: WindowLayoutManager.storageKey(forSpaceID: spaceID, screenID: screenID))

        let autoTiling = AutoTilingService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            layoutManager: appState.layoutManager,
            observeSystemEvents: false
        )
        autoTiling.allTemplates = appState.allTemplates
        var autoPrefs = AutoTilingPreferences.default
        autoPrefs.templateFor2Windows = template.id
        autoPrefs.maxWindows = 4
        autoTiling.preferences = autoPrefs
        autoTiling.enumerateWindowsProvider = { [winA, winB] }
        autoTiling.isWindowEligibleOverride = { _ in true }

        var appliedTargets: [CGWindowID: CGRect] = [:]
        autoTiling.batchSetFramesHandler = { targets in
            var results: [CGWindowID: Bool] = [:]
            for target in targets {
                appliedTargets[target.window.windowID] = target.frame
                results[target.window.windowID] = true
            }
            return results
        }
        appState.autoTilingService = autoTiling

        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { .unchanged },
            screens: {
                [AppState.PauseResumeScreenEntry(screenID: screenID, displayID: displayID, visibleFrame: visible, screen: screen)]
            },
            authoritativeSpaceID: { _ in spaceID },
            modeForScreen: { _, _ in .autoTiling },
            applyModeForScreen: { _, targetSpaceID, _ in
                autoTiling.startDynamic(forScreenID: screenID, skipInitialRedistribute: true, savedSpaceID: targetSpaceID)
            },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { sid, targetSpaceID, prevGaps in
                autoTiling.setPendingSavedGaps(prevGaps, forScreenID: sid, spaceID: targetSpaceID)
            },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )

        // Pause -> change gaps -> Resume
        appState.isPaused = true
        appState.setWindowGap(newGaps.windowGap)
        appState.setScreenEdgeGap(newGaps.screenEdgeGap)
        appState.isPaused = false

        #expect(autoTiling.pendingSavedGaps(forScreenID: screenID, spaceID: spaceID) == oldGaps)

        // Run the delayed Auto Tiling restore
        autoTiling.redistributeWindows(forScreenID: screenID, savedSpaceID: spaceID)
        defer { autoTiling.stop() }

        #expect(autoTiling.pendingSavedGaps(forScreenID: screenID, spaceID: spaceID) == nil)
        let slot0 = appliedTargets[winA.windowID]
        let slot1 = appliedTargets[winB.windowID]
        #expect(slot0 != nil && slot1 != nil)
        if let slot0, let slot1 {
            // New outer edge gaps (16px) and inner gap (20px) are applied
            #expect(abs(slot0.minX - (visible.minX + newGaps.screenEdgeGap)) < 0.5)
            #expect(abs(slot1.maxX - (visible.maxX - newGaps.screenEdgeGap)) < 0.5)
            #expect(abs((slot1.minX - slot0.maxX) - newGaps.windowGap) < 0.5)
            // Custom 60/40 proportion is preserved
            #expect(slot0.width > slot1.width * 1.3)
        }

        // Persisted SavedLayoutInfo was updated so later Space returns don't revert to old gaps
        let persisted = appState.layoutManager.loadSavedLayoutInfo(forSpaceID: spaceID, screenID: screenID)
        #expect(persisted?.slots.count == 2)
        if let persistedLeft = persisted?.slots[0].frame {
            #expect(abs(persistedLeft.minX - (visible.minX + newGaps.screenEdgeGap)) < 0.5)
        }
    }

    // MARK: - 9. P2 #11 & P2 #12: Focus Mode Custom Zone, Deferred Gaps & Off-Desktop Disable

    @Test("Custom 60% Focus zone is never saved as Manual slot geometry, and deferred gap reapply updates slotFrame without unfocusing")
    func focusModeCustomZoneAndDeferredGapReapply() {
        let appState = AppState(startServices: false)
        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let spaceID = appState.spaceID(for: screen)

        let focusService = FocusModeService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            observeMouseEvents: false
        )
        focusService.spaceIDForScreen = { _ in spaceID }
        focusService.customZone = CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        focusService.setFrameHandler = { _, _ in true }
        focusService.start()
        appState.focusModeService = focusService

        let snapBack = SnapBackService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            layoutManager: appState.layoutManager,
            observeMouseEvents: false
        )
        snapBack.focusModeService = focusService
        appState.snapBackService = snapBack

        appState.setWindowGap(4)
        appState.setScreenEdgeGap(4)
        appState.screenConfigurations[ConfigurationKey.make(spaceID: spaceID, screenID: screenID)] = ScreenConfiguration(
            mode: .manualAssignment,
            templateID: PredefinedTemplates.halvesVertical.id
        )

        let visible = appState.screenManager.visibleCGFrame(for: screen)
        let initialLeft = CGRect(x: visible.minX + 4, y: visible.minY + 4, width: visible.width / 2 - 6, height: visible.height - 8)
        let initialRight = CGRect(x: visible.minX + visible.width / 2 + 2, y: visible.minY + 4, width: visible.width / 2 - 6, height: visible.height - 8)

        let focusedWin = makeWindow(id: 71_001, owner: "Editor", frame: initialLeft)
        let neighborWin = makeWindow(id: 71_002, owner: "Browser", frame: initialRight)

        appState.layoutManager.setLayout(
            template: PredefinedTemplates.halvesVertical,
            windows: [focusedWin, neighborWin],
            forScreenID: screenID,
            spaceID: spaceID
        )
        let originalSlot0Frame = appState.layoutManager.state(forScreenID: screenID).slots[0].frame

        // Expand focusedWin into central 60% custom zone
        focusService.expand(focusedWin, on: screen)
        #expect(focusService.isFocusedWindow(focusedWin.windowID))

        let focusedLiveFrame = focusService.focusedWindows[focusedWin.windowID]!.focusFrame
        let movedFocusedWin = makeWindow(id: focusedWin.windowID, owner: "Editor", frame: focusedLiveFrame)

        // Updating slot frames (e.g. on Pause) MUST skip the focused window so its 60% zone does not overwrite Slot 0
        appState.updateSlotFramesFromWindows(
            forScreenID: screenID,
            currentWindows: [movedFocusedWin, neighborWin],
            screenFrame: appState.screenManager.visibleFrame(for: screen),
            isShownAtRealFrame: { _ in true }
        )
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[0].frame == originalSlot0Frame)

        // Deferred gap reapply while focusedWin stays in Focus Mode must NOT move focusedWin,
        // MUST move neighborWin, and MUST update focusedWin's saved slotFrame
        var repositionedIDs: [CGWindowID] = []
        snapBack.enumerateWindowsProvider = { [movedFocusedWin, neighborWin] }
        snapBack.setFrameHandler = { win, _ in
            repositionedIDs.append(win.windowID)
            return true
        }

        appState.isPaused = true
        appState.setWindowGap(24)
        appState.setScreenEdgeGap(20)
        appState.isPaused = false

        let updatedSlot0Frame = appState.layoutManager.state(forScreenID: screenID).slots[0].frame
        #expect(updatedSlot0Frame != originalSlot0Frame)
        #expect(repositionedIDs == [neighborWin.windowID], "Focused window must stay expanded and not be moved back into its slot")
        #expect(focusService.isFocusedWindow(focusedWin.windowID))
        #expect(focusService.focusedWindows[focusedWin.windowID]?.slotFrame == updatedSlot0Frame)
    }

    @Test("Disabling Focus Mode while paused on another desktop preserves slotFrame until returning to that desktop")
    func focusModeDeferredDisableOffDesktopPreservesPendingReturn() {
        let appState = AppState(startServices: false)
        let screen = appState.screenManager.activeScreen()
        var currentSpace = "space-A"

        let focusService = FocusModeService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            observeMouseEvents: false
        )
        focusService.spaceIDForScreen = { _ in currentSpace }
        focusService.restoreDelaySeconds = 0
        appState.focusModeService = focusService
        appState.focusModeEnabled = true
        focusService.start()

        let originalSlot = CGRect(x: 20, y: 40, width: 700, height: 900)
        let winA = makeWindow(id: 72_001, owner: "Writer", frame: originalSlot)

        var visibleWindows: [WindowInfo] = [winA]
        var restoredFrames: [(CGWindowID, CGRect)] = []
        focusService.enumerateWindowsProvider = { visibleWindows }
        focusService.windowExistsChecker = { $0 == winA.windowID }
        focusService.isWindowFullScreenChecker = { _ in false }
        focusService.raiseWindowHandler = { _ in }
        focusService.setFrameHandler = { win, frame in
            restoredFrames.append((win.windowID, frame))
            return true
        }

        // Expand winA on space-A
        focusService.expand(winA, on: screen)
        #expect(focusService.isFocusedWindow(winA.windowID))
        restoredFrames.removeAll()

        // Pause -> switch to space-B (winA is off-desktop, still exists) -> disable Focus Mode -> Resume on space-B
        appState.isPaused = true
        currentSpace = "space-B"
        visibleWindows = []
        appState.focusModeEnabled = false
        #expect(focusService.isActive, "Focus Mode stop must be deferred until Resume")

        appState.isPaused = false
        #expect(!focusService.isActive)
        #expect(!focusService.isFocusedWindow(winA.windowID))
        #expect(focusService.hasPendingReturn(windowID: winA.windowID))
        #expect(focusService.pendingReturnFrame(for: winA.windowID) == originalSlot)
        #expect(restoredFrames.isEmpty)

        // Return to space-A -> returnPendingWindows() restores winA to its exact slotFrame even with Focus Mode off
        currentSpace = "space-A"
        visibleWindows = [winA]
        focusService.returnPendingWindows()

        #expect(!focusService.hasPendingReturn(windowID: winA.windowID))
        #expect(restoredFrames.count == 1)
        #expect(restoredFrames[0].0 == winA.windowID)
        #expect(restoredFrames[0].1 == originalSlot)
    }

    @Test("Pause interrupting FocusModeService delayed restore preserves window in pendingReturns")
    func focusModeRestoreInterruptedByPausePreservesPendingReturn() async throws {
        let appState = AppState(startServices: false)
        let screen = appState.screenManager.activeScreen()
        let focusService = FocusModeService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            observeMouseEvents: false
        )
        focusService.spaceIDForScreen = { _ in "space-1" }
        focusService.restoreDelaySeconds = 0.04
        focusService.start()

        let originalSlot = CGRect(x: 30, y: 50, width: 640, height: 800)
        let win = makeWindow(id: 72_099, owner: "Notes", frame: originalSlot)
        var restoredFrames: [CGRect] = []
        focusService.enumerateWindowsProvider = { [win] }
        focusService.windowExistsChecker = { $0 == win.windowID }
        focusService.isWindowFullScreenChecker = { _ in false }
        focusService.raiseWindowHandler = { _ in }
        focusService.setFrameHandler = { _, frame in
            restoredFrames.append(frame)
            return true
        }

        focusService.expand(win, on: screen)
        restoredFrames.removeAll()

        let focused = focusService.focusedWindows[win.windowID]!
        focusService.restoreWindow(focused)
        // Pause before the 40ms delayed restore executes
        focusService.setPaused(true)

        try await Task.sleep(nanoseconds: 80_000_000)

        #expect(restoredFrames.isEmpty, "Delayed restore must not move window while paused")
        #expect(focusService.hasPendingReturn(windowID: win.windowID))
        #expect(focusService.pendingReturnFrame(for: win.windowID) == originalSlot)

        // Resume restores it cleanly via returnPendingWindows()
        focusService.setPaused(false)
        focusService.returnPendingWindows()
        #expect(restoredFrames == [originalSlot])
    }

    // MARK: - 10. P2 #13: Floating Window Dock Return During Pause

    @Test("Floating window restored from Dock during Pause is reconciled on Resume even when auto-grouping is off")
    func floatingWindowReturnedFromDockDuringPauseReconcilesOnResume() {
        let appState = AppState(startServices: false)
        let floating = FloatingWindowService(
            accessibilityService: appState.accessibilityService,
            windowManager: appState.windowManager,
            screenManager: appState.screenManager,
            observeAppActivation: false,
            observeMouseEvents: false
        )
        appState.floatingWindowService = floating

        let win = makeWindow(id: 81_001, owner: "Mail", frame: CGRect(x: 40, y: 40, width: 600, height: 700))
        var visibleWindows: [WindowInfo] = [win]
        var isMinimized = false
        var restoredCallbacks: [CGWindowID] = []

        floating.enumerateWindowsProvider = { visibleWindows }
        floating.windowExistsChecker = { $0 == win.windowID }
        floating.isWindowMinimizedChecker = { _ in isMinimized }
        floating.isWindowFullScreenChecker = { _ in false }
        floating.raiseWindowHandler = { _, _ in true }
        floating.onRestoreWindow = { restoredWin, _ in
            restoredCallbacks.append(restoredWin.windowID)
            return true
        }

        // Float win, then minimize it so it enters pendingReturns BEFORE Pause
        floating.float(window: win, slotIndex: 0, wasGrouped: false, screenID: "screen-1", spaceID: "space-1")
        isMinimized = true
        visibleWindows = []
        #expect(floating.endForHiddenWindows())
        #expect(floating.hasPendingReturn(windowID: win.windowID))

        // Pause -> user restores win from Dock and turns off autoGroupSameApp -> Resume
        appState.isPaused = true
        isMinimized = false
        visibleWindows = [win]
        appState.autoGroupSameApp = false

        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { .unchanged },
            screens: {
                [AppState.PauseResumeScreenEntry(screenID: "screen-1", displayID: "display-1", visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000), screen: nil)]
            },
            authoritativeSpaceID: { _ in "space-1" },
            modeForScreen: { _, _ in .manualAssignment },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {
                appState.reconcileFloatingAndFocusAfterResume(visibleWindowIDs: Set(visibleWindows.map(\.windowID)))
            },
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )

        appState.isPaused = false

        #expect(!floating.hasPendingReturn(windowID: win.windowID))
        #expect(restoredCallbacks == [win.windowID])
    }

    // MARK: - 11. P2 #14: Ignore Added During Pause Promotes Grouped Window

    @Test("Adding an app to Ignore while paused promotes a grouped Manual window into the freed slot on Resume")
    func ignoreAddedDuringPausePromotesGroupedWindowOnResume() {
        let (isolatedDefaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = isolatedDefaults
        appState.isGroupingEnabled = true

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let visible = appState.screenManager.visibleCGFrame(for: screen)
        let spaceID = "space-ignore-promote"
        let template = PredefinedTemplates.halvesVertical

        let leftFrame = CGRect(x: visible.minX, y: visible.minY, width: visible.width / 2, height: visible.height)
        let rightFrame = CGRect(x: visible.minX + visible.width / 2, y: visible.minY, width: visible.width / 2, height: visible.height)

        let winA = makeWindow(id: 90_001, pid: 9001, owner: "AppA", bundleID: "com.example.appa", frame: leftFrame)
        let winB = makeWindow(id: 90_002, pid: 9002, owner: "AppB", bundleID: "com.example.appb", frame: rightFrame)
        let winC = makeWindow(id: 90_003, pid: 9003, owner: "AppC", bundleID: "com.example.appc", frame: rightFrame)

        // Before Pause: Slot 0 = [A], Slot 1 = [B, C], saved to isolated storage
        appState.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: leftFrame, windows: [winA]),
                Slot(id: template.zones[1].id, index: 1, frame: rightFrame, windows: [winB, winC])
            ],
            forScreenID: screenID,
            spaceID: spaceID
        )
        appState.layoutManager.saveLayoutInfo(forSpaceID: spaceID, screenID: screenID)

        // Pause -> add AppA to Ignore
        appState.isPaused = true
        appState.addIgnoredApp("com.example.appa")
        #expect(appState.ignoredApps.contains("com.example.appa"))

        var positioned: [(CGWindowID, Int)] = []
        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { .unchanged },
            screens: {
                [AppState.PauseResumeScreenEntry(screenID: screenID, displayID: displayID, visibleFrame: visible, screen: screen)]
            },
            authoritativeSpaceID: { _ in spaceID },
            modeForScreen: { _, _ in .manualAssignment },
            applyModeForScreen: { _, targetSpaceID, _ in
                // Simulate Manual restore where windowManager excludes newly-ignored AppA:
                // Slot 0 restores empty, Slot 1 restores [B, C].
                if let loaded = appState.layoutManager.loadSavedLayout(forSpaceID: targetSpaceID, screenID: screenID) {
                    _ = appState.layoutManager.restoreLayout(
                        from: loaded.info,
                        template: template,
                        currentWindows: [winB, winC],
                        forScreenID: screenID,
                        spaceID: targetSpaceID,
                        allowIdentityFallbackWithoutOverlap: true
                    )
                }
            },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { bundleID, screenIDs in
                appState.evictIgnoredAppFromLayouts(
                    bundleID,
                    screenIDs: screenIDs,
                    redistributeAutoTiling: false,
                    enumerateWindowsProvider: { [winB, winC] },
                    positionWindow: { win, slotIdx, _ in positioned.append((win.windowID, slotIdx)) }
                )
            },
            promoteGroupedWindowsOnManualScreen: { sid, targetSpaceID in
                appState.promoteGroupedWindowsIntoEmptySlots(
                    on: sid,
                    visibleWindowIDs: [winB.windowID, winC.windowID],
                    positionWindow: { win, slotIdx, _ in positioned.append((win.windowID, slotIdx)) }
                )
                appState.layoutManager.saveLayoutInfo(forSpaceID: targetSpaceID, screenID: sid)
            },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )

        // Resume -> C must be promoted from Slot 1 into the freed Slot 0!
        appState.isPaused = false

        let finalSlots = appState.layoutManager.state(forScreenID: screenID).slots
        #expect(finalSlots[0].windows.map(\.windowID) == [winC.windowID])
        #expect(finalSlots[1].windows.map(\.windowID) == [winB.windowID])
        #expect(positioned.count == 1)
        #expect(positioned[0].0 == winC.windowID)
        #expect(positioned[0].1 == 0)
        #expect(appState.ignoredAppsBeforePause == nil)
    }

    // MARK: - 12. P2 #15 & P2 #16: Stale Space Inspection & Isolated Menu/Defaults

    @Test("Stale layoutManager from previous desktop does not leak into CLI, AppleScript, or SpaceBar menu while paused")
    func staleLayoutFromPreviousDesktopDoesNotLeakWhilePaused() async {
        let previousAppState = Scripting.appState
        defer { Scripting.appState = previousAppState }

        let appState = AppState(startServices: false)
        appState.spaceBarController.switcherWindowsProvider = { [] }
        Scripting.appState = appState

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let displayID = appState.screenManager.displayIdentifier(for: screen)

        // Seed space-A with an active Manual layout (Halves)
        appState.spaceManager.snapshotProvider = {
            SpaceSnapshot(
                displayOrder: [displayID],
                displaySpaces: [displayID: DisplaySpaceInfo(displayID: displayID, spaceIDs: ["space-A", "space-B"], currentSpaceID: "space-A", currentSpaceIndex: 1)]
            )
        }
        _ = appState.spaceManager.syncSpacesResult()

        let winA = makeWindow(id: 95_001, owner: "OldDesktopApp")
        appState.screenConfigurations[ConfigurationKey.make(spaceID: "space-A", screenID: screenID)] = ScreenConfiguration(
            mode: .manualAssignment,
            templateID: PredefinedTemplates.halvesVertical.id
        )
        appState.screenConfigurations[ConfigurationKey.make(spaceID: "space-B", screenID: screenID)] = ScreenConfiguration(
            mode: .manualAssignment,
            templateID: PredefinedTemplates.thirdsVertical.id
        )
        appState.layoutManager.setLayout(
            template: PredefinedTemplates.halvesVertical,
            windows: [winA],
            forScreenID: screenID,
            spaceID: "space-A"
        )

        // Pause and switch macOS desktop to space-B (layoutManager still holds stale space-A state)
        appState.isPaused = true
        appState.spaceManager.snapshotProvider = {
            SpaceSnapshot(
                displayOrder: [displayID],
                displaySpaces: [displayID: DisplaySpaceInfo(displayID: displayID, spaceIDs: ["space-A", "space-B"], currentSpaceID: "space-B", currentSpaceIndex: 2)]
            )
        }
        _ = appState.spaceManager.syncSpacesResult()

        // CLI `slots --json` must NOT report space-A's OldDesktopApp slot
        let slotsResp = await RaptoCommandExecutor.handleCLI(arguments: ["slots", "--json"], appState: appState)
        #expect(slotsResp.ok)
        #expect(!slotsResp.stdout.contains("OldDesktopApp"))
        #expect(slotsResp.stdout.contains(PredefinedTemplates.thirdsVertical.name))

        // CLI `status --json` must report space-B's template (Thirds), not space-A's (Halves)
        let statusResp = await RaptoCommandExecutor.handleCLI(arguments: ["status", "--json"], appState: appState)
        #expect(statusResp.ok)
        #expect(statusResp.stdout.contains(PredefinedTemplates.thirdsVertical.name))
        #expect(!statusResp.stdout.contains(PredefinedTemplates.halvesVertical.name))

        // AppleScript desktopJSON must report space-B's template ID as currentLayoutID
        let desktopJSON = Scripting.desktopJSON()
        let parsedDesktop = try! JSONSerialization.jsonObject(with: Data(desktopJSON.utf8)) as! [String: Any]
        #expect(parsedDesktop["currentLayoutID"] as? String == PredefinedTemplates.thirdsVertical.id.uuidString)

        // SpaceBarMenu must display space-B's template and disable Restore Layout
        let spaceB = SpaceBarSpace(id: 2, key: "space-B", number: 2, isCurrent: true, isFullScreen: false, glyphs: [])
        let menu = appState.makeSpaceBarMenu(for: spaceB, glyph: nil, displayID: displayID, availableUpdateVersion: nil, switcherSnapshotProvider: { [] })
        #expect(menu != nil)
        #expect(menu?.items.contains { $0.title == "Layout: \(PredefinedTemplates.thirdsVertical.name)" } == true)
        #expect(menu?.items.first { $0.title == "Restore Layout" }?.isEnabled == false)
    }

    @Test("Isolated SpaceBar menu and paused settings do not instantiate Sparkle, lazy switchers, or write UserDefaults.standard")
    func isolatedMenuAndPausedSettingsNeverTouchStandardDefaultsOrLiveServices() {
        let defaults = UserDefaults.standard
        let watchedKeys = [
            "windowGap",
            "screenEdgeGap",
            "focusModeEnabled",
            "groupIndicatorsHidden",
            "defaultModeForNewSpaces",
            "rapto.hotkeyPreset",
            "rapto.customHotkeyBindings",
            "rapto.hotkeyPreset.backup"
        ]
        let before = Dictionary(uniqueKeysWithValues: watchedKeys.map { ($0, defaults.object(forKey: $0)) })

        let appState = AppState(startServices: false)
        let screen = appState.screenManager.activeScreen()
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let screenID = appState.screenManager.identifier(for: screen)
        let spaceKey = appState.spaceID(for: screen)
        appState.screenConfigurations[ConfigurationKey.make(spaceID: spaceKey, screenID: screenID)] = ScreenConfiguration(
            mode: .manualAssignment,
            templateID: PredefinedTemplates.halvesVertical.id
        )
        appState.workspaces = [Workspace(name: "Dev", screens: [])]
        appState.isOverlayVisible = true

        appState.isPaused = true
        appState.setWindowGap(42)
        appState.setScreenEdgeGap(36)
        appState.focusModeEnabled = false
        appState.groupIndicatorsHidden = true
        appState.defaultModeForNewSpaces = .autoTiling

        #expect(!appState.isOverlayVisible)
        #expect(appState.spaceBarController.isPaused)
        #expect(!appState.didCreateWindowFlow)
        #expect(!appState.didCreateWindowSwitcher)
        appState.toggleOverlay()
        #expect(!appState.isOverlayVisible)

        let space = SpaceBarSpace(id: 1, key: spaceKey, number: 1, isCurrent: true, isFullScreen: false, glyphs: [])
        let menu = appState.makeSpaceBarMenu(
            for: space,
            glyph: nil,
            displayID: displayID,
            availableUpdateVersion: nil,
            switcherSnapshotProvider: { [] }
        )
        #expect(menu != nil)
        #expect(menu?.items.first { $0.title == "Resume Rapto" }?.isEnabled == true)
        #expect(menu?.items.first { $0.title == "Settings…" }?.isEnabled == true)
        #expect(menu?.items.first { $0.title == "Quit Rapto" }?.isEnabled == true)
        #expect(menu?.items.first { $0.title.hasPrefix("Open Window Flow") }?.isEnabled == false)
        #expect(menu?.items.first { $0.title.hasPrefix("Mode:") }?.isEnabled == false)
        #expect(menu?.items.first { $0.title.hasPrefix("Layout:") }?.isEnabled == false)
        #expect(menu?.items.first { $0.title == "Open Overlay" }?.isEnabled == false)
        #expect(menu?.items.first { $0.title == "Restore Layout" }?.isEnabled == false)

        let workspacesMenu = menu?.items.first { $0.title == "Workspaces" }?.submenu
        #expect(workspacesMenu?.items.first { $0.title == "Dev" }?.isEnabled == false)
        #expect(workspacesMenu?.items.first { $0.title == "Open in New Desktop" }?.isEnabled == false)
        #expect(workspacesMenu?.items.first { $0.title == "Close Workspace" }?.isEnabled == false)

        for key in watchedKeys {
            let afterVal = defaults.object(forKey: key) as? NSObject
            let beforeVal = before[key] as? NSObject
            #expect(afterVal == beforeVal, "Isolated test must not write '\(key)' to UserDefaults.standard")
        }
    }

    // MARK: - 13. FloatingWindowService, DoubleClickGuard & SpaceBarController Core Pause Contracts

    @Test("FloatingWindowService pause suppresses raising, double-tap, and mutations while preserving state")
    func floatingWindowServicePauseContract() {
        let accessibility = AccessibilityService(configureSystemTimeout: false)
        let windowManager = WindowManager()
        let screenManager = ScreenManager(startMonitoring: false)
        let service = FloatingWindowService(
            accessibilityService: accessibility,
            windowManager: windowManager,
            screenManager: screenManager,
            observeAppActivation: false,
            observeMouseEvents: false
        )

        let floatedWin = makeWindow(id: 88_101, pid: 5001, owner: "Notes")
        let otherWin = makeWindow(id: 88_102, pid: 5002, owner: "Terminal")
        var visibleWindows: [WindowInfo] = [floatedWin, otherWin]
        var silentRaiseCount = 0
        var restoredFrames: [CGWindowID] = []

        service.doubleTapEnabled = true
        service.doubleTapModifier = .optionCommand
        service.enumerateWindowsProvider = { visibleWindows }
        service.windowExistsChecker = { id in id == floatedWin.windowID || id == otherWin.windowID }
        service.raiseWindowHandler = { _, activateApp in
            if !activateApp { silentRaiseCount += 1 }
            return true
        }
        service.restoreFrameHandler = { win, _ in restoredFrames.append(win.windowID) }

        service.float(window: floatedWin, slotIndex: 0, wasGrouped: false, screenID: "screen-1", spaceID: "space-1")
        #expect(service.isFloating(windowID: floatedWin.windowID))
        #expect(service.isDoubleTapModifierHeld([.option, .command]))

        service.setPaused(true)
        #expect(service.isPaused)
        #expect(service.isFloating(windowID: floatedWin.windowID))
        #expect(!service.isDoubleTapModifierHeld([.option, .command]))

        service.handleApplicationActivated(pid: 5002)
        service.raiseAllFloatingWindows()
        #expect(silentRaiseCount == 0)

        service.float(window: otherWin)
        #expect(!service.isFloating(windowID: otherWin.windowID))
        service.unfloat(window: floatedWin)
        #expect(service.isFloating(windowID: floatedWin.windowID))
        #expect(restoredFrames.isEmpty)

        visibleWindows = [otherWin]
        service.endForHiddenWindows()
        #expect(service.isFloating(windowID: floatedWin.windowID))
        #expect(!service.hasPendingReturn(windowID: floatedWin.windowID))

        visibleWindows = [floatedWin, otherWin]
        service.setPaused(false)
        #expect(!service.isPaused)
        #expect(service.isFloating(windowID: floatedWin.windowID))
        #expect(service.isDoubleTapModifierHeld([.option, .command]))

        service.handleApplicationActivated(pid: 5002)
        #expect(silentRaiseCount == 1)
    }

    @Test("DoubleClickGuard and SpaceBarController enforce Pause cleanly")
    func doubleClickGuardAndSpaceBarControllerPauseContract() {
        let guardService = DoubleClickGuard()
        guardService.setPaused(true)
        #expect(guardService.isPaused)
        #expect(!guardService.context.isWatching)
        guardService.setPaused(false)
        #expect(!guardService.isPaused)
        #expect(!guardService.context.isWatching)

        var tracker = SpaceBarNavigationTracker()
        let switchHandle = tracker.allocateHandle()
        let addHandle = tracker.allocateHandle()
        let initialGen = tracker.beginSwitch(handle: switchHandle)

        var addOutcome: SpaceBarAddDesktopOutcome?
        #expect(tracker.beginAddDesktop(handle: addHandle) { addOutcome = $0 })

        let cancelled = tracker.cancelAll()
        #expect(cancelled.shouldCloseMissionControl)
        #expect(cancelled.addDesktopCompletions.count == 1)
        #expect(tracker.switchGeneration > initialGen)
        #expect(tracker.activeSwitchHandle == nil)
        #expect(!tracker.isAddingDesktop)
        cancelled.addDesktopCompletions.first?(.cancelled)
        #expect(addOutcome == .cancelled)

        let controller = SpaceBarController()
        controller.setPaused(true)
        #expect(controller.isPaused)
        #expect(!controller.switchDesktop(to: .next, onDisplayID: "display-1"))
        #expect(!controller.moveFrontWindow(to: .next, followOverride: nil))

        let moveResult = controller.moveWindow(matchingApp: "Safari", windowID: nil, to: .number(2), followOverride: nil)
        if case .failure(let error) = moveResult {
            #expect(error.message == RaptoCommandExecutor.pausedErrorMessage)
            #expect(error.exitCode == 1)
        } else {
            Issue.record("Expected moveWindow to fail while paused")
        }

        var performOutcome: SpaceBarNavigationOutcome?
        controller.perform(on: 42, displayID: "display-1", handle: nil) { performOutcome = $0 }
        #expect(performOutcome == .cancelled)

        var addDesktopOutcome: SpaceBarAddDesktopOutcome?
        controller.addDesktop(displayID: "display-1", handle: nil) { addDesktopOutcome = $0 }
        #expect(addDesktopOutcome == .cancelled)
    }

    // MARK: - 14. Round 2 Edge Cases (P1 #1, P1 #2, P2 #7, #8, #9, #10, #11, #12)

    @Test("Already-resumed display keeps handling Space switches while another display is pending, disconnecting pending display clears wait, and reconnect without authoritative Space defers")
    func partialResumeSpaceSwitchDisconnectAndReconnectWithoutAuthoritativeSpace() {
        let appState = AppState(startServices: false)
        let screen = appState.screenManager.activeScreen()
        let activeScreenID = appState.screenManager.identifier(for: screen)
        let activeDisplayID = appState.screenManager.displayIdentifier(for: screen)

        // 1. P1 #1: Only displays in resumingScreenIDs or pendingResumeScreenIDs are deferred;
        // an already-resumed display (D1) processes Space transitions immediately while D2 awaits Spaces.
        #expect(!AppState.shouldDeferDisplaySpaceChange(
            screenID: activeScreenID,
            resumingScreenIDs: [],
            pendingResumeScreenIDs: ["screen-2"],
            pendingResumeAfterSpaceSync: true
        ))
        #expect(AppState.shouldDeferDisplaySpaceChange(
            screenID: "screen-2",
            resumingScreenIDs: [],
            pendingResumeScreenIDs: ["screen-2"],
            pendingResumeAfterSpaceSync: true
        ))
        #expect(!AppState.shouldDeferDisplaySpaceChange(
            screenID: activeScreenID,
            resumingScreenIDs: ["screen-2"],
            pendingResumeScreenIDs: ["screen-2"],
            pendingResumeAfterSpaceSync: true
        ))

        // Live handleDisplaySpaceChanged updates previousDisplaySpaceIDs for D1 (not deferred),
        // and leaves D2 untouched when D2 is deferred.
        appState.pendingResumeScreenIDs = ["screen-2"]
        appState.pendingResumeAfterSpaceSync = true
        appState.previousDisplaySpaceIDs[activeDisplayID] = "space-1A"
        appState.handleDisplaySpaceChanged(displayID: activeDisplayID, to: "space-1B")
        #expect(appState.previousDisplaySpaceIDs[activeDisplayID] == "space-1B")

        // 2. P1 #2: Disconnecting pending screen-2 removes it from pendingResumeScreenIDs,
        // ends pendingResumeAfterSpaceSync, clears ignoredAppsBeforePause, and marks screen-2 lost.
        var connectedEntries = [
            AppState.PauseResumeScreenEntry(screenID: activeScreenID, displayID: activeDisplayID, visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000), screen: screen),
            AppState.PauseResumeScreenEntry(screenID: "screen-2", displayID: "display-2", visibleFrame: CGRect(x: 1600, y: 0, width: 1600, height: 1000), screen: nil)
        ]
        var snapshot: SpaceSnapshot? = SpaceSnapshot(
            displayOrder: [activeDisplayID],
            displaySpaces: [activeDisplayID: DisplaySpaceInfo(displayID: activeDisplayID, spaceIDs: ["space-1A"], currentSpaceID: "space-1A", currentSpaceIndex: 1)]
        )
        appState.spaceManager.snapshotProvider = { snapshot }

        var reconcileCalled = 0
        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { appState.spaceManager.syncSpacesResult() },
            screens: { connectedEntries },
            authoritativeSpaceID: { appState.spaceManager.authoritativeSpaceID(forDisplayID: $0, screensHaveSeparateSpaces: true) },
            modeForScreen: { _, _ in .none },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: { reconcileCalled += 1 },
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )

        appState.isPaused = true
        appState.isPaused = false
        #expect(appState.pendingResumeAfterSpaceSync)
        #expect(appState.pendingResumeScreenIDs == ["screen-2"])

        // Physically disconnect screen-2 while pending
        connectedEntries = [connectedEntries[0]]
        appState.completePendingResumeIfPossible()
        #expect(!appState.pendingResumeAfterSpaceSync)
        #expect(appState.pendingResumeScreenIDs.isEmpty)
        #expect(appState.lostScreenIDs.contains("screen-2"))
        #expect(appState.ignoredAppsBeforePause == nil)
        #expect(reconcileCalled >= 2)

        // 3. P2 #7: Reconnecting a lost screen when its display lacks an authoritative Space ID
        // defers it into pendingResumeScreenIDs instead of applying fallback global Space ID.
        appState.lostScreenIDs.insert(activeScreenID)
        snapshot = SpaceSnapshot(
            displayOrder: ["other-display"],
            displaySpaces: ["other-display": DisplaySpaceInfo(displayID: "other-display", spaceIDs: ["space-other"], currentSpaceID: "space-other", currentSpaceIndex: 1)]
        )
        _ = appState.spaceManager.syncSpacesResult()
        appState.pendingResumeScreenIDs.removeAll()
        appState.pendingResumeAfterSpaceSync = false
        appState.handleScreensChanged()

        if NSScreen.screensHaveSeparateSpaces {
            #expect(appState.pendingResumeScreenIDs.contains(activeScreenID))
            #expect(appState.pendingResumeAfterSpaceSync)
            #expect(appState.lostScreenIDs.contains(activeScreenID))
        }
    }

    @Test("Second Pause before Auto Tiling delayed restore or after unavailable Resume preserves earliest pre-pause gaps and ignoredApps")
    func secondPauseBeforeAutoTilingDelayedRestorePreservesGapsAndIgnoredApps() {
        let (isolatedDefaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = isolatedDefaults

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let visible = appState.screenManager.visibleCGFrame(for: screen)
        let spaceID = "space-auto-repause"
        let template = PredefinedTemplates.halvesVertical

        let oldGaps = ScreenManager.GapSettings(windowGap: 8, screenEdgeGap: 8)
        let newGaps = ScreenManager.GapSettings(windowGap: 20, screenEdgeGap: 16)
        appState.setWindowGap(oldGaps.windowGap)
        appState.setScreenEdgeGap(oldGaps.screenEdgeGap)

        let leftSaved = CGRect(x: visible.minX + 8, y: visible.minY + 8, width: visible.width / 2 - 12, height: visible.height - 16)
        let rightSaved = CGRect(x: visible.minX + visible.width / 2 + 4, y: visible.minY + 8, width: visible.width / 2 - 12, height: visible.height - 16)
        let winA = makeWindow(id: 62_001, pid: 6201, owner: "Alpha", frame: leftSaved)
        let winB = makeWindow(id: 62_002, pid: 6202, owner: "Beta", frame: rightSaved)

        let savedInfo = SavedLayoutInfo(
            templateID: template.id,
            slots: [
                SavedLayoutInfo.SavedSlotInfo(slotID: template.zones[0].id, index: 0, ownerName: winA.ownerName, bundleIdentifier: winA.bundleIdentifier, frame: leftSaved, groupBundleIDs: nil, groupPIDs: [winA.ownerPID]),
                SavedLayoutInfo.SavedSlotInfo(slotID: template.zones[1].id, index: 1, ownerName: winB.ownerName, bundleIdentifier: winB.bundleIdentifier, frame: rightSaved, groupBundleIDs: nil, groupPIDs: [winB.ownerPID])
            ],
            visibleFrame: visible
        )
        isolatedDefaults.set(try! JSONEncoder().encode(savedInfo), forKey: WindowLayoutManager.storageKey(forSpaceID: spaceID, screenID: screenID))

        let autoTiling = AutoTilingService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            layoutManager: appState.layoutManager,
            observeSystemEvents: false
        )
        autoTiling.allTemplates = appState.allTemplates
        var autoPrefs = AutoTilingPreferences.default
        autoPrefs.templateFor2Windows = template.id
        autoPrefs.maxWindows = 4
        autoTiling.preferences = autoPrefs
        autoTiling.enumerateWindowsProvider = { [winA, winB] }
        autoTiling.isWindowEligibleOverride = { _ in true }
        var appliedTargets: [CGWindowID: CGRect] = [:]
        autoTiling.batchSetFramesHandler = { targets in
            var results: [CGWindowID: Bool] = [:]
            for target in targets {
                appliedTargets[target.window.windowID] = target.frame
                results[target.window.windowID] = true
            }
            return results
        }
        appState.autoTilingService = autoTiling

        var syncResult: SpaceManager.SyncResult = .unavailable
        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { syncResult },
            screens: {
                [AppState.PauseResumeScreenEntry(screenID: screenID, displayID: displayID, visibleFrame: visible, screen: screen)]
            },
            authoritativeSpaceID: { _ in syncResult == .unavailable ? nil : spaceID },
            modeForScreen: { _, _ in .autoTiling },
            applyModeForScreen: { _, targetSpaceID, _ in
                autoTiling.startDynamic(forScreenID: screenID, skipInitialRedistribute: true, savedSpaceID: targetSpaceID)
            },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { sid, targetSpaceID, prevGaps in
                autoTiling.setPendingSavedGaps(prevGaps, forScreenID: sid, spaceID: targetSpaceID)
            },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )

        // Pause #1 -> change gaps and add an ignored app -> Resume while Spaces are .unavailable
        let initialIgnored = appState.ignoredApps
        appState.isPaused = true
        appState.setWindowGap(newGaps.windowGap)
        appState.setScreenEdgeGap(newGaps.screenEdgeGap)
        appState.addIgnoredApp("com.example.tempignored")
        appState.isPaused = false
        #expect(appState.pendingResumeAfterSpaceSync)

        // Pause #2 after .unavailable Resume MUST preserve earliest pre-pause gaps and ignoredAppsBeforePause
        appState.isPaused = true
        #expect(appState.pendingGapsBeforePauseByScreen[screenID] == oldGaps)
        #expect(appState.ignoredAppsBeforePause == initialIgnored)

        // Resume #2 with authoritative Spaces sets pendingSavedGaps on autoTiling
        syncResult = .unchanged
        appState.isPaused = false
        #expect(autoTiling.pendingSavedGaps(forScreenID: screenID, spaceID: spaceID) == oldGaps)

        // Pause #3 BEFORE the 600ms delayed Auto Tiling restore runs MUST recover oldGaps before stop()
        appState.isPaused = true
        #expect(appState.pendingAutoTilingGapsByDesktop["\(spaceID)|\(screenID)"] == oldGaps)

        // Resume #3 hands oldGaps back to Auto Tiling; an intermediate savedSpaceID: nil call must NOT consume it
        appState.isPaused = false
        #expect(autoTiling.pendingSavedGaps(forScreenID: screenID, spaceID: spaceID) == oldGaps)
        autoTiling.redistributeWindows(forScreenID: screenID, savedSpaceID: nil)
        #expect(autoTiling.pendingSavedGaps(forScreenID: screenID, spaceID: spaceID) == oldGaps)

        // Final delayed restore with savedSpaceID consumes oldGaps and applies newGaps (20/16)
        appState.layoutManager.setMode(.idle)
        appliedTargets.removeAll()
        autoTiling.redistributeWindows(forScreenID: screenID, savedSpaceID: spaceID)
        defer { autoTiling.stop() }
        #expect(autoTiling.pendingSavedGaps(forScreenID: screenID, spaceID: spaceID) == nil)
        if let slot0 = appliedTargets[winA.windowID], let slot1 = appliedTargets[winB.windowID] {
            #expect(abs(slot0.minX - (visible.minX + newGaps.screenEdgeGap)) < 0.5)
            #expect(abs((slot1.minX - slot0.maxX) - newGaps.windowGap) < 0.5)
        } else {
            Issue.record("Expected both Auto Tiling windows to receive rescaled frames")
        }
    }

    @Test("Resolution change with active Focus Mode and unchanged gaps updates focused and pending-return slotFrames")
    func focusModeSlotFrameUpdatesOnResolutionChangeWithoutGapChange() {
        let appState = AppState(startServices: false)
        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let spaceID = "space-focus-res"

        let focusService = FocusModeService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            observeMouseEvents: false
        )
        focusService.spaceIDForScreen = { _ in spaceID }
        focusService.setFrameHandler = { _, _ in true }
        focusService.start()
        appState.focusModeService = focusService

        let oldLeft = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let newLeft = CGRect(x: 0, y: 0, width: 800, height: 1000)
        let focusedWin = makeWindow(id: 74_001, owner: "Editor", frame: oldLeft)

        focusService.expand(focusedWin, on: screen)
        #expect(focusService.focusedWindows[focusedWin.windowID]?.slotFrame == oldLeft)

        // Restore rescaled slot frame (no gap change) and run repositionRestoredSlots
        let template = PredefinedTemplates.halvesVertical
        appState.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: newLeft, windows: [focusedWin]),
                Slot(id: template.zones[1].id, index: 1, frame: CGRect(x: 800, y: 0, width: 800, height: 1000), windows: [])
            ],
            forScreenID: screenID,
            spaceID: spaceID
        )
        appState.repositionRestoredSlots(forScreenID: screenID)

        #expect(focusService.isFocusedWindow(focusedWin.windowID), "Focused window must remain in Focus Mode")
        #expect(focusService.focusedWindows[focusedWin.windowID]?.slotFrame == newLeft, "Focused window's saved slotFrame must update to the rescaled slot")
    }

    @Test("Fast Pause -> Resume before FocusModeService 50ms restore callback restores immediately and never strands window")
    func fastPauseResumeBeforeFocusModeDelayedRestoreRestoresImmediately() async throws {
        let appState = AppState(startServices: false)
        let screen = appState.screenManager.activeScreen()
        let focusService = FocusModeService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            observeMouseEvents: false
        )
        focusService.spaceIDForScreen = { _ in "space-1" }
        focusService.restoreDelaySeconds = 0.05
        focusService.start()

        let originalSlot = CGRect(x: 16, y: 32, width: 700, height: 800)
        let win = makeWindow(id: 75_001, owner: "Notes", frame: originalSlot)
        var restoredFrames: [CGRect] = []
        focusService.enumerateWindowsProvider = { [win] }
        focusService.windowExistsChecker = { $0 == win.windowID }
        focusService.isWindowFullScreenChecker = { _ in false }
        focusService.raiseWindowHandler = { _ in }
        focusService.setFrameHandler = { _, frame in
            restoredFrames.append(frame)
            return true
        }

        focusService.expand(win, on: screen)
        restoredFrames.removeAll()

        let focused = focusService.focusedWindows[win.windowID]!
        focusService.restoreWindow(focused)
        #expect(focusService.hasPendingReturn(windowID: win.windowID), "pendingReturn must be registered synchronously")

        // Fast Pause -> Resume BEFORE the 50ms restore callback fires
        focusService.setPaused(true)
        focusService.setPaused(false)
        focusService.returnPendingWindows()

        #expect(restoredFrames == [originalSlot], "Resume must restore immediately without waiting for stale callback")
        #expect(!focusService.hasPendingReturn(windowID: win.windowID))

        // Wait past the 50ms delayed callback: stale callback must NOT restore a second time or re-add pendingReturn
        try await Task.sleep(nanoseconds: 90_000_000)
        #expect(restoredFrames == [originalSlot])
        #expect(!focusService.hasPendingReturn(windowID: win.windowID))
    }

    @Test("Floating window returning from Dock on an unconfirmed display stays queued during partial Resume until display confirms")
    func floatingWindowReturnOnUnconfirmedDisplayWaitsForConfirmation() {
        let appState = AppState(startServices: false)
        let floating = FloatingWindowService(
            accessibilityService: appState.accessibilityService,
            windowManager: appState.windowManager,
            screenManager: appState.screenManager,
            observeAppActivation: false,
            observeMouseEvents: false
        )
        appState.floatingWindowService = floating

        let winD2 = makeWindow(id: 83_001, owner: "Chat", frame: CGRect(x: 1700, y: 100, width: 600, height: 700))
        var visibleWindows: [WindowInfo] = [winD2]
        var isMinimized = false
        var restoredIDs: [CGWindowID] = []

        floating.enumerateWindowsProvider = { visibleWindows }
        floating.windowExistsChecker = { $0 == winD2.windowID }
        floating.isWindowMinimizedChecker = { _ in isMinimized }
        floating.isWindowFullScreenChecker = { _ in false }
        floating.raiseWindowHandler = { _, _ in true }
        floating.onRestoreWindow = { win, _ in
            restoredIDs.append(win.windowID)
            return true
        }

        // Float winD2 on screen-2, minimize it into pendingReturns, then restore from Dock during Pause
        floating.float(window: winD2, slotIndex: 0, wasGrouped: false, screenID: "screen-2", spaceID: "space-2A")
        isMinimized = true
        visibleWindows = []
        #expect(floating.endForHiddenWindows())
        #expect(floating.hasPendingReturn(windowID: winD2.windowID))

        appState.isPaused = true
        isMinimized = false
        visibleWindows = [winD2]

        // Partial Resume: screen-1 is confirmed, screen-2 is still pending
        var snapshot: SpaceSnapshot? = SpaceSnapshot(
            displayOrder: ["display-1"],
            displaySpaces: ["display-1": DisplaySpaceInfo(displayID: "display-1", spaceIDs: ["space-1A"], currentSpaceID: "space-1A", currentSpaceIndex: 1)]
        )
        appState.spaceManager.snapshotProvider = { snapshot }
        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { appState.spaceManager.syncSpacesResult() },
            screens: {
                [
                    AppState.PauseResumeScreenEntry(screenID: "screen-1", displayID: "display-1", visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000), screen: nil),
                    AppState.PauseResumeScreenEntry(screenID: "screen-2", displayID: "display-2", visibleFrame: CGRect(x: 1600, y: 0, width: 1600, height: 1000), screen: nil)
                ]
            },
            authoritativeSpaceID: { appState.spaceManager.authoritativeSpaceID(forDisplayID: $0, screensHaveSeparateSpaces: true) },
            modeForScreen: { _, _ in .manualAssignment },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {
                appState.reconcileFloatingAndFocusAfterResume(
                    visibleWindowIDs: Set(visibleWindows.map(\.windowID)),
                    screenIDForWindow: { _ in "screen-2" }
                )
            },
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )

        appState.isPaused = false
        #expect(appState.pendingResumeScreenIDs == ["screen-2"])
        #expect(floating.hasPendingReturn(windowID: winD2.windowID), "Pending floating return on unconfirmed screen-2 must NOT be dropped")
        #expect(restoredIDs.isEmpty)

        // Ordinary returnPendingWindows() WITHOUT explicit excludingScreenIDs (e.g. D1's desktop-switch
        // 1s handler or window-restored handler) must STILL leave pending screen-2 queued via AppState wiring.
        floating.returnPendingWindows(screenIDForWindow: { _ in "screen-2" })
        #expect(floating.hasPendingReturn(windowID: winD2.windowID))
        #expect(restoredIDs.isEmpty)

        // Later screen-2 receives authoritative Space ID -> pending return restores cleanly
        snapshot = SpaceSnapshot(
            displayOrder: ["display-1", "display-2"],
            displaySpaces: [
                "display-1": DisplaySpaceInfo(displayID: "display-1", spaceIDs: ["space-1A"], currentSpaceID: "space-1A", currentSpaceIndex: 1),
                "display-2": DisplaySpaceInfo(displayID: "display-2", spaceIDs: ["space-2A"], currentSpaceID: "space-2A", currentSpaceIndex: 1)
            ]
        )
        _ = appState.spaceManager.syncSpacesResult()

        #expect(appState.pendingResumeScreenIDs.isEmpty)
        #expect(!floating.hasPendingReturn(windowID: winD2.windowID))
        #expect(restoredIDs == [winD2.windowID])
    }

    @Test("DragSnapService.applyPendingRescales makes zero AX writes on an inactive screen and applies once active")
    func dragSnapApplyPendingRescalesSkipsInactiveScreen() {
        let appState = AppState(startServices: false)
        let dragSnap = DragSnapService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            observeMouseEvents: false
        )
        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let zoneFrame = CGRect(x: 40, y: 60, width: 700, height: 800)
        let queuedWin = makeWindow(id: 84_001, owner: "Terminal", frame: CGRect(x: 10, y: 10, width: 600, height: 600))

        var appliedFrames: [(CGWindowID, CGRect)] = []
        dragSnap.enumerateWindowsProvider = { [queuedWin] }
        dragSnap.setFrameHandler = { winID, frame in
            appliedFrames.append((winID, frame))
        }
        dragSnap.seedPendingRescaleForTesting(window: queuedWin, zoneFrame: zoneFrame, screenID: screenID)

        // Screen is NOT active in dragSnap (e.g. desktop switched to None mode): zero AX writes!
        #expect(!dragSnap.isActive(forScreenID: screenID))
        dragSnap.applyPendingRescales(forScreenID: screenID, allowDelayedRetry: false)
        #expect(appliedFrames.isEmpty, "Inactive Drag to Snap screen must never apply AX frames for pending rescales")

        // Once the screen returns to Drag to Snap, the queued rescale applies cleanly
        dragSnap.start(forScreenID: screenID)
        defer { dragSnap.stop() }
        dragSnap.applyPendingRescales(forScreenID: screenID, allowDelayedRetry: false)
        #expect(appliedFrames.count == 1)
        #expect(appliedFrames.first?.0 == queuedWin.windowID)
        #expect(appliedFrames.first?.1 == zoneFrame)
    }

    // MARK: - 15. Round 3 Edge Cases (P1 #1, P2 #2–#10)

    @Test("Pending display is isolated from Manual integration, auto-group, and gap reapply while another display resumes")
    func pendingDisplayExcludedFromManualIntegrationAutoGroupAndGapReapply() {
        let appState = AppState(startServices: false)
        appState.isGroupingEnabled = true
        appState.autoGroupSameApp = true
        appState.defaultModeForNewSpaces = .manualAssignment

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let visible = appState.screenManager.visibleCGFrame(for: screen)
        let template = PredefinedTemplates.halvesVertical

        // Seed a stable Spaces snapshot so catchUpWithDesktopChange() / hasUnhandledDesktopChange()
        // return false and the check genuinely exercises isScreenPendingResume(_:).
        let stableSnapshot = SpaceSnapshot(
            displayOrder: [displayID],
            displaySpaces: [displayID: DisplaySpaceInfo(displayID: displayID, spaceIDs: ["space-stale-manual"], currentSpaceID: "space-stale-manual", currentSpaceIndex: 1)]
        )
        appState.spaceManager.snapshotProvider = { stableSnapshot }
        _ = appState.spaceManager.syncSpacesResult()
        appState.previousDisplaySpaceIDs[displayID] = "space-stale-manual"

        let leftFrame = CGRect(x: visible.minX, y: visible.minY, width: visible.width / 2, height: visible.height)
        let rightFrame = CGRect(x: visible.minX + visible.width / 2, y: visible.minY, width: visible.width / 2, height: visible.height)
        let existingWin = makeWindow(id: 91_001, pid: 9101, owner: "ExistingApp", bundleID: "com.example.existing", frame: leftFrame)
        let strayWin = makeWindow(id: 91_002, pid: 9102, owner: "StrayApp", bundleID: "com.example.stray", frame: CGRect(x: visible.minX + 100, y: visible.minY + 100, width: 600, height: 500))

        // Stale pre-pause Manual layout with an empty slot 1 still sits in memory while screenID awaits Spaces sync
        appState.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: leftFrame, windows: [existingWin]),
                Slot(id: template.zones[1].id, index: 1, frame: rightFrame, windows: [])
            ],
            forScreenID: screenID,
            spaceID: "space-stale-manual"
        )
        appState.layoutManager.setMode(.idle)
        appState.pendingResumeScreenIDs = [screenID]
        appState.pendingResumeAfterSpaceSync = true
        #expect(appState.isScreenPendingResume(screenID))
        #expect(appState.layoutManager.operationMode == .idle)
        #expect(!appState.spaceManager.catchUpWithDesktopChange())

        // 1. Integration check (500 ms post-move) MUST skip pending screenID and leave Slot 1 empty
        appState.checkForWindowsNeedingIntegration(currentWindowsOverride: [existingWin, strayWin])
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[1].isEmpty)

        // 2. Direct tryAutoGroupWindow (both implicit and explicit targetScreenID) MUST skip pending screenID
        appState.tryAutoGroupWindow(strayWin)
        appState.tryAutoGroupWindow(strayWin, forScreenID: screenID)
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[1].isEmpty)

        // 3. Gap change while active on D1 must NOT mutate pending screenID and must record deferred gaps for it
        let originalGaps = appState.screenManager.currentGaps
        appState.setWindowGap(24)
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[0].frame == leftFrame)
        #expect(appState.pendingGapsBeforePauseByScreen[screenID] == originalGaps)
    }

    @Test("Pause saves live Auto Tiling layout BEFORE AutoTilingService.stop() clears it and preserves per-desktop gaps across Auto -> None -> Auto")
    func pauseSavesLiveAutoTilingLayoutBeforeStopAndPreservesDesktopGapsAcrossNoneSwitch() {
        let (isolatedDefaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = isolatedDefaults

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let visible = appState.screenManager.visibleCGFrame(for: screen)
        let spaceA = "space-auto-A"
        let template = PredefinedTemplates.halvesVertical

        let snapshot = SpaceSnapshot(
            displayOrder: [displayID],
            displaySpaces: [displayID: DisplaySpaceInfo(displayID: displayID, spaceIDs: [spaceA, "space-none-B"], currentSpaceID: spaceA, currentSpaceIndex: 1)]
        )
        appState.spaceManager.snapshotProvider = { snapshot }
        _ = appState.spaceManager.syncSpacesResult()

        let oldGaps = ScreenManager.GapSettings(windowGap: 8, screenEdgeGap: 8)
        let newGaps = ScreenManager.GapSettings(windowGap: 20, screenEdgeGap: 16)
        appState.setWindowGap(oldGaps.windowGap)
        appState.setScreenEdgeGap(oldGaps.screenEdgeGap)

        // Outdated saved snapshot on disk vs fresher live Auto Tiling layout in memory (e.g. after a resize/gap update)
        let staleLeft = CGRect(x: visible.minX + 8, y: visible.minY + 8, width: visible.width * 0.5 - 12, height: visible.height - 16)
        let staleRight = CGRect(x: visible.minX + visible.width * 0.5 + 4, y: visible.minY + 8, width: visible.width * 0.5 - 12, height: visible.height - 16)
        let liveSplitX = visible.minX + visible.width * 0.65
        let liveLeft = CGRect(x: visible.minX + 8, y: visible.minY + 8, width: (liveSplitX - 4) - (visible.minX + 8), height: visible.height - 16)
        let liveRight = CGRect(x: liveSplitX + 4, y: visible.minY + 8, width: (visible.maxX - 8) - (liveSplitX + 4), height: visible.height - 16)

        let winA = makeWindow(id: 92_001, pid: 9201, owner: "Alpha", frame: liveLeft)
        let winB = makeWindow(id: 92_002, pid: 9202, owner: "Beta", frame: liveRight)

        let staleSaved = SavedLayoutInfo(
            templateID: template.id,
            slots: [
                SavedLayoutInfo.SavedSlotInfo(slotID: template.zones[0].id, index: 0, ownerName: winA.ownerName, bundleIdentifier: winA.bundleIdentifier, frame: staleLeft, groupBundleIDs: nil, groupPIDs: [winA.ownerPID]),
                SavedLayoutInfo.SavedSlotInfo(slotID: template.zones[1].id, index: 1, ownerName: winB.ownerName, bundleIdentifier: winB.bundleIdentifier, frame: staleRight, groupBundleIDs: nil, groupPIDs: [winB.ownerPID])
            ],
            visibleFrame: visible
        )
        isolatedDefaults.set(try! JSONEncoder().encode(staleSaved), forKey: WindowLayoutManager.storageKey(forSpaceID: spaceA, screenID: screenID))

        let autoTiling = AutoTilingService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            layoutManager: appState.layoutManager,
            observeSystemEvents: false
        )
        autoTiling.allTemplates = appState.allTemplates
        var autoPrefs = AutoTilingPreferences.default
        autoPrefs.templateFor2Windows = template.id
        autoPrefs.maxWindows = 4
        autoTiling.preferences = autoPrefs
        autoTiling.enumerateWindowsProvider = { [winA, winB] }
        autoTiling.isWindowEligibleOverride = { _ in true }
        var appliedTargets: [CGWindowID: CGRect] = [:]
        autoTiling.batchSetFramesHandler = { targets in
            var results: [CGWindowID: Bool] = [:]
            for target in targets {
                appliedTargets[target.window.windowID] = target.frame
                results[target.window.windowID] = true
            }
            return results
        }
        appState.autoTilingService = autoTiling

        // Active Auto Tiling layout has the fresher 65/35 split in memory
        autoTiling.startDynamic(forScreenID: screenID, skipInitialRedistribute: true, savedSpaceID: spaceA)
        appState.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: liveLeft, windows: [winA]),
                Slot(id: template.zones[1].id, index: 1, frame: liveRight, windows: [winB])
            ],
            forScreenID: screenID,
            spaceID: spaceA
        )
        appState.layoutManager.setMode(.idle)

        // Pause #1 MUST save the fresher live 65/35 Auto Tiling layout BEFORE autoTiling.stop() clears layoutManager
        appState.isPaused = true
        #expect(!autoTiling.isActive)
        let savedOnPause = appState.layoutManager.loadSavedLayoutInfo(forSpaceID: spaceA, screenID: screenID)
        #expect(savedOnPause?.slots.first?.frame == liveLeft, "Live Auto Tiling layout must be saved before autoTilingService.stop() clears it")

        // Change gaps while paused, then Resume on Auto A
        appState.setWindowGap(newGaps.windowGap)
        appState.setScreenEdgeGap(newGaps.screenEdgeGap)
        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { .unchanged },
            screens: { [AppState.PauseResumeScreenEntry(screenID: screenID, displayID: displayID, visibleFrame: visible, screen: screen)] },
            authoritativeSpaceID: { _ in spaceA },
            modeForScreen: { _, _ in .autoTiling },
            applyModeForScreen: { _, targetSpaceID, _ in
                autoTiling.startDynamic(forScreenID: screenID, skipInitialRedistribute: true, savedSpaceID: targetSpaceID)
            },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { sid, targetSpaceID, prevGaps in
                autoTiling.setPendingSavedGaps(prevGaps, forScreenID: sid, spaceID: targetSpaceID)
            },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )
        appState.isPaused = false
        #expect(autoTiling.pendingSavedGaps(forScreenID: screenID, spaceID: spaceA) == oldGaps)

        // Switch from Auto A -> None B within 600ms (calls autoTiling.stop(forScreenID:)) -> MUST keep A's pending gaps!
        autoTiling.stop(forScreenID: screenID)
        #expect(!autoTiling.isActive(forScreenID: screenID))
        #expect(autoTiling.pendingSavedGaps(forScreenID: screenID, spaceID: spaceA) == oldGaps)

        // Return to Auto A later -> delayed redistribute consumes A's pending gaps and applies newGaps while keeping 65/35 split
        autoTiling.startDynamic(forScreenID: screenID, skipInitialRedistribute: true, savedSpaceID: spaceA)
        appState.layoutManager.setMode(.idle)
        appliedTargets.removeAll()
        autoTiling.redistributeWindows(forScreenID: screenID, savedSpaceID: spaceA)
        defer { autoTiling.stop() }
        #expect(autoTiling.pendingSavedGaps(forScreenID: screenID, spaceID: spaceA) == nil)
        if let slot0 = appliedTargets[winA.windowID], let slot1 = appliedTargets[winB.windowID] {
            #expect(abs(slot0.minX - (visible.minX + newGaps.screenEdgeGap)) < 0.5)
            #expect(abs((slot1.minX - slot0.maxX) - newGaps.windowGap) < 0.5)
            // 65/35 proportion from the live pre-pause layout must be preserved (not reverted to stale 50/50!)
            #expect(slot0.width > slot1.width + 50)
        } else {
            Issue.record("Expected both Auto Tiling windows to receive rescaled frames on return to Auto A")
        }
    }

    @Test("Display unplugged during Pause (Auto Tiling) is marked lost on Resume and receives deferred gaps upon reconnect")
    func reconnectingLostDisplayAppliesDeferredGapsViaCommonRestorePath() {
        let appState = AppState(startServices: false)
        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let visible = appState.screenManager.visibleCGFrame(for: screen)
        let spaceD1 = "space-none-D1"
        let spaceD2 = "space-auto-D2"

        let oldGaps = ScreenManager.GapSettings(windowGap: 8, screenEdgeGap: 8)
        let newGaps = ScreenManager.GapSettings(windowGap: 24, screenEdgeGap: 16)
        appState.setWindowGap(oldGaps.windowGap)
        appState.setScreenEdgeGap(oldGaps.screenEdgeGap)

        let autoTiling = AutoTilingService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            layoutManager: appState.layoutManager,
            observeSystemEvents: false
        )
        appState.autoTilingService = autoTiling
        autoTiling.startDynamic(forScreenID: screenID, skipInitialRedistribute: true, savedSpaceID: spaceD2)

        let entryD1 = AppState.PauseResumeScreenEntry(
            screenID: "screen-D1-none",
            displayID: "display-D1-none",
            visibleFrame: CGRect(x: -1600, y: 0, width: 1600, height: 1000),
            screen: nil
        )
        let entryD2 = AppState.PauseResumeScreenEntry(
            screenID: screenID,
            displayID: displayID,
            visibleFrame: visible,
            screen: screen
        )
        var connectedEntries = [entryD1, entryD2]
        var snapshot = SpaceSnapshot(
            displayOrder: ["display-D1-none", displayID],
            displaySpaces: [
                "display-D1-none": DisplaySpaceInfo(displayID: "display-D1-none", spaceIDs: [spaceD1], currentSpaceID: spaceD1, currentSpaceIndex: 1),
                displayID: DisplaySpaceInfo(displayID: displayID, spaceIDs: [spaceD2], currentSpaceID: spaceD2, currentSpaceIndex: 1)
            ]
        )
        appState.spaceManager.snapshotProvider = { snapshot }
        _ = appState.spaceManager.syncSpacesResult()

        var deferredAutoGaps: [(String, String, ScreenManager.GapSettings)] = []
        var globalSetupCount = 0
        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { appState.spaceManager.syncSpacesResult() },
            screens: { connectedEntries },
            authoritativeSpaceID: { appState.spaceManager.authoritativeSpaceID(forDisplayID: $0, screensHaveSeparateSpaces: true) },
            modeForScreen: { entry, _ in entry.screenID == screenID ? .autoTiling : .none },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { sid, sp, gaps in deferredAutoGaps.append((sid, sp, gaps)) },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: { globalSetupCount += 1 },
            finalizeResume: {}
        )

        // 1. Pause with both D1 (None) and D2 (Auto Tiling) connected -> AutoTiling stops and clears D2's state
        appState.isPaused = true
        #expect(!autoTiling.isActive)
        #expect(appState.screenIDsConnectedAtPause.contains(screenID))

        // 2. Edit gaps and physically unplug D2 while paused
        appState.setWindowGap(newGaps.windowGap)
        appState.setScreenEdgeGap(newGaps.screenEdgeGap)
        connectedEntries = [entryD1]
        snapshot = SpaceSnapshot(
            displayOrder: ["display-D1-none"],
            displaySpaces: ["display-D1-none": DisplaySpaceInfo(displayID: "display-D1-none", spaceIDs: [spaceD1], currentSpaceID: spaceD1, currentSpaceIndex: 1)]
        )

        // 3. Resume on D1 only -> D2 MUST be recorded in lostScreenIDs with its pre-pause gaps preserved
        appState.isPaused = false
        #expect(appState.lostScreenIDs.contains(screenID), "Display unplugged during Pause must enter lostScreenIDs even after AutoTilingService.stop() cleared its state")
        #expect(appState.pendingGapsBeforePauseByScreen[screenID] == oldGaps)
        #expect(globalSetupCount == 1)

        // 4. Reconnect D2 on its original Space ID -> handleScreensChanged() routes it through common restore path without recursing or re-running global setup
        connectedEntries = [entryD1, entryD2]
        snapshot = SpaceSnapshot(
            displayOrder: ["display-D1-none", displayID],
            displaySpaces: [
                "display-D1-none": DisplaySpaceInfo(displayID: "display-D1-none", spaceIDs: [spaceD1], currentSpaceID: spaceD1, currentSpaceIndex: 1),
                displayID: DisplaySpaceInfo(displayID: displayID, spaceIDs: [spaceD2], currentSpaceID: spaceD2, currentSpaceIndex: 1)
            ]
        )
        _ = appState.spaceManager.syncSpacesResult()
        appState.pauseResumeActionsOverride?.handleScreensChanged = {
            Issue.record("Reconnect must not recurse back into handleScreensChanged")
        }

        appState.handleScreensChanged()

        #expect(!appState.lostScreenIDs.contains(screenID))
        #expect(deferredAutoGaps.count == 1)
        #expect(deferredAutoGaps.first?.0 == screenID)
        #expect(deferredAutoGaps.first?.1 == spaceD2)
        #expect(deferredAutoGaps.first?.2 == oldGaps)
        #expect(globalSetupCount == 1, "Reconnecting D2 must not re-run setupGlobalServices")
    }

    @Test("Pause during Focus Mode 50ms restore window does not overwrite Manual slot frame, and AX failure keeps pendingReturn")
    func pauseDuringFocusModePendingReturnProtectsManualSlotAndAxFailureKeepsPendingReturn() {
        let appState = AppState(startServices: false)
        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let spaceID = "space-focus-50ms"

        let focusService = FocusModeService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            observeMouseEvents: false
        )
        focusService.spaceIDForScreen = { _ in spaceID }
        focusService.restoreDelaySeconds = 0.05
        focusService.raiseWindowHandler = { _ in }
        focusService.start()
        appState.focusModeService = focusService

        let screenFrame = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let slot0Frame = CGRect(x: 0, y: 0, width: 800, height: 1000)
        let slot1Frame = CGRect(x: 800, y: 0, width: 800, height: 1000)
        // 60% custom Focus zone overlaps slot0 cleanly and stays under area/coverage thresholds
        let expandedFocusFrame = CGRect(x: 0, y: 0, width: 960, height: 1000)

        let win = makeWindow(id: 93_001, owner: "Editor", frame: slot0Frame)
        let expandedWin = win.with(frame: expandedFocusFrame)
        var axShouldSucceed = true
        focusService.enumerateWindowsProvider = { [expandedWin] }
        focusService.windowExistsChecker = { $0 == win.windowID }
        focusService.isWindowFullScreenChecker = { _ in false }
        focusService.setFrameHandler = { _, _ in axShouldSucceed }

        let template = PredefinedTemplates.halvesVertical
        appState.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: slot0Frame, windows: [win]),
                Slot(id: template.zones[1].id, index: 1, frame: slot1Frame, windows: [])
            ],
            forScreenID: screenID,
            spaceID: spaceID
        )

        focusService.expand(win, on: screen)
        let focused = focusService.focusedWindows[win.windowID]!
        focusService.restoreWindow(focused)
        #expect(!focusService.isFocusedWindow(win.windowID))
        #expect(focusService.hasPendingReturn(windowID: win.windowID))

        // Pause immediately during the 50ms restore window: updateSlotFramesFromWindows must NOT overwrite slot 0
        focusService.setPaused(true)
        appState.updateSlotFramesFromWindows(
            forScreenID: screenID,
            currentWindows: [expandedWin],
            screenFrame: screenFrame,
            isShownAtRealFrame: { _ in true }
        )
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[0].frame == slot0Frame)

        // Resume when AX fails: pendingReturn MUST stay queued until a later attempt succeeds
        focusService.setPaused(false)
        axShouldSucceed = false
        focusService.returnPendingWindows()
        #expect(focusService.hasPendingReturn(windowID: win.windowID), "Failed AX restore must retain pendingReturn for retry")

        // Pending display exclusion via AppState wiring also protects Focus pendingReturn
        appState.pendingResumeScreenIDs = [screenID]
        axShouldSucceed = true
        focusService.returnPendingWindows()
        #expect(focusService.hasPendingReturn(windowID: win.windowID), "Pending screen must keep Focus pendingReturn even without explicit excludingScreenIDs")

        appState.pendingResumeScreenIDs.removeAll()
        focusService.returnPendingWindows()
        #expect(!focusService.hasPendingReturn(windowID: win.windowID))
    }

    @Test("Aborted neighbor resize saves clean pre-resize slot geometry and scopes realignment to the source desktop")
    func abortedResizePreservesCleanSavedSlotGeometryAndDesktopScopedRealign() {
        let (isolatedDefaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = isolatedDefaults

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let spaceA = "space-resize-A"
        let spaceB = "space-none-B"

        let snapshot = SpaceSnapshot(
            displayOrder: [displayID],
            displaySpaces: [displayID: DisplaySpaceInfo(displayID: displayID, spaceIDs: [spaceA, spaceB], currentSpaceID: spaceA, currentSpaceIndex: 1)]
        )
        appState.spaceManager.snapshotProvider = { snapshot }
        _ = appState.spaceManager.syncSpacesResult()

        let resizeService = WindowResizeService(
            accessibilityService: appState.accessibilityService,
            windowManager: appState.windowManager,
            screenManager: appState.screenManager
        )
        resizeService.setLayoutManager(appState.layoutManager)
        appState.windowResizeService = resizeService

        let template = PredefinedTemplates.halvesVertical
        let cleanLeft = CGRect(x: 0, y: 0, width: 800, height: 1000)
        let cleanRight = CGRect(x: 800, y: 0, width: 800, height: 1000)
        // Half-written intermediate frame after cancel between setSize(700) and setPosition(900)
        let halfWrittenRight = CGRect(x: 800, y: 0, width: 700, height: 1000)

        let leftWin = makeWindow(id: 94_001, owner: "Left", frame: cleanLeft)
        let rightWin = makeWindow(id: 94_002, owner: "Right", frame: halfWrittenRight)

        appState.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: cleanLeft, windows: [leftWin]),
                Slot(id: template.zones[1].id, index: 1, frame: cleanRight, windows: [rightWin])
            ],
            forScreenID: screenID,
            spaceID: spaceA
        )

        appState.pauseSnapshotWindowsProvider = { [leftWin, rightWin] }
        appState.pauseSnapshotShownAtRealFrame = { _ in true }

        // Pause #1 right after aborting a resize on screenID: must save cleanRight (800, 800), NOT halfWrittenRight (800, 700)!
        appState.snapshotActiveLayoutsForPause(abortedResizeScreenID: screenID)

        let saved = appState.layoutManager.loadSavedLayoutInfo(forSpaceID: spaceA, screenID: screenID)
        #expect(saved?.slots.count == 2)
        #expect(saved?.slots[1].frame == cleanRight, "Saved slot frame must stay consistent instead of recording half-written intermediate resize geometry")

        // A second Pause before Spaces are available must still preserve the original slot frames.
        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { .unavailable },
            screens: { [AppState.PauseResumeScreenEntry(screenID: screenID, displayID: displayID, visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000), screen: screen)] },
            authoritativeSpaceID: { _ in nil },
            modeForScreen: { _, _ in .manualAssignment },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )
        appState.isPaused = true
        appState.isPaused = false // .unavailable
        #expect(appState.pendingResumeAfterSpaceSync)
        appState.isPaused = true // Pause #2 before Space confirmation

        let savedAfterSecondPause = appState.layoutManager.loadSavedLayoutInfo(forSpaceID: spaceA, screenID: screenID)
        #expect(savedAfterSecondPause?.slots[1].frame == cleanRight, "Second Pause after .unavailable Resume must not overwrite clean slot geometry with intermediate resize frames")

        // Desktop-scoped realign: resuming on Desktop B (None) must NOT consume Desktop A's realign flag
        #expect(!resizeService.consumeNeedsRealignAfterAbort(forScreenID: screenID, spaceID: spaceB))
        #expect(resizeService.consumeNeedsRealignAfterAbort(forScreenID: screenID, spaceID: spaceA))
        #expect(!resizeService.consumeNeedsRealignAfterAbort(forScreenID: screenID, spaceID: spaceA))
    }

    @Test("Adding an app to Ignore while paused promotes grouped windows when returning to an untouched Manual desktop after resuming elsewhere")
    func deferredIgnorePromotesGroupedWindowUponLaterReturnToManualDesktop() {
        let (isolatedDefaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = isolatedDefaults
        appState.isGroupingEnabled = true

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let visible = appState.screenManager.visibleCGFrame(for: screen)
        let spaceA = "space-manual-A"
        let spaceB = "space-none-B"
        let template = PredefinedTemplates.halvesVertical

        let leftFrame = CGRect(x: visible.minX, y: visible.minY, width: visible.width / 2, height: visible.height)
        let rightFrame = CGRect(x: visible.minX + visible.width / 2, y: visible.minY, width: visible.width / 2, height: visible.height)
        let winX = makeWindow(id: 95_001, pid: 9501, owner: "AppX", bundleID: "com.example.x", frame: leftFrame)
        let winY = makeWindow(id: 95_002, pid: 9502, owner: "AppY", bundleID: "com.example.y", frame: rightFrame)
        let winZ = makeWindow(id: 95_003, pid: 9503, owner: "AppZ", bundleID: "com.example.z", frame: rightFrame)

        // Manual A saved with [X] [Y, Z]
        appState.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: leftFrame, windows: [winX]),
                Slot(id: template.zones[1].id, index: 1, frame: rightFrame, windows: [winY, winZ])
            ],
            forScreenID: screenID,
            spaceID: spaceA
        )
        appState.layoutManager.saveLayoutInfo(forSpaceID: spaceA, screenID: screenID)

        // Pause -> add X to Ignore -> Resume on Desktop B (None)
        appState.isPaused = true
        appState.addIgnoredApp("com.example.x")
        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { .unchanged },
            screens: { [AppState.PauseResumeScreenEntry(screenID: screenID, displayID: displayID, visibleFrame: visible, screen: screen)] },
            authoritativeSpaceID: { _ in spaceB },
            modeForScreen: { _, _ in .none },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )
        appState.isPaused = false
        #expect(appState.ignoredAppsBeforePause == nil)
        #expect(appState.deferredIgnoredBundleIDsForSavedDesktops.contains("com.example.x"))

        // Later return to Manual A: X is excluded from visible windows, leaving [empty] [Y, Z] before deferred promotion
        let loaded = appState.layoutManager.loadSavedLayout(forSpaceID: spaceA, screenID: screenID)!
        let restored = appState.layoutManager.restoreLayout(
            from: loaded.info,
            template: template,
            currentWindows: [winY, winZ],
            forScreenID: screenID,
            spaceID: spaceA,
            allowIdentityFallbackWithoutOverlap: true
        )
        #expect(restored)
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[0].isEmpty)

        var positioned: [(CGWindowID, Int)] = []
        let promoted = appState.promoteDeferredIgnoredWindowsIfNeeded(
            savedInfo: loaded.info,
            spaceID: spaceA,
            screenID: screenID,
            visibleWindowIDs: Set([winY.windowID, winZ.windowID]),
            positionWindow: { win, slotIdx, _ in positioned.append((win.windowID, slotIdx)) }
        )
        #expect(promoted)
        #expect(positioned.count == 1)
        #expect(positioned.first?.0 == winZ.windowID)
        #expect(positioned.first?.1 == 0)

        let slotsAfter = appState.layoutManager.state(forScreenID: screenID).slots
        #expect(slotsAfter[0].windows.map(\.windowID) == [winZ.windowID])
        #expect(slotsAfter[1].windows.map(\.windowID) == [winY.windowID])

        // Saved layout no longer references X, so subsequent visits do not re-trigger promotion
        let updatedSaved = appState.layoutManager.loadSavedLayoutInfo(forSpaceID: spaceA, screenID: screenID)!
        #expect(!appState.savedLayoutReferencesAnyBundle(updatedSaved, bundleIDs: appState.deferredIgnoredBundleIDsForSavedDesktops))
    }

    @Test("SpaceBarMoveLifecycle prevents Move #1's returnHome from hijacking Move #2 and safeOutsideReleasePoint rejects full-screen windows")
    func spaceBarMoveLifecycleSupersedesReturnHomeAndSafeOutsideReleasePointRejectsFullScreenWindow() {
        var lifecycle = SpaceBarMoveLifecycle()
        let move1 = lifecycle.beginMove()
        lifecycle.finishActiveMove(move1)
        #expect(lifecycle.isLatestMove(move1))
        #expect(lifecycle.isPauseEpochCurrent(move1))

        // Move #2 starts within Move #1's 40ms returnHome window without any Pause occurring
        let move2 = lifecycle.beginMove()
        #expect(!lifecycle.isLatestMove(move1), "Move #1's delayed returnHome/performFocus must not fire after Move #2 begins")
        #expect(lifecycle.isPauseEpochCurrent(move1), "Move #1's pauseEpoch stays current for cleanup callbacks")
        #expect(lifecycle.isLatestMove(move2))

        // Full-screen window covering entire screen bounds has no safe outside release point
        let screenBounds = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let fullWindow = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let grabPoint = CGPoint(x: 800, y: 20)
        #expect(
            DesktopMoveGrabPlanner.safeOutsideReleasePoint(
                for: grabPoint,
                windowFrame: fullWindow,
                screenBounds: screenBounds
            ) == nil
        )

        // Window with margin below it produces a safe release point strictly outside its frame
        let insetWindow = CGRect(x: 100, y: 50, width: 800, height: 600)
        let safePoint = DesktopMoveGrabPlanner.safeOutsideReleasePoint(
            for: CGPoint(x: 400, y: 70),
            windowFrame: insetWindow,
            screenBounds: screenBounds
        )
        #expect(safePoint != nil)
        if let safePoint {
            #expect(!insetWindow.contains(safePoint))
        }
        // Unconfirmed press (including cached CG spot) on full-screen window is refused; confirmed drag is allowed
        #expect(!DesktopMoveGrabPlanner.canPressGrab(at: grabPoint, windowFrame: fullWindow, screenBounds: screenBounds, confirmedDrag: false))
        #expect(DesktopMoveGrabPlanner.canPressGrab(at: grabPoint, windowFrame: fullWindow, screenBounds: screenBounds, confirmedDrag: true))
        #expect(DesktopMoveGrabPlanner.canPressGrab(at: CGPoint(x: 400, y: 70), windowFrame: insetWindow, screenBounds: screenBounds, confirmedDrag: false))
    }

    // MARK: - 16. Round 4 Edge Cases (P2 #2, #4, #5, #6, #8)

    @Test("Switching from Auto A to None B during Pause keeps Auto A's pre-pause gaps until user returns to Auto A")
    func pauseGapEditOnAutoAWithResumeOnNoneBPreservesAutoAPendingGaps() {
        let (isolatedDefaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = isolatedDefaults

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let visible = appState.screenManager.visibleCGFrame(for: screen)
        let spaceA = "space-auto-before-pause"
        let spaceB = "space-none-on-resume"
        let template = PredefinedTemplates.halvesVertical

        let oldGaps = ScreenManager.GapSettings(windowGap: 8, screenEdgeGap: 8)
        let newGaps = ScreenManager.GapSettings(windowGap: 24, screenEdgeGap: 16)
        appState.setWindowGap(oldGaps.windowGap)
        appState.setScreenEdgeGap(oldGaps.screenEdgeGap)

        var currentSpace = spaceA
        appState.spaceManager.snapshotProvider = {
            SpaceSnapshot(
                displayOrder: [displayID],
                displaySpaces: [displayID: DisplaySpaceInfo(displayID: displayID, spaceIDs: [spaceA, spaceB], currentSpaceID: currentSpace, currentSpaceIndex: currentSpace == spaceA ? 1 : 2)]
            )
        }
        _ = appState.spaceManager.syncSpacesResult()

        let leftSaved = CGRect(x: visible.minX + 8, y: visible.minY + 8, width: visible.width / 2 - 12, height: visible.height - 16)
        let rightSaved = CGRect(x: visible.minX + visible.width / 2 + 4, y: visible.minY + 8, width: visible.width / 2 - 12, height: visible.height - 16)
        let winA = makeWindow(id: 96_001, pid: 9601, owner: "Alpha", frame: leftSaved)
        let winB = makeWindow(id: 96_002, pid: 9602, owner: "Beta", frame: rightSaved)

        let autoTiling = AutoTilingService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            layoutManager: appState.layoutManager,
            observeSystemEvents: false
        )
        autoTiling.allTemplates = appState.allTemplates
        var autoPrefs = AutoTilingPreferences.default
        autoPrefs.templateFor2Windows = template.id
        autoPrefs.maxWindows = 4
        autoTiling.preferences = autoPrefs
        autoTiling.enumerateWindowsProvider = { [winA, winB] }
        autoTiling.isWindowEligibleOverride = { _ in true }
        var appliedTargets: [CGWindowID: CGRect] = [:]
        autoTiling.batchSetFramesHandler = { targets in
            var results: [CGWindowID: Bool] = [:]
            for target in targets {
                appliedTargets[target.window.windowID] = target.frame
                results[target.window.windowID] = true
            }
            return results
        }
        appState.autoTilingService = autoTiling

        autoTiling.startDynamic(forScreenID: screenID, skipInitialRedistribute: true, savedSpaceID: spaceA)
        appState.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: leftSaved, windows: [winA]),
                Slot(id: template.zones[1].id, index: 1, frame: rightSaved, windows: [winB])
            ],
            forScreenID: screenID,
            spaceID: spaceA
        )
        appState.layoutManager.setMode(.idle)

        // Pause on Auto A -> change gaps 8 -> 24 -> switch to None B -> Resume on None B
        appState.isPaused = true
        appState.setWindowGap(newGaps.windowGap)
        appState.setScreenEdgeGap(newGaps.screenEdgeGap)
        currentSpace = spaceB

        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { appState.spaceManager.syncSpacesResult() },
            screens: { [AppState.PauseResumeScreenEntry(screenID: screenID, displayID: displayID, visibleFrame: visible, screen: screen)] },
            authoritativeSpaceID: { _ in spaceB },
            modeForScreen: { _, _ in .none },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { sid, sp, gaps in autoTiling.setPendingSavedGaps(gaps, forScreenID: sid, spaceID: sp) },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )
        appState.isPaused = false
        #expect(autoTiling.pendingSavedGaps(forScreenID: screenID, spaceID: spaceA) == oldGaps)

        // Later return to Auto A -> redistributes with newGaps (24/16)
        autoTiling.startDynamic(forScreenID: screenID, skipInitialRedistribute: true, savedSpaceID: spaceA)
        appState.layoutManager.setMode(.idle)
        autoTiling.redistributeWindows(forScreenID: screenID, savedSpaceID: spaceA)
        defer { autoTiling.stop() }
        #expect(autoTiling.pendingSavedGaps(forScreenID: screenID, spaceID: spaceA) == nil)
        if let slot0 = appliedTargets[winA.windowID], let slot1 = appliedTargets[winB.windowID] {
            #expect(abs(slot0.minX - (visible.minX + newGaps.screenEdgeGap)) < 0.5)
            #expect(abs((slot1.minX - slot0.maxX) - newGaps.windowGap) < 0.5)
        } else {
            Issue.record("Expected Auto A windows to rescale to newGaps upon returning from None B")
        }
    }

    @Test("FocusModeService.stop() defers windows on pending displays and forgetWindow clears both active Focus and pendingReturns")
    func focusModeStopDefersPendingDisplayAndForgetWindowClearsPendingReturn() {
        let appState = AppState(startServices: false)
        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)

        let focusService = FocusModeService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            observeMouseEvents: false
        )
        focusService.spaceIDForScreen = { _ in "space-focus-d2" }
        focusService.restoreDelaySeconds = 0
        appState.focusModeService = focusService

        let slotFrame = CGRect(x: 20, y: 20, width: 700, height: 800)
        let win = makeWindow(id: 97_001, owner: "Notes", frame: slotFrame)
        var raiseCount = 0
        var setFrameCount = 0
        focusService.enumerateWindowsProvider = { [win] }
        focusService.windowExistsChecker = { $0 == win.windowID }
        focusService.isWindowFullScreenChecker = { _ in false }
        focusService.raiseWindowHandler = { _ in raiseCount += 1 }
        focusService.setFrameHandler = { _, _ in
            setFrameCount += 1
            return true
        }
        focusService.start()
        focusService.expand(win, on: screen)
        raiseCount = 0
        setFrameCount = 0

        // While screenID is awaiting Spaces confirmation, disabling Focus Mode via stop() MUST NOT raise or move win
        appState.pendingResumeScreenIDs = [screenID]
        focusService.stop()
        #expect(raiseCount == 0, "Disabling Focus Mode must not raise a window on a pending display")
        #expect(setFrameCount == 0, "Disabling Focus Mode must not move a window on a pending display")
        #expect(focusService.hasPendingReturn(windowID: win.windowID))

        // If user now floats the window, forgetWindow() MUST clear pendingReturns so later returnPendingWindows() won't yank it back
        appState.pendingResumeScreenIDs.removeAll()
        focusService.forgetWindow(win.windowID)
        #expect(!focusService.hasPendingReturn(windowID: win.windowID))
        focusService.returnPendingWindows()
        #expect(setFrameCount == 0, "Floating a window after Focus pendingReturn must cancel any pending Focus return")
    }

    @Test("Deferred Ignore reconciles a desktop only once so user-created groups are never broken on later visits")
    func deferredIgnoreReconcilesEachDesktopOnceAndPreservesSubsequentUserGroups() {
        let (isolatedDefaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = isolatedDefaults
        appState.isGroupingEnabled = true

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let visible = appState.screenManager.visibleCGFrame(for: screen)
        let spaceA = "space-three-slots"
        let template = PredefinedTemplates.thirdsVertical

        let w = visible.width / 3
        let f0 = CGRect(x: visible.minX, y: visible.minY, width: w, height: visible.height)
        let f1 = CGRect(x: visible.minX + w, y: visible.minY, width: w, height: visible.height)
        let f2 = CGRect(x: visible.minX + 2 * w, y: visible.minY, width: w, height: visible.height)
        let winX = makeWindow(id: 98_001, pid: 9801, owner: "AppX", bundleID: "com.example.x3", frame: f0)
        let winY = makeWindow(id: 98_002, pid: 9802, owner: "AppY", bundleID: "com.example.y3", frame: f1)
        let winZ = makeWindow(id: 98_003, pid: 9803, owner: "AppZ", bundleID: "com.example.z3", frame: f2)

        // Manual A starts as [X] [Y] [Z] (no groups)
        appState.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: f0, windows: [winX]),
                Slot(id: template.zones[1].id, index: 1, frame: f1, windows: [winY]),
                Slot(id: template.zones[2].id, index: 2, frame: f2, windows: [winZ])
            ],
            forScreenID: screenID,
            spaceID: spaceA
        )
        appState.layoutManager.saveLayoutInfo(forSpaceID: spaceA, screenID: screenID)

        // Pause -> Ignore X -> Resume elsewhere
        appState.isPaused = true
        appState.addIgnoredApp("com.example.x3")
        appState.isPaused = false
        #expect(appState.deferredIgnoredBundleIDsForSavedDesktops.contains("com.example.x3"))

        // First return to A: restores [empty(originalBundleID=X)] [Y] [Z] -> no group to promote, desktop marked reconciled
        let firstLoad = appState.layoutManager.loadSavedLayout(forSpaceID: spaceA, screenID: screenID)!
        #expect(appState.layoutManager.restoreLayout(from: firstLoad.info, template: template, currentWindows: [winY, winZ], forScreenID: screenID, spaceID: spaceA, allowIdentityFallbackWithoutOverlap: true))
        let firstHandled = appState.promoteDeferredIgnoredWindowsIfNeeded(
            savedInfo: firstLoad.info,
            spaceID: spaceA,
            screenID: screenID,
            visibleWindowIDs: Set([winY.windowID, winZ.windowID]),
            positionWindow: { _, _, _ in }
        )
        #expect(firstHandled)

        // User intentionally groups Y and Z into slot 1 while leaving slot 0 empty (slot 0 still saves originalBundleID = X!)
        appState.layoutManager.moveWindowToSlot(windowID: winZ.windowID, targetWindowID: winY.windowID, forScreenID: screenID)
        appState.layoutManager.saveLayoutInfo(forSpaceID: spaceA, screenID: screenID)

        // Second return to A: MUST NOT break apart the user's [Y, Z] group even though saved slot 0 retains originalBundleID = X
        let secondLoad = appState.layoutManager.loadSavedLayout(forSpaceID: spaceA, screenID: screenID)!
        #expect(secondLoad.info.slots[0].bundleIdentifier == "com.example.x3")
        let winZInSlot1 = winZ.with(frame: f1)
        #expect(appState.layoutManager.restoreLayout(from: secondLoad.info, template: template, currentWindows: [winY, winZInSlot1], forScreenID: screenID, spaceID: spaceA, allowIdentityFallbackWithoutOverlap: true))
        var secondPositions = 0
        let secondHandled = appState.promoteDeferredIgnoredWindowsIfNeeded(
            savedInfo: secondLoad.info,
            spaceID: spaceA,
            screenID: screenID,
            visibleWindowIDs: Set([winY.windowID, winZInSlot1.windowID]),
            positionWindow: { _, _, _ in secondPositions += 1 }
        )
        #expect(!secondHandled)
        #expect(secondPositions == 0)
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[0].isEmpty)
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[1].windows.count == 2)
    }

    @Test("Confirming a deferred display later in the same Resume cycle runs setupGlobalServices once and preserves lastKnownWindowIDs")
    func secondDisplayConfirmationDoesNotResetGlobalMonitoringOrLastKnownWindowIDs() {
        let appState = AppState(startServices: false)
        var snapshot: SpaceSnapshot? = SpaceSnapshot(
            displayOrder: ["display-1"],
            displaySpaces: ["display-1": DisplaySpaceInfo(displayID: "display-1", spaceIDs: ["space-1A"], currentSpaceID: "space-1A", currentSpaceIndex: 1)]
        )
        appState.spaceManager.snapshotProvider = { snapshot }

        var globalSetupCalls = 0
        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { appState.spaceManager.syncSpacesResult() },
            screens: {
                [
                    AppState.PauseResumeScreenEntry(screenID: "screen-1", displayID: "display-1", visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000), screen: nil),
                    AppState.PauseResumeScreenEntry(screenID: "screen-2", displayID: "display-2", visibleFrame: CGRect(x: 1600, y: 0, width: 1600, height: 1000), screen: nil)
                ]
            },
            authoritativeSpaceID: { appState.spaceManager.authoritativeSpaceID(forDisplayID: $0, screensHaveSeparateSpaces: true) },
            modeForScreen: { entry, _ in entry.screenID == "screen-1" ? .manualAssignment : .none },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {
                globalSetupCalls += 1
                appState.setupWindowMonitoring()
            },
            finalizeResume: {}
        )

        // Pause -> partial Resume (D1 ready, D2 pending)
        appState.isPaused = true
        appState.isPaused = false
        #expect(globalSetupCalls == 1)
        let observersAfterD1 = appState.manualModeObservers.count
        defer { appState.removeManualModeGroupingObservers() }

        // Seed synthetic known set (simulating a brand-new window on D1 not yet in lastKnownWindowIDs)
        appState.lastKnownWindowIDs = [99_001]

        // Calling setupWindowMonitoring() directly while active must be a no-op (no observer duplicate or lastKnownWindowIDs reset)
        appState.setupWindowMonitoring()
        #expect(appState.lastKnownWindowIDs == [99_001])
        #expect(appState.manualModeObservers.count == observersAfterD1)

        // D2 confirms in None mode -> must NOT re-run setupGlobalServices or overwrite D1's lastKnownWindowIDs
        snapshot = SpaceSnapshot(
            displayOrder: ["display-1", "display-2"],
            displaySpaces: [
                "display-1": DisplaySpaceInfo(displayID: "display-1", spaceIDs: ["space-1A"], currentSpaceID: "space-1A", currentSpaceIndex: 1),
                "display-2": DisplaySpaceInfo(displayID: "display-2", spaceIDs: ["space-2A"], currentSpaceID: "space-2A", currentSpaceIndex: 1)
            ]
        )
        _ = appState.spaceManager.syncSpacesResult()

        #expect(appState.pendingResumeScreenIDs.isEmpty)
        #expect(globalSetupCalls == 1)
        #expect(appState.lastKnownWindowIDs == [99_001])
        #expect(appState.manualModeObservers.count == observersAfterD1)
    }

    // MARK: - 17. Round 5 Edge Cases (P2 #1, #2, #3)

    @Test("Restoring Manual on D2 or confirming D2 inside checkForNewWindows preserves D1's unplaced new window and pending check")
    func d2ManualRestoreAndCatchUpInsideNewWindowCheckPreserveD1NewWindow() {
        let appState = AppState(startServices: false)
        appState.isGroupingEnabled = true
        appState.autoGroupSameApp = true

        let screen = appState.screenManager.activeScreen()
        let d1ScreenID = appState.screenManager.identifier(for: screen)
        let d1DisplayID = appState.screenManager.displayIdentifier(for: screen)
        let d2ScreenID = "screen-D2-manual"
        let d2DisplayID = "display-D2-manual"
        let template = PredefinedTemplates.halvesVertical
        let slotFrame = CGRect(x: 0, y: 0, width: 800, height: 1000)

        let winD1Existing = makeWindow(id: 99_101, pid: 9911, owner: "D1App", frame: slotFrame)
        let winD1BrandNew = makeWindow(id: 99_102, pid: 9912, owner: "D1New", frame: CGRect(x: 800, y: 0, width: 700, height: 900))
        let winD2Managed = makeWindow(id: 99_201, pid: 9921, owner: "D2App", frame: CGRect(x: 1600, y: 0, width: 800, height: 1000))

        // D1 is already resumed in Manual with active observers
        var snapshot = SpaceSnapshot(
            displayOrder: [d1DisplayID],
            displaySpaces: [d1DisplayID: DisplaySpaceInfo(displayID: d1DisplayID, spaceIDs: ["space-1A"], currentSpaceID: "space-1A", currentSpaceIndex: 1)]
        )
        appState.spaceManager.snapshotProvider = { snapshot }
        _ = appState.spaceManager.syncSpacesResult()
        appState.previousDisplaySpaceIDs[d1DisplayID] = "space-1A"
        appState.screenConfigurations[ConfigurationKey.make(spaceID: "space-1A", screenID: d1ScreenID)] = ScreenConfiguration(mode: .manualAssignment, templateID: template.id)
        appState.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: slotFrame, windows: [winD1Existing]),
                Slot(id: template.zones[1].id, index: 1, frame: CGRect(x: 800, y: 0, width: 800, height: 1000), windows: [])
            ],
            forScreenID: d1ScreenID,
            spaceID: "space-1A"
        )
        appState.setupManualModeGroupingObservers(forScreenID: d1ScreenID)
        defer { appState.removeManualModeGroupingObservers() }
        appState.lastKnownWindowIDs = [winD1Existing.windowID]

        // Path A: A pending new-window check is scheduled on D1 while D2 restores Manual and calls setupManualModeGroupingObservers
        let pendingCheck = DispatchWorkItem {}
        appState.newWindowCheckWorkItem = pendingCheck
        appState.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: CGRect(x: 1600, y: 0, width: 800, height: 1000), windows: [winD2Managed]),
                Slot(id: template.zones[1].id, index: 1, frame: CGRect(x: 2400, y: 0, width: 800, height: 1000), windows: [])
            ],
            forScreenID: d2ScreenID,
            spaceID: "space-2A"
        )
        appState.setupManualModeGroupingObservers(forScreenID: d2ScreenID)

        #expect(!pendingCheck.isCancelled, "Restoring Manual on D2 must not cancel D1's pending new-window check")
        #expect(!appState.lastKnownWindowIDs.contains(winD1BrandNew.windowID), "D1's unplaced new window must remain unknown")
        #expect(appState.lastKnownWindowIDs.contains(winD2Managed.windowID), "D2's restored slot window is tracked")
        #expect(appState.manualModeObservers.isEmpty && appState.axObservers.isEmpty && appState.manualModeClickMonitor == nil, "startServices: false tests must never register live system observers or AX observers")

        // Path B: Alternating partial snapshots [D1] -> [D2] -> [D1, D2] inside checkForNewWindows()
        appState.pendingResumeScreenIDs = [d2ScreenID]
        appState.pendingResumeAfterSpaceSync = true
        appState.lastKnownWindowIDs = [winD1Existing.windowID]
        appState.newWindowCheckWorkItem?.cancel()
        appState.newWindowCheckWorkItem = nil

        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { appState.spaceManager.syncSpacesResult() },
            screens: {
                [
                    AppState.PauseResumeScreenEntry(screenID: d1ScreenID, displayID: d1DisplayID, visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000), screen: screen),
                    AppState.PauseResumeScreenEntry(screenID: d2ScreenID, displayID: d2DisplayID, visibleFrame: CGRect(x: 1600, y: 0, width: 1600, height: 1000), screen: nil)
                ]
            },
            authoritativeSpaceID: { appState.spaceManager.authoritativeSpaceID(forDisplayID: $0, screensHaveSeparateSpaces: true) },
            modeForScreen: { _, _ in .manualAssignment },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )

        let separateSpacesAuthoritative: (String) -> String? = {
            appState.spaceManager.authoritativeSpaceID(forDisplayID: $0, screensHaveSeparateSpaces: true)
        }
        let d2OnlyHiddenResult = SpaceManager.HiddenDesktopWindowsResult(
            hiddenWindowIDs: [winD1Existing.windowID, winD1BrandNew.windowID],
            snapshotDisplayIDs: [d2DisplayID]
        )
        let emptyHiddenResult = SpaceManager.HiddenDesktopWindowsResult(
            hiddenWindowIDs: [],
            snapshotDisplayIDs: [d1DisplayID, d2DisplayID]
        )

        // Step 0 (split-read with cached [D1], hiddenDesktopWindows CGS read returning ONLY [D2],
        // and catchUpWithDesktopChange() immediately returning BOTH [D1, D2]):
        // D1 was in cache before AND after catchUp, yet hiddenDesktopWindows omitted D1 -> MUST retry!
        snapshot = SpaceSnapshot(
            displayOrder: [d1DisplayID, d2DisplayID],
            displaySpaces: [
                d1DisplayID: DisplaySpaceInfo(displayID: d1DisplayID, spaceIDs: ["space-1A"], currentSpaceID: "space-1A", currentSpaceIndex: 1),
                d2DisplayID: DisplaySpaceInfo(displayID: d2DisplayID, spaceIDs: ["space-2A"], currentSpaceID: "space-2A", currentSpaceIndex: 1)
            ]
        )
        appState.checkForNewWindows(
            currentWindowsOverride: [winD1Existing, winD1BrandNew, winD2Managed],
            hiddenDesktopResultOverride: d2OnlyHiddenResult,
            screenIDForWindow: { $0.windowID == winD2Managed.windowID ? d2ScreenID : d1ScreenID },
            allScreenDisplayPairsOverride: [(d1ScreenID, d1DisplayID), (d2ScreenID, d2DisplayID)],
            authoritativeSpaceIDOverride: separateSpacesAuthoritative
        )
        #expect(!appState.lastKnownWindowIDs.contains(winD1BrandNew.windowID), "Cache [D1] -> hidden CGS [D2] -> catchUp [D1, D2] must NOT swallow D1's new window")
        #expect(appState.newWindowCheckWorkItem != nil, "Omitted display in hiddenDesktopWindows CGS snapshot must schedule retry even when SpaceManager cache held D1 before and after catchUp")

        // Reset back to [D1] cached + D2 pending to exercise full [D1] -> [D2] -> [D2] -> [D1, D2] sequence
        appState.newWindowCheckWorkItem?.cancel()
        appState.newWindowCheckWorkItem = nil
        snapshot = SpaceSnapshot(
            displayOrder: [d1DisplayID],
            displaySpaces: [d1DisplayID: DisplaySpaceInfo(displayID: d1DisplayID, spaceIDs: ["space-1A"], currentSpaceID: "space-1A", currentSpaceIndex: 1)]
        )
        _ = appState.spaceManager.syncSpacesResult()
        appState.pendingResumeScreenIDs = [d2ScreenID]
        appState.pendingResumeAfterSpaceSync = true
        appState.lastKnownWindowIDs = [winD1Existing.windowID]

        // Step 1 ([D1] -> [D2] only, with hiddenDesktopWindows filtering winD1BrandNew):
        // D1 is temporarily absent (liveSpace == nil) while D2 confirms
        snapshot = SpaceSnapshot(
            displayOrder: [d2DisplayID],
            displaySpaces: [
                d2DisplayID: DisplaySpaceInfo(displayID: d2DisplayID, spaceIDs: ["space-2A"], currentSpaceID: "space-2A", currentSpaceIndex: 1)
            ]
        )

        appState.checkForNewWindows(
            currentWindowsOverride: [winD1Existing, winD1BrandNew, winD2Managed],
            hiddenDesktopResultOverride: d2OnlyHiddenResult,
            screenIDForWindow: { $0.windowID == winD2Managed.windowID ? d2ScreenID : d1ScreenID },
            allScreenDisplayPairsOverride: [(d1ScreenID, d1DisplayID), (d2ScreenID, d2DisplayID)],
            authoritativeSpaceIDOverride: separateSpacesAuthoritative
        )

        #expect(appState.pendingResumeScreenIDs.isEmpty, "D2 should confirm during catchUpWithDesktopChange()")
        #expect(appState.lastKnownWindowIDs.contains(winD2Managed.windowID), "D2's windows are absorbed")
        #expect(!appState.lastKnownWindowIDs.contains(winD1BrandNew.windowID), "Missing D1 (liveSpace == nil) must NOT be treated as switched; D1's brand-new window stays unknown")
        #expect(appState.newWindowCheckWorkItem != nil, "Follow-up new-window check must be scheduled even when windowsOnHiddenDesktops filtered D1's window")

        // Step 2a ([D2] -> [D2] repeated partial snapshot with hidden filter): catchUp is false,
        // D1 still lacks authoritative Space -> winD1BrandNew stays unknown and retry is scheduled.
        appState.newWindowCheckWorkItem?.cancel()
        appState.newWindowCheckWorkItem = nil
        appState.checkForNewWindows(
            currentWindowsOverride: [winD1Existing, winD1BrandNew, winD2Managed],
            hiddenDesktopResultOverride: d2OnlyHiddenResult,
            screenIDForWindow: { $0.windowID == winD2Managed.windowID ? d2ScreenID : d1ScreenID },
            allScreenDisplayPairsOverride: [(d1ScreenID, d1DisplayID), (d2ScreenID, d2DisplayID)],
            authoritativeSpaceIDOverride: separateSpacesAuthoritative
        )
        #expect(!appState.lastKnownWindowIDs.contains(winD1BrandNew.windowID))
        #expect(appState.newWindowCheckWorkItem != nil, "Repeated partial snapshot [D2] with hidden D1 window must keep scheduling retry")

        // Step 2b ([D2] -> [D2] repeated partial snapshot WITHOUT hidden filter): D1 lacks confirmed Space ID,
        // so checkForNewWindows / tryAutoGroupWindow must defer winD1BrandNew instead of falling back to D2's Space and marking it known!
        appState.newWindowCheckWorkItem?.cancel()
        appState.newWindowCheckWorkItem = nil
        appState.checkForNewWindows(
            currentWindowsOverride: [winD1Existing, winD1BrandNew, winD2Managed],
            hiddenDesktopResultOverride: emptyHiddenResult,
            screenIDForWindow: { $0.windowID == winD2Managed.windowID ? d2ScreenID : d1ScreenID },
            allScreenDisplayPairsOverride: [(d1ScreenID, d1DisplayID), (d2ScreenID, d2DisplayID)],
            authoritativeSpaceIDOverride: separateSpacesAuthoritative
        )
        #expect(!appState.lastKnownWindowIDs.contains(winD1BrandNew.windowID), "D1 window without confirmed Space ID must be deferred, never absorbed into lastKnownWindowIDs")
        #expect(appState.newWindowCheckWorkItem != nil, "Deferred D1 window must schedule short retry")

        // Step 3 ([D2] -> [D1, D2], split read where hiddenDesktopWindows still saw [D2] and filtered winD1BrandNew
        // right before catchUpWithDesktopChange() read the newly restored full [D1, D2] snapshot!):
        appState.newWindowCheckWorkItem?.cancel()
        appState.newWindowCheckWorkItem = nil
        snapshot = SpaceSnapshot(
            displayOrder: [d1DisplayID, d2DisplayID],
            displaySpaces: [
                d1DisplayID: DisplaySpaceInfo(displayID: d1DisplayID, spaceIDs: ["space-1A"], currentSpaceID: "space-1A", currentSpaceIndex: 1),
                d2DisplayID: DisplaySpaceInfo(displayID: d2DisplayID, spaceIDs: ["space-2A"], currentSpaceID: "space-2A", currentSpaceIndex: 1)
            ]
        )

        appState.checkForNewWindows(
            currentWindowsOverride: [winD1Existing, winD1BrandNew, winD2Managed],
            hiddenDesktopResultOverride: d2OnlyHiddenResult,
            screenIDForWindow: { $0.windowID == winD2Managed.windowID ? d2ScreenID : d1ScreenID },
            allScreenDisplayPairsOverride: [(d1ScreenID, d1DisplayID), (d2ScreenID, d2DisplayID)],
            authoritativeSpaceIDOverride: separateSpacesAuthoritative
        )

        #expect(!appState.lastKnownWindowIDs.contains(winD1BrandNew.windowID), "Returning to full snapshot [D1, D2] must NOT swallow D1's brand-new window")
        #expect(appState.newWindowCheckWorkItem != nil, "Returning D1 after split hiddenDesktopWindows/catchUp read must still schedule follow-up check")
    }

    @Test("Deferred Ignore is never marked handled while in None mode and is not re-applied on re-Pause before D2 confirms")
    func deferredIgnoreNotMarkedInNoneModeAndNotReappliedOnRepauseBeforeD2Confirms() {
        let (isolatedDefaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = isolatedDefaults
        appState.isGroupingEnabled = true

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let visible = appState.screenManager.visibleCGFrame(for: screen)
        let spaceA = "space-none-then-manual"
        let template = PredefinedTemplates.halvesVertical

        let leftFrame = CGRect(x: visible.minX, y: visible.minY, width: visible.width / 2, height: visible.height)
        let rightFrame = CGRect(x: visible.minX + visible.width / 2, y: visible.minY, width: visible.width / 2, height: visible.height)
        let winX = makeWindow(id: 99_301, pid: 9931, owner: "AppX", bundleID: "com.example.ignoreA", frame: leftFrame)
        let winY = makeWindow(id: 99_302, pid: 9932, owner: "AppY", bundleID: "com.example.ignoreY", frame: rightFrame)
        let winZ = makeWindow(id: 99_303, pid: 9933, owner: "AppZ", bundleID: "com.example.ignoreZ", frame: rightFrame)

        // Scenario A: Manual [X][Y, Z] saved -> switched to None -> Pause -> Ignore X -> Resume on None -> return to Manual on SAME desktop
        appState.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: leftFrame, windows: [winX]),
                Slot(id: template.zones[1].id, index: 1, frame: rightFrame, windows: [winY, winZ])
            ],
            forScreenID: screenID,
            spaceID: spaceA
        )
        appState.layoutManager.saveLayoutInfo(forSpaceID: spaceA, screenID: screenID)

        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { .unchanged },
            screens: { [AppState.PauseResumeScreenEntry(screenID: screenID, displayID: displayID, visibleFrame: visible, screen: screen)] },
            authoritativeSpaceID: { _ in spaceA },
            modeForScreen: { _, _ in .none },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )

        appState.isPaused = true
        appState.addIgnoredApp("com.example.ignoreA")
        appState.isPaused = false // Resumes in .none on spaceA

        let desktopKey = AppState.deferredIgnoredDesktopKey(spaceID: spaceA, screenID: screenID)
        #expect(appState.handledDeferredIgnoredByDesktop[desktopKey]?.contains("com.example.ignoreA") != true, "None mode must NOT mark deferred Ignore handled")

        // User switches SAME desktop back to Manual -> Z promotes cleanly into slot 0
        let loaded = appState.layoutManager.loadSavedLayout(forSpaceID: spaceA, screenID: screenID)!
        #expect(appState.layoutManager.restoreLayout(from: loaded.info, template: template, currentWindows: [winY, winZ], forScreenID: screenID, spaceID: spaceA, allowIdentityFallbackWithoutOverlap: true))
        let promoted = appState.promoteDeferredIgnoredWindowsIfNeeded(
            savedInfo: loaded.info,
            spaceID: spaceA,
            screenID: screenID,
            visibleWindowIDs: Set([winY.windowID, winZ.windowID]),
            positionWindow: { _, _, _ in }
        )
        #expect(promoted)
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[0].windows.map(\.windowID) == [winZ.windowID])

        // Scenario B: D1 reconciled Ignore on partial Resume while D2 is still pending; user re-groups and hits Pause #2 -> Resume #2 must NOT re-promote D1
        let appState2 = AppState(startServices: false)
        appState2.layoutManager.storageDefaults = isolatedDefaults
        appState2.isGroupingEnabled = true
        let space1B = "space-d1-repause"
        let winX2 = makeWindow(id: 99_401, pid: 9941, owner: "AppX2", bundleID: "com.example.ignoreB", frame: leftFrame)
        let winY2 = makeWindow(id: 99_402, pid: 9942, owner: "AppY2", bundleID: "com.example.ignoreY2", frame: rightFrame)
        appState2.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: leftFrame, windows: [winX2]),
                Slot(id: template.zones[1].id, index: 1, frame: rightFrame, windows: [winY2])
            ],
            forScreenID: screenID,
            spaceID: space1B
        )
        appState2.layoutManager.saveLayoutInfo(forSpaceID: space1B, screenID: screenID)

        var promoteCallsForD1 = 0
        appState2.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { .unchanged },
            screens: {
                [
                    AppState.PauseResumeScreenEntry(screenID: screenID, displayID: displayID, visibleFrame: visible, screen: screen),
                    AppState.PauseResumeScreenEntry(screenID: "screen-D2-pending", displayID: "display-D2-pending", visibleFrame: CGRect(x: 1600, y: 0, width: 1600, height: 1000), screen: nil)
                ]
            },
            authoritativeSpaceID: { $0 == displayID ? space1B : nil },
            modeForScreen: { _, _ in .manualAssignment },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { sid, _ in
                if sid == screenID { promoteCallsForD1 += 1 }
            },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )

        appState2.isPaused = true
        appState2.addIgnoredApp("com.example.ignoreB")
        appState2.isPaused = false // D1 reconciles once, D2 stays pending (ignoredAppsBeforePause kept)
        #expect(promoteCallsForD1 == 1)
        #expect(appState2.ignoredAppsBeforePause != nil)

        // Pause #2 -> Resume #2 before D2 confirms: D1 must NOT be promoted a second time!
        appState2.isPaused = true
        appState2.isPaused = false
        #expect(promoteCallsForD1 == 1, "Already-reconciled D1 must not re-run promoteGroupedWindowsOnManualScreen on subsequent Pause -> Resume")
    }

    @Test("Switching from Manual A or Drag to Snap A to None B during Pause preserves deferred gaps until returning to desktop A")
    func pauseGapEditOnManualOrDragSnapWithResumeOnNoneBAppliesNewGapsOnReturn() {
        let (isolatedDefaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        // 1. Manual A -> Pause -> gaps 8 -> 24 -> switch to None B -> Resume on None B -> return to Manual A
        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = isolatedDefaults
        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let visible = appState.screenManager.visibleCGFrame(for: screen)
        let spaceManualA = "space-manual-gap-A"
        let spaceNoneB = "space-none-gap-B"
        let template = PredefinedTemplates.halvesVertical

        let oldGaps = ScreenManager.GapSettings(windowGap: 8, screenEdgeGap: 8)
        let newGaps = ScreenManager.GapSettings(windowGap: 24, screenEdgeGap: 16)
        appState.setWindowGap(oldGaps.windowGap)
        appState.setScreenEdgeGap(oldGaps.screenEdgeGap)

        var currentSpace = spaceManualA
        appState.spaceManager.snapshotProvider = {
            SpaceSnapshot(
                displayOrder: [displayID],
                displaySpaces: [displayID: DisplaySpaceInfo(displayID: displayID, spaceIDs: [spaceManualA, spaceNoneB], currentSpaceID: currentSpace, currentSpaceIndex: currentSpace == spaceManualA ? 1 : 2)]
            )
        }
        _ = appState.spaceManager.syncSpacesResult()

        let leftOld = CGRect(x: visible.minX + 8, y: visible.minY + 8, width: visible.width / 2 - 12, height: visible.height - 16)
        let rightOld = CGRect(x: visible.minX + visible.width / 2 + 4, y: visible.minY + 8, width: visible.width / 2 - 12, height: visible.height - 16)
        let winL = makeWindow(id: 99_501, pid: 9951, owner: "Left", frame: leftOld)
        let winR = makeWindow(id: 99_502, pid: 9952, owner: "Right", frame: rightOld)

        appState.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: leftOld, windows: [winL]),
                Slot(id: template.zones[1].id, index: 1, frame: rightOld, windows: [winR])
            ],
            forScreenID: screenID,
            spaceID: spaceManualA
        )

        appState.isPaused = true
        appState.setWindowGap(newGaps.windowGap)
        appState.setScreenEdgeGap(newGaps.screenEdgeGap)
        currentSpace = spaceNoneB

        appState.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { appState.spaceManager.syncSpacesResult() },
            screens: { [AppState.PauseResumeScreenEntry(screenID: screenID, displayID: displayID, visibleFrame: visible, screen: screen)] },
            authoritativeSpaceID: { _ in spaceNoneB },
            modeForScreen: { _, _ in .none },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )
        appState.isPaused = false

        let manualKey = AutoTilingService.desktopGapKey(screenID: screenID, spaceID: spaceManualA)
        #expect(appState.pendingManualGapsByDesktop[manualKey] == oldGaps)

        // Second Pause on None B with round-trip gap edit (24 -> 16 -> 24) -> switch back to Manual A -> Resume #2
        // MUST NOT clear Manual A's earlier 8px deferred gap entry!
        var manualReapplyCount = 0
        appState.isPaused = true
        appState.setWindowGap(16)
        appState.setWindowGap(newGaps.windowGap) // Back to 24 (previousGaps == currentGaps for cycle #2!)
        currentSpace = spaceManualA
        appState.pauseResumeActionsOverride?.authoritativeSpaceID = { _ in spaceManualA }
        appState.pauseResumeActionsOverride?.modeForScreen = { _, _ in .manualAssignment }
        appState.pauseResumeActionsOverride?.applyModeForScreen = { _, targetSpaceID, _ in
            let loaded = appState.layoutManager.loadSavedLayout(
                forSpaceID: targetSpaceID,
                screenID: screenID,
                fromGaps: appState.pendingManualGapsByDesktop[manualKey]
            )!
            #expect(loaded.wasRescaled, "Second Resume after 24->16->24 round-trip must still see Manual A's 8px pending gaps")
            #expect(appState.restoreManualLayoutState(
                spaceID: targetSpaceID,
                screenID: screenID,
                screen: screen,
                windowsOnScreen: [winL, winR],
                allowIdentityFallbackWithoutOverlap: true,
                fromGaps: appState.pendingManualGapsByDesktop.removeValue(forKey: manualKey)
            ))
        }
        appState.pauseResumeActionsOverride?.reapplyManualGaps = { _, _ in manualReapplyCount += 1 }
        appState.isPaused = false

        let restoredSlots = appState.layoutManager.state(forScreenID: screenID).slots
        #expect(abs(restoredSlots[0].frame.minX - (visible.minX + newGaps.screenEdgeGap)) < 0.5)
        #expect(abs((restoredSlots[1].frame.minX - restoredSlots[0].frame.maxX) - newGaps.windowGap) < 0.5)
        #expect(appState.pendingManualGapsByDesktop[manualKey] == nil)
        #expect(manualReapplyCount == 0, "Already rescaled during applyModeForScreen without double reapply")

        // 2. Drag to Snap A -> Pause -> gaps 8 -> 24 -> switch to None B -> Resume on None B -> return to Drag to Snap A
        let appStateDrag = AppState(startServices: false)
        appStateDrag.setWindowGap(oldGaps.windowGap)
        appStateDrag.setScreenEdgeGap(oldGaps.screenEdgeGap)
        let spaceDragA = "space-dragsnap-gap-A"
        var dragSpace = spaceDragA
        appStateDrag.spaceManager.snapshotProvider = {
            SpaceSnapshot(
                displayOrder: [displayID],
                displaySpaces: [displayID: DisplaySpaceInfo(displayID: displayID, spaceIDs: [spaceDragA, spaceNoneB], currentSpaceID: dragSpace, currentSpaceIndex: dragSpace == spaceDragA ? 1 : 2)]
            )
        }
        _ = appStateDrag.spaceManager.syncSpacesResult()

        let dragSnap = DragSnapService(
            accessibilityService: appStateDrag.accessibilityService,
            screenManager: appStateDrag.screenManager,
            windowManager: appStateDrag.windowManager,
            observeMouseEvents: false
        )
        let leftRel = CGRect(x: 0, y: 0, width: 0.5, height: 1.0)
        let screenFrameAppKit = appStateDrag.screenManager.visibleFrame(for: screen)
        let oldZoneAbs = appStateDrag.screenManager.calculateAbsoluteFrame(relativeFrame: leftRel, in: screenFrameAppKit)
        let oldZoneCG = appStateDrag.screenManager.convertToCGCoordinates(frame: oldZoneAbs, for: screen)
        let snappedWin = makeWindow(id: 99_601, pid: 9961, owner: "SnappedApp", frame: oldZoneCG)

        var appliedDragFrames: [(CGWindowID, CGRect)] = []
        dragSnap.enumerateWindowsProvider = { [snappedWin] }
        dragSnap.setFrameHandler = { wid, frame in appliedDragFrames.append((wid, frame)) }
        dragSnap.seedSnappedWindowForTesting(window: snappedWin, relativeFrame: leftRel, zoneFrame: oldZoneCG, screenID: screenID)
        dragSnap.start(forScreenID: screenID)
        appStateDrag.dragSnapService = dragSnap

        appStateDrag.isPaused = true
        appStateDrag.setWindowGap(newGaps.windowGap)
        appStateDrag.setScreenEdgeGap(newGaps.screenEdgeGap)
        dragSpace = spaceNoneB

        appStateDrag.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { appStateDrag.spaceManager.syncSpacesResult() },
            screens: { [AppState.PauseResumeScreenEntry(screenID: screenID, displayID: displayID, visibleFrame: visible, screen: screen)] },
            authoritativeSpaceID: { _ in spaceNoneB },
            modeForScreen: { _, _ in .none },
            applyModeForScreen: { _, _, _ in },
            reapplyManualGaps: { _, _ in },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )
        appStateDrag.isPaused = false

        let dragKey = AutoTilingService.desktopGapKey(screenID: screenID, spaceID: spaceDragA)
        #expect(appStateDrag.pendingDragSnapGapsByDesktop[dragKey] == oldGaps)
        #expect(appliedDragFrames.isEmpty)

        // Second Pause on None B with round-trip gap edit (24 -> 16 -> 24) -> switch back to Drag to Snap A -> Resume #2
        // MUST NOT clear Drag to Snap A's pending gap reapply!
        appStateDrag.isPaused = true
        appStateDrag.setWindowGap(16)
        appStateDrag.setWindowGap(newGaps.windowGap)
        dragSpace = spaceDragA
        appStateDrag.pauseResumeActionsOverride?.authoritativeSpaceID = { _ in spaceDragA }
        appStateDrag.pauseResumeActionsOverride?.modeForScreen = { _, _ in .dragSnap }
        appStateDrag.pauseResumeActionsOverride?.applyModeForScreen = { _, _, _ in
            appStateDrag.handleModeChange(to: .dragSnap, for: screen, inheritAutoTilingLayout: false)
        }
        appStateDrag.pauseResumeActionsOverride?.reapplyDragSnapGaps = { sid in
            dragSnap.reapplyGaps(forScreenID: sid)
        }
        appStateDrag.isPaused = false
        defer { dragSnap.stop() }

        #expect(appStateDrag.pendingDragSnapGapsByDesktop[dragKey] == nil)
        #expect(appliedDragFrames.count == 1)
        if let updated = appliedDragFrames.first?.1 {
            let expectedNewAbs = appStateDrag.screenManager.calculateAbsoluteFrame(relativeFrame: leftRel, in: screenFrameAppKit)
            let expectedNewCG = appStateDrag.screenManager.convertToCGCoordinates(frame: expectedNewAbs, for: screen)
            #expect(abs(updated.minX - expectedNewCG.minX) < 0.5)
            #expect(abs(updated.width - expectedNewCG.width) < 0.5)
        }

        // 3. Round-trip 8 -> 24 (Resume on None B) -> Pause -> 8 (Resume on Manual A) preserves custom 70/30 Manual proportions!
        let appState7030 = AppState(startServices: false)
        appState7030.layoutManager.storageDefaults = isolatedDefaults
        appState7030.setWindowGap(oldGaps.windowGap)
        appState7030.setScreenEdgeGap(oldGaps.screenEdgeGap)
        let space7030 = "space-manual-7030"
        var space7030Current = space7030
        appState7030.spaceManager.snapshotProvider = {
            SpaceSnapshot(
                displayOrder: [displayID],
                displaySpaces: [displayID: DisplaySpaceInfo(displayID: displayID, spaceIDs: [space7030, spaceNoneB], currentSpaceID: space7030Current, currentSpaceIndex: space7030Current == space7030 ? 1 : 2)]
            )
        }
        _ = appState7030.spaceManager.syncSpacesResult()

        let split70X = visible.minX + visible.width * 0.7
        let left70 = CGRect(x: visible.minX + 8, y: visible.minY + 8, width: (split70X - 4) - (visible.minX + 8), height: visible.height - 16)
        let right30 = CGRect(x: split70X + 4, y: visible.minY + 8, width: (visible.maxX - 8) - (split70X + 4), height: visible.height - 16)
        let win70 = makeWindow(id: 99_701, pid: 9971, owner: "Left70", frame: left70)
        let win30 = makeWindow(id: 99_702, pid: 9972, owner: "Right30", frame: right30)
        appState7030.layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: template.zones[0].id, index: 0, frame: left70, windows: [win70]),
                Slot(id: template.zones[1].id, index: 1, frame: right30, windows: [win30])
            ],
            forScreenID: screenID,
            spaceID: space7030
        )

        var roundTripReapplyCalls = 0
        appState7030.pauseResumeActionsOverride = AppState.PauseResumeActions(
            syncSpaces: { appState7030.spaceManager.syncSpacesResult() },
            screens: { [AppState.PauseResumeScreenEntry(screenID: screenID, displayID: displayID, visibleFrame: visible, screen: screen)] },
            authoritativeSpaceID: { _ in space7030Current },
            modeForScreen: { _, sp in sp == space7030 ? .manualAssignment : .none },
            applyModeForScreen: { _, targetSpaceID, mode in
                if mode == .none {
                    appState7030.layoutManager.clearLayout(forScreenID: screenID)
                    return
                }
                guard mode == .manualAssignment else { return }
                let key = AutoTilingService.desktopGapKey(screenID: screenID, spaceID: targetSpaceID)
                let pending = appState7030.pendingManualGapsByDesktop.removeValue(forKey: key)
                let restored7030 = appState7030.restoreManualLayoutState(
                    spaceID: targetSpaceID,
                    screenID: screenID,
                    screen: screen,
                    windowsOnScreen: [win70, win30],
                    allowIdentityFallbackWithoutOverlap: true,
                    fromGaps: pending
                )
                #expect(restored7030, "Manual 70/30 layout must genuinely restore from saved snapshot on Resume #2")
            },
            reapplyManualGaps: { _, _ in roundTripReapplyCalls += 1 },
            deferAutoTilingGaps: { _, _, _ in },
            reapplyDragSnapGaps: { _ in },
            flushDragSnapVisibleAreaRescale: { _, _, _ in },
            evictIgnoredApp: { _, _ in },
            promoteGroupedWindowsOnManualScreen: { _, _ in },
            reconcileFocusModeState: {},
            reconcileFloatingAndFocus: {},
            handleScreensChanged: {},
            setupGlobalServices: {},
            finalizeResume: {}
        )

        // Pause #1 -> change gaps 8 -> 24 -> switch to None B -> Resume #1
        appState7030.isPaused = true
        appState7030.setWindowGap(newGaps.windowGap)
        appState7030.setScreenEdgeGap(newGaps.screenEdgeGap)
        space7030Current = spaceNoneB
        appState7030.isPaused = false
        let key7030 = AutoTilingService.desktopGapKey(screenID: screenID, spaceID: space7030)
        #expect(appState7030.pendingManualGapsByDesktop[key7030] == oldGaps)

        // Pause #2 -> revert gaps 24 -> 8 -> switch back to Manual A -> Resume #2
        appState7030.isPaused = true
        appState7030.setWindowGap(oldGaps.windowGap)
        appState7030.setScreenEdgeGap(oldGaps.screenEdgeGap)
        space7030Current = space7030
        appState7030.isPaused = false

        #expect(roundTripReapplyCalls == 0, "Returning Manual A to its original 8px gaps must NOT call reapplyManualGaps and reset 70/30 to 50/50")
        let final7030Slots = appState7030.layoutManager.state(forScreenID: screenID).slots
        #expect(abs(final7030Slots[0].frame.width - left70.width) < 0.5, "Custom 70/30 left slot width must stay preserved")
        #expect(abs(final7030Slots[1].frame.width - right30.width) < 0.5, "Custom 70/30 right slot width must stay preserved")

        // Staying on A also restores its saved frames. A second screen-wide reapply would reset the divider.
        appState7030.isPaused = true
        appState7030.setWindowGap(newGaps.windowGap)
        appState7030.isPaused = false
        let adjusted = appState7030.layoutManager.state(forScreenID: screenID).slots
        guard adjusted.count == 2 else { Issue.record("Expected two slots after resume"); return }
        #expect(abs(adjusted[0].frame.maxX - split70X + newGaps.windowGap / 2) < 0.5)
        #expect(abs(adjusted[1].frame.minX - split70X - newGaps.windowGap / 2) < 0.5)
        #expect(roundTripReapplyCalls == 0)

        // This time we paused on B. Returning to A must use A's own saved gaps.
        appState7030.layoutManager.saveLayoutInfo(forSpaceID: space7030, screenID: screenID)
        appState7030.layoutManager.clearLayout(forScreenID: screenID)
        space7030Current = spaceNoneB
        _ = appState7030.spaceManager.syncSpacesResult()
        appState7030.isPaused = true
        appState7030.setWindowGap(4)
        space7030Current = space7030
        appState7030.isPaused = false
        let returned = appState7030.layoutManager.state(forScreenID: screenID).slots
        guard returned.count == 2 else { Issue.record("Expected two slots on return"); return }
        #expect(abs(returned[0].frame.maxX - split70X + 2) < 0.5)
        #expect(abs(returned[1].frame.minX - split70X - 2) < 0.5)
        #expect(roundTripReapplyCalls == 0)
    }
}
