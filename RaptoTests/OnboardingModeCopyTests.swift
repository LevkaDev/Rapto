//
//  OnboardingModeCopyTests.swift
//  RaptoTests
//
//  Mode display names and onboarding mode descriptions.
//

import AppKit
import Testing
@testable import Rapto

@Suite("Onboarding Mode Copy Tests")
struct OnboardingModeCopyTests {

    @Test("TilingMode display names match menu labels")
    func tilingModeDisplayNames() {
        #expect(TilingMode.none.displayName == "None")
        #expect(TilingMode.autoTiling.displayName == "Auto-tiling")
        #expect(TilingMode.dragSnap.displayName == "Drag to Snap")
        #expect(TilingMode.manualAssignment.displayName == "Manual")
    }

    @Test("Onboarding mode cards describe all three modes and explain Manual auto-grouping with indicator")
    func onboardingModeChoices() {
        let choices = ModeChoice.all(overlayShortcut: "⌃⌥G")
        #expect(choices.map(\.mode) == [.dragSnap, .manualAssignment, .autoTiling])

        let manual = choices.first { $0.mode == .manualAssignment }
        #expect(manual?.title == "Manual")
        #expect(manual?.text.contains("slots") == true)
        #expect(manual?.text.contains("group automatically") == true)
        #expect(manual?.text.contains("group indicator") == true)
        #expect(manual?.text.contains("⌃⌥G") == false)
    }

    @Test("Onboarding macOS tiling step stays navigable after turning off the last conflict")
    func macTilingStepRemainsNavigableWhenCleared() {
        // Drag to Snap: 2 conflicts -> 1 conflict -> 0 conflicts ("All set")
        var dragFlow = OnboardingFlow(
            currentStep: .setup,
            chosenMode: .dragSnap,
            macTilingOptions: [.edgeDrag, .menuBarDrag]
        )
        dragFlow.goForward()
        #expect(dragFlow.currentStep == .macTiling)
        #expect(dragFlow.showsSkipMacTilingButton == true)

        // One conflict remaining
        dragFlow.macTilingOptions = [.edgeDrag]
        #expect(dragFlow.steps.contains(.macTiling))
        #expect(dragFlow.showsSkipMacTilingButton == true)

        // Zero conflicts remaining ("All set"): both Continue and Back must keep working
        dragFlow.macTilingOptions = []
        #expect(dragFlow.steps.contains(.macTiling))
        #expect(dragFlow.currentStepIndex == 2)
        #expect(dragFlow.showsSkipMacTilingButton == false)

        var forwardFlow = dragFlow
        forwardFlow.goForward()
        #expect(forwardFlow.currentStep == .quickStart)
        // Going Back from Quick Start now skips the resolved macTiling step
        forwardFlow.goBack()
        #expect(forwardFlow.currentStep == .setup)
        // Going Forward from Setup skips the resolved macTiling step too
        forwardFlow.goForward()
        #expect(forwardFlow.currentStep == .quickStart)

        var backFlow = dragFlow
        backFlow.goBack()
        #expect(backFlow.currentStep == .setup)
        #expect(!backFlow.steps.contains(.macTiling))

        // Manual mode with Stage Manager + edge tiling on: turning off Stage Manager resolves the conflict
        var manualFlow = OnboardingFlow(
            currentStep: .setup,
            chosenMode: .manualAssignment,
            macTilingOptions: [.stageManager, .edgeDrag]
        )
        manualFlow.goForward()
        #expect(manualFlow.currentStep == .macTiling)
        #expect(manualFlow.conflictingMacTilingOptions == [.stageManager])

        manualFlow.macTilingOptions = [.edgeDrag]
        #expect(manualFlow.conflictingMacTilingOptions.isEmpty)
        #expect(manualFlow.showsSkipMacTilingButton == false)
        #expect(manualFlow.steps.contains(.macTiling))
        manualFlow.goForward()
        #expect(manualFlow.currentStep == .quickStart)
    }

