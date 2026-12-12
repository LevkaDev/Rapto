import AppKit
import Testing
@testable import Rapto

@MainActor
@Suite("Manual layouts after importing settings")
struct SettingsRestorePriorityTests {
    private let space = "desktop-a"
    private let screen = "display-left"
    private let selected = PredefinedTemplates.halvesVertical
    private let other = PredefinedTemplates.halvesHorizontal
    private let window = WindowInfo(
        windowID: 901, ownerPID: 901, title: "Test", ownerName: "Test",
        bundleIdentifier: "app.test", frame: CGRect(x: 0, y: 0, width: 700, height: 600)
    )

    private func withStore(_ body: (UserDefaults, URL, AppState) throws -> Void) rethrows {
        let store = TestDefaults(prefix: "rapto.restore")
        let folder = URL(fileURLWithPath: store.name)
        defer {
            store.remove()
            try? FileManager.default.removeItem(at: folder)
        }
        let app = AppState(startServices: false)
        app.layoutManager.storageDefaults = store.defaults
        app.layoutManager.existingWindowIDs = { [901] }
        try body(store.defaults, folder.appendingPathComponent("custom_templates.json"), app)
    }

    private func archive(_ defaults: UserDefaults, _ file: URL, templateID: UUID) throws -> SettingsBackup.Archive {
        let key = ConfigurationKey.make(spaceID: space, screenID: screen)
        let config = ScreenConfiguration(mode: .manualAssignment, templateID: templateID)
        ScreenConfigurationStorage.save([key: config], to: defaults)
        return try SettingsBackup.read(SettingsBackup.export(from: defaults, templatesFile: file, appVersion: "6.9"))
    }

    private func remember(_ template: GridTemplate, in manager: WindowLayoutManager) {
        manager.setLayout(template: template, windows: [window], forScreenID: screen, spaceID: space)
        manager.updateSlotFrame(0, frame: window.frame, forScreenID: screen)
        manager.saveManualLayout(forSpaceID: space, screenID: screen)
        manager.saveLayoutInfo(forSpaceID: space, screenID: screen)
        manager.clearLayout(forScreenID: screen)
    }

