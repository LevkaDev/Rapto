#if DEBUG
import Carbon
import Foundation
import Testing
@testable import Rapto

@MainActor
@Suite("Portable settings preview")
struct ProfilePreviewTests {
    @Test("The app accepts only a complete typed preview request")
    func request() throws {
        #expect(RaptoCommandParser.helpText.contains("config validate <path>"))
        #expect(RaptoCommandParser.helpText.contains("config apply <path> --dry-run"))
        let patch = try ProfilePatch(["appearance.windowGap": .integer(0), "appearance.highlightActiveWindow": .boolean(false)])
        let args = try patch.arguments()
        let command = try RaptoCommandParser.parse(cliArguments: args).get()
        #expect(command == .configPreview(patch))
        #expect(command.isAllowedWhilePaused)
        let prefix = ProfilePatch.prefix
        let payload = try #require(args.last)
        let duplicate = String(payload.dropLast()) + "," + String(payload.dropFirst())
        let invalid = [
            "{}", duplicate, #"{"other":{"integer":{"_0":4}}}"#,
            #"{"appearance.windowGap":{"integer":{"_0":6}}}"#,
            #"{"appearance.windowGap":{"integer":{"_0":4,"path":"local"}}}"#,
            #"{"appearance.windowGap":{"integer":{"_0":4.0}}}"#,
            String(repeating: "a", count: RaptoControlRequest.maxRequestBytes)
        ]
        let requests = [
            ["config", "validate", "file.toml"], ["config", "apply", "file.toml"],
            ["config", "apply", "file.toml", "--dry-run"], ["config", "apply", "--profile-v1", payload],
            ["config", "apply", "--dry-run", "--profile-v2", payload], prefix, args + ["file.toml"]
        ] + invalid.map { prefix + [$0] }
        for request in requests {
            #expect(throws: RaptoCommandError.self) { try RaptoCommandParser.parse(cliArguments: request).get() }
        }
        for command in ["validate", "apply", "apply/--dry-run"] {
            let url = try #require(URL(string: "rapto://config/" + command))
            #expect(throws: RaptoCommandError.self) { try RaptoCommandParser.parse(url: url).get() }
        }
    }

