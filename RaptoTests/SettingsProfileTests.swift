#if DEBUG
import Carbon
import Foundation
import Testing
@testable import Rapto

@MainActor
@Suite("Portable settings export")
struct SettingsProfileTests {
    @Test("Recovery instructions name the app, even when the client runs separately")
    func recoveryAppName() {
        let debug = RaptoControlPaths.debugBundleID
        let release = RaptoControlPaths.releaseBundleID
        #expect(ProfileAppName.resolve(bundleID: debug, displayName: "Rapto (Debug)", bundleName: "Rapto") == "Rapto Debug")
        #expect(ProfileAppName.resolve(bundleID: release, displayName: "Rapto", bundleName: "Rapto") == "Rapto")
        #expect(ProfileAppName.resolve(bundleID: release, displayName: "Example App", bundleName: "Example") == "Example App")
        #expect(ProfileAppName.resolve(bundleID: debug, displayName: nil, bundleName: "Example") == "Example Debug")
        #expect(ProfileAppName.resolve(bundleID: release, displayName: " ", bundleName: "") == "Rapto")
        for id in [nil, "app.rapto.mac.cli"] {
            #expect(ProfileAppName.resolve(bundleID: id, displayName: "rapto", bundleName: "rapto", debugBuild: true) == "Rapto Debug")
            #expect(ProfileAppName.resolve(bundleID: id, displayName: "rapto", bundleName: "rapto", debugBuild: false) == "Rapto")
        }
        #expect(ProfilePatch.recoveryMessage.contains("Restart Rapto Debug before"))
        #expect(ProfilePatch.restartMessage.contains("Wait for Rapto Debug to restart"))
        #expect(RaptoControlRequest.settingsHelp.contains("restart Rapto Debug before importing"))
    }

