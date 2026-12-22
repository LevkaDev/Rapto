#if DEBUG
import Combine
import Foundation
import Testing
@testable import Rapto

@MainActor
@Suite("Applying directional shortcuts")
struct ProfileShortcutTests {
    private let files = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let keys = TestHotkeys()

    private func copies() throws -> [URL] {
        let folder = RaptoStoragePaths(directory: root).safetyCopiesDirectory.appendingPathComponent("Profiles")
        return try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    }

    private func start() -> AppState {
        let app = AppState(startServices: false, customTemplateStorage: CustomTemplateStorage(storageDirectory: root))
        keys.install(.rapto, on: app.hotkeyManager)
        return app
    }

    private func mixed(_ key: String = "f18") throws -> ProfilePatch {
        try ProfilePatch(["shortcuts.focus_left": .string(key), "appearance.windowGap": .integer(12)])
    }

    @Test("Apply publishes each custom edit after verification, even when the preset type stays Custom")
    func custom() async throws {
        let app = start()
        defer { try? files.removeItem(at: root) }
        let defaults = app.layoutManager.storageDefaults
        let store = HotkeyPresetStorage(userDefaults: defaults)
        let original = store.loadState()
        let editor = original.updating([.restoreLayout: .cleared])
        try #require(store.save(editor, replacing: original) == .saved)
        app.activeHotkeyPreset = editor.type
        let before = defaults.data(forKey: "customHotkeyBindings")
        var observed: [HotkeyPresetState] = []
        let subscription = app.$activeHotkeyPreset.sink { _ in observed.append(store.loadState()) }
        defer { subscription.cancel() }
        let patch = try mixed("disabled")
        let preview = patch.preview(in: app)
        #expect(preview.stdout.contains("ctrl-alt-left (⌃⌥←) → disabled"))
        #expect(keys.requestsSinceInstall.isEmpty && keys.releasedSinceInstall.isEmpty)
        let reply = await patch.apply(in: app)
        try #require(reply.profileApplyV1 == .applied, "\(reply.stderr)")
        let after = editor.updating([.focusLeft: .cleared])
        #expect(observed == [editor, after])
        #expect(store.loadState() == after)
        #expect(app.hotkeyManager.directional.matches(after.preset))
        #expect(app.windowGap == 12 && keys.held.count == 11)
        #expect(SettingsProfile(appState: app).shortcuts["focus_left"] == "disabled")
        let copy = try #require(try copies().first)
        let backup = try SettingsBackup.read(Data(contentsOf: copy))
        #expect(backup.settings["customHotkeyBindings"] as? Data == before)
        #expect(backup.settings["hotkeyPresetType"] as? String == editor.type.rawValue)
        #expect(backup.settings["hotkeyBasePresetType"] as? String == editor.base.rawValue)
        #expect(store.save(editor.reset(), replacing: editor) == .stale)
        let second = await patch.apply(in: app)
        #expect(second.profileApplyV1 == .unchanged && observed.count == 2)
        #expect(try copies() == [copy])
        #expect(keys.requestsSinceInstall.isEmpty && keys.releasedSinceInstall.count == 1)
        let enable = try ProfilePatch(["shortcuts.focus_left": .string("ctrl-alt-left")])
        let restored = await enable.apply(in: app)
        #expect(restored.profileApplyV1 == .applied && observed == [editor, after, editor])
        #expect(app.windowGap == 12 && keys.held.count == 12)
        #expect(app.hotkeyManager.directional.matches(editor.preset))
    }

    @Test("A partial profile can free the Window Flow shortcut without assigning it to Window Flow",
          arguments: [HotkeyPresetType.rapto, .vimStyle])
    func windowFlow(base: HotkeyPresetType) async throws {
        let app = AppState(startServices: false, customTemplateStorage: CustomTemplateStorage(storageDirectory: root))
        defer { try? files.removeItem(at: root) }
        let store = HotkeyPresetStorage(userDefaults: app.layoutManager.storageDefaults)
        let preset = HotkeyPreset.preset(for: base)
        let key = try #require(preset.bindings[.openWindowFlow])
        let focus = try #require(preset.bindings[.focusLeft])
        let name = try #require(focus.profileName)
        store.savePresetType(.custom)
        store.saveBasePresetType(base)
        store.saveCustomBindings([.focusLeft: key])
        app.activeHotkeyPreset = .custom
        let old = store.loadState()
        keys.install(old.preset, on: app.hotkeyManager)
        try #require(old.bindings[.openWindowFlow] == nil && keys.held[key] != nil)

        let patch = try ProfilePatch(["shortcuts.focus_left": .string(name)])
        #expect(patch.preview(in: app).ok)
        #expect(store.loadState() == old)
        let reply = await patch.apply(in: app)
        try #require(reply.profileApplyV1 == .applied, "\(reply.stderr)")
        let saved = store.loadState()
        #expect(saved.base == base && saved.overrides == [.openWindowFlow: .cleared])
        #expect(saved.bindings[.openWindowFlow] == nil && saved.bindings[.focusLeft] == focus)
        #expect(keys.held[key] == nil && keys.held[focus] != nil)
        #expect(await patch.apply(in: app).profileApplyV1 == .unchanged)
        #expect(try copies().count == 1)
    }

