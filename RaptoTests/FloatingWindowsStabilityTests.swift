//
//  FloatingWindowsStabilityTests.swift
//  RaptoTests
//
//  Regression tests for PR 10 (#15, #16, E1):
//  - Safe unfloat restoration checking slot occupancy, group state, desktop Space, template, mode, and display connectivity (#15)
//  - Pending Dock/fullscreen return isolation against tryAutoGroupWindow & renewed-window displacement (#15)
//  - Centralized floating/pending-return exclusion across Manual and Workspace paths + explicit unfloat in Manual overlay & CLI (#16)
//  - AX failure rollback preserving floating state and exact slot indices (#16)
//  - Silent kAXRaiseAction background raising on app activation without activating floating apps or stealing keyboard focus (E1)
//

import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import Rapto

@Suite("Floating Windows Stability")
@MainActor
struct FloatingWindowsStabilityTests {

    private func makeWindow(
        _ id: CGWindowID,
        pid: pid_t,
        app: String,
        title: String = "Main",
        frame: CGRect = CGRect(x: 100, y: 100, width: 600, height: 400)
    ) -> WindowInfo {
        WindowInfo(
            windowID: id,
            ownerPID: pid,
            title: title,
            ownerName: app,
            bundleIdentifier: "com.test.\(app.lowercased())",
            frame: frame
        )
    }

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "app.rapto.tests.floating.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    /// Sets per-screen mode strictly in memory without writing to `UserDefaults.standard`.
    private func setModeInMemory(
        _ mode: TilingMode,
        spaceID: String,
        screenID: String,
        on appState: AppState
    ) {
        let key = ConfigurationKey.make(spaceID: spaceID, screenID: screenID)
        var cfg = appState.configuration(forSpaceID: spaceID, screenID: screenID)
        cfg.mode = mode
        appState.screenConfigurations[key] = cfg
    }

    // MARK: - #15 Pure Restore Policy & Multi-Display Target Selection

    @Test("Unfloating into an empty original slot assigns directly")
    func restorePolicyAssignsEmptyOriginalSlot() {
        let origin = FloatingWindowOrigin(
            frame: CGRect(x: 0, y: 25, width: 720, height: 875),
            slotIndex: 0,
            wasGrouped: false,
            screenID: "screen-1",
            spaceID: "space-1",
            templateID: PredefinedTemplates.halvesVertical.id
        )

        let action = AppState.floatingRestoreAction(
            origin: origin,
            originContextMatches: true,
            targetScreenID: "screen-1",
            targetScreenMode: .manualAssignment,
            currentSpaceID: "space-1",
            isLayoutActive: true,
            layoutBelongsToCurrentSpace: true,
            currentTemplateID: PredefinedTemplates.halvesVertical.id,
            slotWindowCounts: [0, 1],
            isGroupingEnabled: true
        )

        #expect(action == .assignToEmptySlot(screenID: "screen-1", slotIndex: 0))
    }

    @Test("Unfloating into an occupied slot never overwrites occupant: joins group when all slots are full")
    func restorePolicyJoinsOccupiedSlotWhenAllSlotsFull() {
        let origin = FloatingWindowOrigin(
            frame: CGRect(x: 0, y: 25, width: 720, height: 875),
            slotIndex: 0,
            wasGrouped: false,
            screenID: "screen-1",
            spaceID: "space-1",
            templateID: PredefinedTemplates.halvesVertical.id
        )

        let action = AppState.floatingRestoreAction(
            origin: origin,
            originContextMatches: true,
            targetScreenID: "screen-1",
            targetScreenMode: .manualAssignment,
            currentSpaceID: "space-1",
            isLayoutActive: true,
            layoutBelongsToCurrentSpace: true,
            currentTemplateID: PredefinedTemplates.halvesVertical.id,
            slotWindowCounts: [1, 1],
            isGroupingEnabled: true
        )

        #expect(action == .joinOccupiedSlot(screenID: "screen-1", slotIndex: 0))
    }

    @Test("Unfloating a solo window whose old slot is occupied takes an alternate empty slot when available")
    func restorePolicyTakesAlternateEmptySlotWhenSoloOriginOccupied() {
        let origin = FloatingWindowOrigin(
            frame: CGRect(x: 0, y: 25, width: 720, height: 875),
            slotIndex: 0,
            wasGrouped: false,
            screenID: "screen-1",
            spaceID: "space-1",
            templateID: PredefinedTemplates.halvesVertical.id
        )

        let action = AppState.floatingRestoreAction(
            origin: origin,
            originContextMatches: true,
            targetScreenID: "screen-1",
            targetScreenMode: .manualAssignment,
            currentSpaceID: "space-1",
            isLayoutActive: true,
            layoutBelongsToCurrentSpace: true,
            currentTemplateID: PredefinedTemplates.halvesVertical.id,
            slotWindowCounts: [1, 0],
            isGroupingEnabled: true
        )

        #expect(action == .assignToAlternateEmptySlot(screenID: "screen-1", slotIndex: 1))
    }

    @Test("Unfloating into an occupied slot with grouping disabled falls back to original frame instead of overwriting")
    func restorePolicyRestoresFrameWhenOccupiedAndGroupingOff() {
        let origin = FloatingWindowOrigin(
            frame: CGRect(x: 0, y: 25, width: 720, height: 875),
            slotIndex: 0,
            wasGrouped: false,
            screenID: "screen-1",
            spaceID: "space-1",
            templateID: PredefinedTemplates.halvesVertical.id
        )

        let action = AppState.floatingRestoreAction(
            origin: origin,
            originContextMatches: true,
            targetScreenID: "screen-1",
            targetScreenMode: .manualAssignment,
            currentSpaceID: "space-1",
            isLayoutActive: true,
            layoutBelongsToCurrentSpace: true,
            currentTemplateID: PredefinedTemplates.halvesVertical.id,
            slotWindowCounts: [1, 1],
            isGroupingEnabled: false
        )

        #expect(action == .restoreOriginalFrame)
    }

