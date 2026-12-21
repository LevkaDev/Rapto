//
//  OnboardingView.swift
//  Rapto
//
//  Focused first-launch onboarding:
//  1. Welcome & Accessibility (no Screen Recording wall up front)
//  2. Auto-tuned Setup for this Mac + Mode choice (pre-selected, no "None" exit)
//  3. Optional macOS Tiling step (only when Stage Manager or Drag-to-Snap edge conflict is on)
//  4. Quick Start: Arrange My Windows (with Undo) or Sample Windows, Launch at Login, Start Short Tour
//

import Combine
import SwiftUI

nonisolated enum OnboardingStep: Int, CaseIterable, Identifiable {
    case welcomePermissions
    case setup
    case macTiling
    case quickStart

    var id: Int { rawValue }
}

/// Pure navigation and mode-application state for first-run onboarding.
nonisolated struct OnboardingFlow: Equatable {
    enum FinishScreenPlan: Equatable {
        case applyToAllScreens
        case applyToOtherScreensOnly
        case keepActiveScreenAsUndone
    }

    var currentStep: OnboardingStep = .welcomePermissions
    var chosenMode: TilingMode = .dragSnap
    var macTilingOptions: [MacOSTiling.Option] = []
    /// The mode applied on the active screen when the user clicked "Arrange Now".
    var arrangedMode: TilingMode? = nil
    /// The mode explicitly undone via "Put Back" without changing to another mode afterward.
    var undoneMode: TilingMode? = nil

    /// Only show switches that actually fight `chosenMode`:
    /// Stage Manager fights every mode; macOS edge tiling fights Drag to Snap.
    var relevantMacTilingOptions: [MacOSTiling.Option] {
        chosenMode == .dragSnap ? MacOSTiling.Option.allCases : [.stageManager]
    }

    var conflictingMacTilingOptions: [MacOSTiling.Option] {
        macTilingOptions.filter { relevantMacTilingOptions.contains($0) }
    }

    var showsMacTilingStep: Bool {
        !conflictingMacTilingOptions.isEmpty
    }

    /// Keeps `.macTiling` in `steps` while the user is viewing it so turning off the last
    /// conflicting macOS switch shows "All set" and both Continue and Back remain functional.
    var steps: [OnboardingStep] {
        OnboardingStep.allCases.filter {
            $0 != .macTiling || showsMacTilingStep || currentStep == .macTiling
        }
    }

    var currentStepIndex: Int {
        steps.firstIndex(of: currentStep) ?? 0
    }

    var showsSkipMacTilingButton: Bool {
        currentStep == .macTiling && !conflictingMacTilingOptions.isEmpty
    }

    var isArrangedForChosenMode: Bool {
        arrangedMode == chosenMode
    }

    mutating func goForward() {
        guard let index = steps.firstIndex(of: currentStep), index + 1 < steps.count else { return }
        currentStep = steps[index + 1]
    }

    mutating func goBack() {
        guard let index = steps.firstIndex(of: currentStep), index > 0 else { return }
        currentStep = steps[index - 1]
    }

    mutating func recordArrangeSucceeded() {
        arrangedMode = chosenMode
        undoneMode = nil
    }

    mutating func recordUndo() {
        undoneMode = arrangedMode ?? chosenMode
        arrangedMode = nil
    }

    func doneScreenPlan() -> FinishScreenPlan {
        if arrangedMode == chosenMode {
            return .applyToOtherScreensOnly
        }
        if undoneMode == chosenMode {
            // Drag to Snap never moves existing windows, so enabling it after undoing the preview
            // arrange still respects the restored window positions.
            return chosenMode == .dragSnap ? .applyToAllScreens : .keepActiveScreenAsUndone
        }
        return .applyToAllScreens
    }

    func tourLaunchPlan() -> (screenPlan: FinishScreenPlan, alreadyArranged: Bool) {
        if arrangedMode == chosenMode {
            return (.applyToOtherScreensOnly, true)
        }
        if chosenMode == .dragSnap {
            return (.applyToAllScreens, false)
        }
        return (.keepActiveScreenAsUndone, false)
    }
}

