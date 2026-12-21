//
//  OnboardingStepViews.swift
//  Rapto
//
//  The text half of each onboarding step. The demos live in OnboardingDemos.swift.
//

import SwiftUI

// MARK: - Shortcuts

/// The user's current shortcuts, formatted for display
struct OnboardingShortcuts {
    let switcher: String
    let overlay: String
    let restore: String
    let focus: String
    let swap: String
    let focusRight: String
    let focusDown: String
    let swapLeft: String

    init(bindings: [HotkeyAction: HotkeyBinding] = HotkeyPresetStorage().loadCurrentPreset().bindings) {
        func key(_ action: HotkeyAction) -> String {
            bindings[action]?.displayString ?? "—"
        }

        /// "⌃⌥←→↑↓" when the four directions share modifiers, otherwise just left and right
        func directions(_ left: HotkeyAction, _ right: HotkeyAction, _ up: HotkeyAction, _ down: HotkeyAction) -> String {
            guard let l = bindings[left], let r = bindings[right], let u = bindings[up], let d = bindings[down] else {
                return key(left)
            }
            let all = [l, r, u, d]
            guard all.allSatisfy({ $0.modifiers == l.modifiers }) else {
                return "\(l.displayString) \(r.displayString)"
            }
            let modifiers = String(l.displayString.dropLast(HotkeyBinding.keyCodeToString(l.keyCode).count))
            let arrowCodes: Set<UInt32> = [0x7B, 0x7C, 0x7D, 0x7E]
            let keys = all.allSatisfy({ arrowCodes.contains($0.keyCode) })
                ? "←→↑↓"
                : [l, d, u, r].map { HotkeyBinding.keyCodeToString($0.keyCode) }.joined()
            return modifiers + keys
        }

        switcher = key(.openWindowSwitcher)
        overlay = key(.openOverlay)
        restore = key(.restoreLayout)
        focus = directions(.focusLeft, .focusRight, .focusUp, .focusDown)
        swap = directions(.swapLeft, .swapRight, .swapUp, .swapDown)
        focusRight = key(.focusRight)
        focusDown = key(.focusDown)
        swapLeft = key(.swapLeft)
    }
}

// MARK: - Shared Pieces

struct OnboardingHeader: View {
    let title: String
    let subtitle: String
    var maxWidth: CGFloat = 520
    var showsCheckmark = false

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                if showsCheckmark {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color(red: 0.32, green: 0.86, blue: 0.50))
                        .accessibilityHidden(true)
                }
                Text(title)
                    .foregroundStyle(.white)
            }
            .font(.system(size: 22, weight: .bold))
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.72))
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: maxWidth)
    }
}

/// Sculpted Window Flow dark-glass container that groups rows in the lower half of a step
private struct OnboardingCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .windowFlowGlass(cornerRadius: 15)
    }
}

/// Key caps for the system-styled lower half, in light and dark appearance
struct ShortcutLabel: View {
    let shortcut: String

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(onboardingKeyCaps(shortcut).enumerated()), id: \.offset) { _, cap in
                Text(cap)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .frame(minWidth: 20, minHeight: 20)
                    .padding(.horizontal, cap.count > 1 ? 5 : 0)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.primary.opacity(0.07))
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5)
                            )
                    )
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(shortcut)
    }
}

private struct TipRow: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Welcome & Accessibility

extension WindowAccessScope {
    nonisolated var welcomeTitle: String {
        switch self {
        case .denied: "Let Rapto manage your windows"
        case .limited: "Window control is limited"
        case .full: "You’re ready to go"
        }
    }

    nonisolated var allAppsInstruction: String? {
        self == .full ? nil : "In macOS, select “Override System Protections”."
    }

    nonisolated func needsAutoTilingWarning(for mode: TilingMode) -> Bool {
        self == .limited && mode == .autoTiling
    }
}

struct WelcomeWindowAccessStepView: View {
    let scope: WindowAccessScope

