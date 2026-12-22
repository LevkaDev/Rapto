import Foundation
import Testing
@testable import Rapto

@MainActor
@Suite("Shortcut preset edits")
struct HotkeyPresetStateTests {
    private let custom = HotkeyBinding(keyCode: 0x7A, modifiers: 0)

    @Test("Dropping any of the three shortcut writes restores the original Custom map byte for byte")
    func partialWrite() throws {
        for key in HotkeyPresetStorage.settingKeys {
            let domain = TestDefaults(prefix: "shortcut-write")
            defer { domain.remove() }
            let defaults = try #require(ShortcutWriteDefaults(suiteName: domain.name))
            let store = HotkeyPresetStorage(userDefaults: defaults)
            store.savePresetType(.custom)
            store.saveBasePresetType(.rapto)
            let data = try JSONEncoder().encode([HotkeyAction.focusLeft: HotkeyBinding.cleared])
            let original = Data(" ".utf8) + data
            defaults.set(original, forKey: "customHotkeyBindings")
            let old = store.loadState()
            try #require(old.bindings[.focusLeft] == nil)
            defaults.dropKey = key
            let vim = HotkeyPresetState(selecting: .vimStyle)
            #expect(store.save(vim, replacing: old) == .recoveryRequired)
            #expect(store.loadState() == old)
            #expect(defaults.data(forKey: "customHotkeyBindings") == original)
        }
    }

