import CoreGraphics
import Foundation
import Testing
@testable import Rapto

@MainActor
@Suite("Auto-tiling operation mode")
struct AutoTilingModeTests {
    @Test("Redistributing for a display that is gone leaves the layout idle")
    func missingScreenKeepsIdle() {
        let screenManager = ScreenManager()
        let layoutManager = WindowLayoutManager(screenManager: screenManager)
        let service = AutoTilingService(
            accessibilityService: AccessibilityService(),
            screenManager: screenManager,
            windowManager: WindowManager(),
            layoutManager: layoutManager
        )
        let missingScreenID = "display-missing-test"
        service.startDynamic(forScreenID: missingScreenID, skipInitialRedistribute: true)
        defer { service.stop() }

        service.redistributeWindows(forScreenID: missingScreenID)
        #expect(layoutManager.operationMode == .idle)
        #expect(layoutManager.canPerform(operation: .redistributing))
    }

    @Test("Two quick Space changes: only the second one ends the pause")
    func overlappingSpaceChanges() async throws {
        let screenManager = ScreenManager()
        let service = AutoTilingService(
            accessibilityService: AccessibilityService(),
            screenManager: screenManager,
            windowManager: WindowManager(),
            layoutManager: WindowLayoutManager(screenManager: screenManager)
        )
        // Wide margins: with 100 ms ones the sleeps overran on a busy machine and the test failed
        service.pauseUntilSpaceSettles(nanoseconds: 1_000_000_000)
        try await Task.sleep(nanoseconds: 600_000_000)
        service.pauseUntilSpaceSettles(nanoseconds: 1_000_000_000)

        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(service.isPausedForSpaceChange)

        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(!service.isPausedForSpaceChange)
    }

    @Test("After a Space change, a window outside the screen's layout stays new, so it gets tiled")
    func windowOutsideLayoutStaysNew() {
        let onScreen: Set<CGWindowID> = [1, 2, 3, 4]
        #expect(AutoTilingService.knownWindowIDs(onScreen: onScreen, laidOut: [1, 2, 3]) == [1, 2, 3])
        #expect(AutoTilingService.knownWindowIDs(onScreen: onScreen, laidOut: [1, 2, 3, 4, 9]) == onScreen)
    }

    @Test("A screen without a layout yet keeps all its windows as known")
    func screenWithoutLayoutKnowsAll() {
        let onScreen: Set<CGWindowID> = [5, 6]
        #expect(AutoTilingService.knownWindowIDs(onScreen: onScreen, laidOut: nil) == onScreen)
    }