    private var subtitle: String {
        switch scope {
        case .denied: "In System Settings, click + to add \(PermissionDemo.appName)."
        case .limited: "You can keep your current access or change it in System Settings."
        case .full: "You can change Rapto’s access at any time in System Settings."
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            OnboardingHeader(title: scope.welcomeTitle, subtitle: subtitle, showsCheckmark: scope == .full)
            VStack(alignment: .leading, spacing: 8) {
                allApps
                if scope == .limited {
                    Divider().overlay(.white.opacity(0.13))
                    VStack(alignment: .leading, spacing: 5) {
                        Label(scope.title, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.orange)
                        Text(scope.explanation)
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.88))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .windowFlowGlass(cornerRadius: 16)
            HStack(spacing: 12) {
                Label("Open source. Works locally. No tracking or analytics.", systemImage: "lock")
                    .foregroundStyle(.white.opacity(0.82))
                Spacer(minLength: 0)
                resourceLink("View Source Code", to: "https://github.com/LevkaDev/Rapto")
                resourceLink("Privacy Policy", to: "https://rapto.app/privacy")
            }
            .font(.system(size: 12, weight: .medium))
            .tint(WindowFlowThemeTokens.accentSky)
            .padding(.horizontal, 4)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func resourceLink(_ title: String, to address: String) -> some View {
        Link(destination: URL(string: address)!) {
            HStack(spacing: 3) {
                Text(title)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(WindowFlowThemeTokens.accentSky)
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private var allApps: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: "macwindow.on.rectangle")
                    .foregroundStyle(WindowFlowThemeTokens.accentSky)
                    .accessibilityHidden(true)
                Text(WindowAccessScope.full.title)
                    .font(.system(size: 15, weight: .semibold))
                Text("Required for full functionality")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WindowFlowThemeTokens.accentSky)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(WindowFlowThemeTokens.accentBlue.opacity(0.19), in: Capsule())
                Spacer(minLength: 0)
                if scope == .full {
                    Label("Current", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(red: 0.32, green: 0.86, blue: 0.50))
                }
            }
            .foregroundStyle(.white)
            Text("This permission gives Rapto full control of your Mac.")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            Text("""
                macOS lists everything this permission allows, including access to photos and browsing history.
                Rapto does not access your photo library or browsing history.
                It uses this permission to manage windows and desktops.
                """)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)
            if let instruction = scope.allAppsInstruction {
                Text(instruction)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WindowFlowThemeTokens.accentSky)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct WelcomeAccessibilityStepView: View {
    let hasAccessibility: Bool
    let onRequestAccessibility: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            OnboardingHeader(
                title: "Welcome to Rapto",
                subtitle: "Arrange windows cleanly without fighting macOS. Allow Accessibility once so Rapto can move and resize windows — nothing leaves your Mac"
            )

            OnboardingCard {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("Accessibility")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white)
                            Text("Required")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(0.18), in: Capsule())
                        }
                        Text("Lets Rapto move and resize windows on your Mac")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.68))
                    }
                    Spacer()
                    if hasAccessibility {
                        Label("Allowed", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Color(red: 0.32, green: 0.86, blue: 0.50))
                            .font(.system(size: 13, weight: .semibold))
                    } else {
                        Button("Allow…", action: onRequestAccessibility)
                            .buttonStyle(WindowFlowPrimaryButtonStyle(compact: true))
                    }
                }
                .padding(.vertical, 10)
            }
            .frame(maxWidth: 540)

            if !hasAccessibility {
                Text("Turn on Rapto in System Settings → Privacy & Security → Accessibility, then come back here")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.62))
                    .multilineTextAlignment(.center)
            } else {
                Text("Ready to go — next choose how you want windows to behave")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.66))
            }
        }
    }
}

// MARK: - Auto-Tuned Mode Step

struct AutoTunedModeStepView: View {
    @Binding var selection: TilingMode
    @Binding var hovered: TilingMode?
    @Binding var maxWindows: Int
    let suggestedMaxWindows: Int
    let overlayShortcut: String
    let autoTuneSummary: String
    let accessScope: WindowAccessScope

