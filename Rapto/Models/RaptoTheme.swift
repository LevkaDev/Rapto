//
//  RaptoTheme.swift
//  Rapto
//
//  Extensible theme definitions and central ThemeManager.
//  Built-in themes: macOS (default, native Liquid Glass) and Neumorphic (sculpted matte).
//  Contributors can add a new theme by defining a `RaptoTheme` value and appending it
//  to `RaptoTheme.builtInThemes`.
//

import AppKit
import Combine
import SwiftUI

/// High-level surface rendering language used by a theme.
nonisolated enum ThemeSurfaceStyle: String, Equatable, Hashable, Sendable {
    /// Native macOS 26 translucent Liquid Glass surfaces and system controls.
    case liquidGlass
    /// Tactile carved matte surfaces with dual directional shadows and signature accents.
    case neumorphism
}

/// Paired light and dark sRGB hex colors for a single semantic role.
nonisolated struct ThemeColorPair: Equatable, Hashable, Sendable {
    let lightHex: UInt32
    let darkHex: UInt32

    func hex(isDark: Bool) -> UInt32 {
        isDark ? darkHex : lightHex
    }

    func nsColor(isDark: Bool, alpha: CGFloat = 1) -> NSColor {
        let hex = self.hex(isDark: isDark)
        return NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }

    var dynamicNSColor: NSColor {
        let pair = self
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return pair.nsColor(isDark: isDark)
        }
    }

    var dynamicColor: Color {
        Color(nsColor: dynamicNSColor)
    }
}

/// Color tokens used across Settings and desktop overlays for a theme.
/// Optional tokens fall back to native macOS semantic colors when `nil`.
nonisolated struct ThemePalette: Equatable, Hashable, Sendable {
    /// Solid matte window & panel surface (nil = native macOS `windowBackgroundColor`).
    let surfaceBase: ThemeColorPair?
    /// Primary accent color (nil = native macOS `controlAccentColor`).
    let accent: ThemeColorPair?
    /// Secondary supporting text (nil = native macOS `secondaryLabelColor`).
    let textSecondary: ThemeColorPair?
    /// Recording / destructive action tint.
    let recording: ThemeColorPair
    /// Warning tint.
    let warning: ThemeColorPair
    /// Carved shadow on the dark side (bottom-right) for neumorphic relief.
    let shadowDark: ThemeColorPair
    /// Carved highlight on the light side (top-left) for neumorphic relief.
    let shadowLight: ThemeColorPair

    func resolvedBaseNSColor(isDark: Bool) -> NSColor {
        surfaceBase?.nsColor(isDark: isDark) ?? .windowBackgroundColor
    }

    func resolvedAccentNSColor(isDark: Bool) -> NSColor {
        accent?.nsColor(isDark: isDark) ?? .controlAccentColor
    }

    func resolvedSecondaryTextNSColor(isDark: Bool) -> NSColor {
        textSecondary?.nsColor(isDark: isDark) ?? .secondaryLabelColor
    }

    func resolvedBaseColor(isDark: Bool) -> Color {
        surfaceBase.map { Color(nsColor: $0.nsColor(isDark: isDark)) } ?? Color(nsColor: .windowBackgroundColor)
    }

    func resolvedAccentColor(isDark: Bool) -> Color {
        accent.map { Color(nsColor: $0.nsColor(isDark: isDark)) } ?? Color.accentColor
    }

    func resolvedSecondaryTextColor(isDark: Bool) -> Color {
        textSecondary.map { Color(nsColor: $0.nsColor(isDark: isDark)) } ?? Color.secondary
    }

    func resolvedShadowDarkColor(isDark: Bool) -> Color {
        Color(nsColor: shadowDark.nsColor(isDark: isDark))
    }

    func resolvedShadowLightColor(isDark: Bool) -> Color {
        Color(nsColor: shadowLight.nsColor(isDark: isDark))
    }

    var baseNSColor: NSColor {
        surfaceBase?.dynamicNSColor ?? .windowBackgroundColor
    }

    var baseColor: Color {
        surfaceBase?.dynamicColor ?? Color(nsColor: .windowBackgroundColor)
    }

    var accentNSColor: NSColor {
        accent?.dynamicNSColor ?? .controlAccentColor
    }

    var accentColor: Color {
        accent?.dynamicColor ?? Color.accentColor
    }

    var textSecondaryNSColor: NSColor {
        textSecondary?.dynamicNSColor ?? .secondaryLabelColor
    }

    var textSecondaryColor: Color {
        textSecondary?.dynamicColor ?? Color.secondary
    }

    var recordingColor: Color { recording.dynamicColor }
    var warningColor: Color { warning.dynamicColor }
    var shadowDarkColor: Color { shadowDark.dynamicColor }
    var shadowLightColor: Color { shadowLight.dynamicColor }
}

/// Corner radii shared by overlays and panels under a theme.
nonisolated struct ThemeMetrics: Equatable, Hashable, Sendable {
    let previewZoneRadius: CGFloat
    let panelRadius: CGFloat
    let controlRadius: CGFloat
}

