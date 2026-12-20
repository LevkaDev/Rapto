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

    @Test("Import restores spacing without losing a resized divider or offsetting the next change", arguments: [0.7, 0.75])
    func restoredGaps(share: Double) throws {
        try withStore { defaults, file, app in
            let manager = try #require(app.layoutManager)
            let display = app.screenManager.activeScreen()
            let id = app.screenManager.identifier(for: display)
            let area = app.screenManager.visibleCGFrame(for: display)
            let divider = area.minX + area.width * CGFloat(share)
            let key = ConfigurationKey.make(spaceID: space, screenID: id)
            let config = ScreenConfiguration(mode: .manualAssignment, templateID: selected.id)
            ScreenConfigurationStorage.save([key: config], to: defaults)
            defaults.set(4, forKey: "windowGap")
            defaults.set(4, forKey: "screenEdgeGap")
            let backup = try SettingsBackup.export(from: defaults, templatesFile: file, appVersion: "6.12")

            app.windowGap = 12
            app.screenEdgeGap = 8
            defaults.set(12, forKey: "windowGap")
            defaults.set(8, forKey: "screenEdgeGap")
            let inset = area.insetBy(dx: 8, dy: 8)
            var left = inset
            left.size.width = divider - 6 - inset.minX
            let right = CGRect(x: divider + 6, y: inset.minY, width: inset.maxX - divider - 6, height: inset.height)
            let otherWindow = WindowInfo(windowID: 902, ownerPID: 902, title: "", ownerName: "Other", frame: right)
            manager.existingWindowIDs = { [901, 902] }
            manager.setLayoutWithSlots(template: selected, slots: [
                Slot(id: selected.zones[0].id, index: 0, frame: left, windows: [window]),
                Slot(id: selected.zones[1].id, index: 1, frame: right, windows: [otherWindow])
            ], forScreenID: id, spaceID: space)
            manager.saveManualLayout(forSpaceID: space, screenID: id)
            try SettingsBackup.apply(SettingsBackup.read(backup), to: defaults, templatesFile: file)
            // The outgoing process can save its current frames after the import.
            manager.saveLayoutInfo(forSpaceID: space, screenID: id)
            manager.clearLayout(forScreenID: id)
            app.windowGap = AppState.loadedGap(forKey: "windowGap", from: defaults)
            app.screenEdgeGap = AppState.loadedGap(forKey: "screenEdgeGap", from: defaults)
            app.loadScreenConfigurations()

            let loaded = try #require(manager.loadSavedLayout(forSpaceID: space, screenID: id))
            #expect(loaded.wasRescaled && loaded.gapsChanged)
            let manual = try #require(manager.loadManualLayout(forSpaceID: space, screenID: id))
            let arrangement = try #require(manager.loadTemplateArrangement(selected.id, forSpaceID: space, screenID: id))
            #expect(manual.gapsChanged && arrangement.gapsChanged)
            for frames in [loaded.info.slots.compactMap(\.frame), manual.slots.map(\.frame), arrangement.slots.map(\.frame)] {
                try #require(frames.count == 2)
                #expect(abs(frames[0].minX - area.minX - 4) < 0.01)
                #expect(abs(frames[0].maxX - divider + 2) < 0.01)
                #expect(abs(frames[1].minX - divider - 2) < 0.01)
                #expect(abs(frames[1].maxX - area.maxX + 4) < 0.01)
            }
            try #require(manager.restoreLayout(
                from: loaded.info, template: selected, currentWindows: [window, otherWindow],
                forScreenID: id, spaceID: space, allowIdentityFallbackWithoutOverlap: true
            ))
            let restored = try #require(manager.state(forScreenID: id).slots.first)
            #expect(abs(restored.frame.maxX - divider + 2) < 0.01)
            manager.saveLayoutInfo(forSpaceID: space, screenID: id)
            #expect(manager.loadSavedLayout(forSpaceID: space, screenID: id)?.wasRescaled == false)
            let snap = SnapBackService(accessibilityService: app.accessibilityService, screenManager: app.screenManager,
                                       windowManager: app.windowManager, layoutManager: manager, observeMouseEvents: false)
            app.snapBackService = snap
            snap.enumerateWindowsProvider = { [window, otherWindow] }
            snap.setFrameHandler = { _, _ in true }
            app.screenConfigurations[ConfigurationKey.make(spaceID: app.spaceID(for: display), screenID: id)] = config
            app.setWindowGap(20)
            let slots = manager.state(forScreenID: id).slots
            try #require(slots.count == 2)
            #expect(slots.flatMap(\.windows).map(\.windowID) == [window.windowID, otherWindow.windowID])
            #expect(abs(slots[1].frame.minX - slots[0].frame.maxX - 20) < 0.01)
            #expect(abs(slots[0].frame.maxX - divider + 10) < 0.01)
            app.setScreenEdgeGap(0)
            let updated = manager.state(forScreenID: id).slots
            try #require(updated.count == 2)
            #expect(abs(updated[0].frame.minX - area.minX) < 0.01)
            #expect(abs(updated[1].frame.minX - divider - 10) < 0.01)
        }
    }

    @Test("An inactive desktop keeps the spacing of its frames across a switch out of Manual")
    func inactiveDesktopGaps() throws {
        try withStore { _, _, app in
            let manager = try #require(app.layoutManager)
            let display = app.screenManager.activeScreen()
            let id = app.screenManager.identifier(for: display)
            app.windowGap = 12
            app.screenEdgeGap = 4
            manager.setLayout(template: selected, windows: [window], forScreenID: id, spaceID: space)
            manager.saveLayoutInfo(forSpaceID: space, screenID: id)
            manager.clearLayout(forScreenID: id)
            app.windowGap = 4
            manager.saveManualLayoutFromSavedInfo(forSpaceID: space, screenID: id)
            app.windowGap = 0
            let snapshot = try #require(manager.loadManualLayout(forSpaceID: space, screenID: id))
            let frames = snapshot.slots.map(\.frame).sorted { $0.minX < $1.minX }
            try #require(frames.count == 2)
            #expect(abs(frames[1].minX - frames[0].maxX) < 0.01)
        }
    }

    @Test("Saving again before a deferred change must not label old frames with new gaps")
    func pendingGapsOnSecondSave() throws {
        try withStore { _, _, app in
            let manager = try #require(app.layoutManager)
            let id = app.screenManager.identifier(for: app.screenManager.activeScreen())
            app.windowGap = 4
            manager.setLayout(template: selected, windows: [window], forScreenID: id, spaceID: space)
            manager.saveLayoutInfo(forSpaceID: space, screenID: id)
            app.windowGap = 12
            // A second pause can save the same slots while macOS still hasn't confirmed the desktop.
            manager.saveLayoutInfo(forSpaceID: space, screenID: id)
            let loaded = try #require(manager.loadSavedLayout(forSpaceID: space, screenID: id))
            #expect(loaded.gapsChanged)
            let frames = loaded.info.slots.compactMap(\.frame).sorted { $0.minX < $1.minX }
            try #require(frames.count == 2)
            #expect(abs(frames[1].minX - frames[0].maxX - 12) < 0.01)
        }
    }

    @Test("A final save during import retains the verified gaps of an older layout")
    func legacySaveDuringImport() throws {
        try withStore { defaults, file, app in
            let manager = try #require(app.layoutManager)
            let id = app.screenManager.identifier(for: app.screenManager.activeScreen())
            let key = WindowLayoutManager.storageKey(forSpaceID: space, screenID: id)
            let incoming = try SettingsBackup.read(Data(#"{"app":"Rapto","format":1,"settings":{"windowGap":0,"screenEdgeGap":0}}"#.utf8))
            app.windowGap = 12
            app.screenEdgeGap = 8
            defaults.set(12, forKey: "windowGap")
            defaults.set(8, forKey: "screenEdgeGap")
            manager.setLayout(template: selected, windows: [window], forScreenID: id, spaceID: space)
            manager.saveLayoutInfo(forSpaceID: space, screenID: id)
            var older = try #require(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: id))
            older.gaps = nil
            defaults.set(try JSONEncoder().encode(older), forKey: key)
            manager.clearLayout(forScreenID: id)
            let restored = try #require(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: id))
            try #require(manager.restoreLayout(from: restored, template: selected, currentWindows: [window],
                                               forScreenID: id, spaceID: space, allowIdentityFallbackWithoutOverlap: true))
            try SettingsBackup.apply(incoming, to: defaults, templatesFile: file)
            manager.saveLayoutInfo(forSpaceID: space, screenID: id)
            app.windowGap = 0
            app.screenEdgeGap = 0
            let saved = try #require(manager.loadSavedLayout(forSpaceID: space, screenID: id))
            #expect(saved.gapsChanged)
            let frames = saved.info.slots.compactMap(\.frame).sorted { $0.minX < $1.minX }
            try #require(frames.count == 2)
            #expect(abs(frames[1].minX - frames[0].maxX) < 0.01)
        }
    }

    @Test("An old desktop with unknown spacing does not overlap after an explicit gap edit")
    func differentLegacyGaps() throws {
        try withStore { _, _, app in
            let manager = try #require(app.layoutManager)
            let id = app.screenManager.identifier(for: app.screenManager.activeScreen())
            app.windowGap = 4
            manager.setLayout(template: selected, windows: [window], forScreenID: id, spaceID: space)
            manager.saveManualLayout(forSpaceID: space, screenID: id)
            var older = try #require(manager.loadManualLayout(forSpaceID: space, screenID: id))
            older.gaps = nil
            app.windowGap = 8
            try #require(manager.restoreManualLayout(older, template: selected, currentWindows: [window],
                                                     forScreenID: id, spaceID: space))
            let previous = app.screenManager.currentGaps
            app.windowGap = 0
            manager.rescaleFrames(forScreenIDs: [id], fromGaps: previous)
            let slots = manager.state(forScreenID: id).slots
            try #require(slots.count == 2)
            #expect(abs(slots[1].frame.minX - slots[0].frame.maxX) < 0.01)
        }
    }

    @Test("Older frames stay in place unless a previous gap is known")
    func legacyGaps() throws {
        try withStore { defaults, _, app in
            let manager = try #require(app.layoutManager)
            let display = app.screenManager.activeScreen()
            let id = app.screenManager.identifier(for: display)
            let area = app.screenManager.visibleCGFrame(for: display)
            let left = CGRect(x: area.minX, y: area.minY, width: area.width / 2, height: area.height)
            let saved = SavedLayoutInfo(templateID: selected.id, slots: [
                .init(slotID: selected.zones[0].id, index: 0, ownerName: nil, bundleIdentifier: nil,
                      frame: left, groupBundleIDs: nil, groupPIDs: nil)
            ], visibleFrame: area)
            let key = WindowLayoutManager.storageKey(forSpaceID: space, screenID: id)
            defaults.set(try JSONEncoder().encode(saved), forKey: key)
            app.windowGap = 12
            app.screenEdgeGap = 0
            let unchanged = try #require(manager.loadSavedLayout(forSpaceID: space, screenID: id))
            #expect(!unchanged.wasRescaled)
            #expect(unchanged.info.slots.first?.frame == left)
            let deferred = try #require(manager.loadSavedLayout(
                forSpaceID: space, screenID: id, fromGaps: .init(windowGap: 0, screenEdgeGap: 0)
            ))
            #expect(deferred.wasRescaled)
            let adjusted = try #require(deferred.info.slots.first?.frame)
            #expect(abs(adjusted.maxX - left.maxX + 6) < 0.01)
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