    var body: some View {
        VStack(spacing: 10) {
            OnboardingHeader(
                title: "Choose your style",
                subtitle: "Every desktop can use its own mode — switch or pause Rapto anytime from the menu bar",
                maxWidth: 640
            )

            HStack(spacing: 7) {
                if accessScope.needsAutoTilingWarning(for: selection) {
                    Label("Auto Tiling skips apps you haven’t allowed.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Button("Review Access…", action: AccessibilityService.openAccessibilitySettings)
                        .buttonStyle(.plain)
                        .foregroundStyle(WindowFlowThemeTokens.accentSky)
                } else {
                    Image(systemName: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(WindowFlowThemeTokens.accentSky)
                    Text(autoTuneSummary)
                        .foregroundStyle(.white.opacity(0.84))
                }
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.08), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
            )

            HStack(spacing: 12) {
                ForEach(ModeChoice.all(overlayShortcut: overlayShortcut)) { choice in
                    card(choice)
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            // Always laid out and only faded: inserting it at runtime crashes the window's constraint pass
            windowCountRow
                .opacity(selection == .autoTiling ? 1 : 0)
                .allowsHitTesting(selection == .autoTiling)
                .accessibilityHidden(selection != .autoTiling)
                .animation(.easeInOut(duration: 0.2), value: selection)
        }
    }

    private var windowCountRow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Windows on screen")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Text("Extra windows join a slot as a group. Change it anytime in Settings.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.66))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            HStack(spacing: 4) {
                ForEach(AutoTilingPreferences.maxWindowsRange, id: \.self) { count in
                    let isSelected = maxWindows == count
                    let isSuggested = count == suggestedMaxWindows
                    Button {
                        maxWindows = count
                    } label: {
                        Text("\(count)")
                            .font(.callout.weight(isSelected ? .semibold : .regular))
                            .frame(width: 26, height: 24)
                            .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.82))
                            .background(
                                isSelected ? WindowFlowThemeTokens.accentBlue : Color.white.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(
                                        isSuggested && !isSelected
                                            ? WindowFlowThemeTokens.accentSky.opacity(0.65)
                                            : Color.white.opacity(isSelected ? 0.35 : 0.10),
                                        lineWidth: 1
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(isSuggested ? "Auto-tuned for your display" : "")
                    .accessibilityLabel(isSuggested ? "\(count) windows, auto-tuned for your display" : "\(count) windows")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .windowFlowGlass(cornerRadius: 13)
    }

    private func card(_ choice: ModeChoice) -> some View {
        let isSelected = selection == choice.mode
        let isHovered = hovered == choice.mode
        return Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.72)) {
                selection = choice.mode
            }
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Image(systemName: choice.icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(isSelected ? WindowFlowThemeTokens.accentSky : .white.opacity(0.86))
                        .frame(width: 30, height: 30)
                        .background(
                            (isSelected ? WindowFlowThemeTokens.accentBlue.opacity(0.24) : Color.white.opacity(0.09)),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                    Spacer()
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16))
                        .foregroundStyle(isSelected ? WindowFlowThemeTokens.accentSky : Color.white.opacity(0.28))
                }
                Text(choice.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                Text(choice.text)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.70))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(13)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .windowFlowGlass(cornerRadius: 15, isSelected: isSelected, isHovered: isHovered)
            .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hovered = inside ? choice.mode : (hovered == choice.mode ? nil : hovered)
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Quick Start Step (Arrange + Undo + Launch at Login)

struct QuickStartStepView: View {
    @EnvironmentObject var appState: AppState
    @StateObject private var launchAtLogin = LaunchAtLoginManager.shared

    let mode: TilingMode
    @Binding var didArrange: Bool
    var onArrange: (() -> Bool)? = nil
    var onUndo: (() -> Void)? = nil
    @State private var openWindowCount: Int = 0