    @Test("One unsupported value rejects the whole profile")
    func fields() throws {
        let invalid: [String: ProfilePatch.Value] = [
            "appearance.WindowGap": .integer(8), "appearance.windowGap": .boolean(true),
            "appearance.screenEdgeGap": .string("8"), "appearance.highlightActiveWindow": .integer(1),
            "general.defaultModeForNewSpaces": .string("auto"), "autoTiling.maxWindows": .integer(9),
            "autoTiling.layouts.01": .string("full"), "autoTiling.layouts.2": .string("halves"),
            "shortcuts.focus_l": .string("alt-h"), "shortcuts.move_left": .string("alt-alt-h")
        ]
        for (path, value) in invalid {
            #expect(throws: ProfilePatch.Invalid.self) {
                try ProfilePatch([path: value, "appearance.disableHighlightInDragSnapMode": .boolean(false)])
            }
        }
        #expect(throws: ProfilePatch.Invalid.self) { try ProfilePatch([:]) }
        for key in ["cmd-q", "cmd-w", "cmd-tab"] {
            let binding = try #require(HotkeyBinding(profileName: key))
            #expect(HotkeyConflictDetector.shared.isSystemCritical(binding))
            #expect(throws: ProfilePatch.Invalid.self) { try ProfilePatch(["shortcuts.focus_left": .string(key)]) }
        }
        for (code, key) in SettingsProfile.keys {
            let name = "ctrl-alt-shift-cmd-" + key
            let binding = try #require(HotkeyBinding(profileName: name))
            #expect(binding.keyCode == code)
            #expect(binding.profileName == name)
        }
    }

    @Test("Use final bindings, including unchanged commands, layout keys and cleared actions")
    func conflicts() throws {
        func check(_ left: String, _ right: String? = nil, preset: HotkeyPreset? = nil,
                   layoutKeys: [HotkeyBinding] = []) throws -> RaptoControlResponse {
            var fields = ["shortcuts.focus_left": ProfilePatch.Value.string(left)]
            fields["shortcuts.focus_right"] = right.map(ProfilePatch.Value.string)
            return try ProfilePatch(fields).compare(old: [:], explicitModes: 0, localLimits: [],
                                                    bindings: (preset ?? .rapto).bindings, layoutKeys: layoutKeys)
        }
        #expect(throws: ProfilePatch.Invalid.self) { try check("alt-h", "alt-h") }
        #expect(try check("disabled", "disabled").ok)
        #expect(try check("ctrl-alt-right").exitCode == 2)
        #expect(try check("ctrl-tab").stderr.contains("Cycle Group"))
        #expect(try check("ctrl-alt-left", preset: .vimStyle).stderr.contains("Move to Left Screen"))
        let key = try #require(HotkeyBinding(profileName: "alt-h"))
        #expect(try check("alt-h", layoutKeys: [key]).stderr.contains("layout shortcut"))
        let swap = try check("ctrl-alt-right", "ctrl-alt-left")
        #expect(swap.ok)
        #expect(swap.stdout.contains("ctrl-alt-left (⌃⌥←) → ctrl-alt-right (⌃⌥→)"))
        #expect(swap.stderr.contains("Another app"))
    }

    @Test("Compare only specified fields and distinguish changed gaps from highlight changes")
    func partial() throws {
        let old = ["appearance.windowGap": "6.5", "appearance.highlightActiveWindow": "true"]
        func compare(_ values: [String: ProfilePatch.Value]) throws -> RaptoControlResponse {
            try ProfilePatch(values).compare(old: old, explicitModes: 0, localLimits: [], bindings: [:], layoutKeys: [])
        }
        let unchanged = try compare(["appearance.highlightActiveWindow": .boolean(true)])
        #expect(unchanged.stdout.contains("No differences."))
        #expect(unchanged.stderr.isEmpty)
        let flag = try compare(["appearance.highlightActiveWindow": .boolean(false)])
        #expect(flag.stdout.contains("true → false"))
        #expect(!flag.stdout.contains("windowGap"))
        #expect(flag.stderr.isEmpty)
        let gap = try compare(["appearance.windowGap": .integer(0)])
        #expect(gap.stdout.contains("6.5 → 0"))
        #expect(gap.stderr.contains("move or resize"))
    }

    @Test("Local overrides can matter even if the global setting already matches")
    func exceptions() throws {
        let patch = try ProfilePatch(["autoTiling.maxWindows": .integer(4), "general.defaultModeForNewSpaces": .string("manual")])
        let reply = patch.compare(old: ["autoTiling.maxWindows": "4", "general.defaultModeForNewSpaces": "manual"],
                                  explicitModes: 2, localLimits: [3, 2, 3], bindings: [:], layoutKeys: [])
        #expect(reply.stdout.contains("No differences."))
        #expect(reply.stderr.contains("stay in place: 2, 3"))
        #expect(reply.stderr.contains("Saved modes kept: 2"))
        #expect(!reply.stderr.contains("move or resize"))
    }

    #if !RAPTO_HEADLESS_TESTS
    @Test("The full exported profile has no differences over the local socket")
    func socket() async throws {
        let path = "/tmp/rapto-preview-\(UUID().uuidString).sock"
        let app = AppState(startServices: false)
        app.isPaused = true
        let profile = SettingsProfile(appState: app)
        var fields: [String: ProfilePatch.Value] = [
            "general.defaultModeForNewSpaces": .string(profile.defaultModeForNewSpaces.rawValue),
            "appearance.windowGap": .integer(try #require(profile.windowGap)),
            "appearance.screenEdgeGap": .integer(try #require(profile.screenEdgeGap)),
            "appearance.highlightActiveWindow": .boolean(profile.highlightActiveWindow),
            "appearance.disableHighlightInDragSnapMode": .boolean(profile.disableHighlightInDragSnapMode),
            "autoTiling.maxWindows": .integer(try #require(profile.maxWindows))
        ]
        for (key, layout) in profile.layouts { fields["autoTiling.layouts." + key] = .string(layout.rawValue) }
        for (action, key) in profile.shortcuts { fields["shortcuts." + action] = .string(key) }
        #expect(fields.count == ProfilePatch.paths.count)
        let args = try ProfilePatch(fields).arguments()
        let server = RaptoControlServer(socketPath: path) { request in
            await RaptoCommandExecutor.handleCLI(arguments: request.argv, appState: app)
        }
        try #require(server.start())
        defer { server.stop() }
        let response = await Task.detached {
            RaptoControlClient.send(arguments: args, to: .explicitSocket(path))
        }.value
        #expect(response.ok && response.stdout == ProfilePatch.previewHeader + "No differences.\n")
        #expect(response.stderr.contains("Another app"))
        #expect(SettingsProfile(appState: app) == profile)
        #expect(app.isPaused)
    }

    @Test("Inspect custom bindings without registering keys, loading backups or leaking layout names")
    func storedShortcuts() throws {
        let app = AppState(startServices: false)
        app.isPaused = true
        let defaults = app.layoutManager.storageDefaults
        let storage = HotkeyPresetStorage(userDefaults: defaults)
        app.activeHotkeyPreset = .custom
        storage.savePresetType(.custom)
        storage.saveBasePresetType(.rapto)
        storage.saveCustomBindings([.focusLeft: .cleared])
        let patch = try ProfilePatch(["shortcuts.focus_left": .string("alt-h")])
        let key = try #require(HotkeyBinding(profileName: "alt-h"))
        app.templateHotkeys = [TemplateHotkey(templateID: UUID(), templateName: "private-name",
                                              keyCode: key.keyCode, modifiers: key.modifiers)]
        let conflict = RaptoCommandExecutor.execute(.configPreview(patch), appState: app)
        #expect(conflict.exitCode == 2 && conflict.stderr.contains("layout shortcut"))
        #expect(!conflict.stderr.contains("private-name"))
        app.templateHotkeys = []
        let preview = RaptoCommandExecutor.execute(.configPreview(patch), appState: app)
        #expect(preview.stdout.contains("disabled → alt-h"))
        defaults.set(Data("broken".utf8), forKey: "customHotkeyBindings")
        let original = defaults.dictionaryRepresentation() as NSDictionary
        #expect(RaptoCommandExecutor.execute(.configPreview(patch), appState: app).exitCode == 1)
        let gap = try ProfilePatch(["appearance.windowGap": .integer(4)])
        #expect(RaptoCommandExecutor.execute(.configPreview(gap), appState: app).ok)
        #expect(defaults.dictionaryRepresentation() as NSDictionary == original)
    }

    @Test("Paused previews leave saved settings, local exceptions and custom layouts untouched")
    func paused() throws {
        let app = AppState(startServices: false)
        app.isPaused = true
        app.defaultModeForNewSpaces = .manualAssignment
        app.windowGap = 6.5
        var preferences = AutoTilingPreferences.default
        let id = UUID()
        preferences.templateFor2Windows = id
        app.autoTilingPreferences = preferences
        app.screenConfigurations = ["private-screen": ScreenConfiguration(mode: .autoTiling, autoTilingMaxWindows: 3)]
        let defaults = app.layoutManager.storageDefaults
        let original = defaults.dictionaryRepresentation() as NSDictionary
        let patch = try ProfilePatch([
            "general.defaultModeForNewSpaces": .string("auto-tiling"), "autoTiling.maxWindows": .integer(8),
            "autoTiling.layouts.2": .string("full"), "appearance.windowGap": .integer(0)
        ])
        let reply = RaptoCommandExecutor.execute(.configPreview(patch), appState: app)
        #expect(reply.ok)
        #expect(reply.stdout.contains("manual → auto-tiling"))
        #expect(reply.stdout.contains("6.5 → 0"))
        #expect(reply.stdout.contains("custom or unavailable → full"))
        #expect(reply.stderr.contains("Saved modes kept: 1"))
        #expect(reply.stderr.contains("stay in place: 3"))
        #expect(!(reply.stdout + reply.stderr).contains(id.uuidString))
        #expect(!(reply.stdout + reply.stderr).contains("private-screen"))
        #expect(app.autoTilingPreferences == preferences)
        #expect(app.windowGap == 6.5)
        #expect(app.screenConfigurations["private-screen"]?.autoTilingMaxWindows == 3)
        #expect(app.isPaused)
        #expect(defaults.dictionaryRepresentation() as NSDictionary == original)
        app.settingsImportState = .awaitingRestart
        #expect(!RaptoCommandExecutor.execute(.configPreview(patch), appState: app).ok)
    }
    #endif
}
#endif
