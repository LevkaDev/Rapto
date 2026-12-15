//
//  ManualSpacesAndGroupsTests.swift
//  RaptoTests
//
//  Regression tests for PR 8:
//  - #12: Empty Manual desktop never inherits or saves the previous desktop's layout/groups
//  - #13: Non-Manual screens (.none / .dragSnap / .autoTiling) are skipped by saved-layout restore
//  - #24: Minimized windows stay in Manual slots/groups while closed, off-desktop, and other-screen windows leave
//  - E3: Focus Mode suppression in new-window detection and integration is scoped per screen
//

import CoreGraphics
import Foundation
import Testing
@testable import Rapto

@Suite("Manual Spaces, Groups & Per-Screen Focus")
@MainActor
struct ManualSpacesAndGroupsTests {

    private func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "app.rapto.tests.manual-spaces.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func window(
        _ id: CGWindowID,
        pid: pid_t? = nil,
        app: String = "App",
        bundleID: String? = nil,
        frame: CGRect = CGRect(x: 100, y: 100, width: 600, height: 500)
    ) -> WindowInfo {
        WindowInfo(
            windowID: id,
            ownerPID: pid ?? pid_t(id),
            title: "\(app) \(id)",
            ownerName: app,
            bundleIdentifier: bundleID ?? "com.test.\(app.lowercased())",
            frame: frame
        )
    }

    private func seedLayout(
        _ app: AppState, screen: String, space: String, windows: [WindowInfo], mode: TilingMode = .manualAssignment
    ) {
        var config = app.configuration(forSpaceID: space, screenID: screen)
        config.mode = mode
        app.setConfiguration(config, forSpaceID: space, screenID: screen)
        app.layoutManager.setLayout(template: PredefinedTemplates.halvesVertical, windows: windows,
                                    forScreenID: screen, spaceID: space)
    }

    @Test("Choosing a Manual layout on an empty desktop starts watching for the first window")
    func emptyDesktopChoiceStartsMonitoring() {
        let app = AppState(startServices: false)
        let display = app.screenManager.activeScreen()
        let screen = app.screenManager.identifier(for: display)
        let space = app.spaceID(for: display)
        app.activeWindowsProvider = { [] }
        app.setConfiguration(ScreenConfiguration(mode: .manualAssignment), forSpaceID: space, screenID: screen)
        app.syncGroupingObservers()
        #expect(!app.isManualGroupingObserversActive)

        app.applyTemplateToScreen(template: PredefinedTemplates.halvesVertical, screen: display)

        let state = app.layoutManager.state(forScreenID: screen)
        #expect(state.slots.count == 2)
        #expect(state.managedWindowIDs.isEmpty)
        #expect(app.isManualGroupingObserversActive)
    }

    @Test("Entering Manual on an empty desktop watches for windows without replacing saved slot sizes")
    func emptyDesktopWithSavedLayout() throws {
        let app = AppState(startServices: false)
        let display = app.screenManager.activeScreen()
        let screen = app.screenManager.identifier(for: display)
        let space = app.spaceID(for: display)
        let manager: WindowLayoutManager = app.layoutManager
        let template = PredefinedTemplates.halvesVertical
        app.activeWindowsProvider = { [] }
        app.setConfiguration(ScreenConfiguration(mode: .manualAssignment, templateID: template.id),
                             forSpaceID: space, screenID: screen)
        manager.setLayout(template: template, windows: [window(10)], forScreenID: screen, spaceID: space)
        let frame = manager.state(forScreenID: screen).slots[0].frame.insetBy(dx: 20, dy: 0)
        manager.updateSlotFrame(0, frame: frame, forScreenID: screen)
        manager.saveLayoutInfo(forSpaceID: space, screenID: screen)
        manager.clearLayout(forScreenID: screen)
        #expect(!app.isManualGroupingObserversActive)

        app.handleModeChange(to: .manualAssignment, for: display)

        #expect(app.isManualGroupingObserversActive)
        #expect(!manager.hasActiveLayout(forScreenID: screen))
        let saved = try #require(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen))
        #expect(saved.slots[0].frame == frame)
        #expect(saved.slots[0].groupWindowIDs == [10])
    }

    @Test("An empty Manual desktop respects Pause and disabled automatic grouping")
    func emptyDesktopMonitoringLimits() {
        let app = AppState(startServices: false)
        let display = app.screenManager.activeScreen()
        let screen = app.screenManager.identifier(for: display)
        let space = app.spaceID(for: display)
        let template = PredefinedTemplates.halvesVertical
        app.activeWindowsProvider = { [] }
        app.autoGroupSameApp = false
        app.setConfiguration(ScreenConfiguration(mode: .manualAssignment, templateID: template.id),
                             forSpaceID: space, screenID: screen)
        app.handleModeChange(to: .manualAssignment, for: display)
        app.applyTemplateToScreen(template: template, screen: display)
        #expect(!app.isManualGroupingObserversActive)

        app.isPaused = true
        app.autoGroupSameApp = true
        app.applyTemplateToScreen(template: PredefinedTemplates.thirdsVertical, screen: display)
        #expect(!app.isManualGroupingObserversActive)
        #expect(app.configuration(forSpaceID: space, screenID: screen).templateID == template.id)
    }

    @Test("Choosing an empty layout preserves the pending window check on another display")
    func emptyDesktopPreservesOtherDisplay() {
        let app = AppState(startServices: false)
        let display = app.screenManager.activeScreen()
        let screen = app.screenManager.identifier(for: display)
        app.activeWindowsProvider = { [] }
        seedLayout(app, screen: "second", space: "B", windows: [window(10)])
        app.setupManualModeGroupingObservers(forScreenID: "second")
        let pending = DispatchWorkItem {}
        app.newWindowCheckWorkItem = pending
        app.setConfiguration(ScreenConfiguration(mode: .manualAssignment),
                             forSpaceID: app.spaceID(for: display), screenID: screen)

        app.applyTemplateToScreen(template: PredefinedTemplates.halvesVertical, screen: display)

        #expect(!pending.isCancelled)
        #expect(app.lastKnownWindowIDs == [10])
        #expect(app.layoutManager.state(forScreenID: "second").managedWindowIDs == [10])
    }

    @Test("An app exit frees Manual slots on both displays even after a visibility refresh and without grouping")
    func manualApplicationExit() throws {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let app = AppState(startServices: false)
        let manager: WindowLayoutManager = app.layoutManager
        manager.storageDefaults = defaults
        manager.existingWindowIDs = { [10, 11, 12, 13] }
        let screen = manager.activeScreenID
        seedLayout(app, screen: screen, space: "A", windows: [window(10), window(11)])
        seedLayout(app, screen: "second", space: "B", windows: [window(12, pid: 11), window(13)])
        manager.saveLayoutInfo(forSpaceID: "B", screenID: "second")
        let frames = manager.state(forScreenID: "second").slots.map(\.frame)
        app.isGroupingEnabled = false
        app.lastKnownWindowIDs = [10, 13]
        app.windowIDsAtLayoutApply = [10, 11, 12, 13]
        app.deferredNewWindowRetries = [11: 2]
        app.pendingSlotPlacementWindowIDs = [12]

        app.handleApplicationTermination(11)

        #expect(manager.state.managedWindowIDs == [10])
        #expect(manager.state.slots[1].windows.isEmpty)
        let second = manager.state(forScreenID: "second")
        #expect(second.managedWindowIDs == [13])
        #expect(second.slots.map(\.frame) == frames)
        let saved = try #require(manager.loadSavedLayoutInfo(forSpaceID: "B", screenID: "second"))
        #expect(saved.slots[0].groupWindowIDs == [])
        #expect(saved.slots[0].bundleIdentifier == "com.test.app")
        #expect(saved.slots[1].groupWindowIDs == [13])
        #expect(app.windowIDsAtLayoutApply == [10, 13])
        #expect(app.lastKnownWindowIDs == [10, 13])
        #expect(app.deferredNewWindowRetries.isEmpty)
        #expect(app.pendingSlotPlacementWindowIDs.isEmpty)

        manager.addWindowToSlot(window(11, pid: 99), slotIndex: 1, forScreenID: screen)
        app.handleApplicationTermination(11)
        #expect(manager.state.slots[1].primaryWindow?.ownerPID == 99)
    }

    @Test("An exit preserves the order of hidden siblings from a different process of the same app")
    func manualGroupMemberExit() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let app = AppState(startServices: false)
        let manager: WindowLayoutManager = app.layoutManager
        manager.storageDefaults = defaults
        manager.existingWindowIDs = { [10, 11, 12, 13] }
        let screen = manager.activeScreenID
        seedLayout(app, screen: screen, space: "A", windows: [window(10), window(11)])
        manager.addWindowToSlot(window(12), slotIndex: 1, forScreenID: screen)
        manager.addWindowToSlot(window(13, pid: 11), slotIndex: 1, forScreenID: screen)
        let remaining = manager.state.slots[1].windows.map(\.windowID).filter { $0 != 12 }
        app.lastKnownWindowIDs = [10, 12]
        manager.existingWindowIDs = { Issue.record("An exit should not need a window list"); return [] }
        app.handleApplicationTermination(12)
        #expect(manager.state.slots[1].windows.map(\.windowID) == remaining)
        #expect(app.lastKnownWindowIDs == [10])
        #expect(manager.loadSavedLayoutInfo(forSpaceID: "A", screenID: screen)?.slots[1].groupWindowIDs == remaining)
    }

    @Test("Termination leaves Auto Tiling, pending displays and paused layouts alone")
    func manualExitScope() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let app = AppState(startServices: false)
        let manager: WindowLayoutManager = app.layoutManager
        manager.storageDefaults = defaults
        manager.existingWindowIDs = { [10, 11] }
        let screen = manager.activeScreenID
        seedLayout(app, screen: screen, space: "A", windows: [window(10)])
        seedLayout(app, screen: "second", space: "B", windows: [window(11, pid: 10)], mode: .autoTiling)
        app.pendingResumeScreenIDs = [screen]
        app.handleApplicationTermination(10)
        #expect(manager.state.managedWindowIDs == [10])
        #expect(manager.state(forScreenID: "second").managedWindowIDs == [11])
        app.pendingResumeScreenIDs = []
        app.isPaused = true
        app.handleApplicationTermination(10)
        #expect(manager.state.managedWindowIDs == [10])
    }

    // MARK: - #12: Empty Manual Desktop Must Not Inherit Previous Desktop

    @Test("saveLayoutInfo refuses mismatched space ownership and never falls back to another screen's state")
    func saveLayoutInfoEnforcesSpaceAndScreenOwnership() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let screenManager = ScreenManager()
        let layoutManager = WindowLayoutManager(screenManager: screenManager)
        layoutManager.storageDefaults = defaults
        let screenA = layoutManager.activeScreenID
        let screenB = "display-test-secondary"
        layoutManager.existingWindowIDs = { [1, 2] }

        // Screen A owns space-A with a 2-window layout (with a group in slot 0)
        let w1 = window(1, app: "Safari")
        let w2 = window(2, app: "Notes")
        let w3 = window(3, app: "Terminal")
        layoutManager.existingWindowIDs = { [1, 2, 3] }
        layoutManager.setLayout(template: PredefinedTemplates.halvesVertical, windows: [w1, w2], forScreenID: screenA, spaceID: "space-A")
        layoutManager.addWindowToSlot(w3, slotIndex: 0, forScreenID: screenA)
        #expect(layoutManager.state(forScreenID: screenA).spaceID == "space-A")

        // Saving space-A succeeds
        layoutManager.saveLayoutInfo(forSpaceID: "space-A", screenID: screenA)
        #expect(layoutManager.loadSavedLayout(forSpaceID: "space-A", screenID: screenA) != nil)

        // Attempting to save screenA's space-A layout under space-B must be refused
        layoutManager.saveLayoutInfo(forSpaceID: "space-B", screenID: screenA)
        #expect(layoutManager.loadSavedLayout(forSpaceID: "space-B", screenID: screenA) == nil)

        // Screen B has no layout; calling saveLayoutInfo for screenB must NOT fall back to active screenA's state
        layoutManager.saveLayoutInfo(forSpaceID: "space-C", screenID: screenB)
        #expect(layoutManager.loadSavedLayout(forSpaceID: "space-C", screenID: screenB) == nil)

        // Clearing screenA does not wipe screenA's saved space-A snapshot when saveLayoutInfo is called on empty state
        layoutManager.clearLayout(forScreenID: screenA)
        layoutManager.saveLayoutInfo(forSpaceID: "space-A", screenID: screenA)
        #expect(layoutManager.loadSavedLayout(forSpaceID: "space-A", screenID: screenA) != nil)
    }

    @Test("Failed restore on empty or deleted-template Manual desktop clears only the affected screen and preserves space A")
    func failedRestoreClearsOnlyAffectedScreenAndPreservesSpaceA() throws {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = defaults
        let screen = try #require(appState.screenManager.allScreens().first)
        let screenA = appState.screenManager.identifier(for: screen)
        let screenB = "display-test-second"

        let template = PredefinedTemplates.halvesVertical
        let leftFrame = CGRect(x: 0, y: 0, width: 700, height: 800)
        let rightFrame = CGRect(x: 700, y: 0, width: 700, height: 800)
        let w1 = window(10, app: "Safari", frame: leftFrame)
        let w2 = window(11, app: "Notes", frame: rightFrame)
        let w3 = window(12, app: "Mail", frame: leftFrame)
        let wOther = window(20, app: "Terminal", frame: leftFrame)
        appState.layoutManager.existingWindowIDs = { [10, 11, 12, 20] }

        // Active Manual layout on screenA (space-A) with group [w1, w3] in slot 0 and [w2] in slot 1,
        // plus an active Manual layout on screenB (space-other) that must remain untouched.
        appState.layoutManager.setLayout(template: template, windows: [w1, w2], forScreenID: screenA, spaceID: "space-A")
        appState.layoutManager.addWindowToSlot(w3, slotIndex: 0, forScreenID: screenA)
        appState.layoutManager.saveLayoutInfo(forSpaceID: "space-A", screenID: screenA)
        appState.layoutManager.setLayout(template: template, windows: [wOther], forScreenID: screenB, spaceID: "space-other")

        // 1. Switch screenA to empty space-B (no saved layout) -> screenA clears, screenB stays active
        let restoredNoSaved = appState.restoreManualLayoutState(
            spaceID: "space-B",
            screenID: screenA,
            screen: screen,
            windowsOnScreen: []
        )
        #expect(!restoredNoSaved)
        #expect(!appState.layoutManager.state(forScreenID: screenA).isActive)
        #expect(appState.layoutManager.state(forScreenID: screenB).isActive)
        #expect(appState.layoutManager.loadSavedLayout(forSpaceID: "space-B", screenID: screenA) == nil)

        // 2. Restore back on space-A with space-A's windows -> space-A and its group come back intact
        let screenAFull = appState.screenManager.visibleFrame(for: screen)
        let cgLeft = appState.screenManager.convertToCGCoordinates(
            frame: appState.screenManager.calculateAbsoluteFrame(relativeFrame: template.zones[0].relativeFrame, in: screenAFull),
            for: screen
        )
        let cgRight = appState.screenManager.convertToCGCoordinates(
            frame: appState.screenManager.calculateAbsoluteFrame(relativeFrame: template.zones[1].relativeFrame, in: screenAFull),
            for: screen
        )
        let w1Live = window(10, app: "Safari", frame: cgLeft)
        let w2Live = window(11, app: "Notes", frame: cgRight)
        let w3Live = window(12, app: "Mail", frame: cgLeft)

        let restoredA = appState.restoreManualLayoutState(
            spaceID: "space-A",
            screenID: screenA,
            screen: screen,
            windowsOnScreen: [w1Live, w2Live, w3Live]
        )
        #expect(restoredA)
        let stateA = appState.layoutManager.state(forScreenID: screenA)
        #expect(stateA.isActive)
        #expect(stateA.spaceID == "space-A")
        #expect(stateA.slots[0].windows.map(\.windowID) == [10, 12])
        #expect(stateA.slots[1].windows.map(\.windowID) == [11])

        // 3. Switch screenA to space-deleted whose saved template was removed -> screenA clears, screenB intact
        let deletedTemplateID = UUID()
        let savedDeleted = SavedLayoutInfo(
            templateID: deletedTemplateID,
            slots: [SavedLayoutInfo.SavedSlotInfo(slotID: template.zones[0].id, index: 0, ownerName: "Safari", bundleIdentifier: "com.test.safari", frame: cgLeft, groupBundleIDs: nil, groupPIDs: nil)],
            visibleFrame: nil
        )
        let deletedData = try JSONEncoder().encode(savedDeleted)
        defaults.set(deletedData, forKey: WindowLayoutManager.storageKey(forSpaceID: "space-deleted", screenID: screenA))

        let restoredDeleted = appState.restoreManualLayoutState(
            spaceID: "space-deleted",
            screenID: screenA,
            screen: screen,
            windowsOnScreen: [w1Live]
        )
        #expect(!restoredDeleted)
        #expect(!appState.layoutManager.state(forScreenID: screenA).isActive)
        #expect(appState.layoutManager.state(forScreenID: screenB).isActive)

        // 4. Switch screenA back to space-A, then to space-unmatched (saved layout exists, 0 windows match) -> clears screenA
        #expect(appState.restoreManualLayoutState(
            spaceID: "space-A",
            screenID: screenA,
            screen: screen,
            windowsOnScreen: [w1Live, w2Live, w3Live]
        ))
        let savedUnmatched = SavedLayoutInfo(
            templateID: template.id,
            slots: [SavedLayoutInfo.SavedSlotInfo(slotID: template.zones[0].id, index: 0, ownerName: "Xcode", bundleIdentifier: "com.apple.dt.Xcode", frame: cgLeft, groupBundleIDs: nil, groupPIDs: nil)],
            visibleFrame: nil
        )
        defaults.set(try JSONEncoder().encode(savedUnmatched), forKey: WindowLayoutManager.storageKey(forSpaceID: "space-unmatched", screenID: screenA))

        let restoredUnmatched = appState.restoreManualLayoutState(
            spaceID: "space-unmatched",
            screenID: screenA,
            screen: screen,
            windowsOnScreen: []
        )
        #expect(!restoredUnmatched)
        #expect(!appState.layoutManager.state(forScreenID: screenA).isActive)
        #expect(appState.layoutManager.state(forScreenID: screenB).isActive)
    }

    // MARK: - #13: Non-Manual Screens Skipped During Startup Restore & Gap Reapply

    @Test("manualScreensEligibleForSavedRestore excludes None, Drag to Snap, Auto Tiling, and already-active screens")
    func savedRestoreTargetsOnlyInactiveManualScreens() {
        let eligible = AppState.manualScreensEligibleForSavedRestore(
            screenModes: [
                ("screen-A", .manualAssignment),
                ("screen-B", .none),
                ("screen-C", .dragSnap),
                ("screen-D", .autoTiling),
                ("screen-E", .manualAssignment)
            ],
            activeLayoutScreenIDs: ["screen-A"]
        )
        #expect(eligible == ["screen-E"])

        // When screen-A is Manual (not yet active) and screen-B is None, only screen-A is eligible
        let activeANoneB = AppState.manualScreensEligibleForSavedRestore(
            screenModes: [
                ("screen-A", .manualAssignment),
                ("screen-B", .none)
            ],
            activeLayoutScreenIDs: []
        )
        #expect(activeANoneB == ["screen-A"])

        // Gap reapply plan likewise leaves None screens completely untouched
        let gapPlan = AppState.gapReapplyPlan(screenModes: [
            ("screen-A", .manualAssignment),
            ("screen-B", .none)
        ])
        #expect(gapPlan.manualScreens == ["screen-A"])
        #expect(gapPlan.autoTilingScreens.isEmpty)
        #expect(gapPlan.dragSnapScreens.isEmpty)
    }

    // MARK: - #24: Minimized Windows Stay in Manual Groups While Closed/Off-Desktop/Other-Screen Windows Leave

    @Test("Manual slot retention preserves minimized windows in groups while removing closed, off-desktop, and other-screen windows")
    func manualSlotRetentionPreservesMinimizedAndDropsClosedOrMoved() {
        let screen1Bounds = CGRect(x: 100, y: 100, width: 600, height: 500)
        let screen2Bounds = CGRect(x: 2000, y: 100, width: 600, height: 500)

        // Tracked on screen1:
        //  - 101 (C): visible in slot 0 group [C, A]
        //  - 102 (A): minimized in slot 0 group [C, A] (exists on screen1, not on hidden desktop)
        //  - 103 (B): closed in slot 1 (missing from existingBoundsByWindowID)
        //  - 104 (M): moved to another desktop (exists, but listed in offDesktopWindowIDs)
        //  - 105 (X): minimized on screen2 (exists, but bounds map to screen2 != screen1)
        let retained = WindowLayoutManager.retainedManualSlotWindowIDs(
            trackedWindowIDs: [101, 102, 103, 104, 105],
            visibleWindowIDs: [101],
            existingBoundsByWindowID: [
                101: screen1Bounds,
                102: screen1Bounds,
                104: screen1Bounds,
                105: screen2Bounds
            ],
            offDesktopWindowIDs: [104],
            screenIDForBounds: { bounds in
                bounds.minX >= 1500 ? "screen-2" : "screen-1"
            },
            targetScreenID: "screen-1"
        )
        #expect(retained == [101, 102])

        // Syncing WindowLayoutManager with retained IDs drops B (103), M (104), X (105)
        // while keeping minimized A (102) inside slot 0's group [101, 102]
        let manager = WindowLayoutManager(screenManager: ScreenManager())
        let screenID = manager.activeScreenID
        manager.existingWindowIDs = { [101, 102, 103, 104, 105] }
        let wC = window(101, app: "Safari")
        let wA = window(102, app: "Notes")
        let wB = window(103, app: "Mail")
        let wM = window(104, app: "Slack")
        let wX = window(105, app: "Finder")
        manager.setLayout(template: PredefinedTemplates.halvesVertical, windows: [wC, wB], forScreenID: screenID, spaceID: "space-1")
        manager.addWindowToSlot(wA, slotIndex: 0, forScreenID: screenID)
        manager.addWindowToSlot(wM, slotIndex: 1, forScreenID: screenID)
        manager.addWindowToSlot(wX, slotIndex: 1, forScreenID: screenID)

        manager.syncWithVisibleWindows(retained, forScreenID: screenID, skipRedistribution: true)
        let updated = manager.state(forScreenID: screenID)
        #expect(updated.slots[0].windows.map(\.windowID) == [101, 102])
        #expect(updated.slots[1].windows.isEmpty)
    }

    @Test("SpaceManager.currentSpaceID64 resolves per-display desktop ID strictly when separate Spaces are on and falls back to Main when off")
    func currentSpaceID64Resolution() {
        let dualRaw: [[String: Any]] = [
            ["Display Identifier": "D1", "Current Space": ["id64": 10]],
            ["Display Identifier": "D2", "Current Space": ["id64": 20]]
        ]
        #expect(SpaceManager.currentSpaceID64(forDisplayID: "D1", in: dualRaw, screensHaveSeparateSpaces: true) == 10)
        #expect(SpaceManager.currentSpaceID64(forDisplayID: "D2", in: dualRaw, screensHaveSeparateSpaces: true) == 20)
        #expect(SpaceManager.currentSpaceID64(forDisplayID: "D3", in: dualRaw, screensHaveSeparateSpaces: true) == nil)

        let mainRaw: [[String: Any]] = [
            ["Display Identifier": "Main", "Current Space": ["id64": 42]]
        ]
        #expect(SpaceManager.currentSpaceID64(forDisplayID: "UUID-1", in: mainRaw, screensHaveSeparateSpaces: false) == 42)
        #expect(SpaceManager.currentSpaceID64(forDisplayID: "UUID-1", in: mainRaw, screensHaveSeparateSpaces: true) == nil)
    }

    // MARK: - E3: Per-Screen Focus Mode Checks

    @Test("Focus Mode skips new-window placement and integration only on screens showing a focused window")
    func focusModeChecksAreScopedPerScreen() {
        let focusedScreens: Set<String> = ["screen-A"]

        // Integration check: screen-A is skipped, screen-B proceeds
        #expect(AppState.shouldSkipForFocusMode(screenID: "screen-A", screensInFocusMode: focusedScreens))
        #expect(!AppState.shouldSkipForFocusMode(screenID: "screen-B", screensInFocusMode: focusedScreens))

        // New window opening on screen-B targeting screen-B proceeds immediately while screen-A is in Focus Mode
        #expect(!AppState.shouldSkipNewWindowForFocusMode(
            windowScreenID: "screen-B",
            targetScreenID: "screen-B",
            screensInFocusMode: focusedScreens
        ))

        // New window opening on focused screen-A is skipped
        #expect(AppState.shouldSkipNewWindowForFocusMode(
            windowScreenID: "screen-A",
            targetScreenID: "screen-A",
            screensInFocusMode: focusedScreens
        ))

        // New window opening on screen-B whose app would redirect to focused screen-A is skipped so screen-A stays undisturbed
        #expect(AppState.shouldSkipNewWindowForFocusMode(
            windowScreenID: "screen-B",
            targetScreenID: "screen-A",
            screensInFocusMode: focusedScreens
        ))

        // No screens in Focus Mode -> nothing skipped
        #expect(!AppState.shouldSkipForFocusMode(screenID: "screen-A", screensInFocusMode: []))
        #expect(!AppState.shouldSkipNewWindowForFocusMode(
            windowScreenID: "screen-A",
            targetScreenID: "screen-A",
            screensInFocusMode: []
        ))
    }
}