    var body: some View {
        VStack(spacing: 16) {
            if appState.windowAccessScope.needsAutoTilingWarning(for: mode),
               !appState.restrictedOnboardingApps.isEmpty {
                VStack(spacing: 5) {
                    Text("See Rapto in action")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(.white)
                    HStack(spacing: 8) {
                        Label("No window access for \(AutoTilingAccessNoticePolicy.appList(appState.restrictedOnboardingApps))",
                              systemImage: "exclamationmark.triangle.fill")
                            .lineLimit(1)
                            .foregroundStyle(.orange)
                        Button("Review Access…", action: AccessibilityService.openAccessibilitySettings)
                            .buttonStyle(.plain)
                            .foregroundStyle(WindowFlowThemeTokens.accentSky)
                            .fixedSize()
                    }
                    .font(.system(size: 13, weight: .medium))
                }
            } else {
                OnboardingHeader(
                    title: "See Rapto in action",
                    subtitle: "Try arranging your open windows right now — or jump into a 30-second mouse tour"
                )
            }

            OnboardingCard {
                HStack(spacing: 12) {
                    Image(systemName: didArrange ? "checkmark.circle.fill" : "square.grid.2x2")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(didArrange ? Color(red: 0.32, green: 0.86, blue: 0.50) : WindowFlowThemeTokens.accentSky)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(openWindowCount >= 2 ? "Arrange Your Open Windows" : "Try With Sample Windows")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                        Text(openWindowCount >= 2
                             ? (didArrange ? "Done — you can undo with one click" : "Neatly lays out \(openWindowCount) windows on this screen")
                             : "Opens 2 temporary windows you can drag and snap safely")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.68))
                    }

                    Spacer(minLength: 8)

                    if appState.hasUndoableFirstArrange {
                        Button("Put Back") {
                            if let onUndo {
                                onUndo()
                            } else if appState.undoFirstRunArrange() {
                                didArrange = false
                            }
                        }
                        .buttonStyle(WindowFlowSecondaryButtonStyle(compact: true))
                        .disabled(appState.isPaused)
                    }

                    if openWindowCount >= 2 {
                        Button(didArrange ? "Arrange Again" : "Arrange Now") {
                            let arranged = onArrange?() ?? appState.arrangeWindowsForFirstRun(mode: mode)
                            if arranged {
                                didArrange = true
                            }
                        }
                        .buttonStyle(WindowFlowPrimaryButtonStyle(compact: true))
                        .disabled(appState.isPaused || !appState.canReplayOnboarding)
                    } else {
                        Button("Open 2 Windows") {
                            appState.openTourSandboxWindows()
                            refreshCount()
                        }
                        .buttonStyle(WindowFlowPrimaryButtonStyle(compact: true))
                        .disabled(appState.isPaused)
                    }
                }
                .padding(.vertical, 10)

                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(height: 0.5)

                HStack(spacing: 12) {
                    Image(systemName: "power")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WindowFlowThemeTokens.accentSky)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Launch Rapto at Login")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.white)
                        Text("Keep Rapto ready automatically after you restart your Mac")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.68))
                    }

                    Spacer()

                    Toggle("", isOn: $launchAtLogin.isEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
                .padding(.vertical, 9)
            }
            .frame(maxWidth: 540)

            HStack(spacing: 8) {
                Image(systemName: "menubar.rectangle")
                    .foregroundStyle(.white.opacity(0.62))
                Text("Look for the Rapto icon in your menu bar anytime to switch modes, pause or open Settings")
                    .foregroundStyle(.white.opacity(0.66))
            }
            .font(.caption)
            .frame(maxWidth: 540, alignment: .leading)
        }
        .onAppear {
            refreshCount()
        }
        .onChange(of: appState.restrictedOnboardingApps) { _, _ in refreshCount() }
        .onChange(of: appState.windowAccessScope) { _, _ in refreshCount() }
    }

    private func refreshCount() {
        openWindowCount = appState.eligibleWindowsForFirstArrange(on: appState.screenManager.activeScreen()).count
    }
}

// MARK: - Welcome (legacy reference kept clean)

struct WelcomeStepView: View {
    var body: some View {
        VStack(spacing: 24) {
            OnboardingHeader(
                title: "Welcome to Rapto",
                subtitle: "Snap windows into clean layouts, switch desktops from the menu bar and bring back a whole setup in one click"
            )

            HStack(alignment: .top, spacing: 10) {
                highlight(icon: "square.grid.2x2", title: "Layouts", text: "Windows snap into place")
                highlight(icon: "menubar.rectangle", title: "Desktops Bar", text: "Every desktop at a glance")
                highlight(icon: "square.stack.3d.up", title: "Workspaces", text: "Reopen a task's apps at once")
                highlight(icon: "magnifyingglass", title: "Window Switcher", text: "Find any window by name")
            }
        }
    }

    private func highlight(icon: String, title: String, text: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.tint)
                .frame(height: 24)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Permissions

struct PermissionsStepView: View {
    let hasAccessibility: Bool
    let hasScreenRecording: Bool
    let onRequestAccessibility: () -> Void
    let onRequestScreenRecording: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            OnboardingHeader(
                title: "Let Rapto move your windows",
                subtitle: "macOS asks you to allow this once. Rapto never collects or shares your data"
            )

