//
//  NeumorphicStyle.swift
//  Rapto
//
//  Theme-aware design tokens, surfaces, and control styles used by the Settings window.
//  Renders native macOS 26 Liquid Glass controls when the active theme uses `.liquidGlass`,
//  and Rapto's carved matte relief when the active theme uses `.neumorphism`.
//

import SwiftUI
import AppKit

// MARK: - Layout Tokens

enum AppSpacing {
    static let xs: CGFloat = 4
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
}

enum AppRadius {
    static let sm: CGFloat = 6
    static let md: CGFloat = 10
    static let xl: CGFloat = 16
    static let xxl: CGFloat = 20
}

extension Animation {
    /// Spring for state changes such as a switch flipping.
    static let appSpring = Animation.spring(response: 0.3, dampingFraction: 0.8)
    /// Quick ease for hover and press feedback.
    static let appQuick = Animation.easeOut(duration: 0.15)
}

// MARK: - Dynamic Theme Palette

private func activeThemeForColorResolution() -> RaptoTheme {
    ThemeManager.resolve(id: UserDefaults.standard.string(forKey: ThemeManager.defaultsKey))
}

extension NSColor {
    /// Window background matching the active theme (`windowBackgroundColor` for macOS Liquid Glass,
    /// matte carved base for Neumorphic). Computed per lookup so AppKit never reuses a cached color
    /// from a previously selected theme.
    static var neuBase: NSColor {
        activeThemeForColorResolution().palette.baseNSColor
    }
}

extension Color {
    /// Primary window surface colour for the active theme.
    static var neuBase: Color {
        activeThemeForColorResolution().palette.baseColor
    }

    /// Carved shadow on the dark side (bottom-right) for neumorphic themes.
    static var neuShadowDark: Color {
        activeThemeForColorResolution().palette.shadowDarkColor
    }

    /// Carved highlight on the light side (top-left) for neumorphic themes.
    static var neuShadowLight: Color {
        activeThemeForColorResolution().palette.shadowLightColor
    }

    /// Active theme accent: macOS control accent in macOS theme; indigo (light) / electric lime (dark) in Neumorphic.
    static var neuAccent: Color {
        activeThemeForColorResolution().palette.accentColor
    }

    /// Errors and destructive actions.
    static var neuRecording: Color {
        activeThemeForColorResolution().palette.recordingColor
    }

    static var neuWarning: Color {
        activeThemeForColorResolution().palette.warningColor
    }

    /// Supporting secondary text tuned to the active theme.
    static var neuTextSecondary: Color {
        activeThemeForColorResolution().palette.textSecondaryColor
    }
}

/// Lets the palette be used wherever a `ShapeStyle` is expected (`.fill(.neuAccent)`).
extension ShapeStyle where Self == Color {
    static var neuAccent: Color { Color.neuAccent }
    static var neuRecording: Color { Color.neuRecording }
    static var neuWarning: Color { Color.neuWarning }
    static var neuTextSecondary: Color { Color.neuTextSecondary }
}

// MARK: - Depth

/// How far a surface is pushed out of (or into) the base plane.
enum NeuDepth {
    case small, medium, large

    var offset: CGFloat {
        switch self {
        case .small: return 2
        case .medium: return 4
        case .large: return 6
        }
    }

    var radius: CGFloat {
        switch self {
        case .small: return 4
        case .medium: return 8
        case .large: return 14
        }
    }
}

enum NeuLevel: Equatable {
    case raised(NeuDepth)
    case inset(NeuDepth)
    case flat
}

// MARK: - Surface

struct NeuSurface<S: InsettableShape>: View {
    let shape: S
    var level: NeuLevel = .raised(.medium)