    @Test("Unfloating a grouped window rejoins its original group even when another slot is empty")
    func restorePolicyGroupedOriginRejoinsOriginalGroup() {
        let origin = FloatingWindowOrigin(
            frame: CGRect(x: 0, y: 25, width: 720, height: 875),
            slotIndex: 0,
            wasGrouped: true,
            screenID: "screen-1",
            spaceID: "space-1",
            templateID: PredefinedTemplates.halvesVertical.id
        )

        let action = AppState.floatingRestoreAction(
            origin: origin,
            originContextMatches: true,
            targetScreenID: "screen-1",
            targetScreenMode: .manualAssignment,
            currentSpaceID: "space-1",
            isLayoutActive: true,
            layoutBelongsToCurrentSpace: true,
            currentTemplateID: PredefinedTemplates.halvesVertical.id,
            slotWindowCounts: [1, 0],
            isGroupingEnabled: true
        )

        #expect(action == .joinOccupiedSlot(screenID: "screen-1", slotIndex: 0))

        // If the group emptied while floating, assign directly into the empty original slot.
        let emptiedAction = AppState.floatingRestoreAction(
            origin: origin,
            originContextMatches: true,
            targetScreenID: "screen-1",
            targetScreenMode: .manualAssignment,
            currentSpaceID: "space-1",
            isLayoutActive: true,
            layoutBelongsToCurrentSpace: true,
            currentTemplateID: PredefinedTemplates.halvesVertical.id,
            slotWindowCounts: [0, 1],
            isGroupingEnabled: true
        )
        #expect(emptiedAction == .assignToEmptySlot(screenID: "screen-1", slotIndex: 0))
    }

    @Test("Unfloating after template change uses an open slot or restores original frame without clobbering")
    func restorePolicyHandlesTemplateChangeSafely() {
        let origin = FloatingWindowOrigin(
            frame: CGRect(x: 960, y: 25, width: 480, height: 875),
            slotIndex: 2,
            wasGrouped: false,
            screenID: "screen-1",
            spaceID: "space-1",
            templateID: PredefinedTemplates.thirdsVertical.id
        )

        // Switched to Halves with both slots full -> original frame, never out-of-bounds or overwriting.
        let fullAction = AppState.floatingRestoreAction(
            origin: origin,
            originContextMatches: true,
            targetScreenID: "screen-1",
            targetScreenMode: .manualAssignment,
            currentSpaceID: "space-1",
            isLayoutActive: true,
            layoutBelongsToCurrentSpace: true,
            currentTemplateID: PredefinedTemplates.halvesVertical.id,
            slotWindowCounts: [1, 1],
            isGroupingEnabled: true
        )
        #expect(fullAction == .restoreOriginalFrame)

        // Switched to Halves with slot 1 open -> takes open slot 1 cleanly.
        let openSlotAction = AppState.floatingRestoreAction(
            origin: origin,
            originContextMatches: true,
            targetScreenID: "screen-1",
            targetScreenMode: .manualAssignment,
            currentSpaceID: "space-1",
            isLayoutActive: true,
            layoutBelongsToCurrentSpace: true,
            currentTemplateID: PredefinedTemplates.halvesVertical.id,
            slotWindowCounts: [1, 0],
            isGroupingEnabled: true
        )
        #expect(openSlotAction == .assignToAlternateEmptySlot(screenID: "screen-1", slotIndex: 1))
    }

    @Test("Unfloating on Display 2 when Display 1 switched Spaces evaluates Display 2 and never touches Display 1's new Space")
    func restoreTargetScreenNeverTouchesUnrelatedSpaceOnOriginDisplay() {
        // Window floated on D1 (Space A), dragged to D2 (Space X), while D1 switched to Space B (Auto Tiling)
        let selection = AppState.floatingRestoreTargetScreen(
            originScreenID: "D1",
            originSpaceID: "space-A",
            originScreenConnected: true,
            originScreenLiveSpaceID: "space-B",
            currentScreenID: "D2",
            currentScreenLiveSpaceID: "space-X"
        )
        #expect(selection.targetScreenID == "D2")
        #expect(!selection.originContextMatches)

        let origin = FloatingWindowOrigin(
            frame: CGRect(x: 0, y: 25, width: 720, height: 875),
            slotIndex: 0,
            wasGrouped: false,
            screenID: "D1",
            spaceID: "space-A",
            templateID: PredefinedTemplates.halvesVertical.id
        )

        // D2 is in Manual/None -> keeps current frame on D2 (never pulls back to D1 Space B)
        let manualOnD2 = AppState.floatingRestoreAction(
            origin: origin,
            originContextMatches: selection.originContextMatches,
            targetScreenID: selection.targetScreenID,
            targetScreenMode: .manualAssignment,
            currentSpaceID: "space-X",
            isLayoutActive: true,
            layoutBelongsToCurrentSpace: true,
            currentTemplateID: PredefinedTemplates.halvesVertical.id,
            slotWindowCounts: [0, 0],
            isGroupingEnabled: true
        )
        #expect(manualOnD2 == .keepCurrentFrame)

        // D2 is in Auto Tiling -> retiles D2 only, discarding D1's saved Auto Tiling layout
        let autoOnD2 = AppState.floatingRestoreAction(
            origin: origin,
            originContextMatches: selection.originContextMatches,
            targetScreenID: selection.targetScreenID,
            targetScreenMode: .autoTiling,
            currentSpaceID: "space-X",
            isLayoutActive: true,
            layoutBelongsToCurrentSpace: true,
            currentTemplateID: nil,
            slotWindowCounts: [1],
            isGroupingEnabled: true
        )
        #expect(autoOnD2 == .retileAutoTiling(screenID: "D2", preserveFloatedLayout: false))

        // Spaces snapshot unavailable (.unavailable -> nil live Space IDs) must not guess stale Space match
        // and must keepCurrentFrame even if cached screen mode says Auto Tiling.
        let unavailable = AppState.floatingRestoreTargetScreen(
            originScreenID: "D1",
            originSpaceID: "space-A",
            originScreenConnected: true,
            originScreenLiveSpaceID: nil,
            currentScreenID: "D2",
            currentScreenLiveSpaceID: nil
        )
        #expect(unavailable.targetScreenID == "D2")
        #expect(!unavailable.originContextMatches)
        let unavailableAuto = AppState.floatingRestoreAction(
            origin: origin,
            originContextMatches: unavailable.originContextMatches,
            hasAuthoritativeSpaceState: false,
            targetScreenID: unavailable.targetScreenID,
            targetScreenMode: .autoTiling,
            currentSpaceID: "stale-space",
            isLayoutActive: true,
            layoutBelongsToCurrentSpace: true,
            currentTemplateID: nil,
            slotWindowCounts: [1],
            isGroupingEnabled: true
        )
        #expect(unavailableAuto == .keepCurrentFrame)

        // When D1 is still showing Space A, D1 remains the target screen even if dragged onto D2
        let sameSpaceSelection = AppState.floatingRestoreTargetScreen(
            originScreenID: "D1",
            originSpaceID: "space-A",
            originScreenConnected: true,
            originScreenLiveSpaceID: "space-A",
            currentScreenID: "D2",
            currentScreenLiveSpaceID: "space-X"
        )
        #expect(sameSpaceSelection.targetScreenID == "D1")
        #expect(sameSpaceSelection.originContextMatches)
    }