    @Test("Check all final assignments, including omitted commands and layouts, before creating a copy")
    func conflicts() async throws {
        let app = start()
        defer { try? files.removeItem(at: root) }
        let key = try #require(HotkeyBinding(profileName: "f18"))
        app.templateHotkeys = [.init(templateID: UUID(), templateName: "private-name",
                                     keyCode: key.keyCode, modifiers: key.modifiers)]
        for name in ["ctrl-tab", "ctrl-alt-right", "ctrl-alt-s", "f18"] {
            let patch = try mixed(name)
            let preview = patch.preview(in: app)
            let reply = await patch.apply(in: app)
            #expect(reply.exitCode == 2 && reply.profileApplyV1 == .rejected)
            #expect(reply.stderr == preview.stderr && !reply.stderr.contains("private-name"))
        }
        let store = HotkeyPresetStorage(userDefaults: app.layoutManager.storageDefaults)
        store.savePresetType(.custom)
        app.activeHotkeyPreset = .custom
        for name in ["cmd-q", "ctrl-tab"] {
            store.saveCustomBindings([.restoreLayout: try #require(HotkeyBinding(profileName: name))])
            let reply = try await mixed("disabled").apply(in: app)
            #expect(reply.exitCode == 2, "\(reply.stderr)")
            #expect(reply.stderr.contains(name == "cmd-q" ? "reserved system" : "Restore Layout"), "\(reply.stderr)")
        }
        #expect(keys.requestsSinceInstall.isEmpty && keys.releasedSinceInstall.isEmpty && app.windowGap == 4)
        #expect(!files.fileExists(atPath: root.path))
    }

    @Test("A missing current shortcut is named even when a profile would remove it")
    func missingOnResume() async throws {
        let app = start()
        defer { try? files.removeItem(at: root) }
        let key = try #require(HotkeyBinding(profileName: "f18"))
        let first = try await mixed().apply(in: app)
        try #require(first.profileApplyV1 == .applied)
        let manager = app.hotkeyManager
        manager.suspendHotkeys()
        keys.rejected.insert(key)
        manager.resumeHotkeys()
        try #require(keys.held.count == 11 && keys.held[key] == nil)
        let requests = keys.requests.count
        let before = try copies()
        for field in ["focus_left", "swap_down"] {
            let patch = try ProfilePatch(["shortcuts." + field: .string("disabled"), "appearance.windowGap": .integer(8)])
            let preview = patch.preview(in: app)
            #expect(preview.ok && preview.stderr.contains("tiled windows"))
            let response = await patch.apply(in: app)
            #expect(response.profileApplyV1 == .rejected && response.exitCode == 1 && response.stdout.isEmpty)
            for result in [preview, response] {
                #expect(result.stderr.contains("Focus Left") && result.stderr.contains("f18"))
            }
        }
        #expect(keys.requests.count == requests && app.windowGap == 12)
        #expect(try copies() == before)
        let unchanged = try mixed()
        #expect(await unchanged.apply(in: app).profileApplyV1 == .rejected)
        let conflict = try mixed("ctrl-tab")
        #expect(conflict.preview(in: app).exitCode == 2)
        #expect(await conflict.apply(in: app).exitCode == 2)
        let gaps = try ProfilePatch(["appearance.windowGap": .integer(8)])
        #expect(!gaps.preview(in: app).stderr.contains("Focus Left"))
        #expect(await gaps.apply(in: app).profileApplyV1 == .applied)
        #expect(app.windowGap == 8 && keys.requests.count == requests)
    }

    @Test("Retry restores just the missing exclusive shortcut after each kind of suspension",
          arguments: ["pause", "recording", "passthrough"])
    func retry(_ reason: String) async throws {
        let app = start()
        defer { try? files.removeItem(at: root) }
        let patch = try mixed()
        try #require(await patch.apply(in: app).profileApplyV1 == .applied)
        let manager = app.hotkeyManager
        let key = try #require(HotkeyBinding(profileName: "f18"))
        let before = app.shortcutEditorState
        let backup = try copies()
        switch reason {
        case "pause":
            app.isPaused = true
            app.checkPassthroughState()
        case "recording":
            app.isRecordingShortcut = true
        default:
            app.passthroughApps = ["example.terminal"]
            app.checkPassthroughState(frontmostBundleID: "example.terminal")
        }
        try #require(manager.isSuspended && keys.held.isEmpty)
        let preview = patch.preview(in: app)
        #expect(preview.ok && !preview.stderr.contains("unavailable"))
        #expect(preview.stderr.contains(reason == "passthrough" ? "terminal" : reason))
        #expect(await patch.apply(in: app).profileApplyV1 == .rejected)
        keys.rejected.insert(key)
        app.isPaused = false
        app.isRecordingShortcut = false
        app.checkPassthroughState(frontmostBundleID: "example.editor")
        let missing = DirectionalHotkeys.Unavailable(key: key, needsRestart: false)
        try #require(!manager.isSuspended && manager.directional.unavailable == [.focusLeft: missing])
        let held = keys.held
        let count = keys.requests.count
        let released = keys.released
        try #require(held.count == 11)
        app.retryShortcut(.focusLeft, key: key)
        #expect(manager.directional.unavailable == [.focusLeft: missing] && keys.held == held)
        keys.rejected.remove(key)
        app.retryShortcut(.focusLeft, key: key)
        #expect(manager.directional.unavailable.isEmpty && manager.directional.matches(before.preset))
        app.retryShortcut(.focusLeft, key: key)
        #expect(keys.requests.count == count + 2 && keys.released == released)
        #expect(keys.requests.suffix(2).allSatisfy { $0.key == key && $0.exclusive })
        #expect(keys.held.filter { $0.key != key } == held)
        #expect(!patch.preview(in: app).stderr.contains("Focus Left"))
        #expect(await patch.apply(in: app).profileApplyV1 == .unchanged)
        #expect(try copies() == backup && app.shortcutEditorState == before)
    }

    @Test("Switching apps during recording and recovering settings both prevent a retry")
    func overlappingSuspensions() throws {
        let app = start()
        defer { try? files.removeItem(at: root) }
        let key = try #require(HotkeyPreset.rapto.bindings[.focusLeft])
        app.passthroughApps = ["example.terminal"]
        keys.rejected.insert(key)
        app.checkPassthroughState(frontmostBundleID: "example.terminal")
        app.isRecordingShortcut = true
        app.checkPassthroughState(frontmostBundleID: "example.editor")
        app.retryShortcut(.focusLeft, key: key)
        #expect(app.hotkeyManager.isSuspended && keys.requestsSinceInstall.isEmpty && keys.held.isEmpty)
        app.isRecordingShortcut = false
        #expect(app.hotkeyManager.directional.unavailable[.focusLeft]?.key == key)
        keys.rejected.removeAll()
        let count = keys.requests.count
        app.profileRecoveryRequired = true
        app.retryShortcut(.focusLeft, key: key)
        app.profileRecoveryRequired = false
        app.settingsImportState = .awaitingRestart
        app.retryShortcut(.focusLeft, key: key)
        #expect(keys.requests.count == count && keys.held[key] == nil)
    }

    @Test("A failed unregister blocks dispatch and requests a restart instead of another registration")
    func uncertainOnResume() async throws {
        let app = start()
        defer { try? files.removeItem(at: root) }
        let manager = app.hotkeyManager
        let key = try #require(HotkeyPreset.rapto.bindings[.focusLeft])
        let oldID = try #require(keys.held[key])
        keys.stuck.insert(key)
        manager.suspendHotkeys()
        manager.resumeHotkeys()
        #expect(!manager.directional.dispatch(id: oldID))
        #expect(manager.directional.unavailable[.focusLeft]?.needsRestart == true)
        let count = keys.requests.count
        let patch = try mixed()
        let preview = patch.preview(in: app)
        let reply = await patch.apply(in: app)
        #expect(preview.ok && reply.profileApplyV1 == .rejected)
        #expect(reply.stderr.contains("Focus Left") && reply.stderr.contains("Restart"))
        #expect(preview.stderr.contains(reply.stderr))
        app.retryShortcut(.focusLeft, key: key)
        #expect(keys.requests.count == count && app.windowGap == 4)
        keys.stuck.remove(key)
        manager.suspendHotkeys()
        manager.resumeHotkeys()
        #expect(manager.directional.unavailable.isEmpty && manager.directional.matches(.rapto))
    }

    @Test("Losing a shortcut while backing up cancels the write and reports the current shortcut")
    func missingDuringBackup() async throws {
        let app = start()
        defer { try? files.removeItem(at: root) }
        let key = try #require(HotkeyPreset.rapto.bindings[.moveRight])
        let reply = try await mixed().apply(in: app) { _ in
            app.isRecordingShortcut = true
            keys.rejected.insert(key)
            app.isRecordingShortcut = false
        }
        #expect(reply.profileApplyV1 == .rejected && reply.stderr.contains("Move Right"))
        #expect(try copies().isEmpty)
        #expect(app.windowGap == 4 && app.activeHotkeyPreset == .rapto)
    }

    @Test("Suspended shortcuts block writes including matching assignments while preview stays available")
    func suspended() async throws {
        let app = start()
        defer { try? files.removeItem(at: root) }
        let manager = app.hotkeyManager
        manager.suspendHotkeys()
        for key in ["f18", "ctrl-alt-left"] {
            let patch = try mixed(key)
            let preview = patch.preview(in: app)
            #expect(preview.ok && preview.stderr.contains("Resume shortcuts"))
            let response = await patch.apply(in: app)
            #expect(response.profileApplyV1 == .rejected && response.stderr.contains("Resume shortcuts"))
        }
        #expect(app.windowGap == 4 && keys.held.isEmpty && !files.fileExists(atPath: root.path))
        manager.resumeHotkeys()
        #expect(manager.directional.matches(.rapto))
    }

    @Test("Recheck suspension, layout shortcuts and the preset after preparing a copy", arguments: [0, 1, 2, 3])
    func race(_ kind: Int) async throws {
        let app = start()
        defer { try? files.removeItem(at: root) }
        let reply = try await mixed().apply(in: app) { _ in
            switch kind {
            case 0: app.hotkeyManager.suspendHotkeys()
            case 1: app.templateHotkeys = [.init(templateID: UUID(), templateName: "", keyCode: 0x4F, modifiers: 0)]
            case 2: app.activeHotkeyPreset = .vimStyle
            default: app.layoutManager.storageDefaults.set("new", forKey: "customHotkeyBindings")
            }
        }
        #expect(reply.profileApplyV1 == .rejected)
        #expect(try copies().isEmpty)
        #expect(app.windowGap == 4 && keys.requestsSinceInstall.isEmpty)
    }

    @Test("Failure to reserve a shortcut blocks other changes and reports any unverified cleanup", arguments: [false, true])
    func registration(_ stuck: Bool) async throws {
        let app = start()
        defer { try? files.removeItem(at: root) }
        let a = try #require(HotkeyBinding(profileName: "f18"))
        let b = try #require(HotkeyBinding(profileName: "f19"))
        let before = keys.held
        if stuck { keys.stuck.insert(a) }
        keys.rejected.insert(b)
        let patch = try ProfilePatch(["shortcuts.focus_left": .string("f18"), "shortcuts.swap_up": .string("f19"),
                                      "appearance.windowGap": .integer(12)])
        let reply = await patch.apply(in: app)
        #expect(app.windowGap == 4 && app.screenManager.windowGap == 4)
        #expect(app.activeHotkeyPreset == .rapto)
        #expect(app.layoutManager.storageDefaults.object(forKey: "customHotkeyBindings") == nil)
        #expect(reply.exitCode == 1 && reply.stdout.isEmpty)
        #expect(app.profileRecoveryNotice == (stuck ? ProfilePatch.recoveryMessage : nil))
        #expect(app.canSetBothGaps)
        if stuck {
            #expect(reply.profileApplyV1 == .recoveryRequired)
            let old = HotkeyPresetState(selecting: .rapto)
            #expect(app.shortcutRecoveryState == old)
            #expect(app.saveShortcutEdit(HotkeyPresetState(selecting: .vimStyle), replacing: old) == old)
            let copy = try #require(try copies().first)
            let path = try #require(reply.stderr.components(separatedBy: "Safety copy: ").last)
            let reported = URL(fileURLWithPath: path.trimmingCharacters(in: .newlines))
            #expect(reply.stderr.contains("shortcuts"))
            #expect(reported.resolvingSymlinksInPath() == copy.resolvingSymlinksInPath())
            keys.stuck.removeAll()
        } else {
            #expect(reply.profileApplyV1 == .rejected && reply.stderr.contains("could not register f19"))
            #expect(try copies().isEmpty && keys.held == before)
            #expect(app.hotkeyManager.directional.matches(.rapto))
        }
    }

    @Test("Failed shortcut saves block settings files, including a profile already preparing its copy")
    func failedEditDuringBackup() async throws {
        let domain = TestDefaults(prefix: "shortcut-backup")
        defer { domain.remove() }
        let app = start()
        defer { try? files.removeItem(at: root) }
        let defaults = try #require(ShortcutWriteDefaults(suiteName: domain.name))
        app.layoutManager.useTemporaryDefaults(defaults, domain: domain.name)
        let patch = try mixed()
        let reply = await patch.apply(in: app) { _ in
            let old = app.shortcutEditorState
            defaults.dropKey = "hotkeyPresetType"
            let visible = app.saveShortcutEdit(old.updating([.focusUp: .cleared]), replacing: old)
            #expect(visible == old)
        }
        #expect(reply.profileApplyV1 == .rejected)
        let retry = await patch.apply(in: app)
        #expect(retry.profileApplyV1 == .rejected)
        let commands: [RaptoCommand] = [.configImport(path: root.appendingPathComponent("missing.json").path),
                                        .configExport(path: nil), .configPreview(patch), .configDump]
        for response in [reply, retry] + commands.map({ RaptoCommandExecutor.execute($0, appState: app) }) {
            #expect(!response.ok && response.stdout.isEmpty)
            #expect(response.stderr == ProfileAppName.shortcutRecoveryMessage + "\n")
        }
        #expect(app.windowGap == 4 && keys.releasedSinceInstall.isEmpty && keys.requestsSinceInstall.isEmpty)
        #expect(try copies().isEmpty)
        #expect(RaptoCommandExecutor.execute(.help, appState: app).ok)
    }

    @Test("Rollback checks earlier shortcut registrations and restores exact stored bytes",
          arguments: ["hotkeyPresetType", "hotkeyBasePresetType", "customHotkeyBindings", "windowGap", "lostRegistration"])
    func lostWrite(_ key: String) async throws {
        let domain = TestDefaults(prefix: "shortcut-write")
        defer { domain.remove() }
        let app = start()
        defer { try? files.removeItem(at: root) }
        let defaults = try #require(ShortcutWriteDefaults(suiteName: domain.name))
        app.layoutManager.useTemporaryDefaults(defaults, domain: domain.name)
        let data = Data("[  ]".utf8)
        defaults.set(data, forKey: "customHotkeyBindings")
        let lost = key == "lostRegistration"
        defaults.dropKey = lost ? "windowGap" : key
        if lost { keys.rejected.insert(try #require(HotkeyPreset.rapto.bindings[.focusLeft])) }
        let result = try await mixed().apply(in: app)
        #expect(result.profileApplyV1 == .recoveryRequired)
        // An early shortcut failure leaves the gap editable, even when the
        // original profile requested a gap change.
        #expect(app.isLockedForRecovery(\.windowGap) == (key == "windowGap" || lost))
        #expect(!app.isLockedForRecovery(\.screenEdgeGap))
        #expect(result.stderr.contains("Could not verify recovery of shortcuts or settings"))
        #expect(result.stderr.contains("Safety copy:") && result.exitCode == 1)
        #expect(try copies().count == 1)
        #expect(app.activeHotkeyPreset == .rapto && app.windowGap == 4 && app.screenManager.windowGap == 4)
        #expect(defaults.data(forKey: "customHotkeyBindings") == data)
        for name in ["hotkeyPresetType", "hotkeyBasePresetType", "windowGap"] {
            #expect(defaults.object(forKey: name) == nil)
        }
        #expect(app.hotkeyManager.directional.matches(.rapto) == !lost)
        #expect(app.shortcutRecoveryState == HotkeyPresetState(selecting: .rapto))
        #expect(keys.held.count == (lost ? 11 : 12))
    }
}
#endif