    @ObservedObject private var themeManager = ThemeManager.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        switch themeManager.current.surfaceStyle {
        case .liquidGlass:
            liquidGlassSurface
        case .neumorphism:
            neumorphicSurface
        }
    }

    @ViewBuilder
    private var liquidGlassSurface: some View {
        switch level {
        case .raised(let depth):
            let fill: Color = switch depth {
            case .small:
                isDark ? Color.white.opacity(0.07) : Color.white.opacity(0.92)
            case .medium, .large:
                isDark ? Color.white.opacity(0.055) : Color.white
            }
            let strokeAlpha: Double = contrast == .increased ? 0.35 : (isDark ? 0.11 : 0.08)
            shape
                .fill(fill)
                .overlay(shape.strokeBorder(Color.primary.opacity(strokeAlpha), lineWidth: contrast == .increased ? 1 : 0.5))
                .shadow(
                    color: isDark ? Color.black.opacity(0.22) : Color.black.opacity(0.05),
                    radius: depth == .small ? 2 : 6,
                    y: depth == .small ? 1 : 2
                )
        case .inset:
            shape
                .fill(Color.primary.opacity(isDark ? 0.065 : 0.05))
                .overlay(
                    shape.strokeBorder(
                        Color.primary.opacity(contrast == .increased ? 0.35 : (isDark ? 0.10 : 0.08)),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
                )
        case .flat:
            Color.clear
        }
    }

    private var neumorphicSurface: some View {
        let palette = themeManager.current.palette
        let base = palette.resolvedBaseColor(isDark: isDark)
        let darkShadow = palette.resolvedShadowDarkColor(isDark: isDark)
        let lightShadow = palette.resolvedShadowLightColor(isDark: isDark)

        return ZStack {
            switch level {
            case .raised(let depth):
                shape
                    .fill(base)
                    .shadow(color: darkShadow, radius: depth.radius, x: depth.offset, y: depth.offset)
                    .shadow(color: lightShadow, radius: depth.radius, x: -depth.offset, y: -depth.offset)
            case .inset(let depth):
                shape
                    .fill(
                        base
                            .shadow(.inner(color: darkShadow, radius: depth.radius * 0.6, x: depth.offset, y: depth.offset))
                            .shadow(.inner(color: lightShadow, radius: depth.radius * 0.6, x: -depth.offset, y: -depth.offset))
                    )
            case .flat:
                shape.fill(base)
            }

            // Soft relief alone is too faint for "Increase contrast" users.
            if contrast == .increased && level != .flat {
                shape.strokeBorder(Color.primary.opacity(0.45), lineWidth: 1)
            }
        }
    }
}

extension View {
    func neuRaised(cornerRadius: CGFloat = AppRadius.xl, depth: NeuDepth = .medium) -> some View {
        background(NeuSurface(shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous), level: .raised(depth)))
    }

    func neuInset(cornerRadius: CGFloat = AppRadius.md, depth: NeuDepth = .small) -> some View {
        background(NeuSurface(shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous), level: .inset(depth)))
    }

    func neuSurface<S: InsettableShape>(_ shape: S, level: NeuLevel) -> some View {
        background(NeuSurface(shape: shape, level: level))
    }
}

// MARK: - Icon Well

struct NeuIconWell: View {
    let icon: String
    var color: Color? = nil
    var size: CGFloat = 36

    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.32, style: .continuous)
        let resolvedColor = color ?? themeManager.current.palette.accentColor

        Image(systemName: icon)
            .font(.system(size: size * 0.44, weight: .medium))
            .foregroundStyle(resolvedColor)
            .frame(width: size, height: size)
            .background {
                if themeManager.current.isLiquidGlass {
                    shape
                        .fill(resolvedColor.opacity(0.14))
                        .overlay(shape.strokeBorder(resolvedColor.opacity(0.24), lineWidth: 0.5))
                } else {
                    NeuSurface(shape: shape, level: .inset(.small))
                }
            }
    }
}

// MARK: - Button

struct NeuButtonStyle: ButtonStyle {
    enum Kind {
        /// Accent-coloured primary action of a group.
        case primary
        case standard
        case destructive
    }