/// Complete, self-contained visual theme for Rapto.
nonisolated struct RaptoTheme: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let name: String
    let subtitle: String
    let surfaceStyle: ThemeSurfaceStyle
    let palette: ThemePalette
    let metrics: ThemeMetrics

    static let liquidGlassID = "liquidGlass"
    static let neumorphismID = "neumorphism"

    /// Native macOS 26 Liquid Glass look across Settings and desktop overlays.
    static let liquidGlass = RaptoTheme(
        id: liquidGlassID,
        name: "macOS",
        subtitle: "Native macOS Liquid Glass and system controls",
        surfaceStyle: .liquidGlass,
        palette: ThemePalette(
            surfaceBase: nil,
            accent: nil,
            textSecondary: nil,
            recording: ThemeColorPair(lightHex: 0xD64545, darkHex: 0xFF6B6B),
            warning: ThemeColorPair(lightHex: 0xB7791F, darkHex: 0xFFB800),
            shadowDark: ThemeColorPair(lightHex: 0x000000, darkHex: 0x000000),
            shadowLight: ThemeColorPair(lightHex: 0xFFFFFF, darkHex: 0xFFFFFF)
        ),
        metrics: ThemeMetrics(
            previewZoneRadius: 18,
            panelRadius: 18,
            controlRadius: 10
        )
    )

    /// Rapto's signature sculpted matte look (electric lime in Dark Mode, indigo in Light Mode).
    static let neumorphism = RaptoTheme(
        id: neumorphismID,
        name: "Neumorphic",
        subtitle: "Sculpted matte surfaces with soft relief and Rapto accents",
        surfaceStyle: .neumorphism,
        palette: ThemePalette(
            surfaceBase: ThemeColorPair(lightHex: 0xE6E9EF, darkHex: 0x26262C),
            accent: ThemeColorPair(lightHex: 0x4F46E5, darkHex: 0xBFFF00),
            textSecondary: ThemeColorPair(lightHex: 0x566074, darkHex: 0x9A9AA3),
            recording: ThemeColorPair(lightHex: 0xD64545, darkHex: 0xFF6B6B),
            warning: ThemeColorPair(lightHex: 0xB7791F, darkHex: 0xFFB800),
            shadowDark: ThemeColorPair(lightHex: 0xC2C8D4, darkHex: 0x17171B),
            shadowLight: ThemeColorPair(lightHex: 0xFFFFFF, darkHex: 0x35353D)
        ),
        metrics: ThemeMetrics(
            previewZoneRadius: 16,
            panelRadius: 16,
            controlRadius: 10
        )
    )

    /// Every theme available in Settings → Appearance. Contributors can append new themes here.
    static let builtInThemes: [RaptoTheme] = [
        .liquidGlass,
        .neumorphism
    ]

    var isNeumorphic: Bool { surfaceStyle == .neumorphism }
    var isLiquidGlass: Bool { surfaceStyle == .liquidGlass }
}

// MARK: - Theme Manager

@MainActor
final class ThemeManager: ObservableObject {

    static let shared = ThemeManager()
    nonisolated static let defaultsKey = "appTheme"
    nonisolated static let didChangeNotification = Notification.Name("RaptoThemeDidChange")

    /// Registered themes shown in Settings → Appearance.
    @Published private(set) var themes: [RaptoTheme]

    /// Currently active theme. Changing it persists to `UserDefaults` and notifies live AppKit overlays.
    @Published private(set) var current: RaptoTheme

    private let defaults: UserDefaults

    init(
        themes: [RaptoTheme] = RaptoTheme.builtInThemes,
        defaults: UserDefaults = .standard
    ) {
        self.themes = themes
        self.defaults = defaults
        let storedID = defaults.string(forKey: Self.defaultsKey)
        self.current = Self.resolve(id: storedID, from: themes)
    }

    func select(_ theme: RaptoTheme) {
        select(id: theme.id)
    }

    func select(id: String) {
        let resolved = Self.resolve(id: id, from: themes)
        guard resolved != current else { return }
        defaults.set(resolved.id, forKey: Self.defaultsKey)
        current = resolved
        NotificationCenter.default.post(name: Self.didChangeNotification, object: resolved.id)
    }

    /// Registers an additional theme at runtime if its ID is not already present.
    func register(_ theme: RaptoTheme) {
        guard !themes.contains(where: { $0.id == theme.id }) else { return }
        themes.append(theme)
    }

    /// Resolves a stored theme ID against `available`, falling back safely to Liquid Glass (or the first theme).
    nonisolated static func resolve(id: String?, from available: [RaptoTheme] = RaptoTheme.builtInThemes) -> RaptoTheme {
        if let id, let match = available.first(where: { $0.id == id }) {
            return match
        }
        return available.first(where: { $0.id == RaptoTheme.liquidGlassID }) ?? available.first ?? .liquidGlass
    }
}