    @Test("The app only accepts a versioned, path-free request, including while paused")
    func request() throws {
        #expect(RaptoCommandParser.helpText.contains("config dump [path]"))
        for args in [["config"], ["config", "dmp"]] {
            guard case .failure(let error) = RaptoCommandParser.parse(cliArguments: args) else {
                Issue.record("Expected a usage error")
                continue
            }
            #expect(error.message.contains("dump"))
        }
        let command = try RaptoCommandParser.parse(cliArguments: SettingsProfile.request).get()
        #expect(command == .configDump)
        #expect(command.isAllowedWhilePaused)
        for args in [[], ["file.toml"], ["--profile-v2"], ["--profile-v1", "file.toml"]] {
            #expect(throws: RaptoCommandError.self) {
                try RaptoCommandParser.parse(cliArguments: ["config", "dump"] + args).get()
            }
        }
        let url = try #require(URL(string: "rapto://config/dump"))
        #expect(throws: RaptoCommandError.self) { try RaptoCommandParser.parse(url: url).get() }
    }

    @Test("Built-in layout names cover every ID once and map retired IDs to the current layout")
    func builtInLayouts() {
        let layouts = SettingsProfile.Layout.allCases
        let ids = Set(layouts.map(\.templateID))
        #expect(ids.count == layouts.count)
        #expect(ids == Set(PredefinedTemplates.all.map(\.id)))
        for layout in layouts {
            #expect(SettingsProfile.Layout(templateID: layout.templateID) == layout)
        }
        #expect(SettingsProfile.Layout(templateID: PredefinedTemplates.retiredTwoOneTwoID) == .centerSplitSidebars)
        #expect(SettingsProfile.Layout(templateID: UUID()) == nil)
    }

    @Test("Physical keys have unique names, independent of the current keyboard layout")
    func keys() {
        let flags = UInt32(controlKey | optionKey | shiftKey | cmdKey)
        for (code, name) in SettingsProfile.keys {
            #expect(SettingsProfile.keyCodes[name] == code)
            let binding = HotkeyBinding(keyCode: code, modifiers: flags)
            #expect(binding.profileName == "ctrl-alt-shift-cmd-" + name)
            let bare = HotkeyBinding(keyCode: code, modifiers: 0)
            #expect((bare.profileName != nil) == HotkeyBinding.functionKeyCodes.contains(code))
        }
        #expect(HotkeyBinding(keyCode: 0x10, modifiers: UInt32(optionKey)).profileName == "alt-y")
        #expect(HotkeyBinding(keyCode: 0x50, modifiers: 0).profileName == "f19")
        #expect(HotkeyBinding(keyCode: 0x7B, modifiers: .max).profileName == nil)
        #expect(HotkeyBinding(keyCode: .max, modifiers: UInt32(optionKey)).profileName == nil)
    }

    @Test("Defaults and old preset names can be read without migrations or backups")
    func presets() {
        let domain = TestDefaults(prefix: "profile")
        defer { domain.remove() }
        let store = HotkeyPresetStorage(userDefaults: domain.defaults)
        let rapto = store.profileShortcuts(active: .rapto)
        #expect(rapto.count == 12)
        #expect(rapto["focus_left"] == "ctrl-alt-left")
        #expect(rapto["swap_down"] == "ctrl-shift-down")
        #expect(rapto["move_up"] == "alt-shift-up")
        domain.defaults.set(Data([0]), forKey: "customHotkeyBindings")
        for name in ["Yabai", "Aerospace", "Amethyst", "Vim Style"] {
            domain.defaults.set(name, forKey: "hotkeyPresetType")
            let vim = store.profileShortcuts(active: .vimStyle)
            #expect(vim["focus_left"] == "alt-h")
            #expect(vim["swap_down"] == "alt-shift-j")
            #expect(vim["move_up"] == "ctrl-alt-shift-k")
            #expect(vim["focus_right"] == "alt-l")
            #expect(domain.defaults.string(forKey: "hotkeyPresetType") == name)
        }
        #expect(store.profileShortcuts(active: .rapto).isEmpty)
        #expect(domain.defaults.data(forKey: "customHotkeyBindings_backup") == nil)
    }

    @Test("Custom shortcuts keep inherited and cleared bindings distinct from unknown keys")
    func custom() {
        let domain = TestDefaults(prefix: "profile")
        defer { domain.remove() }
        let store = HotkeyPresetStorage(userDefaults: domain.defaults)
        store.savePresetType(.custom)
        store.saveBasePresetType(.vimStyle)
        store.saveCustomBindings([
            .focusLeft: .cleared,
            .swapRight: HotkeyBinding(keyCode: 0x7A, modifiers: 0),
            .moveUp: HotkeyBinding(keyCode: 999, modifiers: UInt32(optionKey)),
            .toggleFloat: HotkeyBinding(keyCode: 0x03, modifiers: UInt32(controlKey))
        ])
        let result = store.profileShortcuts(active: .custom)
        #expect(result["focus_left"] == "disabled")
        #expect(result["focus_right"] == "alt-l")
        #expect(result["swap_right"] == "f1")
        #expect(result["move_up"] == nil)
        #expect(result["toggle_float"] == nil)
        #expect(result.count == 11)
    }

    @Test("An unreadable or ambiguous override cannot turn into a preset shortcut")
    func corrupt() {
        let domain = TestDefaults(prefix: "profile")
        defer { domain.remove() }
        let store = HotkeyPresetStorage(userDefaults: domain.defaults)
        store.savePresetType(.custom)
        let data = Data(#"["focus_left",{},"move_down",{"keyCode":1,"modifiers":256},"move_down",{"keyCode":2,"modifiers":256},"future",{}]"#.utf8)
        domain.defaults.set(data, forKey: "customHotkeyBindings")
        domain.defaults.set(Data([7]), forKey: "customHotkeyBindings_backup")
        let result = store.profileShortcuts(active: .custom)
        #expect(result.count == 10)
        #expect(result["focus_left"] == nil)
        #expect(result["move_down"] == nil)
        #expect(domain.defaults.data(forKey: "customHotkeyBindings") == data)
        domain.defaults.set(Data([0]), forKey: "customHotkeyBindings")
        #expect(store.profileShortcuts(active: .custom).isEmpty)
        #expect(domain.defaults.data(forKey: "customHotkeyBindings_backup") == Data([7]))
        domain.defaults.set("Unknown", forKey: "hotkeyPresetType")
        #expect(store.profileShortcuts(active: .rapto).isEmpty)
    }

    @Test("Only supported values are rendered, preserving zero, false and stable order")
    func render() throws {
        func sample(schema: Int = 1, gap: Int = 0, shortcut: String = "disabled") -> SettingsProfile {
            SettingsProfile(schema: schema, defaultModeForNewSpaces: .manual, windowGap: gap, screenEdgeGap: nil,
                            highlightActiveWindow: false, disableHighlightInDragSnapMode: true, maxWindows: 2,
                            layouts: ["8": .quarters, "1": .centerFocus],
                            shortcuts: ["move_up": "cmd-tab", "focus_left": shortcut])
        }
        let text = try #require(sample().render())
        #expect(text.toml == """
        schema = 1

        [general]
        defaultModeForNewSpaces = "manual"

        [appearance]
        windowGap = 0
        highlightActiveWindow = false
        disableHighlightInDragSnapMode = true

        [autoTiling]
        maxWindows = 2

        [autoTiling.layouts]
        1 = "center-focus"
        8 = "quarters"

        [shortcuts]
        focus_left = "disabled"

        """)
        #expect(text.skipped.first == "appearance.screenEdgeGap")
        #expect(text.skipped.contains("autoTiling.layouts.2"))
        #expect(text.skipped.contains("shortcuts.focus_right"))
        #expect(text.skipped.contains("shortcuts.move_up"))
        #expect(sample(schema: 2).render() == nil)
        #expect(sample(gap: 6).render() == nil)
        let encoded = String(decoding: try JSONEncoder().encode(sample()), as: UTF8.self)
        for key in ["01", "+1", "9"] {
            let invalid = encoded.replacingOccurrences(of: "\"8\":", with: "\"\(key)\":")
            let profile = try JSONDecoder().decode(SettingsProfile.self, from: Data(invalid.utf8))
            #expect(profile.render() == nil)
        }
        for bad in ["x", "alt-alt-h", "shift-ctrl-h", "ctrl-999", "alt-x\"\npath = \"private"] {
            #expect(sample(shortcut: bad).render() == nil)
        }
    }

    @Test("Export omits every owner of a repeated shortcut and keeps explicit clears in schema order")
    func conflictingShortcuts() throws {
        func sample(_ shortcuts: [String: String]) -> SettingsProfile {
            SettingsProfile(schema: 1, defaultModeForNewSpaces: .manual, windowGap: 4, screenEdgeGap: 4,
                            highlightActiveWindow: false, disableHighlightInDragSnapMode: true, maxWindows: 4,
                            layouts: Dictionary(uniqueKeysWithValues: SettingsProfile.layoutKeys.map { ($0, .full) }),
                            shortcuts: shortcuts)
        }
        let shortcuts = [
            "focus_left": "alt-h", "focus_down": "disabled", "focus_up": "cmd-w", "focus_right": "alt-h",
            "swap_left": "cmd-q", "swap_down": "shift-cmd-tab", "swap_up": "f18", "swap_right": "disabled",
            "move_left": "alt-h", "move_down": "f18", "move_up": "cmd-tab", "move_right": "ctrl-tab"
        ]
        let result = try #require(sample(shortcuts).render())
        #expect(result.skipped == [
            "shortcuts.focus_left", "shortcuts.focus_up", "shortcuts.focus_right",
            "shortcuts.swap_left", "shortcuts.swap_up", "shortcuts.move_left",
            "shortcuts.move_down", "shortcuts.move_up"
        ])
        #expect(result.toml.hasSuffix("""
        [shortcuts]
        focus_down = "disabled"
        swap_down = "shift-cmd-tab"
        swap_right = "disabled"
        move_right = "ctrl-tab"

        """))
        let empty = try #require(sample(["focus_left": "cmd-tab", "swap_up": "f18", "move_down": "f18"]).render())
        #expect(!empty.toml.contains("[shortcuts]"))
        #expect(empty.skipped == SettingsProfile.actions.map { "shortcuts." + $0 })
        #expect(sample(["unknown": "cmd-w"]).render() == nil)
    }

    #if !RAPTO_HEADLESS_TESTS
    @Test("Exports the running global settings on pause without saving or exposing local data")
    func liveState() throws {
        let app = AppState(startServices: false)
        app.isPaused = true
        let defaults = app.layoutManager.storageDefaults
        defaults.set("private-data", forKey: "unrelated")
        app.windowGap = 6.5
        app.screenEdgeGap = 0
        app.defaultModeForNewSpaces = .dragSnap
        app.highlightActiveWindow = false
        app.disableHighlightInDragSnapMode = false
        var preferences = AutoTilingPreferences.default
        let custom = UUID()
        preferences.templateFor2Windows = custom
        preferences.templateFor3Windows = PredefinedTemplates.retiredTwoOneTwoID
        app.autoTilingPreferences = preferences
        let original = defaults.dictionaryRepresentation() as NSDictionary
        let reply = RaptoCommandExecutor.execute(.configDump, appState: app)
        #expect(reply.ok)
        #expect(!reply.stdout.contains("private-data"))
        #expect(!reply.stdout.contains(custom.uuidString))
        let profile = try JSONDecoder().decode(SettingsProfile.self, from: Data(reply.stdout.utf8))
        #expect(profile.defaultModeForNewSpaces == .dragSnap)
        #expect(profile.screenEdgeGap == 0)
        #expect(!profile.highlightActiveWindow && !profile.disableHighlightInDragSnapMode)
        #expect(profile.layouts["3"] == .centerSplitSidebars)
        #expect(profile.layouts.count == 7)
        #expect(profile.render()?.skipped == ["appearance.windowGap", "autoTiling.layouts.2"])
        #expect(SettingsProfile(appState: app).render()?.toml == profile.render()?.toml)
        #expect(defaults.dictionaryRepresentation() as NSDictionary == original)
        #expect(app.autoTilingPreferences == preferences)
        #expect(app.windowGap == 6.5)
        #expect(app.isPaused)
        app.settingsImportState = .awaitingRestart
        #expect(!RaptoCommandExecutor.execute(.configDump, appState: app).ok)
    }
    #endif
}

#if !RAPTO_HEADLESS_TESTS
@Suite("Bundled settings export")
struct ConfigDumpTests {
    @Test("Only the CLI sees the output path and it never replaces files or links")
    func dump() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let path = "/tmp/rapto-profile-\(UUID().uuidString).sock"
        let server = RaptoControlServer(socketPath: path) { request in
            guard request.argv == SettingsProfile.request else { return .failure("Invalid request") }
            let app = AppState(startServices: false)
            app.windowGap = 6
            return RaptoCommandExecutor.execute(.configDump, appState: app)
        }
        try #require(server.start())
        defer { server.stop() }

        func run(_ arguments: [String], status: Int32) throws -> String {
            let process = Process()
            process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rapto")
            process.arguments = ["config", "dump"] + arguments
            process.environment = ["RAPTO_SOCKET": path, "LLVM_PROFILE_FILE": "/dev/null"]
            process.currentDirectoryURL = folder
            let output = Pipe()
            let errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == status)
            let error = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            #expect(!error.isEmpty)
            if status == 0 { #expect(error.contains("appearance.windowGap")) }
            return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        let text = try run([], status: 0)
        #expect(text.hasPrefix("schema = 1\n"))
        #expect(!text.contains("windowGap"))
        #expect(try run(["my profile.toml"], status: 0).isEmpty)
        let file = folder.appendingPathComponent("my profile.toml")
        #expect(try String(contentsOf: file, encoding: .utf8) == text)
        try Data("keep".utf8).write(to: file)
        let link = folder.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(try run(["my profile.toml"], status: 1).isEmpty)
        #expect(try run(["link"], status: 1).isEmpty)
        #expect(try run(["--json"], status: 2).isEmpty)
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == file.path)
        #expect(try String(contentsOf: file, encoding: .utf8) == "keep")
        #expect(try fm.contentsOfDirectory(atPath: folder.path).sorted() == ["link", "my profile.toml"])
    }
}
#endif
#endif