    @Test("Import skips both conflicting histories and keeps the arrangement for an explicit layout switch")
    func conflictingHistories() throws {
        try withStore { defaults, file, app in
            let backup = try archive(defaults, file, templateID: selected.id)
            let manager = try #require(app.layoutManager)
            let key = ConfigurationKey.make(spaceID: space, screenID: screen)
            ScreenConfigurationStorage.save([key: ScreenConfiguration(mode: .manualAssignment, templateID: other.id)], to: defaults)
            remember(other, in: manager)
            #expect(manager.loadManualLayout(forSpaceID: space, screenID: screen)?.templateID == other.id)
            #expect(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen)?.templateID == other.id)

            try SettingsBackup.apply(backup, to: defaults, templatesFile: file)
            app.loadScreenConfigurations()
            #expect(app.screenConfigurations[key]?.templateID == selected.id)
            #expect(manager.loadManualLayout(forSpaceID: space, screenID: screen) == nil)
            #expect(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen) == nil)
            #expect(manager.loadTemplateArrangement(other.id, forSpaceID: space, screenID: screen) != nil)
            #expect(!app.restoreManualLayoutState(
                spaceID: space, screenID: screen, screen: app.screenManager.activeScreen(), windowsOnScreen: [window]
            ))
            #expect(!manager.hasActiveLayout(forScreenID: screen))
        }
    }

    @Test("A matching layout retains the window positions recorded after export")
    func matchingHistory() throws {
        try withStore { defaults, file, app in
            let backup = try archive(defaults, file, templateID: selected.id)
            let manager = try #require(app.layoutManager)
            remember(selected, in: manager)
            try SettingsBackup.apply(backup, to: defaults, templatesFile: file)
            app.loadScreenConfigurations()
            let kept = try #require(manager.loadManualLayout(forSpaceID: space, screenID: screen))
            #expect(kept.slots.first?.windowIDs == [window.windowID])
            #expect(kept.slots.first?.frame == window.frame)
            let saved = try #require(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen))
            #expect(saved.slots.first?.frame == window.frame)
            #expect(app.restoreManualLayoutState(
                spaceID: space, screenID: screen, screen: app.screenManager.activeScreen(), windowsOnScreen: [window]
            ))
            #expect(manager.state(forScreenID: screen).template?.id == selected.id)
        }
    }

    @Test("A shared legacy snapshot stays available to the other display")
    func sharedLegacyHistory() throws {
        try withStore { defaults, file, app in
            let backup = try archive(defaults, file, templateID: selected.id)
            let legacy = SavedLayoutInfo(templateID: other.id, slots: [])
            defaults.set(try JSONEncoder().encode(legacy), forKey: "savedLayoutInfo_v3_\(space)")
            try SettingsBackup.apply(backup, to: defaults, templatesFile: file)
            app.loadScreenConfigurations()
            let manager = try #require(app.layoutManager)
            #expect(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen) == nil)
            #expect(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: "display-right")?.templateID == other.id)
        }
    }

    @Test("Switching an inactive desktop to Auto keeps its fresh return to Manual")
    func keepsNewReturnSnapshot() throws {
        try withStore { defaults, file, app in
            let backup = try archive(defaults, file, templateID: selected.id)
            let manager = try #require(app.layoutManager)
            remember(selected, in: manager)
            manager.removeManualLayout(forSpaceID: space, screenID: screen)
            try SettingsBackup.apply(backup, to: defaults, templatesFile: file)
            app.loadScreenConfigurations()
            manager.saveManualLayoutFromSavedInfo(forSpaceID: space, screenID: screen)
            manager.setLayout(template: other, windows: [window], forScreenID: screen, spaceID: space)
            manager.saveLayoutInfo(forSpaceID: space, screenID: screen)
            #expect(manager.loadManualLayout(forSpaceID: space, screenID: screen)?.templateID == selected.id)
            #expect(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen)?.templateID == other.id)
        }
    }

    @Test("The Manual panel changes the choice that travels in a backup, even in Manual mode")
    func panelUpdatesExportedChoice() throws {
        try withStore { defaults, file, app in
            let display = app.screenManager.activeScreen()
            let id = app.screenManager.identifier(for: display)
            let desktop = app.spaceID(for: display)
            let key = ConfigurationKey.make(spaceID: desktop, screenID: id)
            app.screenConfigurations[key] = ScreenConfiguration(mode: .manualAssignment, templateID: other.id)
            app.layoutManager.setLayout(template: selected, windows: [window], forScreenID: id, spaceID: desktop)
            app.enterManualKeepingLayout(on: display)
            let backup = try SettingsBackup.export(from: defaults, templatesFile: file, appVersion: "6.9")
            try SettingsBackup.apply(SettingsBackup.read(backup), to: defaults, templatesFile: file)
            app.loadScreenConfigurations()
            #expect(app.screenConfigurations[key]?.templateID == selected.id)
        }
    }

    @Test("A pending desktop survives restart and a later deliberate change ends the override")
    func delayedRestore() throws {
        try withStore { defaults, file, app in
            let backup = try archive(defaults, file, templateID: selected.id)
            let manager = try #require(app.layoutManager)
            try SettingsBackup.apply(backup, to: defaults, templatesFile: file)
            // The outgoing process can save its current layout before the CLI restarts Rapto.
            remember(other, in: manager)
            app.loadScreenConfigurations()
            app.loadScreenConfigurations()
            #expect(manager.importedManualTemplateID(forSpaceID: space, screenID: screen) == selected.id)
            #expect(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen) == nil)
            let exported = try SettingsBackup.export(from: defaults, templatesFile: file, appVersion: "6.9")
            #expect(!String(decoding: exported, as: UTF8.self).contains(SettingsBackup.pendingManualLayoutsKey))
            manager.setLayout(template: selected, windows: [window], forScreenID: screen, spaceID: space)
            manager.saveLayoutInfo(forSpaceID: space, screenID: screen)
            #expect(manager.loadManualLayout(forSpaceID: space, screenID: screen) == nil)
            #expect(manager.loadTemplateArrangement(other.id, forSpaceID: space, screenID: screen) != nil)
            remember(other, in: manager)
            app.loadScreenConfigurations()
            #expect(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen)?.templateID == other.id)
        }
    }

    @Test("A deleted custom layout cannot override the imported choice")
    func deletedLocalLayout() throws {
        try withStore { defaults, file, app in
            let custom = GridTemplate(name: "Saved", icon: "rectangle", zones: selected.zones)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode([custom]).write(to: file)
            let backup = try archive(defaults, file, templateID: custom.id)
            let manager = try #require(app.layoutManager)
            let deleted = GridTemplate(name: "Later", icon: "rectangle", zones: other.zones)
            remember(deleted, in: manager)
            try Data("[]".utf8).write(to: file)
            try SettingsBackup.apply(backup, to: defaults, templatesFile: file)
            app.customTemplates = try JSONDecoder().decode([GridTemplate].self, from: Data(contentsOf: file))
            app.loadScreenConfigurations()
            #expect(manager.importedManualTemplateID(forSpaceID: space, screenID: screen) == custom.id)
            #expect(manager.loadManualLayout(forSpaceID: space, screenID: screen) == nil)
            #expect(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen) == nil)
        }
    }

    @Test("An imported choice follows a disconnected display when its old number is migrated later")
    func delayedDisplayMigration() throws {
        try withStore { defaults, file, app in
            let old = ConfigurationKey.make(spaceID: space, screenID: "display-23")
            let config = ScreenConfiguration(mode: .manualAssignment, templateID: selected.id)
            ScreenConfigurationStorage.save([old: config], to: defaults)
            let backup = try SettingsBackup.export(from: defaults, templatesFile: file, appVersion: "6.9")
            let manager = try #require(app.layoutManager)
            remember(other, in: manager)
            try SettingsBackup.apply(SettingsBackup.read(backup), to: defaults, templatesFile: file)
            app.loadScreenConfigurations()
            #expect(manager.importedManualTemplateID(forSpaceID: space, screenID: "display-23") == selected.id)
            let moved = ScreenIDMigration.migrateConfigurations(["display-23": screen], rank: { _ in 1 }, defaults: defaults)
            #expect(moved == 1)
            app.loadScreenConfigurations()
            #expect(manager.importedManualTemplateID(forSpaceID: space, screenID: screen) == selected.id)
            #expect(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen) == nil)
        }
    }

    @Test("No explicit Manual choice leaves local histories alone")
    func noExplicitManualChoice() throws {
        try withStore { defaults, file, app in
            let key = ConfigurationKey.make(spaceID: space, screenID: screen)
            let manager = try #require(app.layoutManager)
            remember(other, in: manager)
            for config in [
                ScreenConfiguration(mode: .manualAssignment),
                ScreenConfiguration(mode: .manualAssignment, templateID: UUID()),
                ScreenConfiguration(mode: .autoTiling, templateID: selected.id),
                ScreenConfiguration(mode: .none, templateID: selected.id),
                ScreenConfiguration(mode: .dragSnap, templateID: selected.id)
            ] {
                ScreenConfigurationStorage.save([key: config], to: defaults)
                let backup = try SettingsBackup.export(from: defaults, templatesFile: file, appVersion: "6.9")
                try SettingsBackup.apply(SettingsBackup.read(backup), to: defaults, templatesFile: file)
                app.loadScreenConfigurations()
                #expect(manager.loadManualLayout(forSpaceID: space, screenID: screen)?.templateID == other.id)
                #expect(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen)?.templateID == other.id)
            }
        }
    }

    @Test("A failed import leaves a previous pending choice intact and a successful retry replaces it")
    func failedAndRepeatedImport() throws {
        try withStore { defaults, file, app in
            let second = try archive(defaults, file, templateID: other.id)
            let first = try archive(defaults, file, templateID: selected.id)
            try SettingsBackup.apply(first, to: defaults, templatesFile: file)
            app.loadScreenConfigurations()
            let manager = try #require(app.layoutManager)
            #expect(throws: (any Error).self) {
                try SettingsBackup.apply(second, to: defaults, templatesFile: file.appendingPathComponent("invalid"))
            }
            app.loadScreenConfigurations()
            #expect(manager.importedManualTemplateID(forSpaceID: space, screenID: screen) == selected.id)
            try SettingsBackup.apply(second, to: defaults, templatesFile: file)
            app.loadScreenConfigurations()
            #expect(manager.importedManualTemplateID(forSpaceID: space, screenID: screen) == other.id)
        }
    }

    @Test("Retired layout IDs reuse their equivalent current layout's window positions")
    func retiredLayoutAlias() throws {
        try withStore { defaults, file, app in
            let backup = try archive(defaults, file, templateID: PredefinedTemplates.retiredTwoOneTwoID)
            let manager = try #require(app.layoutManager)
            remember(PredefinedTemplates.centerSplitSidebars, in: manager)
            try SettingsBackup.apply(backup, to: defaults, templatesFile: file)
            app.loadScreenConfigurations()
            #expect(manager.loadManualLayout(forSpaceID: space, screenID: screen)?.slots.first?.frame == window.frame)
            #expect(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen)?.slots.first?.frame == window.frame)
        }
    }

    @Test("An explicit choice on an empty imported desktop survives restart")
    func emptyDesktopChoice() throws {
        try withStore { defaults, file, app in
            let display = app.screenManager.activeScreen()
            let id = app.screenManager.identifier(for: display)
            let desktop = app.spaceID(for: display)
            let key = ConfigurationKey.make(spaceID: desktop, screenID: id)
            let config = ScreenConfiguration(mode: .manualAssignment, templateID: selected.id)
            ScreenConfigurationStorage.save([key: config], to: defaults)
            let backup = try SettingsBackup.export(from: defaults, templatesFile: file, appVersion: "6.9")
            let manager = try #require(app.layoutManager)
            manager.setLayout(template: other, windows: [window], forScreenID: id, spaceID: desktop)
            manager.saveManualLayout(forSpaceID: desktop, screenID: id)
            manager.saveLayoutInfo(forSpaceID: desktop, screenID: id)
            manager.clearLayout(forScreenID: id)
            try SettingsBackup.apply(SettingsBackup.read(backup), to: defaults, templatesFile: file)
            app.loadScreenConfigurations()
            app.activeWindowsProvider = { [] }
            let choice = PredefinedTemplates.thirdsVertical
            app.applyTemplateToScreen(template: choice, screen: display)
            manager.clearLayout(forScreenID: id)
            app.loadScreenConfigurations()
            #expect(app.screenConfigurations[key]?.templateID == choice.id)
            #expect(manager.loadManualLayout(forSpaceID: desktop, screenID: id) == nil)
            #expect(manager.loadSavedLayoutInfo(forSpaceID: desktop, screenID: id)?.templateID == choice.id)
        }
    }
}