    @Test("Waking unresponsive window from saved Auto-tiling layout is preserved instead of collapsing slots")
    func unresponsiveSavedLayoutWindowIsPreserved() {
        let saved = SavedLayoutInfo(
            templateID: UUID(),
            slots: [
                SavedLayoutInfo.SavedSlotInfo(
                    slotID: UUID(), index: 0, ownerName: "Simplenote",
                    bundleIdentifier: "com.automattic.SimplenoteMac",
                    frame: CGRect(x: 8, y: 34, width: 1342, height: 753),
                    groupBundleIDs: nil, groupPIDs: [41401]
                ),
                SavedLayoutInfo.SavedSlotInfo(
                    slotID: UUID(), index: 1, ownerName: "Maps",
                    bundleIdentifier: "com.apple.Maps",
                    frame: CGRect(x: 9, y: 805, width: 1341, height: 782),
                    groupBundleIDs: nil, groupPIDs: [67214]
                ),
                SavedLayoutInfo.SavedSlotInfo(
                    slotID: UUID(), index: 2, ownerName: "Dia",
                    bundleIdentifier: "company.thebrowser.dia",
                    frame: CGRect(x: 1374, y: 34, width: 2461, height: 1544),
                    groupBundleIDs: nil, groupPIDs: [60288]
                )
            ]
        )
        let mapsWindow = WindowInfo(
            windowID: 6104,
            ownerPID: 67214,
            title: "Maps",
            ownerName: "Maps",
            bundleIdentifier: "com.apple.Maps",
            frame: CGRect(x: 9, y: 805, width: 1341, height: 782)
        )
        // Maps waking from App Nap (not responding yet) matches saved layout -> preserved
        #expect(AutoTilingService.shouldPreserveUnresponsiveWindow(
            mapsWindow,
            isResponding: false,
            knownWindowIDs: [],
            savedLayout: saved
        ))
        // Once Maps answers again, normal AX classification/accessibility checks apply
        #expect(!AutoTilingService.shouldPreserveUnresponsiveWindow(
            mapsWindow,
            isResponding: true,
            knownWindowIDs: [6104],
            savedLayout: saved
        ))
        // Already-tiled window stays preserved even without a saved layout
        #expect(AutoTilingService.shouldPreserveUnresponsiveWindow(
            mapsWindow,
            isResponding: false,
            knownWindowIDs: [6104],
            savedLayout: nil
        ))
        // Unrelated unresponsive app not in known or saved layout is NOT preserved
        let stranger = WindowInfo(
            windowID: 9999,
            ownerPID: 99999,
            title: "Other",
            ownerName: "Other",
            bundleIdentifier: "com.example.other",
            frame: CGRect(x: 100, y: 100, width: 800, height: 600)
        )
        #expect(!AutoTilingService.shouldPreserveUnresponsiveWindow(
            stranger,
            isResponding: false,
            knownWindowIDs: [6104],
            savedLayout: saved
        ))
        // Small dialog from an unresponsive app is never preserved
        let smallDialog = WindowInfo(
            windowID: 6105,
            ownerPID: 67214,
            title: "Alert",
            ownerName: "Maps",
            bundleIdentifier: "com.apple.Maps",
            frame: CGRect(x: 500, y: 400, width: 240, height: 180)
        )
        #expect(!AutoTilingService.shouldPreserveUnresponsiveWindow(
            smallDialog,
            isResponding: false,
            knownWindowIDs: [6105],
            savedLayout: saved
        ))
    }

    @Test("Delayed Auto-tiling redistribution aborts if the desktop changed, mode is not Auto-tiling, or a Desktops Bar move is in flight")
    func delayedAutoTilingRedistributeGuards() {
        #expect(AppState.shouldRunDelayedAutoTilingRedistribute(
            capturedSpaceID: "space-4",
            currentSpaceID: "space-4",
            currentMode: .autoTiling,
            isAutoTilingActive: true,
            isDrivingMouse: false,
            isPaused: false
        ))

        // Desktop switched during the 0.6 s delay (e.g. Auto-tiling space 4 -> Drag to Snap space 5)
        #expect(!AppState.shouldRunDelayedAutoTilingRedistribute(
            capturedSpaceID: "space-4",
            currentSpaceID: "space-5",
            currentMode: .dragSnap,
            isAutoTilingActive: true,
            isDrivingMouse: false,
            isPaused: false
        ))

        // Even another Auto-tiling desktop must not inherit space 4's delayed redistribution
        #expect(!AppState.shouldRunDelayedAutoTilingRedistribute(
            capturedSpaceID: "space-4",
            currentSpaceID: "space-6",
            currentMode: .autoTiling,
            isAutoTilingActive: true,
            isDrivingMouse: false,
            isPaused: false
        ))

        // Desktops Bar move in flight while activeSpaceDidChangeNotification has not caught up yet
        #expect(!AppState.shouldRunDelayedAutoTilingRedistribute(
            capturedSpaceID: "space-4",
            currentSpaceID: "space-4",
            currentMode: .autoTiling,
            isAutoTilingActive: true,
            isDrivingMouse: true,
            isPaused: false
        ))

        // Mode switched away, Auto-tiling stopped, or Rapto paused
        #expect(!AppState.shouldRunDelayedAutoTilingRedistribute(
            capturedSpaceID: "space-4",
            currentSpaceID: "space-4",
            currentMode: .manualAssignment,
            isAutoTilingActive: true,
            isDrivingMouse: false,
            isPaused: false
        ))
        #expect(!AppState.shouldRunDelayedAutoTilingRedistribute(
            capturedSpaceID: "space-4",
            currentSpaceID: "space-4",
            currentMode: .autoTiling,
            isAutoTilingActive: false,
            isDrivingMouse: false,
            isPaused: false
        ))
        #expect(!AppState.shouldRunDelayedAutoTilingRedistribute(
            capturedSpaceID: "space-4",
            currentSpaceID: "space-4",
            currentMode: .autoTiling,
            isAutoTilingActive: true,
            isDrivingMouse: false,
            isPaused: true
        ))
    }

    @Test("SnapBackService.reapplyLayout does not overwrite custom slot proportions on excluded screens")
    func snapBackReapplyDoesNotClobberExcludedAutoTilingScreen() throws {
        let screenManager = ScreenManager(startMonitoring: false)
        screenManager.windowGap = 4
        screenManager.screenEdgeGap = 4
        let screens = screenManager.allScreens()
        let primaryScreen = try #require(screens.first)
        let primaryID = screenManager.identifier(for: primaryScreen)
        let autoScreenID = primaryID
        let manualScreenID = "manual-other-screen"

        let layoutManager = WindowLayoutManager(screenManager: screenManager)
        let template = PredefinedTemplates.halvesVertical
        let customSlot0 = CGRect(x: 4, y: 40, width: 644, height: 900)
        let customSlot1 = CGRect(x: 652, y: 40, width: 344, height: 900)
        let slots = [
            Slot(id: template.zones[0].id, index: 0, frame: customSlot0, windows: []),
            Slot(id: template.zones[1].id, index: 1, frame: customSlot1, windows: [])
        ]
        layoutManager.setLayoutWithSlots(template: template, slots: slots, forScreenID: autoScreenID)
        layoutManager.setLayoutWithSlots(template: template, slots: slots, forScreenID: manualScreenID)

        let snapBack = SnapBackService(
            accessibilityService: AccessibilityService(configureSystemTimeout: false),
            screenManager: screenManager,
            windowManager: WindowManager(),
            layoutManager: layoutManager
        )

        screenManager.windowGap = 12
        snapBack.reapplyLayout(forScreenIDs: [manualScreenID])

        let autoSlotsAfter = layoutManager.state(forScreenID: autoScreenID).slots
        #expect(autoSlotsAfter.count == 2)
        #expect(autoSlotsAfter[0].frame == customSlot0)
        #expect(autoSlotsAfter[1].frame == customSlot1)
    }

    @Test("ScreenManager.rescale updates window and screen edge gaps while preserving custom resized proportions")
    func screenManagerRescaleUpdatesGapsWhilePreservingCustomProportions() {
        let screenManager = ScreenManager(startMonitoring: false)
        let visible = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let oldGaps = ScreenManager.GapSettings(windowGap: 4, screenEdgeGap: 4)
        // Custom 65% / 35% split with 4px inner gap and 4px edge gap:
        // Left:  minX = 4,   maxX = 650 - 2 = 648 (width 644), minY = 4, maxY = 796 (height 792)
        // Right: minX = 652, maxX = 996           (width 344), minY = 4, maxY = 796 (height 792)
        let leftOld = CGRect(x: 4, y: 4, width: 644, height: 792)
        let rightOld = CGRect(x: 652, y: 4, width: 344, height: 792)

        // Increase inner window gap from 4 -> 12 while keeping edge gap at 4
        let innerGapOnly = ScreenManager.GapSettings(windowGap: 12, screenEdgeGap: 4)
        let leftInner = screenManager.rescale(leftOld, from: visible, to: visible, fromGaps: oldGaps, toGaps: innerGapOnly)
        let rightInner = screenManager.rescale(rightOld, from: visible, to: visible, fromGaps: oldGaps, toGaps: innerGapOnly)
        #expect(abs(leftInner.minX - 4) < 0.01)
        #expect(abs(leftInner.maxX - 644) < 0.01)
        #expect(abs(rightInner.minX - 656) < 0.01)
        #expect(abs(rightInner.maxX - 996) < 0.01)
        #expect(abs((rightInner.minX - leftInner.maxX) - 12) < 0.01)
        // Divider midpoint stays at 650 (65%)
        #expect(abs(((leftInner.maxX + rightInner.minX) / 2) - 650) < 0.01)

        // Now also increase screen edge gap from 4 -> 20
        let bothGaps = ScreenManager.GapSettings(windowGap: 12, screenEdgeGap: 20)
        let leftBoth = screenManager.rescale(leftInner, from: visible, to: visible, fromGaps: innerGapOnly, toGaps: bothGaps)
        let rightBoth = screenManager.rescale(rightInner, from: visible, to: visible, fromGaps: innerGapOnly, toGaps: bothGaps)
        #expect(abs(leftBoth.minX - 20) < 0.01)
        #expect(abs(leftBoth.minY - 20) < 0.01)
        #expect(abs(leftBoth.maxY - 780) < 0.01)
        #expect(abs(rightBoth.maxX - 980) < 0.01)
        #expect(abs((rightBoth.minX - leftBoth.maxX) - 12) < 0.01)
        #expect(abs(((leftBoth.maxX + rightBoth.minX) / 2) - 650) < 0.01)

        // Non-border floating zone (Center Focus: x=0.15, w=0.70, y=0, h=1) matches calculateAbsoluteFrame
        screenManager.windowGap = 4
        screenManager.screenEdgeGap = 4
        let centerOld = screenManager.calculateAbsoluteFrame(
            relativeFrame: CGRect(x: 0.15, y: 0, width: 0.70, height: 1),
            in: visible
        )
        screenManager.windowGap = 12
        screenManager.screenEdgeGap = 20
        let centerExpected = screenManager.calculateAbsoluteFrame(
            relativeFrame: CGRect(x: 0.15, y: 0, width: 0.70, height: 1),
            in: visible
        )
        let centerRescaled = screenManager.rescale(centerOld, from: visible, to: visible, fromGaps: oldGaps, toGaps: bothGaps)
        #expect(abs(centerRescaled.minX - centerExpected.minX) < 0.01)
        #expect(abs(centerRescaled.maxX - centerExpected.maxX) < 0.01)
        #expect(abs(centerRescaled.minY - centerExpected.minY) < 0.01)
        #expect(abs(centerRescaled.maxY - centerExpected.maxY) < 0.01)
    }

    @Test("AutoTilingService.slotFrames recalculates gaps on the same layout without losing custom proportions")
    func autoTilingSlotFramesUpdateForWindowAndEdgeGaps() throws {
        let screenManager = ScreenManager(startMonitoring: false)
        screenManager.windowGap = 4
        screenManager.screenEdgeGap = 4
        let screen = try #require(screenManager.allScreens().first)
        let screenID = screenManager.identifier(for: screen)
        let visible = screenManager.visibleCGFrame(for: screen)

        let layoutManager = WindowLayoutManager(screenManager: screenManager)
        let service = AutoTilingService(
            accessibilityService: AccessibilityService(configureSystemTimeout: false),
            screenManager: screenManager,
            windowManager: WindowManager(),
            layoutManager: layoutManager
        )

        let template = PredefinedTemplates.halvesVertical
        let sortedZones = template.zones.sorted { $0.fillOrder < $1.fillOrder }
        let dividerX = visible.minX + visible.width * 0.65
        let customLeft = CGRect(
            x: visible.minX + 4,
            y: visible.minY + 4,
            width: (dividerX - 2) - (visible.minX + 4),
            height: visible.height - 8
        )
        let customRight = CGRect(
            x: dividerX + 2,
            y: visible.minY + 4,
            width: (visible.maxX - 4) - (dividerX + 2),
            height: visible.height - 8
        )
        let w1 = WindowInfo(windowID: 101, ownerPID: 10, title: "A", ownerName: "AppA", bundleIdentifier: "com.test.a", frame: customLeft)
        let w2 = WindowInfo(windowID: 102, ownerPID: 11, title: "B", ownerName: "AppB", bundleIdentifier: "com.test.b", frame: customRight)
        layoutManager.setLayoutWithSlots(
            template: template,
            slots: [
                Slot(id: sortedZones[0].id, index: 0, frame: customLeft, windows: [w1]),
                Slot(id: sortedZones[1].id, index: 1, frame: customRight, windows: [w2])
            ],
            forScreenID: screenID
        )
        service.startDynamic(forScreenID: screenID, skipInitialRedistribute: true)
        defer { service.stop() }

        // Change inner window gap from 4 -> 12
        screenManager.windowGap = 12
        let updatedInner = service.slotFrames(
            for: template,
            sortedZones: sortedZones,
            windowCount: 2,
            on: screen,
            screenID: screenID
        )
        #expect(updatedInner.count == 2)
        #expect(abs((updatedInner[1].minX - updatedInner[0].maxX) - 12) < 0.01)
        #expect(abs((updatedInner[0].minX - visible.minX) - 4) < 0.01)
        #expect(abs(((updatedInner[0].maxX + updatedInner[1].minX) / 2) - dividerX) < 0.01)

        // Also change screen edge gap from 4 -> 20
        screenManager.screenEdgeGap = 20
        let updatedBoth = service.slotFrames(
            for: template,
            sortedZones: sortedZones,
            windowCount: 2,
            on: screen,
            screenID: screenID
        )
        #expect(updatedBoth.count == 2)
        #expect(abs((updatedBoth[1].minX - updatedBoth[0].maxX) - 12) < 0.01)
        #expect(abs((updatedBoth[0].minX - visible.minX) - 20) < 0.01)
        #expect(abs((visible.maxX - updatedBoth[1].maxX) - 20) < 0.01)
        #expect(abs((updatedBoth[0].minY - visible.minY) - 20) < 0.01)
        #expect(abs(((updatedBoth[0].maxX + updatedBoth[1].minX) / 2) - dividerX) < 0.01)
    }

    @Test("AutoTilingService.selectTemplate enforces maxWindows limit across window count transitions and per-screen caps")
    func autoTilingSelectTemplateEnforcesMaxWindows() {
        let screenManager = ScreenManager(startMonitoring: false)
        let service = AutoTilingService(
            accessibilityService: AccessibilityService(configureSystemTimeout: false),
            screenManager: screenManager,
            windowManager: WindowManager(),
            layoutManager: WindowLayoutManager(screenManager: screenManager)
        )
        service.allTemplates = PredefinedTemplates.all

        // Limit = 2: transitions 4 -> 3 -> 2 -> 3 all stay on the 2-window layout (Halves Vertical)
        var prefs = AutoTilingPreferences.default
        prefs.maxWindows = 2
        service.preferences = prefs

        #expect(service.selectTemplate(for: 4)?.id == PredefinedTemplates.halvesVertical.id)
        #expect(service.selectTemplate(for: 3)?.id == PredefinedTemplates.halvesVertical.id)
        #expect(service.selectTemplate(for: 2)?.id == PredefinedTemplates.halvesVertical.id)
        #expect(service.selectTemplate(for: 1)?.id == PredefinedTemplates.centerFocus.id)
        #expect(service.selectTemplate(for: 0) == nil)

        // Default limit = 4: 6 -> 5 -> 4 stays on Quarters (4 slots), 3 drops to 1+2 Left
        prefs.maxWindows = 4
        service.preferences = prefs
        #expect(service.selectTemplate(for: 6)?.id == PredefinedTemplates.quarters.id)
        #expect(service.selectTemplate(for: 5)?.id == PredefinedTemplates.quarters.id)
        #expect(service.selectTemplate(for: 4)?.id == PredefinedTemplates.quarters.id)
        #expect(service.selectTemplate(for: 3)?.id == PredefinedTemplates.onePlusTwoLeft.id)

        // Per-screen override beats global maxWindows
        prefs.maxWindows = 6
        service.preferences = prefs
        service.getMaxWindowsForScreen = { screenID in
            screenID == "screen-small" ? 2 : 4
        }
        #expect(service.selectTemplate(for: 5, forScreenID: "screen-small")?.id == PredefinedTemplates.halvesVertical.id)
        #expect(service.selectTemplate(for: 5, forScreenID: "screen-wide")?.id == PredefinedTemplates.quarters.id)
    }

    @Test("Deleting a custom layout clears Auto Tiling and default references and falls back to the built-in layout for that count")
    func deletedCustomTemplateCleansReferencesAndFallsBack() {
        let customTwo = GridTemplate(
            id: UUID(),
            name: "Custom 2-Up",
            icon: "square.grid.2x2",
            zones: [
                Zone(relativeFrame: CGRect(x: 0, y: 0, width: 0.6, height: 1), fillOrder: 0),
                Zone(relativeFrame: CGRect(x: 0.6, y: 0, width: 0.4, height: 1), fillOrder: 1)
            ]
        )
        let customFour = GridTemplate(
            id: UUID(),
            name: "Custom 4-Up",
            icon: "square.grid.2x2",
            zones: PredefinedTemplates.quarters.zones
        )

        // 1. AutoTilingPreferences helpers reset only deleted/missing IDs to the count's built-in default
        var prefs = AutoTilingPreferences.default
        prefs.templateFor2Windows = customTwo.id
        prefs.templateFor3Windows = customTwo.id
        prefs.templateFor4Windows = customFour.id

        let afterDelete = prefs.replacingDeletedTemplate(customTwo.id)
        #expect(afterDelete.templateFor2Windows == PredefinedTemplates.halvesVertical.id)
        #expect(afterDelete.templateFor3Windows == PredefinedTemplates.onePlusTwoLeft.id)
        #expect(afterDelete.templateFor4Windows == customFour.id)

        let validIDs = Set(PredefinedTemplates.all.map(\.id))
        let afterSanitize = prefs.replacingMissingTemplates(validTemplateIDs: validIDs)
        #expect(afterSanitize.templateFor2Windows == PredefinedTemplates.halvesVertical.id)
        #expect(afterSanitize.templateFor3Windows == PredefinedTemplates.onePlusTwoLeft.id)
        #expect(afterSanitize.templateFor4Windows == PredefinedTemplates.quarters.id)

        // 2. AutoTilingService.selectTemplate falls back to the built-in layout for that count
        // even when stored preferences still reference a deleted UUID (with or without a stale activeTemplate)
        let screenManager = ScreenManager(startMonitoring: false)
        let service = AutoTilingService(
            accessibilityService: AccessibilityService(configureSystemTimeout: false),
            screenManager: screenManager,
            windowManager: WindowManager(),
            layoutManager: WindowLayoutManager(screenManager: screenManager)
        )
        service.allTemplates = PredefinedTemplates.all
        service.preferences = prefs
        #expect(service.selectTemplate(for: 2)?.id == PredefinedTemplates.halvesVertical.id)
        #expect(service.selectTemplate(for: 3)?.id == PredefinedTemplates.onePlusTwoLeft.id)

        // Even after starting with the custom template cached as activeTemplate, deleting clears it
        service.allTemplates = PredefinedTemplates.all + [customTwo]
        service.start(with: customTwo, forScreenID: "missing-screen-cache-test")
        defer { service.stop() }
        #expect(service.activeTemplate?.id == customTwo.id)
        service.allTemplates = PredefinedTemplates.all
        service.handleDeletedTemplate(id: customTwo.id)
        #expect(service.activeTemplate == nil)
        #expect(service.selectTemplate(for: 2)?.id == PredefinedTemplates.halvesVertical.id)

        // 3. AppState.deleteCustomTemplate clears customTemplates, autoTilingPreferences,
        // defaultTemplateForNewSpaces, selectedTemplate, and dragSnapPickerTemplateIDs
        let appState = AppState(startServices: false)
        appState.customTemplates = [customTwo, customFour]
        appState.autoTilingPreferences = prefs
        appState.defaultTemplateForNewSpaces = customTwo.id
        appState.selectedTemplate = customTwo
        appState.dragSnapPickerTemplateIDs = [customTwo.id, customFour.id]

        appState.deleteCustomTemplate(customTwo)

        #expect(appState.customTemplates.map(\.id) == [customFour.id])
        #expect(appState.autoTilingPreferences.templateFor2Windows == PredefinedTemplates.halvesVertical.id)
        #expect(appState.autoTilingPreferences.templateFor3Windows == PredefinedTemplates.onePlusTwoLeft.id)
        #expect(appState.autoTilingPreferences.templateFor4Windows == customFour.id)
        #expect(appState.defaultTemplateForNewSpaces == nil)
        #expect(appState.selectedTemplate == nil)
        #expect(appState.dragSnapPickerTemplateIDs == [customFour.id])
    }
}