    @Test("Unfloating after Space, mode, or display changes never mutates an unrelated layout")
    func restorePolicyRespectsSpaceModeAndDisplayChanges() {
        let origin = FloatingWindowOrigin(
            frame: CGRect(x: 0, y: 25, width: 720, height: 875),
            slotIndex: 0,
            wasGrouped: false,
            screenID: "screen-1",
            spaceID: "space-1",
            templateID: PredefinedTemplates.halvesVertical.id
        )

        // Different desktop Space on same monitor -> keep current frame (never jump to Space 1 coordinates)
        #expect(
            AppState.floatingRestoreAction(
                origin: origin,
                originContextMatches: false,
                targetScreenID: "screen-1",
                targetScreenMode: .manualAssignment,
                currentSpaceID: "space-2",
                isLayoutActive: true,
                layoutBelongsToCurrentSpace: true,
                currentTemplateID: PredefinedTemplates.halvesVertical.id,
                slotWindowCounts: [0, 0],
                isGroupingEnabled: true
            ) == .keepCurrentFrame
        )

        // Active layout state belongs to another Space while origin screen/Space still matches -> restore original frame
        #expect(
            AppState.floatingRestoreAction(
                origin: origin,
                originContextMatches: true,
                targetScreenID: "screen-1",
                targetScreenMode: .manualAssignment,
                currentSpaceID: "space-1",
                isLayoutActive: true,
                layoutBelongsToCurrentSpace: false,
                currentTemplateID: PredefinedTemplates.halvesVertical.id,
                slotWindowCounts: [0, 0],
                isGroupingEnabled: true
            ) == .restoreOriginalFrame
        )

        // Mode changed to Drag to Snap / None on same Space -> restore original frame
        #expect(
            AppState.floatingRestoreAction(
                origin: origin,
                originContextMatches: true,
                targetScreenID: "screen-1",
                targetScreenMode: .dragSnap,
                currentSpaceID: "space-1",
                isLayoutActive: true,
                layoutBelongsToCurrentSpace: true,
                currentTemplateID: PredefinedTemplates.halvesVertical.id,
                slotWindowCounts: [0, 0],
                isGroupingEnabled: true
            ) == .restoreOriginalFrame
        )

        // Mode changed to Auto Tiling on same Space vs different Space
        #expect(
            AppState.floatingRestoreAction(
                origin: origin,
                originContextMatches: true,
                targetScreenID: "screen-1",
                targetScreenMode: .autoTiling,
                currentSpaceID: "space-1",
                isLayoutActive: true,
                layoutBelongsToCurrentSpace: true,
                currentTemplateID: PredefinedTemplates.halvesVertical.id,
                slotWindowCounts: [1],
                isGroupingEnabled: true
            ) == .retileAutoTiling(screenID: "screen-1", preserveFloatedLayout: true)
        )
        #expect(
            AppState.floatingRestoreAction(
                origin: origin,
                originContextMatches: false,
                targetScreenID: "screen-1",
                targetScreenMode: .autoTiling,
                currentSpaceID: "space-2",
                isLayoutActive: true,
                layoutBelongsToCurrentSpace: true,
                currentTemplateID: PredefinedTemplates.halvesVertical.id,
                slotWindowCounts: [1],
                isGroupingEnabled: true
            ) == .retileAutoTiling(screenID: "screen-1", preserveFloatedLayout: false)
        )

        // Original monitor disconnected -> keep current frame on Manual/None instead of moving off-screen
        let disconnected = AppState.floatingRestoreTargetScreen(
            originScreenID: "screen-1",
            originSpaceID: "space-1",
            originScreenConnected: false,
            originScreenLiveSpaceID: nil,
            currentScreenID: "screen-2",
            currentScreenLiveSpaceID: "space-9"
        )
        #expect(disconnected.targetScreenID == "screen-2")
        #expect(!disconnected.originContextMatches)
        #expect(
            AppState.floatingRestoreAction(
                origin: origin,
                originContextMatches: disconnected.originContextMatches,
                targetScreenID: disconnected.targetScreenID,
                targetScreenMode: .manualAssignment,
                currentSpaceID: "space-9",
                isLayoutActive: true,
                layoutBelongsToCurrentSpace: true,
                currentTemplateID: PredefinedTemplates.halvesVertical.id,
                slotWindowCounts: [0, 0],
                isGroupingEnabled: true
            ) == .keepCurrentFrame
        )
    }

    // MARK: - #15 End-to-End Integration with AppState + FloatingWindowService

    @Test("Float A -> B moves into A's slot -> Unfloat A preserves B in a group and saves layout")
    func endToEndUnfloatPreservesNewSlotOccupant() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = defaults

        let floatingService = FloatingWindowService(
            accessibilityService: appState.accessibilityService,
            windowManager: appState.windowManager,
            screenManager: appState.screenManager,
            observeAppActivation: false
        )
        floatingService.raiseWindowHandler = { _, _ in true }
        var restoredFrames: [(CGWindowID, CGRect)] = []
        floatingService.restoreFrameHandler = { window, frame in
            restoredFrames.append((window.windowID, frame))
        }
        appState.floatingWindowService = floatingService
        appState.wireFloatingWindowCallbacks()

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let currentSpaceID = appState.spaceID(for: screen)
        setModeInMemory(.manualAssignment, spaceID: currentSpaceID, screenID: screenID, on: appState)

        let windowA = makeWindow(101, pid: 5001, app: "Safari", frame: CGRect(x: 10, y: 40, width: 500, height: 600))
        let windowB = makeWindow(102, pid: 5002, app: "Notes", frame: CGRect(x: 10, y: 40, width: 500, height: 600))
        let windowC = makeWindow(103, pid: 5003, app: "Mail", frame: CGRect(x: 520, y: 40, width: 500, height: 600))

        appState.layoutManager.setLayout(
            template: PredefinedTemplates.halvesVertical,
            windows: [windowA, windowC],
            forScreenID: screenID,
            spaceID: currentSpaceID
        )

        // Float A from slot 0
        appState.toggleFloating(windowA)
        #expect(appState.isWindowFloating(windowID: windowA.windowID))
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[0].isEmpty)

        // While A floats, B takes slot 0 (now both slots are occupied)
        appState.layoutManager.assignWindow(windowB, to: 0, forScreenID: screenID)
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[0].windows.map(\.windowID) == [102])

        // Unfloat A -> must NOT overwrite B; A becomes active primary in slot 0 while B stays grouped
        appState.toggleFloating(windowA)
        #expect(!appState.isWindowFloating(windowID: windowA.windowID))
        let slot0IDs = appState.layoutManager.state(forScreenID: screenID).slots[0].windows.map(\.windowID)
        let slot1IDs = appState.layoutManager.state(forScreenID: screenID).slots[1].windows.map(\.windowID)
        #expect(slot0IDs == [101, 102])
        #expect(slot1IDs == [103])
        #expect(restoredFrames.isEmpty)

        // Saved layout info must also reflect both A and B in slot 0
        let saved = appState.layoutManager.loadSavedLayoutInfo(forSpaceID: currentSpaceID, screenID: screenID)
        #expect(saved?.slots.first(where: { $0.index == 0 })?.groupPIDs == [5001, 5002])
    }

    @Test("Float A -> switch template to Full (occupied) -> Unfloat A restores A's original frame without touching Full slot")
    func endToEndUnfloatAfterTemplateChangeDoesNotClobberNewLayout() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = defaults

        let floatingService = FloatingWindowService(
            accessibilityService: appState.accessibilityService,
            windowManager: appState.windowManager,
            screenManager: appState.screenManager,
            observeAppActivation: false
        )
        floatingService.raiseWindowHandler = { _, _ in true }
        var restoredFrames: [(CGWindowID, CGRect)] = []
        floatingService.restoreFrameHandler = { window, frame in
            restoredFrames.append((window.windowID, frame))
        }
        appState.floatingWindowService = floatingService
        appState.wireFloatingWindowCallbacks()

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let currentSpaceID = appState.spaceID(for: screen)
        setModeInMemory(.manualAssignment, spaceID: currentSpaceID, screenID: screenID, on: appState)

        let originalFrameA = CGRect(x: 20, y: 50, width: 520, height: 640)
        let windowA = makeWindow(201, pid: 6001, app: "Safari", frame: originalFrameA)
        let windowB = makeWindow(202, pid: 6002, app: "Notes", frame: CGRect(x: 560, y: 50, width: 520, height: 640))

        appState.layoutManager.setLayout(
            template: PredefinedTemplates.halvesVertical,
            windows: [windowA, windowB],
            forScreenID: screenID,
            spaceID: currentSpaceID
        )

        appState.toggleFloating(windowA)
        #expect(appState.isWindowFloating(windowID: windowA.windowID))

        // Switch active layout to Full with B occupying the only slot
        appState.layoutManager.setLayout(
            template: PredefinedTemplates.full,
            windows: [windowB],
            forScreenID: screenID,
            spaceID: currentSpaceID
        )

        // Unfloat A -> Full slot keeps only B; A restores its original pre-float frame
        appState.toggleFloating(windowA)
        #expect(!appState.isWindowFloating(windowID: windowA.windowID))
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[0].windows.map(\.windowID) == [202])
        #expect(restoredFrames.count == 1)
        #expect(restoredFrames[0].0 == 201)
        #expect(restoredFrames[0].1 == originalFrameA)
    }

    private func dockService(_ app: AppState) -> FloatingWindowService {
        let service = FloatingWindowService(
            accessibilityService: app.accessibilityService,
            windowManager: app.windowManager, screenManager: app.screenManager,
            observeAppActivation: false, observeMouseEvents: false
        )
        service.raiseWindowHandler = { _, _ in true }
        service.isWindowMinimizedChecker = { _ in false }
        service.isWindowFullScreenChecker = { _ in false }
        app.floatingWindowService = service
        return service
    }

    @Test("A quick Dock return keeps the exact window and origin before the delayed scan",
          arguments: [false, true])
    func fastDockReturn(grouped: Bool) {
        let app = AppState(startServices: false)
        let service = dockService(app)
        let a = makeWindow(501, pid: 7101, app: "Same")
        let b = makeWindow(502, pid: 7101, app: "Same")
        service.enumerateWindowsProvider = { [b, a] }
        var returned: [CGWindowID] = []
        service.onRestoreWindow = { window, origin in
            returned.append(window.windowID)
            #expect(origin.frame == a.frame)
            #expect(origin.slotIndex == 1)
            #expect(origin.wasGrouped == grouped)
            #expect(origin.screenID == "display")
            #expect(origin.spaceID == "desktop")
            return true
        }
        service.float(window: a, slotIndex: 1, wasGrouped: grouped, screenID: "display", spaceID: "desktop")
        service.float(window: b, slotIndex: 0)
        app.handleWindowMinimized(windowID: nil, ownerPID: a.ownerPID)
        app.handleWindowMinimized(windowID: a.windowID, ownerPID: a.ownerPID + 1)
        #expect(service.isFloating(windowID: a.windowID))
        app.handleWindowMinimized(windowID: a.windowID, ownerPID: a.ownerPID)
        app.handleWindowMinimized(windowID: a.windowID, ownerPID: a.ownerPID)
        #expect(service.hasPendingReturn(windowID: a.windowID))
        #expect(!service.isFloating(windowID: a.windowID))
        #expect(service.isFloating(windowID: b.windowID))
        // The window is already visible again when the normal delayed scan runs.
        #expect(!service.endForHiddenWindows())
        service.returnPendingWindows()
        service.returnPendingWindows()
        #expect(returned == [a.windowID])
        #expect(!service.hasPendingReturn(windowID: a.windowID))
    }

    @Test("The Dock animation and Pause keep a return pending until the window is ready")
    func dockReturnWaitsForRestore() {
        let app = AppState(startServices: false)
        let service = dockService(app)
        let window = makeWindow(503, pid: 7102, app: "Test")
        service.enumerateWindowsProvider = { [window] }
        var returned = 0
        service.onRestoreWindow = { _, _ in returned += 1; return true }
        service.float(window: window, slotIndex: 0)
        app.handleWindowMinimized(windowID: window.windowID, ownerPID: window.ownerPID)
        service.isWindowMinimizedChecker = { _ in true }
        service.returnPendingWindows()
        #expect(service.hasPendingReturn(windowID: window.windowID))
        service.setPaused(true)
        service.isWindowMinimizedChecker = { _ in false }
        service.returnPendingWindows()
        #expect(returned == 0)
        service.setPaused(false)
        service.returnPendingWindows()
        #expect(returned == 1)
    }

    @Test("An explicit placement or a reused ID cancels the old Dock return", arguments: [false, true])
    func staleDockReturn(explicitPlacement: Bool) {
        let app = AppState(startServices: false)
        let service = dockService(app)
        let window = makeWindow(504, pid: 7103, app: "Test")
        let other = makeWindow(504, pid: 7104, app: "Test")
        service.enumerateWindowsProvider = { [explicitPlacement ? window : other] }
        service.onRestoreWindow = { _, _ in Issue.record("Stale Dock return"); return true }
        service.float(window: window, slotIndex: 0)
        app.handleWindowMinimized(windowID: window.windowID, ownerPID: window.ownerPID)
        #expect(service.hasPendingReturn(windowID: window.windowID))
        if explicitPlacement {
            #expect(service.unfloatWithoutRestoring(windowID: window.windowID))
        }
        service.returnPendingWindows()
        #expect(!service.hasPendingReturn(windowID: window.windowID))
    }

    @Test("A busy layout retries a Dock return and respects later explicit placement", arguments: [false, true])
    func dockRestoreDuringLayout(explicitPlacement: Bool) async throws {
        let app = AppState(startServices: false)
        let service = dockService(app)
        let window = makeWindow(505, pid: 7105, app: "Test")
        service.enumerateWindowsProvider = { [window] }
        var returned = 0
        service.onRestoreWindow = { _, _ in returned += 1; return true }
        service.float(window: window, slotIndex: 0)
        app.handleWindowMinimized(windowID: window.windowID, ownerPID: window.ownerPID)
        app.layoutManager.setMode(.applyingLayout)
        app.handleWindowRestored(ownerPID: window.ownerPID)
        try await Task.sleep(for: .milliseconds(420))
        #expect(returned == 0)
        if explicitPlacement {
            #expect(service.unfloatWithoutRestoring(windowID: window.windowID))
        }
        app.layoutManager.setMode(.idle)
        try await Task.sleep(for: .milliseconds(420))
        #expect(returned == (explicitPlacement ? 0 : 1))
        #expect(service.dockObserverPIDs.isEmpty)
    }

    @Test("A terminated app drops its floating and pending windows only")
    func floatingAppTerminates() {
        let app = AppState(startServices: false)
        let service = dockService(app)
        let a = makeWindow(506, pid: 7106, app: "One")
        let b = makeWindow(507, pid: 7106, app: "One")
        let c = makeWindow(508, pid: 7107, app: "Two")
        for window in [a, b, c] { service.float(window: window) }
        app.handleWindowMinimized(windowID: a.windowID, ownerPID: a.ownerPID)
        #expect(service.dockObserverPIDs == [a.ownerPID, c.ownerPID])
        service.forgetTerminatedApp(a.ownerPID)
        #expect(service.getFloatingAndPendingReturnWindowIDs() == [c.windowID])
        #expect(service.dockObserverPIDs == [c.ownerPID])
        #expect(app.axObservers.isEmpty)
    }

    @Test("Pending Dock return is skipped by tryAutoGroupWindow and never displaces a live minimized same-title sibling")
    func pendingReturnSkipsTryAutoGroupAndPreservesMinimizedSameTitleOccupant() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = defaults

        // Same app PID + same non-empty title as minimized slot occupant B!
        let windowA = makeWindow(301, pid: 7001, app: "Safari", title: "Dashboard")
        let windowB = makeWindow(302, pid: 7001, app: "Safari", title: "Dashboard")
        let windowC = makeWindow(303, pid: 7003, app: "Mail", title: "Inbox")

        var existingIDs: Set<CGWindowID> = [301, 302, 303]
        var visibleWindows: [WindowInfo] = [windowA, windowB, windowC]

        let floatingService = FloatingWindowService(
            accessibilityService: appState.accessibilityService,
            windowManager: appState.windowManager,
            screenManager: appState.screenManager,
            observeAppActivation: false
        )
        floatingService.raiseWindowHandler = { _, _ in true }
        floatingService.windowExistsChecker = { existingIDs.contains($0) }
        floatingService.enumerateWindowsProvider = { visibleWindows }
        floatingService.isWindowFullScreenChecker = { _ in false }
        floatingService.isWindowMinimizedChecker = { _ in false }
        appState.floatingWindowService = floatingService
        appState.wireFloatingWindowCallbacks()

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let currentSpaceID = appState.spaceID(for: screen)
        setModeInMemory(.manualAssignment, spaceID: currentSpaceID, screenID: screenID, on: appState)

        appState.layoutManager.setLayout(
            template: PredefinedTemplates.halvesVertical,
            windows: [windowA, windowC],
            forScreenID: screenID,
            spaceID: currentSpaceID
        )

        // Float A, then B (same app, same title) takes slot 0.
        appState.toggleFloating(windowA)
        appState.layoutManager.assignWindow(windowB, to: 0, forScreenID: screenID)

        // A is minimized -> moves into pendingReturns (isFloating == false, hasPendingReturn == true).
        existingIDs.remove(windowA.windowID)
        #expect(floatingService.cleanupClosedWindows())
        #expect(!floatingService.isFloating(windowID: windowA.windowID))
        #expect(appState.hasPendingFloatingReturn(windowID: windowA.windowID))
        #expect(appState.isWindowFloatingOrPendingReturn(windowID: windowA.windowID))

        // A unminimizes while B is still minimized; tryAutoGroupWindow runs BEFORE returnPendingWindows().
        // Ensure layoutManager is .idle so tryAutoGroupWindow actually reaches the pending-return check
        // (and does NOT bail early on `.applyingLayout` from `setLayout`).
        appState.layoutManager.setMode(.idle)
        #expect(appState.layoutManager.canPerform(operation: .idle))

        existingIDs.insert(windowA.windowID)
        visibleWindows = [windowA, windowC]
        var didDefer = false
        appState.tryAutoGroupWindow(
            windowA,
            forScreenID: screenID,
            screensInFocusMode: [],
            onDefer: { didDefer = true }
        )
        #expect(!didDefer)
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[0].windows.map(\.windowID) == [302])

        // Also verify renewed-window policy directly rejects replacing any still-existing minimized window.
        #expect(
            !AppState.canTreatAsRenewedWindow(
                existingWindow: windowB,
                newWindow: windowA,
                hasSameTitleSiblingOnScreen: false,
                existingWindowStillExists: true
            )
        )
        #expect(
            AppState.canTreatAsRenewedWindow(
                existingWindow: windowB,
                newWindow: windowA,
                hasSameTitleSiblingOnScreen: false,
                existingWindowStillExists: false
            )
        )

        // Now returnPendingWindows() runs -> A joins slot 0 alongside B without overwriting B!
        floatingService.returnPendingWindows()
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[0].windows.map(\.windowID) == [301, 302])
        #expect(appState.layoutManager.state(forScreenID: screenID).slots[1].windows.map(\.windowID) == [303])
    }

    // MARK: - #16 Floating Window Exclusion, Explicit Overlay Return & AX Rollback

    @Test("Central Manual candidate filter excludes floating and pending-return windows while preserving order")
    func manualCandidateFilterExcludesFloatingAndPendingReturnWindows() {
        let w1 = makeWindow(1, pid: 10, app: "Safari")
        let w2Floating = makeWindow(2, pid: 20, app: "Notes")
        let w3 = makeWindow(3, pid: 30, app: "Mail")
        let w4 = makeWindow(4, pid: 40, app: "Terminal")

        let candidates = AppState.manualCandidateWindows(
            [w1, w2Floating, w3, w4],
            floatingWindowIDs: [w2Floating.windowID],
            prioritizedWindows: [w3, w2Floating, w1]
        )

        #expect(candidates.map(\.windowID) == [3, 1, 4])

        // Verify AppState.excludingFloatingWindows also excludes windows waiting in pendingReturns
        let appState = AppState(startServices: false)
        let floatingService = FloatingWindowService(
            accessibilityService: appState.accessibilityService,
            windowManager: appState.windowManager,
            screenManager: appState.screenManager,
            observeAppActivation: false
        )
        floatingService.raiseWindowHandler = { _, _ in true }
        floatingService.windowExistsChecker = { _ in false }
        appState.floatingWindowService = floatingService

        floatingService.float(window: w2Floating, slotIndex: 0, wasGrouped: false, screenID: "screen-1")
        _ = floatingService.cleanupClosedWindows()
        #expect(appState.hasPendingFloatingReturn(windowID: w2Floating.windowID))
        #expect(appState.excludingFloatingWindows([w1, w2Floating, w3]).map(\.windowID) == [1, 3])
    }

    @Test("Manual overlay explicitly unfloats picked floating windows, spares unselected floating windows, and rolls back failed AX moves")
    func manualOverlayExplicitUnfloatMinimizeOthersAndAXFailureRollback() {
        let template = PredefinedTemplates.halvesVertical
        let normal1 = makeWindow(11, pid: 100, app: "Safari")
        let pickedFloating = makeWindow(12, pid: 200, app: "Notes")
        let unselectedFloating = makeWindow(13, pid: 300, app: "Calculator")
        let unselectedNormal = makeWindow(14, pid: 400, app: "Mail")

        var selection = OverlayZoneSelection()
        // Pick floating window into zone 0 and normal window into zone 1
        selection.toggle(pickedFloating, zoneCount: template.zones.count, autoGroupSameApp: true)
        selection.toggle(normal1, zoneCount: template.zones.count, autoGroupSameApp: true)

        let floatingIDs: Set<CGWindowID> = [pickedFloating.windowID, unselectedFloating.windowID]
        let plan = OverlayApplyPlan.build(
            selection: selection,
            template: template,
            screenWindows: [normal1, pickedFloating, unselectedFloating, unselectedNormal],
            minimizeOthers: true,
            floatingWindowIDs: floatingIDs
        )

        #expect(plan.allWindowIDs == [12, 11])
        #expect(plan.windowsToUnfloat.map(\.windowID) == [12])
        // Unselected normal window is minimized; unselected floating window is NOT minimized.
        #expect(plan.windowsToMinimize.map(\.windowID) == [14])

        // If AX positioning fails for pickedFloating (12) but succeeds for normal1 (11):
        // - pickedFloating is dropped from committed slots & windowsToUnfloat (keeps floating state!)
        // - normal1 keeps its exact zoneIndex == 1 (does NOT shift into zone 0!)
        let committed = plan.committing(
            positionedWindowIDs: [normal1.windowID],
            protectedFloatingIDs: floatingIDs
        )
        #expect(committed.windowsToUnfloat.isEmpty)
        #expect(committed.slots.count == 1)
        #expect(committed.slots[0].zoneIndex == 1)
        #expect(committed.slots[0].windows.map(\.windowID) == [11])
        #expect(committed.allWindowIDs == [11])
        // Unselected floating window remains protected from Minimize Others
        #expect(committed.windowsToMinimize.map(\.windowID) == [14])

        // If AX positioning fails for a pending-return window (protectedFloatingIDs includes it) while
        // normal1 succeeds, the pending-return window is also dropped so its pending return is preserved.
        let pendingReturnPlan = OverlayApplyPlan.build(
            selection: selection,
            template: template,
            screenWindows: [normal1, pickedFloating, unselectedFloating, unselectedNormal],
            minimizeOthers: true,
            floatingWindowIDs: [unselectedFloating.windowID]
        )
        let committedPendingFail = pendingReturnPlan.committing(
            positionedWindowIDs: [normal1.windowID],
            protectedFloatingIDs: [pickedFloating.windowID, unselectedFloating.windowID]
        )
        #expect(committedPendingFail.slots.count == 1)
        #expect(committedPendingFail.slots[0].zoneIndex == 1)
        #expect(committedPendingFail.allWindowIDs == [11])

        // If AX positioning fails for EVERY selected window (mixed normal + floating), commit plan is
        // completely empty (including windowsToMinimize) so existing layout and windows stay untouched.
        let committedNone = plan.committing(
            positionedWindowIDs: [],
            protectedFloatingIDs: floatingIDs
        )
        #expect(committedNone.slots.isEmpty)
        #expect(committedNone.allWindows.isEmpty)
        #expect(committedNone.windowsToUnfloat.isEmpty)
        #expect(committedNone.windowsToMinimize.isEmpty)

        // If AX positioning succeeds for both, both commit at their exact zone indices
        let committedBoth = plan.committing(
            positionedWindowIDs: [pickedFloating.windowID, normal1.windowID],
            protectedFloatingIDs: floatingIDs
        )
        #expect(committedBoth.windowsToUnfloat.map(\.windowID) == [12])
        #expect(committedBoth.slots.map(\.zoneIndex) == [0, 1])
    }

    @Test("unfloatWithoutRestoring returns true for both floating and pending-return windows and cancels delayed returnPendingWindows")
    func unfloatWithoutRestoringClearsFloatingAndPendingReturns() {
        let appState = AppState(startServices: false)
        let floatingService = FloatingWindowService(
            accessibilityService: appState.accessibilityService,
            windowManager: appState.windowManager,
            screenManager: appState.screenManager,
            observeAppActivation: false
        )
        floatingService.raiseWindowHandler = { _, _ in true }

        var restoreWindowCalled = false
        var restoreFrameCalled = false
        var stateChangingIDs: [CGWindowID] = []

        floatingService.onFloatStateChanging = { stateChangingIDs.append($0) }
        floatingService.onRestoreWindow = { _, _ in
            restoreWindowCalled = true
            return true
        }
        floatingService.restoreFrameHandler = { _, _ in
            restoreFrameCalled = true
        }
        appState.floatingWindowService = floatingService

        let win = makeWindow(401, pid: 8001, app: "Notes")
        floatingService.float(
            window: win,
            slotIndex: 0,
            wasGrouped: false,
            screenID: "screen-1",
            spaceID: "space-1",
            templateID: PredefinedTemplates.halvesVertical.id
        )
        #expect(appState.isWindowFloating(windowID: 401))

        let didUnfloat = appState.unfloatWindowWithoutRestoring(401)
        #expect(didUnfloat)
        #expect(!appState.isWindowFloating(windowID: 401))
        #expect(!restoreWindowCalled)
        #expect(!restoreFrameCalled)
        #expect(stateChangingIDs == [401, 401])

        // When window is ONLY in pendingReturns (after Dock minimize), explicit placement via
        // unfloatWindowWithoutRestoring must ALSO return true and cancel returnPendingWindows().
        floatingService.float(window: win, slotIndex: 0, wasGrouped: false, screenID: "screen-1")
        floatingService.windowExistsChecker = { _ in false }
        #expect(floatingService.cleanupClosedWindows())
        #expect(!appState.isWindowFloating(windowID: 401))
        #expect(appState.hasPendingFloatingReturn(windowID: 401))

        floatingService.enumerateWindowsProvider = { [win] }
        floatingService.isWindowFullScreenChecker = { _ in false }
        floatingService.isWindowMinimizedChecker = { _ in false }

        let clearedPending = appState.unfloatWindowWithoutRestoring(401)
        #expect(clearedPending)
        #expect(!appState.hasPendingFloatingReturn(windowID: 401))

        floatingService.returnPendingWindows()
        #expect(!restoreWindowCalled)
        #expect(!restoreFrameCalled)
    }

    @Test("AutoTilingService.syncKnownWindow syncs explicitly placed windows and avoids false new-window redirects")
    func autoTilingSyncKnownWindowUpdatesTargetScreenAndClearsOtherScreens() {
        var known: [String: Set<CGWindowID>] = [
            "screen-1": [100],
            "screen-2": [200, 901]
        ]
        let active: Set<String> = ["screen-1", "screen-2"]

        // After explicit placement onto screen-1, 901 is known on screen-1 and removed from screen-2
        AutoTilingService.syncKnownWindow(&known, windowID: 901, onScreenID: "screen-1", activeScreens: active)
        #expect(known["screen-1"] == [100, 901])
        #expect(known["screen-2"] == [200])

        // Moving onto an inactive (non-Auto-Tiling) screen removes it from Auto Tiling screens without adding an inactive key
        AutoTilingService.syncKnownWindow(&known, windowID: 901, onScreenID: "screen-3", activeScreens: active)
        #expect(known["screen-1"] == [100])
        #expect(known["screen-3"] == nil)
    }

    @Test("Manual saved-layout restore paths exclude floating windows even when frames match saved slots")
    func restoreManualLayoutPathsExcludeFloatingWindows() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appState = AppState(startServices: false)
        appState.layoutManager.storageDefaults = defaults
        let floatingService = FloatingWindowService(
            accessibilityService: appState.accessibilityService,
            windowManager: appState.windowManager,
            screenManager: appState.screenManager,
            observeAppActivation: false
        )
        floatingService.raiseWindowHandler = { _, _ in true }
        appState.floatingWindowService = floatingService

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let currentSpaceID = appState.spaceID(for: screen)

        let leftFrame = CGRect(x: 0, y: 25, width: 700, height: 850)
        let rightFrame = CGRect(x: 700, y: 25, width: 700, height: 850)
        let wA = makeWindow(501, pid: 9001, app: "Safari", frame: leftFrame)
        let wB = makeWindow(502, pid: 9002, app: "Notes", frame: rightFrame)

        appState.layoutManager.setLayout(
            template: PredefinedTemplates.halvesVertical,
            windows: [wA, wB],
            forScreenID: screenID,
            spaceID: currentSpaceID
        )
        appState.layoutManager.updateSlotFrame(0, frame: leftFrame, forScreenID: screenID)
        appState.layoutManager.updateSlotFrame(1, frame: rightFrame, forScreenID: screenID)
        appState.layoutManager.saveLayoutInfo(forSpaceID: currentSpaceID, screenID: screenID)

        // Float wA and clear active layout, then restore from saved layout passing BOTH wA and wB
        floatingService.float(window: wA, slotIndex: 0, wasGrouped: false, screenID: screenID)
        appState.layoutManager.clearLayout(forScreenID: screenID)

        let restored = appState.restoreManualLayoutState(
            spaceID: currentSpaceID,
            screenID: screenID,
            screen: screen,
            windowsOnScreen: [wA, wB]
        )
        #expect(restored)
        let managedIDs = appState.layoutManager.state(forScreenID: screenID).managedWindowIDs
        #expect(!managedIDs.contains(wA.windowID))
        #expect(managedIDs.contains(wB.windowID))
    }

    @Test("Workspace opening excludes floating windows during initial match, polling, and post-launch settle")
    func workspaceOpenExcludesFloatingWindows() {
        let workspace = Workspace(
            name: "Dev",
            screens: [
                Workspace.Screen(
                    screenID: "screen-1",
                    displayUUID: "display-1",
                    displayName: "Main",
                    templateID: PredefinedTemplates.halvesVertical.id,
                    slots: [
                        Workspace.Slot(
                            frame: CGRect(x: 0, y: 0, width: 0.5, height: 1),
                            apps: [Workspace.App(bundleID: "com.test.safari", name: "Safari")]
                        ),
                        Workspace.Slot(
                            frame: CGRect(x: 0.5, y: 0, width: 0.5, height: 1),
                            apps: [Workspace.App(bundleID: "com.test.notes", name: "Notes")]
                        )
                    ]
                )
            ]
        )
        let target = WorkspaceOpenTarget(
            screenID: "screen-1",
            displayID: "display-1",
            spaceID: "space-1",
            expectsManualMode: true,
            expectedMode: .manualAssignment
        )

        let floatingSafari = makeWindow(601, pid: 1001, app: "Safari")
        let normalNotes = makeWindow(602, pid: 1002, app: "Notes")
        var floatingIDs: Set<CGWindowID> = [floatingSafari.windowID]
        var placedIDs: [CGWindowID] = []
        var settledIDs: [CGWindowID] = []
        var scheduled: [@MainActor () -> Void] = []
        var pending: PendingWorkspaceOpen?
        var generation: UInt64 = 1

        let env = WorkspaceOpenEnvironment(
            currentGeneration: { generation },
            bumpGeneration: { generation &+= 1 },
            getPending: { pending },
            setPending: { pending = $0 },
            allocateNavigationHandle: { SpaceBarNavigationHandle(id: 1) },
            getNavigationHandle: { nil },
            setNavigationHandle: { _ in },
            cancelDesktopNavigation: { _ in },
            isPaused: { false },
            isUserSessionActive: { true },
            syncSpaces: { .unchanged },
            liveScreens: {
                [WorkspaceOpenGuard.LiveScreenState(
                    screenID: "screen-1",
                    displayID: "display-1",
                    spaceID: "space-1",
                    mode: .manualAssignment,
                    activeTemplateID: PredefinedTemplates.halvesVertical.id
                )]
            },
            switchDisplayToDesktop: { _, _, _, completion in completion(.completed(spaceKey: "space-1")) },
            setModeToManual: { _ in true },
            enumerateWindows: { [floatingSafari, normalNotes] },
            isWindowFloating: { floatingIDs.contains($0) },
            screenIDForWindow: { _ in "screen-1" },
            appKeyForWindow: { $0.bundleIdentifier ?? $0.ownerName },
            launchMissingApps: { _, _, _ in ["com.test.notes"] },
            placeWorkspace: { _, _, matched in
                let all = matched.joined().joined()
                placedIDs = all.map(\.windowID)
                return all.map { ($0, $0.frame, "screen-1") }
            },
            recordSessionWindowIDs: { _, _ in },
            reapplyWindowFrame: { window, _ in settledIDs.append(window.windowID) },
            schedule: { _, action in scheduled.append(action) },
            now: { Date() }
        )

        WorkspaceOpenCoordinator.run(
            workspace: workspace,
            parts: workspace.screens,
            initialTargets: [target],
            separatelyOn: [],
            generation: generation,
            env: env
        )

        // Run placeWhenReady
        #expect(scheduled.count == 1)
        scheduled.removeFirst()()
        #expect(placedIDs == [normalNotes.windowID])

        // Float normalNotes BEFORE the 1.0s settle pass fires -> settle must skip it!
        floatingIDs.insert(normalNotes.windowID)
        #expect(scheduled.count == 1)
        scheduled.removeFirst()()
        #expect(settledIDs.isEmpty)
    }

    // MARK: - E1 Silent Background Raising Without Focus Stealing

    @Test("Background raise on app activation uses silent kAXRaiseAction (activateApp=false) and preserves z-order")
    func backgroundRaiseUsesSilentRaiseWithoutActivatingApps() {
        let appState = AppState(startServices: false)
        let floatingService = FloatingWindowService(
            accessibilityService: appState.accessibilityService,
            windowManager: appState.windowManager,
            screenManager: appState.screenManager,
            observeAppActivation: false
        )

        let float1 = makeWindow(701, pid: 11001, app: "Notes")
        let float2 = makeWindow(702, pid: 11002, app: "Calculator")
        let otherAppWindow = makeWindow(703, pid: 11003, app: "Safari")

        // On-screen front-to-back order: active Safari, then float1 in front of float2
        floatingService.enumerateWindowsProvider = { [otherAppWindow, float1, float2] }

        var raiseCalls: [(windowID: CGWindowID, activateApp: Bool)] = []
        floatingService.raiseWindowHandler = { window, activateApp in
            raiseCalls.append((window.windowID, activateApp))
            return true
        }

        // Explicit user float calls raise with activateApp=true
        floatingService.float(window: float1)
        floatingService.float(window: float2)
        #expect(raiseCalls.count == 2)
        #expect(raiseCalls[0].windowID == 701 && raiseCalls[0].activateApp == true)
        #expect(raiseCalls[1].windowID == 702 && raiseCalls[1].activateApp == true)
        raiseCalls.removeAll()

        // Activating an unrelated app (Safari, PID 11003) raises both floating windows SILENTLY
        // (activateApp == false) in back-to-front order [702, 701] so float1 stays above float2.
        floatingService.handleApplicationActivated(pid: 11003)
        #expect(raiseCalls.count == 2)
        #expect(raiseCalls[0].windowID == 702 && raiseCalls[0].activateApp == false)
        #expect(raiseCalls[1].windowID == 701 && raiseCalls[1].activateApp == false)
        raiseCalls.removeAll()

        // Activating an app that owns one of the floating windows does not re-raise floating windows
        floatingService.handleApplicationActivated(pid: 11001)
        #expect(raiseCalls.isEmpty)

        // Activating Rapto's own PID does not raise floating windows over Rapto's Settings/dialogs
        floatingService.handleApplicationActivated(pid: ProcessInfo.processInfo.processIdentifier)
        #expect(raiseCalls.isEmpty)
    }

    @Test("AccessibilityService.raiseWindowSilently honors XCTest window-control isolation")
    func raiseWindowSilentlyBlockedUnderXCTest() {
        let accessibility = AccessibilityService(configureSystemTimeout: false)
        let dummy = makeWindow(801, pid: 99999, app: "Dummy")
        #expect(!accessibility.allowsWindowControl)
        #expect(!accessibility.raiseWindowSilently(dummy))
    }
}