    var kind: Kind = .standard
    var cornerRadius: CGFloat = AppRadius.md
    /// Small 11pt variant for dense rows.
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        NeuButtonBody(configuration: configuration, kind: kind, cornerRadius: compact ? AppRadius.sm + 2 : cornerRadius, compact: compact)
    }

    private struct NeuButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let kind: Kind
        let cornerRadius: CGFloat
        let compact: Bool

        @ObservedObject private var themeManager = ThemeManager.shared
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorScheme) private var colorScheme

        private var isLiquidGlass: Bool { themeManager.current.isLiquidGlass }

        private var labelColor: Color {
            let palette = themeManager.current.palette
            let isDark = colorScheme == .dark
            guard isEnabled else { return palette.resolvedSecondaryTextColor(isDark: isDark).opacity(0.6) }
            if isLiquidGlass {
                switch kind {
                case .primary: return .white
                case .standard: return .primary
                case .destructive: return .red
                }
            } else {
                switch kind {
                case .primary: return palette.resolvedAccentColor(isDark: isDark)
                case .standard: return .primary
                case .destructive: return Color(nsColor: palette.recording.nsColor(isDark: isDark))
                }
            }
        }

        private var level: NeuLevel {
            if !isEnabled { return .flat }
            return configuration.isPressed ? .inset(.small) : .raised(.small)
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            configuration.label
                .font(compact ? .system(size: 11, weight: .medium) : .subheadline.weight(.medium))
                .foregroundStyle(labelColor)
                .padding(.horizontal, compact ? AppSpacing.sm + 2 : AppSpacing.lg)
                .padding(.vertical, compact ? 5 : 7)
                .background {
                    if isLiquidGlass {
                        liquidGlassButtonBackground(shape: shape)
                    } else {
                        NeuSurface(shape: shape, level: level)
                    }
                }
                .contentShape(shape)
                .scaleEffect(isLiquidGlass && configuration.isPressed ? 0.98 : 1)
                .animation(.appQuick, value: configuration.isPressed)
        }

        @ViewBuilder
        private func liquidGlassButtonBackground(shape: RoundedRectangle) -> some View {
            let isDark = colorScheme == .dark
            switch kind {
            case .primary:
                shape
                    .fill(
                        isEnabled
                            ? Color.accentColor.opacity(configuration.isPressed ? 0.82 : 1)
                            : Color.primary.opacity(0.10)
                    )
                    .overlay(
                        shape.strokeBorder(
                            Color.white.opacity(isEnabled ? 0.28 : 0),
                            lineWidth: 0.75
                        )
                    )
            case .standard:
                shape
                    .fill(
                        isDark
                            ? Color.white.opacity(configuration.isPressed ? 0.14 : 0.09)
                            : Color.white.opacity(configuration.isPressed ? 0.75 : 0.96)
                    )
                    .overlay(
                        shape.strokeBorder(Color.primary.opacity(isDark ? 0.14 : 0.12), lineWidth: 0.5)
                    )
                    .shadow(
                        color: isDark ? .clear : Color.black.opacity(0.06),
                        radius: 1.5,
                        y: 0.75
                    )
            case .destructive:
                shape
                    .fill(Color.red.opacity(configuration.isPressed ? 0.22 : 0.13))
                    .overlay(
                        shape.strokeBorder(Color.red.opacity(0.28), lineWidth: 0.5)
                    )
            }
        }
    }
}

extension ButtonStyle where Self == NeuButtonStyle {
    static var neu: NeuButtonStyle { NeuButtonStyle() }
    static var neuPrimary: NeuButtonStyle { NeuButtonStyle(kind: .primary) }
    static var neuDestructive: NeuButtonStyle { NeuButtonStyle(kind: .destructive) }
}

// MARK: - Toggle

