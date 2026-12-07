import Testing
import Foundation
@testable import Rapto

@Suite("Theme Manager")
struct ThemeManagerTests {

    @Test("Resolves built-in themes by ID and falls back to Liquid Glass for unknown IDs")
    func resolveAndFallback() {
        #expect(ThemeManager.resolve(id: nil) == .liquidGlass)
        #expect(ThemeManager.resolve(id: RaptoTheme.liquidGlassID) == .liquidGlass)
        #expect(ThemeManager.resolve(id: RaptoTheme.neumorphismID) == .neumorphism)
        #expect(ThemeManager.resolve(id: "future-contributor-theme") == .liquidGlass)
    }

    @Test("ThemeManager persists selected theme and supports registering contributor themes")
    @MainActor
    func persistsSelectionAndRegistersThemes() {
        let suiteName = "app.rapto.tests.theme.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = ThemeManager(defaults: defaults)
        #expect(manager.current == .liquidGlass)

        manager.select(.neumorphism)
        #expect(manager.current == .neumorphism)
        #expect(defaults.string(forKey: ThemeManager.defaultsKey) == RaptoTheme.neumorphismID)

        let custom = RaptoTheme(
            id: "monochrome",
            name: "Monochrome",
            subtitle: "Test contributor theme",
            surfaceStyle: .neumorphism,
            palette: RaptoTheme.neumorphism.palette,
            metrics: RaptoTheme.neumorphism.metrics
        )
        manager.register(custom)
        #expect(manager.themes.contains(custom))

        manager.select(id: "monochrome")
        #expect(manager.current == custom)

        // Reloading with the same catalog restores the stored choice
        let reloaded = ThemeManager(themes: manager.themes, defaults: defaults)
        #expect(reloaded.current == custom)

        // Reloading without the custom theme falls back cleanly
        let fallback = ThemeManager(defaults: defaults)
        #expect(fallback.current == .liquidGlass)
    }

    @Test("SettingsBackup includes appTheme and SettingsSearch finds visual themes")
    func backupAndSearchIncludeAppTheme() {
        #expect(SettingsBackup.settingKeys.contains(ThemeManager.defaultsKey))
        let macOSResults = SettingsSearch.filter(query: "macOS")
        #expect(macOSResults.contains { $0.id == "appearance.visualStyle" && $0.tab == .appearance })
        let neuResults = SettingsSearch.filter(query: "Neumorphic")
        #expect(neuResults.contains { $0.id == "appearance.visualStyle" && $0.tab == .appearance })
    }
}