extension WindowAccessScope {
    nonisolated enum WelcomeAction: String {
        case allowAccessibility = "Allow Accessibility…"
        case openSettings = "Open System Settings…"
        case continueSetup = "Continue"
    }

    nonisolated func welcomeAction(scoped: Bool) -> WelcomeAction {
        if scoped && self != .full { return .openSettings }
        return self == .denied ? .allowAccessibility : .continueSetup
    }
}

struct OnboardingView: View {
    @EnvironmentObject var appState: AppState

    let onComplete: () -> Void
    var onStartTour: ((TilingMode, Bool) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var flow = OnboardingFlow(macTilingOptions: MacOSTiling.enabledOptions())
    @State private var didAskAccessibility = false
    @State private var hoveredMode: TilingMode?
    @State private var autoTilingMaxWindows = OnboardingView.suggestedMaxWindows()
    private var shortcuts: OnboardingShortcuts {
        OnboardingShortcuts(bindings: appState.currentHotkeyPreset().bindings)
    }

    private var welcomeAction: WindowAccessScope.WelcomeAction {
        appState.windowAccessScope.welcomeAction(scoped: WindowAccess.usesScopedPermissions)
    }

    private var hasAccessibilityPermission: Bool { appState.hasAccessibilityPermission }

    private var dominantProfile: DisplayProfile {
        DisplayProfile.dominant(for: appState.screenManager.allScreens())
    }

    static let stageHeight: CGFloat = 200

    var body: some View {
        ZStack {
            OnboardingSkyBackdrop()

            VStack(spacing: 0) {
                OnboardingStage(clip: clip) { stage }
                    .frame(height: Self.stageHeight)
                    .padding(.horizontal, 28)
                    .padding(.top, 34)

                stepContent
                    .padding(.horizontal, 28)
                    .padding(.top, 20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .id(flow.currentStep)
                    .transition(stepTransition)

                Rectangle()
                    .fill(Color.white.opacity(0.12))
                    .frame(height: 0.5)

                navigation
                    .padding(.horizontal, 28)
                    .padding(.vertical, 14)
                    .background(Color(red: 0.03, green: 0.05, blue: 0.10).opacity(0.35))
            }
        }
        .environment(\.colorScheme, .dark)
        .onAppear {
            if appState.currentMode != .none {
                flow.chosenMode = appState.currentMode
            } else {
                flow.chosenMode = .dragSnap
            }
            if appState.hasCompletedOnboarding {
                autoTilingMaxWindows = appState.autoTilingPreferences.maxWindows
            } else {
                autoTilingMaxWindows = dominantProfile.suggestedMaxWindows
            }
        }
        .task(id: flow.currentStep) {
            guard flow.currentStep == .welcomePermissions || flow.currentStep == .macTiling else { return }
            while !Task.isCancelled {
                if flow.currentStep == .welcomePermissions {
                    appState.refreshAccessibilityPermission()
                } else {
                    checkMacTiling()
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appState.refreshAccessibilityPermission()
            checkMacTiling()
        }
    }

    // MARK: - Stage

    private var clip: OnboardingClip? {
        switch flow.currentStep {
        case .welcomePermissions:
            return hasAccessibilityPermission ? .welcome : nil
        case .setup:
            return .forMode(hoveredMode ?? flow.chosenMode)
        case .macTiling:
            return nil
        case .quickStart:
            return .forMode(flow.chosenMode)
        }
    }

    @ViewBuilder
    private var stage: some View {
        switch flow.currentStep {
        case .welcomePermissions:
            PermissionDemo(isGranted: hasAccessibilityPermission)
        case .macTiling:
            MacTilingDemo(
                options: flow.relevantMacTilingOptions,
                enabled: flow.conflictingMacTilingOptions
            )
        default:
            EmptyView()
        }
    }

    // MARK: - Step

    @ViewBuilder
    private var stepContent: some View {
        switch flow.currentStep {
        case .welcomePermissions:
            if WindowAccess.usesScopedPermissions {
                WelcomeWindowAccessStepView(scope: appState.windowAccessScope)
            } else {
                WelcomeAccessibilityStepView(
                    hasAccessibility: hasAccessibilityPermission,
                    onRequestAccessibility: requestAccessibilityPermission
                )
            }
        case .setup:
            AutoTunedModeStepView(
                selection: $flow.chosenMode,
                hovered: $hoveredMode,
                maxWindows: $autoTilingMaxWindows,
                suggestedMaxWindows: Self.suggestedMaxWindows(),
                overlayShortcut: shortcuts.overlay,
                autoTuneSummary: dominantProfile.autoTuneSummary(
                    screenCount: appState.screenManager.screenCount,
                    desktopCount: appState.desktopCountOnActiveScreen
                ),
                accessScope: appState.windowAccessScope
            )
        case .macTiling:
            MacTilingStepView(
                options: flow.relevantMacTilingOptions,
                enabled: flow.conflictingMacTilingOptions,
                onOpenSettings: { MacOSTiling.openSettings() }
            )
        case .quickStart:
            QuickStartStepView(
                mode: flow.chosenMode,
                didArrange: Binding(
                    get: { flow.isArrangedForChosenMode },
                    set: { isArranged in
                        if isArranged {
                            flow.recordArrangeSucceeded()
                        } else {
                            flow.arrangedMode = nil
                        }
                    }
                ),
                onArrange: {
                    guard appState.canReplayOnboarding else { return false }
                    applyAutoTilingPreferencesIfNeeded()
                    let arranged = appState.arrangeWindowsForFirstRun(mode: flow.chosenMode)
                    if arranged {
                        flow.recordArrangeSucceeded()
                    }
                    appState.defaultModeForNewSpaces = flow.chosenMode
                    return arranged
                },
                onUndo: {
                    if appState.undoFirstRunArrange() {
                        flow.recordUndo()
                    }
                }
            )
        }
    }

    private var stepTransition: AnyTransition {
        reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .move(edge: .leading).combined(with: .opacity)
            )
    }

    // MARK: - Navigation

    private var navigation: some View {
        HStack(spacing: 10) {
            progressDots

            Spacer()

            if flow.currentStep == .welcomePermissions,
               WindowAccess.usesScopedPermissions {
                switch appState.windowAccessScope {
                case .limited:
                    Button("Continue with Limited Access", action: goForward)
                        .buttonStyle(WindowFlowSecondaryButtonStyle())
                case .full:
                    Button("Open System Settings…", action: AccessibilityService.openAccessibilitySettings)
                        .buttonStyle(WindowFlowSecondaryButtonStyle())
                case .denied:
                    EmptyView()
                }
            }

            if flow.showsSkipMacTilingButton {
                Button("Skip for Now", action: goForward)
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.68))
                    .padding(.horizontal, 8)
            }

            if flow.currentStep == .quickStart {
                Button("Done") {
                    finishOnboardingWithoutTour()
                }
                .disabled(!canProceed)
                .buttonStyle(.plain)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.68))
                .padding(.horizontal, 8)
            }

            if flow.currentStep != .welcomePermissions {
                Button("Back", action: goBack)
                    .buttonStyle(WindowFlowSecondaryButtonStyle())
                    .keyboardShortcut(.leftArrow, modifiers: [])
            }

            Button(primaryTitle, action: primaryAction)
                .buttonStyle(WindowFlowPrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!canProceed)
        }
    }

    private var progressDots: some View {
        HStack(spacing: 6) {
            ForEach(flow.steps) { step in
                Capsule()
                    .fill(step == flow.currentStep
                          ? Color.white
                          : Color.white.opacity(step.rawValue < flow.currentStep.rawValue ? 0.50 : 0.22))
                    .frame(width: step == flow.currentStep ? 20 : 6, height: 6)
                    .shadow(color: step == flow.currentStep ? Color.white.opacity(0.4) : .clear, radius: 4)
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: flow.currentStep)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(flow.currentStepIndex + 1) of \(flow.steps.count)")
    }

    private var primaryTitle: String {
        switch flow.currentStep {
        case .welcomePermissions:
            return welcomeAction.rawValue
        case .quickStart: return "Start Short Tour"
        default: return "Continue"
        }
    }

    private var canProceed: Bool {
        // A profile may fail while this window is already open. Keep Back
        // and Put Back available without applying only part of the setup.
        flow.currentStep != .quickStart || appState.canReplayOnboarding
    }

    private func primaryAction() {
        switch flow.currentStep {
        case .welcomePermissions:
            switch welcomeAction {
            case .allowAccessibility: requestAccessibilityPermission()
            case .openSettings: AccessibilityService.openAccessibilitySettings()
            case .continueSetup: goForward()
            }
        case .setup:
            // Wait until Quick Start (Arrange Now / Start Short Tour / Done) to switch the active
            // desktop's mode so tiling doesn't raise user windows on top of onboarding mid-flow.
            goForward()
        case .macTiling:
            goForward()
        case .quickStart:
            startShortTour()
        }
    }

    private func finishOnboardingWithoutTour() {
        guard appState.canReplayOnboarding else { return }
        applyAutoTilingPreferencesIfNeeded()
        applyChosenMode(using: flow.doneScreenPlan())
        appState.defaultModeForNewSpaces = flow.chosenMode
        onComplete()
    }

    private func startShortTour() {
        guard appState.canReplayOnboarding else { return }
        applyAutoTilingPreferencesIfNeeded()
        // For Drag to Snap, activate immediately (it never moves existing windows).
        // For Manual / Auto-tiling, if the user didn't click Arrange Now for this mode yet,
        // the tour's first task ("Arrange your open windows") activates it on demand with Undo support.
        let launch = flow.tourLaunchPlan()
        applyChosenMode(using: launch.screenPlan)
        appState.defaultModeForNewSpaces = flow.chosenMode
        if let onStartTour {
            onStartTour(flow.chosenMode, launch.alreadyArranged)
        } else {
            onComplete()
        }
    }

    private func goForward() {
        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
            flow.goForward()
        }
    }

    private func goBack() {
        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
            flow.goBack()
        }
    }

    private func checkMacTiling() {
        let options = MacOSTiling.enabledOptions()
        guard options != flow.macTilingOptions else { return }
        flow.macTilingOptions = options
        debugLog("Onboarding", "macOS tiling options on: \(options.map(\.rawValue))")
    }

    // MARK: - Mode

    /// Saves Auto-tiling limits without mutating `defaultModeForNewSpaces` before screens are activated.
    private func applyAutoTilingPreferencesIfNeeded() {
        let mode = flow.chosenMode
        if mode == .autoTiling {
            let dominant = DisplayProfile.dominant(for: appState.screenManager.allScreens())
            var prefs = appState.autoTilingPreferences
            prefs.maxWindows = autoTilingMaxWindows
            if !appState.hasCompletedOnboarding {
                prefs.templateFor1Window = dominant.suggestedSingleWindowTemplateID
            }
            if prefs != appState.autoTilingPreferences {
                appState.autoTilingPreferences = prefs
                debugLog("Onboarding", "Auto Tiling windows on screen: \(autoTilingMaxWindows)")
            }
            appState.applyPerScreenAutoTilingOverrides(dominantMaxWindows: autoTilingMaxWindows)
        }
        debugLog("Onboarding", "Chose mode \(mode.rawValue)")
    }

    /// Ensures the chosen mode is configured and running according to the onboarding completion plan.
    private func applyChosenMode(using plan: OnboardingFlow.FinishScreenPlan) {
        let mode = flow.chosenMode
        switch plan {
        case .applyToAllScreens:
            for screen in appState.screenManager.allScreens() {
                appState.ensureModeActive(mode, on: screen)
            }
        case .applyToOtherScreensOnly:
            let activeID = appState.screenManager.identifier(for: appState.screenManager.activeScreen())
            for screen in appState.screenManager.allScreens() {
                if appState.screenManager.identifier(for: screen) != activeID {
                    appState.ensureModeActive(mode, on: screen)
                }
            }
        case .keepActiveScreenAsUndone:
            break
        }
    }

    static func suggestedMaxWindows() -> Int {
        DisplayProfile.dominant(for: NSScreen.screens).suggestedMaxWindows
    }

    // MARK: - Permissions

    /// Older macOS versions show the Accessibility prompt only once.
    private func requestAccessibilityPermission() {
        if didAskAccessibility {
            AccessibilityService.openAccessibilitySettings()
        } else {
            didAskAccessibility = true
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
    }
}

#Preview {
    OnboardingView(onComplete: {})
        .frame(width: 700, height: 600)
}
