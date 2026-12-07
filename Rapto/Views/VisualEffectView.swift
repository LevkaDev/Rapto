//
//  VisualEffectView.swift
//  Rapto
//
//  Behind-window material wrapper and theme-aware floating surface modifier for SwiftUI.
//

import SwiftUI
import AppKit

struct VisualEffectView: NSViewRepresentable {

    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode
    let appearance: NSAppearance.Name?

    init(
        material: NSVisualEffectView.Material = .hudWindow,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow,
        appearance: NSAppearance.Name? = nil
    ) {
        self.material = material
        self.blendingMode = blendingMode
        self.appearance = appearance
    }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        if let appearance {
            view.appearance = NSAppearance(named: appearance)
        }
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.appearance = appearance.flatMap(NSAppearance.init(named:))
    }
}

private struct RaptoSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let interactive: Bool
    let reduceTransparency: Bool

    @ObservedObject private var themeManager = ThemeManager.shared
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let theme = themeManager.current
        switch theme.surfaceStyle {
        case .neumorphism:
            let palette = theme.palette
            let isDark = colorScheme == .dark
            content
                .background {
                    shape
                        .fill(palette.resolvedBaseColor(isDark: isDark))
                        .overlay {
                            shape.strokeBorder(
                                LinearGradient(
                                    colors: [
                                        palette.resolvedShadowLightColor(isDark: isDark).opacity(isDark ? 0.55 : 0.95),
                                        palette.resolvedShadowDarkColor(isDark: isDark).opacity(isDark ? 0.65 : 0.40)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 1
                            )
                        }
                }
        case .liquidGlass:
            if reduceTransparency {
                content
                    .background(shape.fill(.regularMaterial))
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.18), lineWidth: 1))
            } else {
                content
                    .glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            }
        }
    }
}

extension View {
    /// Applies the active theme's floating surface: native macOS Liquid Glass under `.liquidGlass`,
    /// or Rapto's sculpted matte surface under `.neumorphism`.
    func raptoGlass<S: InsettableShape>(
        in shape: S,
        interactive: Bool = false,
        reduceTransparency: Bool
    ) -> some View {
        modifier(RaptoSurfaceModifier(shape: shape, interactive: interactive, reduceTransparency: reduceTransparency))
    }
}

// MARK: - Preview

#if DEBUG
struct VisualEffectView_Previews: PreviewProvider {
    static var previews: some View {
        ZStack {
            Color.red
            VisualEffectView()
                .frame(width: 200, height: 200)
        }
        .frame(width: 400, height: 400)
    }
}
#endif
