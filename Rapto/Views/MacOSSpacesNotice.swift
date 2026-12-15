//
//  MacOSSpacesNotice.swift
//  Rapto
//
//  Theme-aware interactive floating notice shown for conflicting macOS Spaces settings
//  (auto-rearrange Spaces on reorder, or "Displays have separate Spaces" off on 2+ displays).
//  Also used for session-only window access reminders with a simple Dismiss action.
//

import AppKit
import SwiftUI

@MainActor
final class MacOSSpacesNotice {
    private var panel: NSPanel?
    var isVisible: Bool { panel?.isVisible == true }
    private var hideWork: DispatchWorkItem?
    private var generation: Int = 0
    private var isHovered = false

    private static let autoHideSeconds: TimeInterval = 12
    private static let hoverExitAutoHideSeconds: TimeInterval = 4

    func show(
        title: String,
        detail: String,
        below anchor: NSRect,
        on screen: NSScreen,
        onOpenSettings: @escaping () -> Void,
        onDontShowAgain: (() -> Void)? = nil
    ) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }

        generation &+= 1
        hideWork?.cancel()
        hideWork = nil
        isHovered = false

        let view = MacOSSpacesNoticeView(
            title: title,
            detail: detail,
            onOpenSettings: { [weak self] in
                self?.hide()
                onOpenSettings()
            },
            settingsTitle: onDontShowAgain == nil ? "Open System Settings…" : "Open Settings…",
            dismissTitle: onDontShowAgain == nil ? "Dismiss" : "Don't Show Again",
            onDismiss: { [weak self] in
                self?.hide()
                onDontShowAgain?()
            },
            onClose: { [weak self] in
                self?.hide()
            },
            onHoverChanged: { [weak self] hovering in
                self?.handleHoverChanged(hovering)
            }
        )

        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        let wasVisible = panel?.isVisible == true && (panel?.alphaValue ?? 0) > 0.5
        let panel = self.panel ?? makePanel()
        panel.contentView = hosting

        let visible = screen.visibleFrame
        let rawX = anchor.midX - size.width / 2
        let rawY = anchor.height > 0
            ? (anchor.minY - size.height - 10)
            : (visible.maxY - size.height - 18)

        let clampedX = min(max(rawX, visible.minX + 12), visible.maxX - size.width - 12)
        let clampedY = min(max(rawY, visible.minY + 12), visible.maxY - size.height - 10)

        panel.setFrame(NSRect(x: clampedX, y: clampedY, width: size.width, height: size.height).integral, display: true)
        panel.invalidateShadow()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !wasVisible && !reduceMotion {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        } else {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }
        self.panel = panel

        scheduleAutoHide(after: Self.autoHideSeconds)
    }

    func hide() {
        generation &+= 1
        let hideGeneration = generation
        hideWork?.cancel()
        hideWork = nil
        isHovered = false

        guard let panel else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.orderOut(nil)
            if self.panel === panel {
                self.panel = nil
            }
            return
        }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == hideGeneration else { return }
                panel.orderOut(nil)
                // MARK: - Workaround: a hidden .canJoinAllSpaces panel ends up on one desktop
                // Same as SpaceBarHint: drop the hidden panel so the next show creates a fresh one.
                if self.panel === panel {
                    self.panel = nil
                }
            }
        }
    }

    private func handleHoverChanged(_ hovering: Bool) {
        isHovered = hovering
        hideWork?.cancel()
        hideWork = nil
        if !hovering, panel?.isVisible == true {
            scheduleAutoHide(after: Self.hoverExitAutoHideSeconds)
        }
    }

    private func scheduleAutoHide(after delay: TimeInterval) {
        hideWork?.cancel()
        let currentGeneration = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == currentGeneration, !self.isHovered else { return }
            self.hide()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        return panel
    }
}

private struct MacOSSpacesNoticeView: View {
    let title: String
    let detail: String
    let onOpenSettings: () -> Void
    let settingsTitle: String
    let dismissTitle: String
    let onDismiss: () -> Void
    let onClose: () -> Void
    let onHoverChanged: (Bool) -> Void

    @ObservedObject private var themeManager = ThemeManager.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let cornerRadius: CGFloat = 16
    private var isNeumorphic: Bool { themeManager.current.isNeumorphic }
    private var palette: ThemePalette { themeManager.current.palette }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        let badgeShape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let secondaryColor: Color = isNeumorphic ? palette.textSecondaryColor : .secondary

        HStack(alignment: .top, spacing: 12) {
            ZStack {
                if isNeumorphic {
                    NeuSurface(shape: badgeShape, level: .inset(.small))
                } else {
                    badgeShape.fill(Color.orange.opacity(0.18))
                    badgeShape.strokeBorder(Color.orange.opacity(0.34), lineWidth: 0.75)
                }
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.warningColor)
            }
            .frame(width: 30, height: 30)
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)

                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(secondaryColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 4)

                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(secondaryColor)
                            .frame(width: 20, height: 20)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Close")
                    .accessibilityLabel("Close")
                }

                HStack(spacing: 8) {
                    if isNeumorphic {
                        Button(settingsTitle, action: onOpenSettings)
                            .buttonStyle(NeuButtonStyle(kind: .primary, compact: true))
                        Button(dismissTitle, action: onDismiss)
                            .buttonStyle(NeuButtonStyle(compact: true))
                    } else {
                        Button(action: onOpenSettings) {
                            Text(settingsTitle)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Color.accentColor)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        Button(action: onDismiss) {
                            Text(dismissTitle)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Color.primary.opacity(0.08))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                                        )
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 12)
        .padding(.vertical, 12)
        .frame(width: 410, alignment: .leading)
        .raptoGlass(in: shape, reduceTransparency: reduceTransparency)
        .onHover(perform: onHoverChanged)
    }
}