            OnboardingCard {
                row(
                    title: "Accessibility",
                    badge: "Required",
                    text: "Lets Rapto move and resize windows",
                    isGranted: hasAccessibility,
                    isPrimary: true,
                    action: onRequestAccessibility
                )
                Divider()
                row(
                    title: "Screen Recording",
                    badge: "Optional",
                    text: "Shows window previews instead of app icons in the layout overlay",
                    isGranted: hasScreenRecording,
                    isPrimary: false,
                    action: onRequestScreenRecording
                )
            }
            .frame(maxWidth: 520)

            if !hasAccessibility {
                Text("Turn on Rapto in System Settings → Privacy & Security → Accessibility, then come back here")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private func row(title: String, badge: String, text: String, isGranted: Bool, isPrimary: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.body.weight(.semibold))
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isPrimary ? Color.orange : Color.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background((isPrimary ? Color.orange : Color.secondary).opacity(0.15), in: Capsule())
                }
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if isGranted {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.body.weight(.medium))
            } else if isPrimary {
                Button("Allow…", action: action)
                    .buttonStyle(.borderedProminent)
            } else {
                Button("Allow…", action: action)
                    .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 10)
    }
}

// MARK: - macOS Tiling

struct MacTilingStepView: View {
    let options: [MacOSTiling.Option]
    let enabled: [MacOSTiling.Option]
    let onOpenSettings: () -> Void

    init(
        options: [MacOSTiling.Option] = MacOSTiling.Option.allCases,
        enabled: [MacOSTiling.Option],
        onOpenSettings: @escaping () -> Void
    ) {
        self.options = options
        self.enabled = enabled
        self.onOpenSettings = onOpenSettings
    }

    var body: some View {
        VStack(spacing: 20) {
            OnboardingHeader(
                title: enabled.isEmpty ? "All set" : enabled == [.stageManager] ? "Turn off Stage Manager" : "Turn off macOS window tiling",
                subtitle: enabled.isEmpty
                    ? "macOS won't get in the way of your windows"
                    : "macOS can arrange windows too. When both try to place a window, it jumps around"
            )

            OnboardingCard {
                ForEach(Array(options.enumerated()), id: \.element) { index, option in
                    if index > 0 {
                        Rectangle().fill(Color.white.opacity(0.10)).frame(height: 0.5)
                    }
                    row(option)
                }
            }
            .frame(maxWidth: 540)

            if !enabled.isEmpty {
                VStack(spacing: 8) {
                    Button("Open \(MacOSTiling.paneName)…", action: onOpenSettings)
                        .buttonStyle(WindowFlowPrimaryButtonStyle(compact: true))
                    Text("Turn these off in System Settings → \(MacOSTiling.paneName) → \(MacOSTiling.sections(of: enabled).joined(separator: " and ")), then come back here")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.64))
                }
            }
        }
    }

    private func row(_ option: MacOSTiling.Option) -> some View {
        let isOn = enabled.contains(option)
        return HStack(spacing: 12) {
            Text(option.title)
                .foregroundStyle(.white.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if isOn {
                Text("On")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.18), in: Capsule())
            } else {
                Label("Off", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Color(red: 0.32, green: 0.86, blue: 0.50))
                    .font(.system(size: 13, weight: .semibold))
            }
        }
        .padding(.vertical, 8)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isOn)
    }
}

// MARK: - Mode

struct ModeChoice: Identifiable {
    let mode: TilingMode
    let icon: String
    let title: String
    let text: String
    var id: TilingMode { mode }

    static func all(overlayShortcut: String) -> [ModeChoice] {
        [
            ModeChoice(mode: .dragSnap, icon: "hand.draw", title: "Drag to Snap",
                       text: "Snap dragged windows to edges, the top bar or a layout. Drop in one zone to group"),
            ModeChoice(mode: .manualAssignment, icon: "square.grid.2x2", title: "Manual",
                       text: "Fixed grid for the desktop: windows stay in slots, extras group automatically, and a group indicator lets you switch between them"),
            ModeChoice(mode: .autoTiling, icon: "wand.and.stars", title: "Auto-tiling",
                       text: "Switches layouts on its own as windows open and close, grouping any extras"),
        ]
    }
}

struct ModeStepView: View {
    @Binding var selection: TilingMode?
    @Binding var hovered: TilingMode?
    @Binding var maxWindows: Int
    let suggestedMaxWindows: Int
    let overlayShortcut: String