struct NeuToggleStyle: ToggleStyle {
    /// Pushes the switch to the trailing edge (settings rows). Off: the switch hugs its label.
    var fillsWidth = false
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        NeuToggleBody(configuration: configuration, fillsWidth: fillsWidth, compact: compact)
    }

    private struct NeuToggleBody: View {
        let configuration: ToggleStyleConfiguration
        let fillsWidth: Bool
        let compact: Bool

        @ObservedObject private var themeManager = ThemeManager.shared
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            if themeManager.current.isLiquidGlass {
                HStack(spacing: AppSpacing.md) {
                    configuration.label
                    if fillsWidth {
                        Spacer(minLength: AppSpacing.md)
                    }
                    Toggle(isOn: configuration.$isOn) {
                        EmptyView()
                    }
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(compact ? .mini : .small)
                }
            } else {
                let palette = themeManager.current.palette
                HStack(spacing: AppSpacing.md) {
                    configuration.label
                    if fillsWidth {
                        Spacer(minLength: AppSpacing.md)
                    }
                    ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                        Capsule()
                            .fill(Color.clear)
                            .frame(width: compact ? 34 : 46, height: compact ? 20 : 26)
                            .neuSurface(Capsule(), level: .inset(.small))
                        Circle()
                            .fill(configuration.isOn ? palette.accentColor : palette.textSecondaryColor)
                            .frame(width: compact ? 12 : 18, height: compact ? 12 : 18)
                            .shadow(color: palette.shadowDarkColor, radius: 2, x: 1, y: 1)
                            .padding(4)
                    }
                    .opacity(isEnabled ? 1 : 0.45)
                    .animation(.appSpring, value: configuration.isOn)
                }
                .contentShape(Rectangle())
                .onTapGesture { configuration.isOn.toggle() }
                .accessibilityRepresentation {
                    Toggle(isOn: configuration.$isOn) { configuration.label }
                }
            }
        }
    }
}

extension ToggleStyle where Self == NeuToggleStyle {
    static var neu: NeuToggleStyle { NeuToggleStyle() }
}

// MARK: - Segmented Control

struct NeuSegmentedControl<T: Hashable>: View {
    @Binding var selection: T
    let options: [(value: T, label: String)]

    @ObservedObject private var themeManager = ThemeManager.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isLiquidGlass = themeManager.current.isLiquidGlass
        let palette = themeManager.current.palette
        let isDark = colorScheme == .dark

        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let isSelected = option.value == selection
                let pillShape = RoundedRectangle(cornerRadius: AppRadius.sm + 2, style: .continuous)
                Button {
                    selection = option.value
                } label: {
                    Text(option.label)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(
                            isLiquidGlass
                                ? (isSelected ? Color.primary : Color.secondary)
                                : (isSelected ? palette.accentColor : palette.textSecondaryColor)
                        )
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .padding(.horizontal, AppSpacing.sm)
                        .background {
                            if isLiquidGlass {
                                if isSelected {
                                    pillShape
                                        .fill(isDark ? Color.white.opacity(0.18) : Color.white)
                                        .overlay(
                                            pillShape.strokeBorder(
                                                Color.primary.opacity(isDark ? 0.14 : 0.08),
                                                lineWidth: 0.5
                                            )
                                        )
                                        .shadow(
                                            color: Color.black.opacity(isDark ? 0.25 : 0.10),
                                            radius: 2.5,
                                            y: 1
                                        )
                                }
                            } else {
                                NeuSurface(
                                    shape: pillShape,
                                    level: isSelected ? .raised(.small) : .flat
                                )
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(isLiquidGlass ? 3 : 4)
        .background {
            let trackShape = RoundedRectangle(cornerRadius: AppRadius.md + 2, style: .continuous)
            if isLiquidGlass {
                trackShape
                    .fill(Color.primary.opacity(isDark ? 0.09 : 0.065))
                    .overlay(trackShape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
            } else {
                NeuSurface(shape: trackShape, level: .inset(.small))
            }
        }
        .animation(.appQuick, value: selection)
    }
}

#Preview {
    VStack(spacing: 24) {
        HStack(spacing: 16) {
            NeuIconWell(icon: "square.grid.3x3")
            Button("Save") {}.buttonStyle(.neuPrimary)
            Button("Clear") {}.buttonStyle(.neu)
        }
        Toggle("Launch at Login", isOn: .constant(true)).toggleStyle(.neu)
        NeuSegmentedControl(
            selection: .constant("a"),
            options: [(value: "a", label: "Small"), (value: "b", label: "Medium"), (value: "c", label: "Large")]
        )
    }
    .padding(32)
    .frame(width: 420)
    .background(Color.neuBase)
}