    @Test("Onboarding tracks arranged and undone modes across Back, mode switches, Done, and Tour")
    func onboardingModeTrackingAcrossArrangeUndoAndBack() {
        // Manual -> Arrange Now -> Back -> Drag to Snap -> Done must apply Drag to Snap to all screens
        var flow = OnboardingFlow(currentStep: .quickStart, chosenMode: .manualAssignment)
        flow.recordArrangeSucceeded()
        #expect(flow.isArrangedForChosenMode == true)
        #expect(flow.doneScreenPlan() == .applyToOtherScreensOnly)

        flow.goBack()
        flow.chosenMode = .dragSnap
        flow.goForward()
        #expect(flow.isArrangedForChosenMode == false)
        #expect(flow.doneScreenPlan() == .applyToAllScreens)
        #expect(flow.tourLaunchPlan() == (.applyToAllScreens, false))

        // Manual -> Arrange Now -> Put Back (Undo) -> Done with same mode must NOT re-arrange
        var undoSame = OnboardingFlow(currentStep: .quickStart, chosenMode: .manualAssignment)
        undoSame.recordArrangeSucceeded()
        undoSame.recordUndo()
        #expect(undoSame.isArrangedForChosenMode == false)
        #expect(undoSame.doneScreenPlan() == .keepActiveScreenAsUndone)
        #expect(undoSame.tourLaunchPlan() == (.keepActiveScreenAsUndone, false))

        // Manual -> Arrange Now -> Put Back (Undo) -> Back -> Auto-tiling -> Done must apply Auto-tiling
        var undoChanged = undoSame
        undoChanged.goBack()
        undoChanged.chosenMode = .autoTiling
        undoChanged.goForward()
        #expect(undoChanged.doneScreenPlan() == .applyToAllScreens)
        #expect(undoChanged.tourLaunchPlan() == (.keepActiveScreenAsUndone, false))

        // Manual -> Arrange Now -> Back -> Auto-tiling -> Start Short Tour passes alreadyArranged=false
        var tourSwitch = OnboardingFlow(currentStep: .quickStart, chosenMode: .manualAssignment)
        tourSwitch.recordArrangeSucceeded()
        tourSwitch.goBack()
        tourSwitch.chosenMode = .autoTiling
        tourSwitch.goForward()
        #expect(tourSwitch.tourLaunchPlan() == (.keepActiveScreenAsUndone, false))
    }

    #if !RAPTO_HEADLESS_TESTS
    @Test("Undo first-run arrange preserves an already-active Manual layout and clears a temporary one")
    @MainActor
    func undoFirstRunArrangePreservesRestoredManualLayout() throws {
        let appState = AppState()
        guard let screen = NSScreen.screens.first else { return }
        let screenID = appState.screenManager.identifier(for: screen)

        // 1. User already had an active Manual layout before re-running onboarding (in-memory only)
        let configKey = ConfigurationKey.make(spaceID: appState.spaceID(for: screen), screenID: screenID)
        appState.screenConfigurations[configKey] = ScreenConfiguration(mode: .manualAssignment)
        appState.layoutManager.setLayout(template: PredefinedTemplates.halvesVertical, windows: [], forScreenID: screenID)
        #expect(appState.layoutManager.state(forScreenID: screenID).isActive == true)

        appState.preArrangeWindowFrames = [999_999: CGRect(x: 100, y: 100, width: 600, height: 400)]
        appState.preArrangeScreenID = screenID
        appState.preArrangeScreenMode = .manualAssignment
        appState.preArrangeHadActiveService = true
        appState.hasUndoableFirstArrange = true

        appState.undoFirstRunArrange()

        #expect(appState.mode(for: screen) == .manualAssignment)
        #expect(appState.layoutManager.state(forScreenID: screenID).isActive == true)

        // 2. Fresh/inactive screen where onboarding itself activated Manual temporarily
        appState.preArrangeWindowFrames = [999_998: CGRect(x: 100, y: 100, width: 600, height: 400)]
        appState.preArrangeScreenID = screenID
        appState.preArrangeScreenMode = .manualAssignment
        appState.preArrangeHadActiveService = false
        appState.hasUndoableFirstArrange = true

        appState.undoFirstRunArrange()

        #expect(appState.layoutManager.state(forScreenID: screenID).isActive == false)
    }
    #endif
}