    var body: some View {
        VStack(spacing: 16) {
            OnboardingHeader(
                title: "How do you like to arrange windows?",
                subtitle: "Each desktop and display can have its own mode. Change it anytime from the desktops bar"
            )

            HStack(spacing: 12) {
                ForEach(ModeChoice.all(overlayShortcut: overlayShortcut)) { choice in
                    card(choice)
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            // Always laid out and only faded: inserting it at runtime crashes the window's constraint pass
            windowCountRow
                .opacity(selection == .autoTiling ? 1 : 0)
                .allowsHitTesting(selection == .autoTiling)
                .accessibilityHidden(selection != .autoTiling)
                .animation(.easeInOut(duration: 0.2), value: selection)
        }
    }

    private var windowCountRow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Windows on screen")
                    .font(.headline)
                Text("Extra windows join a slot as a group. Change it anytime in Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Label("We recommend 2 for compact laptops, 3–4 for larger displays, 5 for wide displays", systemImage: "exclamationmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            Spacer()
            HStack(spacing: 4) {
                ForEach(AutoTilingPreferences.maxWindowsRange, id: \.self) { count in
                    let isSelected = maxWindows == count
                    let isSuggested = count == suggestedMaxWindows
                    Button {
                        maxWindows = count
                    } label: {
                        Text("\(count)")
                            .font(.callout.weight(isSelected ? .semibold : .regular))
                            .frame(width: 26, height: 24)
                            .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                            .background(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.primary.opacity(0.06)),
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(isSuggested && !isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.clear), lineWidth: 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(isSuggested ? "Recommended for your display" : "")
                    .accessibilityLabel(isSuggested ? "\(count) windows, recommended for your display" : "\(count) windows")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func card(_ choice: ModeChoice) -> some View {
        let isSelected = selection == choice.mode
        return Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                selection = choice.mode
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: choice.icon)
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.tint)
                    Spacer()
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16))
                        .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                }
                Text(choice.title)
                    .font(.headline)
                Text(choice.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.primary.opacity(hovered == choice.mode ? 0.25 : 0.08)),
                                  lineWidth: isSelected ? 2 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hovered = inside ? choice.mode : (hovered == choice.mode ? nil : hovered)
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Desktops Bar

struct DesktopsBarStepView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        VStack(spacing: 16) {
            OnboardingHeader(
                title: "Your desktops, right in the menu bar",
                subtitle: "See every desktop and the apps open on it"
            )

            OnboardingCard {
                TipRow(icon: "cursorarrow.click", text: "Click a number to switch desktops instantly")
                Divider()
                TipRow(icon: "contextualmenu.and.cursorarrow", text: "Right-click a desktop to change its mode and layout")
                Divider()
                TipRow(icon: "hand.point.up.left", text: "Drag an app icon onto another desktop to move its window there")
                if NSScreen.screens.count > 1 {
                    Divider()
                    TipRow(icon: "display.2", text: "Each display has its own bar")
                }
            }
            .frame(maxWidth: 520)

            Toggle("Show Desktops Bar", isOn: $appState.showsSpaceBar)
                .toggleStyle(.switch)
        }
    }
}

// MARK: - Workspaces

struct WorkspacesStepView: View {
    var body: some View {
        VStack(spacing: 16) {
            OnboardingHeader(
                title: "Workspaces bring a whole setup back",
                subtitle: "Save the apps of a task with their layout, then reopen all of them in one click"
            )

            OnboardingCard {
                TipRow(icon: "square.and.arrow.down", text: "Right-click a desktop → Workspaces → Save as Workspace…")
                Divider()
                TipRow(icon: "macwindow.on.rectangle", text: "Open it on any desktop or in a new one. Rapto starts the apps and puts every window back in its place")
                Divider()
                TipRow(icon: "xmark.rectangle", text: "Done for the day? Close Workspace puts all its windows away at once")
            }
            .frame(maxWidth: 520)

            Text("Rename or delete workspaces in Settings → Workspaces")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Shortcuts

struct ShortcutsStepView: View {
    let shortcuts: OnboardingShortcuts
    let mode: TilingMode?

    var body: some View {
        VStack(spacing: 16) {
            OnboardingHeader(
                title: "A few shortcuts worth knowing",
                subtitle: "Change any of them in Settings → Shortcuts"
            )

            OnboardingCard {
                if mode == .dragSnap {
                    row("Move Without Snapping", shortcut: "⌥", note: "while dragging")
                    Divider()
                }
                row("Window Switcher", shortcut: shortcuts.switcher)
                Divider()
                row("Layout Overlay", shortcut: shortcuts.overlay)
                Divider()
                row("Move Focus", shortcut: shortcuts.focus)
                Divider()
                row("Swap Windows", shortcut: shortcuts.swap)
                Divider()
                row("Restore Layout", shortcut: shortcuts.restore)
            }
            .frame(maxWidth: 460)
        }
    }

    private func row(_ title: String, shortcut: String, note: String? = nil) -> some View {
        HStack(spacing: 8) {
            Text(title)
            Spacer()
            ShortcutLabel(shortcut: shortcut)
            if let note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
    }
}

// MARK: - Try It

enum OnboardingTask: Hashable {
    case windowSwitcher
    case layoutOverlay
    case dragSnap

    static func tasks(for mode: TilingMode?) -> [OnboardingTask] {
        switch mode {
        case .dragSnap: return [.windowSwitcher, .dragSnap]
        case .autoTiling: return [.windowSwitcher]
        default: return [.windowSwitcher, .layoutOverlay]
        }
    }
}

struct TryItStepView: View {
    @EnvironmentObject var appState: AppState
    let mode: TilingMode?
    let shortcuts: OnboardingShortcuts
    let completed: Set<OnboardingTask>

    private var tasks: [OnboardingTask] { OnboardingTask.tasks(for: mode) }

    var body: some View {
        VStack(spacing: 16) {
            OnboardingHeader(
                title: allDone ? "You've got it" : "Try it now",
                subtitle: allDone
                    ? "Rapto is in your menu bar whenever you need it"
                    : "Rapto works in the background. Give it a quick spin"
            )

            OnboardingCard {
                ForEach(Array(tasks.enumerated()), id: \.element) { index, task in
                    if index > 0 { Divider() }
                    row(task)
                }
                if mode == .autoTiling {
                    Divider()
                    TipRow(icon: "macwindow.badge.plus", text: "Open any app and watch its window find its place")
                }
            }
            .frame(maxWidth: 520)

            VStack(alignment: .leading, spacing: 6) {
                if appState.showsSpaceBar && !appState.isMenuBarIconVisible {
                    discover(icon: "menubar.rectangle", text: "Rapto lives in the Desktops Bar. Turn on Menu Bar Icon in Settings if you want both")
                }
                discover(icon: "nosign", text: "Leave out apps Rapto shouldn't touch in Settings → Apps")
            }
            .frame(maxWidth: 520, alignment: .leading)
        }
    }

    private var allDone: Bool { tasks.allSatisfy(completed.contains) }

    private func row(_ task: OnboardingTask) -> some View {
        let isDone = completed.contains(task)
        return HStack(spacing: 12) {
            Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 18))
                .foregroundStyle(isDone ? AnyShapeStyle(Color.green) : AnyShapeStyle(.tertiary))
                .contentTransition(.symbolEffect(.replace))
            VStack(alignment: .leading, spacing: 2) {
                Text(title(task))
                    .strikethrough(isDone, color: .secondary)
                    .foregroundStyle(isDone ? .secondary : .primary)
                Text(detail(task))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let shortcut = shortcut(task) {
                ShortcutLabel(shortcut: shortcut)
            }
        }
        .padding(.vertical, 8)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isDone)
    }

    private func title(_ task: OnboardingTask) -> String {
        switch task {
        case .windowSwitcher: return "Open the Window Switcher"
        case .layoutOverlay: return "Open the Layout Overlay"
        case .dragSnap: return "Drag a window to the left edge"
        }
    }

    private func detail(_ task: OnboardingTask) -> String {
        switch task {
        case .windowSwitcher: return "Type a few letters of an app name, then press Return"
        case .layoutOverlay: return "Pick a layout and click windows in, or right-click a desktop in the bar"
        case .dragSnap: return "It fills the left half of the screen"
        }
    }

    private func shortcut(_ task: OnboardingTask) -> String? {
        switch task {
        case .windowSwitcher: return shortcuts.switcher
        case .layoutOverlay: return shortcuts.overlay
        case .dragSnap: return nil
        }
    }

    private func discover(icon: String, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(text)
                .foregroundStyle(.secondary)
        }
        .font(.caption)
    }
}