    @Test("A failed first edit leaves previously absent keys absent")
    func absentKeys() throws {
        let domain = TestDefaults(prefix: "shortcut-first-write")
        defer { domain.remove() }
        let defaults = try #require(ShortcutWriteDefaults(suiteName: domain.name))
        let store = HotkeyPresetStorage(userDefaults: defaults)
        let old = store.loadState()
        defaults.dropKey = "hotkeyPresetType"
        #expect(store.save(old.updating([.focusLeft: .cleared]), replacing: old) == .recoveryRequired)
        for key in HotkeyPresetStorage.settingKeys { #expect(defaults.object(forKey: key) == nil) }
    }

    @Test("A stale or failed edit does not migrate a legacy preset behind the user's back")
    func legacyPreset() throws {
        let domain = TestDefaults(prefix: "shortcut-legacy")
        defer { domain.remove() }
        let defaults = try #require(ShortcutWriteDefaults(suiteName: domain.name))
        let store = HotkeyPresetStorage(userDefaults: defaults)
        let rapto = HotkeyPresetState(selecting: .rapto)
        let vim = HotkeyPresetState(selecting: .vimStyle)
        defaults.set("Yabai", forKey: "hotkeyPresetType")
        #expect(store.save(vim, replacing: rapto) == .stale)
        #expect(defaults.string(forKey: "hotkeyPresetType") == "Yabai")
        defaults.dropKey = "hotkeyPresetType"
        let result = store.save(rapto, replacing: vim)
        #expect(result == .recoveryRequired)
        #expect(defaults.string(forKey: "hotkeyPresetType") == "Yabai")
    }

    @Test("An outdated read after writing cannot suppress the attempt to restore the previous bytes")
    func cachedRead() throws {
        let domain = TestDefaults(prefix: "shortcut-cached")
        defer { domain.remove() }
        let defaults = try #require(ShortcutWriteDefaults(suiteName: domain.name))
        let store = HotkeyPresetStorage(userDefaults: defaults)
        let old = store.loadState().updating([.focusLeft: .cleared])
        try #require(store.save(old, replacing: store.loadState()) == .saved)
        defaults.cachedBindings = defaults.data(forKey: "customHotkeyBindings")
        try #require(defaults.cachedBindings != nil)
        let result = store.save(HotkeyPresetState(selecting: .vimStyle), replacing: old)
        #expect(result == .recoveryRequired)
        defaults.cachedBindings = nil
        #expect(store.loadState() == old)
    }

    @Test("Rollback leaves a newer assignment alone")
    func concurrentEdit() throws {
        let domain = TestDefaults(prefix: "shortcut-newer")
        defer { domain.remove() }
        let defaults = try #require(ShortcutWriteDefaults(suiteName: domain.name))
        let store = HotkeyPresetStorage(userDefaults: defaults)
        let original = store.loadState()
        let newer = try JSONEncoder().encode([HotkeyAction.swapUp: custom])
        defaults.dropKey = "hotkeyPresetType"
        defaults.afterDrop = { [weak defaults] in defaults?.set(newer, forKey: "customHotkeyBindings") }
        let result = store.save(original.updating([.focusLeft: .cleared]), replacing: original)
        #expect(result == .recoveryRequired)
        #expect(defaults.data(forKey: "customHotkeyBindings") == newer)
        #expect(defaults.object(forKey: "hotkeyBasePresetType") == nil)
    }

    @Test("Even a failed rollback keeps the editor, active shortcuts and file guards on the last known preset")
    func failedRollback() throws {
        let domain = TestDefaults(prefix: "shortcut-rollback")
        defer { domain.remove() }
        let defaults = try #require(ShortcutWriteDefaults(suiteName: domain.name))
        let app = AppState(startServices: false)
        app.layoutManager.storageDefaults = defaults
        let store = HotkeyPresetStorage(userDefaults: defaults)
        let old = store.loadState().updating([.focusLeft: .cleared])
        try #require(store.save(old, replacing: store.loadState()) == .saved)
        app.activeHotkeyPreset = old.type
#if DEBUG
        let keys = TestHotkeys()
        keys.install(old.preset, on: app.hotkeyManager)
        let held = keys.held
#endif
        defaults.dropKey = "hotkeyPresetType"
        defaults.afterDrop = { [weak defaults] in defaults?.dropKey = "customHotkeyBindings" }
        let vim = HotkeyPresetState(selecting: .vimStyle)
        let visible = app.saveShortcutEdit(vim, replacing: old)
        let damaged = store.loadState()
        try #require(damaged != old)
        #expect(visible == old && app.shortcutEditorState == old)
        #expect(app.currentHotkeyPreset().bindings == old.bindings)
        #expect(app.activeHotkeyPreset == old.type)
#if DEBUG
        #expect(app.hotkeyManager.directional.matches(old.preset))
        #expect(keys.held == held && keys.releasedSinceInstall.isEmpty)
#endif
        #expect(app.settingsRecoveryMessage == ShortcutMessages.recovery)
        #expect(!app.canEditShortcuts)
        let file = URL(fileURLWithPath: domain.name).appendingPathComponent("missing.json")
        for command in [RaptoCommand.configImport(path: file.path), .configExport(path: file.path)] {
            let response = RaptoCommandExecutor.execute(command, appState: app)
            #expect(!response.ok && response.stderr == ShortcutMessages.recovery + "\n")
        }
        #expect(RaptoCommandExecutor.execute(.help, appState: app).ok)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        defaults.dropKey = nil
        #expect(app.saveShortcutEdit(old.reset(), replacing: damaged) == old)
        #expect(store.loadState() == damaged)
        #expect(app.shortcutEditorState == old)
        #expect(AppState(startServices: false).settingsRecoveryMessage == nil)
    }

    @Test("Choosing a style discards overrides and Reset restores the style the user customized")
    func selectAndReset() throws {
        let domain = TestDefaults(prefix: "shortcut-styles")
        defer { domain.remove() }
        let store = HotkeyPresetStorage(userDefaults: domain.defaults)
        let original = store.loadState()
        #expect(original.type == .rapto)
        let edited = original.updating([.restoreLayout: custom, .moveLeft: .cleared])
        try #require(store.save(edited, replacing: original) == .saved)
        #expect(store.loadPresetType() == .custom)
        #expect(store.loadBasePresetType() == .rapto)
        #expect(store.loadCustomBindings() == [.restoreLayout: custom, .moveLeft: .cleared])

        let vim = HotkeyPresetState(selecting: .vimStyle)
        try #require(store.save(vim, replacing: edited) == .saved)
        #expect(store.loadCurrentPreset().bindings == HotkeyPreset.vimStyle.bindings)
        #expect(store.loadCustomBindings() == [:])
        let customized = vim.updating([.focusUp: .cleared])
        try #require(store.save(customized, replacing: vim) == .saved)
        #expect(store.loadBasePresetType() == .vimStyle)
        #expect(store.loadCurrentPreset().bindings[.focusUp] == nil)
        try #require(store.save(customized.reset(), replacing: customized) == .saved)
        #expect(store.loadState() == vim)
        #expect(store.loadCustomBindings() == [:])
    }

    @Test("Returning the last shortcut to its base also exits Custom")
    func lastOverride() throws {
        let original = HotkeyPresetState(selecting: .vimStyle)
        let baseKey = try #require(original.bindings[.focusLeft])
        let edited = original.updating([.focusLeft: custom, .applyTemplate1: .cleared])
        #expect(edited.overrides == [.focusLeft: custom])
        #expect(edited.updating([.focusLeft: baseKey]) == original)
        let extra = original.updating([.applyTemplate1: custom])
        #expect(extra.updating([.applyTemplate1: .cleared]) == original)
    }

    @Test("A complete map can swap two keys without changing other assignments or explicit clears")
    func swap() throws {
        let domain = TestDefaults(prefix: "shortcut-swap")
        defer { domain.remove() }
        let store = HotkeyPresetStorage(userDefaults: domain.defaults)
        store.savePresetType(.custom)
        store.saveBasePresetType(.vimStyle)
        let base = HotkeyPreset.vimStyle.bindings
        let redundant = try #require(base[.moveUp])
        store.saveCustomBindings([.restoreLayout: custom, .cycleGroupForward: .cleared, .moveUp: redundant])
        let old = store.loadState()
        var target = old.bindings
        target[.focusLeft] = old.bindings[.focusRight]
        target[.focusRight] = old.bindings[.focusLeft]
        let next = old.replacingBindings(target)
        #expect(next.base == .vimStyle)
        #expect(next.type == .custom)
        #expect(next.bindings == target)
        #expect(next.overrides.count == 4)
        #expect(next.overrides[.moveUp] == nil)
        #expect(next.overrides[.cycleGroupForward] == .cleared)
        #expect(next.overrides[.restoreLayout] == custom)
        try #require(store.save(next, replacing: old) == .saved)
        #expect(store.loadCurrentPreset().bindings == target)
    }

    @Test("Freeing the Window Flow shortcut leaves it unassigned until the user restores it",
          arguments: [HotkeyPresetType.rapto, .vimStyle], [false, true])
    func suppressedDefault(base: HotkeyPresetType, clear: Bool) throws {
        let app = AppState(startServices: false)
        let store = HotkeyPresetStorage(userDefaults: app.layoutManager.storageDefaults)
        let preset = HotkeyPreset.preset(for: base)
        let key = try #require(preset.bindings[.openWindowFlow])
        let focus = try #require(preset.bindings[.focusLeft])
        // A Custom preset saved before Window Flow was added has no entry for it.
        store.savePresetType(.custom)
        store.saveBasePresetType(base)
        store.saveCustomBindings([.focusLeft: key])
        app.activeHotkeyPreset = .custom
        let old = app.shortcutEditorState
        #expect(old.bindings[.openWindowFlow] == nil)
        let edited = app.saveShortcutEdit(old.updating([.swapUp: custom]), replacing: old)
        #expect(edited.overrides == [.focusLeft: key, .swapUp: custom])
        #expect(edited.bindings[.openWindowFlow] == nil)
        let next = edited.updating([.focusLeft: clear ? .cleared : focus])
        let released = app.saveShortcutEdit(next, replacing: edited)
        #expect(released.overrides[.openWindowFlow] == .cleared)
        #expect(app.currentHotkeyPreset().bindings[.openWindowFlow] == nil)
        let reopened = app.shortcutEditorState
        try #require(reopened == released)
        #expect(reopened.bindings[.focusLeft] == (clear ? nil : focus))
        #expect(reopened.reset().bindings == preset.bindings)

        let restored = app.saveShortcutEdit(reopened.updating([.openWindowFlow: key]), replacing: reopened)
        var expected = released.bindings
        expected[.openWindowFlow] = key
        #expect(restored.overrides[.openWindowFlow] == nil)
        #expect(restored.bindings[.swapUp] == custom)
        #expect(store.loadCurrentPreset().bindings == expected)
        #expect(app.currentHotkeyPreset().bindings == expected)
    }

    @Test("No edits leave absent keys and even redundant stored overrides alone")
    func noChanges() throws {
        let domain = TestDefaults(prefix: "shortcut-unchanged")
        defer { domain.remove() }
        let store = HotkeyPresetStorage(userDefaults: domain.defaults)
        let empty = store.loadState()
        try #require(store.save(empty.replacingBindings(empty.bindings), replacing: empty) == .saved)
        for key in HotkeyPresetStorage.settingKeys { #expect(domain.defaults.object(forKey: key) == nil) }

        store.savePresetType(.custom)
        store.saveBasePresetType(.vimStyle)
        let inherited = try #require(HotkeyPreset.vimStyle.bindings[.focusUp])
        store.saveCustomBindings([.focusUp: inherited, .moveDown: .cleared])
        let existing = store.loadState()
        let before = domain.defaults.dictionaryRepresentation() as NSDictionary
        let unchanged = existing.updating([.moveDown: .cleared, .focusUp: inherited])
        #expect(unchanged == existing)
        try #require(store.save(unchanged, replacing: existing) == .saved)
        #expect(domain.defaults.dictionaryRepresentation() as NSDictionary == before)
    }

    @Test("An outdated Custom editor cannot replace a newer Custom map")
    func staleEditor() throws {
        let domain = TestDefaults(prefix: "shortcut-editor")
        defer { domain.remove() }
        let store = HotkeyPresetStorage(userDefaults: domain.defaults)
        let editor = store.loadState().updating([.focusUp: .cleared])
        try #require(store.save(editor, replacing: store.loadState()) == .saved)
        let fresh = editor.updating([.moveDown: custom])
        try #require(store.save(fresh, replacing: editor) == .saved)
        #expect(store.save(editor.updating([.focusLeft: .cleared]), replacing: editor) == .stale)
        let app = AppState(startServices: false)
        app.layoutManager.storageDefaults = domain.defaults
        app.activeHotkeyPreset = fresh.type
        #expect(app.saveShortcutEdit(editor.reset(), replacing: editor) == fresh)
        #expect(app.settingsRecoveryMessage == nil)
        #expect(store.loadState() == fresh)
        let next = store.loadState().updating([.focusLeft: .cleared])
        try #require(store.save(next, replacing: fresh) == .saved)
        #expect(store.loadCurrentPreset().bindings[.moveDown] == custom)
        #expect(store.loadCurrentPreset().bindings[.focusUp] == nil)
    }

    @Test("An open editor cannot overwrite an import or change bindings before the restart")
    func importWhileEditing() {
        let app = AppState(startServices: false)
        let defaults = app.layoutManager.storageDefaults
        let previous = app.shortcutEditorState
        let before = defaults.dictionaryRepresentation() as NSDictionary
        for state in [AppState.SettingsImportState.importing, .awaitingRestart] {
            app.settingsImportState = state
            #expect(!app.canEditShortcuts)
            #expect(app.saveShortcutEdit(previous.updating([.focusUp: .cleared]), replacing: previous) == previous)
            #expect(defaults.dictionaryRepresentation() as NSDictionary == before)
            #expect(app.settingsRecoveryMessage == nil)
        }
        app.settingsImportState = .idle
        #expect(app.canEditShortcuts)
        #expect(app.saveShortcutEdit(previous.updating([.focusUp: .cleared]), replacing: previous).bindings[.focusUp] == nil)
    }

    @Test("An imported out-of-range key code has a readable fallback in Shortcuts")
    func invalidKeyCode() {
        let key = HotkeyBinding(keyCode: 65536, modifiers: 0)
        #expect(key.displayString == "Key 65536")
    }

    #if DEBUG
    @Test("Profile inspection refuses incomplete custom maps without migration or backup")
    func strictInspection() throws {
        let domain = TestDefaults(prefix: "shortcut-inspect")
        defer { domain.remove() }
        let store = HotkeyPresetStorage(userDefaults: domain.defaults)
        domain.defaults.set("Yabai", forKey: "hotkeyPresetType")
        #expect(store.profileState(active: .vimStyle)?.base == .vimStyle)
        #expect(store.profileState(active: .rapto) == nil)
        #expect(domain.defaults.string(forKey: "hotkeyPresetType") == "Yabai")
        store.saveCustomBindings([.restoreLayout: custom])
        #expect(store.profileState(active: .vimStyle) == nil)
        store.saveCustomBindings([:])
        #expect(store.profileState(active: .vimStyle)?.base == .vimStyle)
        store.savePresetType(.custom)
        store.saveBasePresetType(.vimStyle)
        store.saveCustomBindings([.focusLeft: .cleared])
        #expect(store.profileState(active: .custom) == store.loadState())
        for text in ["broken", #"["future",{"keyCode":1,"modifiers":256}]"#, #"["focus_left",{}]"#,
                     #"["focus_left",{"keyCode":1,"modifiers":256},"focus_left",{"keyCode":2,"modifiers":256}]"#] {
            domain.defaults.set(Data(text.utf8), forKey: "customHotkeyBindings")
            let before = domain.defaults.dictionaryRepresentation() as NSDictionary
            #expect(store.profileState(active: .custom) == nil)
            #expect(domain.defaults.dictionaryRepresentation() as NSDictionary == before)
        }
    }
    #endif
}
