#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import Rapto

@MainActor
@Suite("Applying portable settings")
struct ProfileApplyTests {
    private let files = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var paths: RaptoStoragePaths { RaptoStoragePaths(directory: root) }

    private func isolatedApp() -> AppState {
        AppState(startServices: false, customTemplateStorage: CustomTemplateStorage(storageDirectory: root))
    }

    private func copies() throws -> [URL] {
        let dir = paths.safetyCopiesDirectory.appendingPathComponent("Profiles")
        return try files.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    }

    @Test("The app requires an explicit write and rejects forged requests")
    func request() async throws {
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        let patch = try ProfilePatch(["appearance.windowGap": .integer(12)])
        let args = try patch.arguments(writing: true)
        let command = try RaptoCommandParser.parse(cliArguments: args).get()
        #expect(command == .configApply(patch))
        #expect(!command.isAllowedWhilePaused)
        #expect(RaptoControlRequest.settingsHelp.contains("apply a TOML profile"))
        #expect(!RaptoCommandExecutor.execute(command, appState: app).ok)
        let mixed = try ProfilePatch(["appearance.windowGap": .integer(12), "shortcuts.focus_left": .string("disabled")])
        let request = try mixed.arguments(writing: true)
        #expect(try RaptoCommandParser.parse(cliArguments: request).get() == .configApply(mixed))
        let prefix = ProfilePatch.writePrefix
        for request in [
            prefix + [#"{"shortcuts.focus_left":{"string":{"_0":"cmd-q"}}}"#],
            prefix + [#"{"appearance.windowGap":{"integer":{"_0":6}}}"#],
            prefix + ["{}"], prefix + ["file.toml"], Array(args.dropLast()), args + ["--dry-run"],
            ["config", "apply", "--profile-v1", args[4]], ["config", "apply", "--write", "--profile-v2", args[4]]
        ] {
            let response = await RaptoCommandExecutor.handleCLI(arguments: request, appState: app)
            #expect(response.exitCode == 2)
        }
        let refused = await mixed.apply(in: app)
        #expect(refused.exitCode == 1 && refused.stderr.contains("active shortcuts"))
        #expect(app.windowGap == 4)
        #expect(!files.fileExists(atPath: root.path))
    }

    @Test("Preview and apply use current values and preserve omitted fields, shortcuts and local limits")
    func partial() async throws {
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        let defaults = app.layoutManager.storageDefaults
        defaults.set("rapto", forKey: "hotkeyPresetType")
        app.windowGap = 6.5
        app.screenEdgeGap = 7
        let custom = UUID()
        app.autoTilingPreferences.templateFor3Windows = custom
        app.setConfiguration(ScreenConfiguration(mode: .dragSnap, autoTilingMaxWindows: 2), forSpaceID: "desktop", screenID: "screen")
        let config = app.screenConfigurations
        let patch = try ProfilePatch([
            "appearance.windowGap": .integer(12), "appearance.highlightActiveWindow": .boolean(false),
            "appearance.disableHighlightInDragSnapMode": .boolean(false), "autoTiling.maxWindows": .integer(7),
            "autoTiling.layouts.1": .string("full"), "autoTiling.layouts.8": .string("columns-4")
        ])
        #expect(patch.preview(in: app).stdout.contains("6.5 → 12"))
        app.windowGap = 8
        defaults.set(8.0, forKey: "windowGap")
        AutoTilingPreferencesStorage.save(app.autoTilingPreferences, to: defaults)
        let oldData = defaults.data(forKey: AutoTilingPreferencesStorage.key)
        let preview = patch.preview(in: app)
        #expect(!files.fileExists(atPath: root.path))
        let args = try patch.arguments(writing: true)
        let reply = await RaptoCommandExecutor.handleCLI(arguments: args, appState: app)
        try #require(reply.profileApplyV1 == .applied, "\(reply.stderr)")
        let urls = try copies()
        let url = try #require(urls.first)
        let diff = String(preview.stdout.dropFirst(ProfilePatch.previewHeader.count))
        let header = "Applied profile settings.\n" + diff + "Safety copy: "
        #expect(reply.stdout.hasPrefix(header) && reply.stdout.hasSuffix("\n"))
        let reported = URL(fileURLWithPath: String(reply.stdout.dropFirst(header.count).dropLast()))
        #expect(reported.resolvingSymlinksInPath() == url.resolvingSymlinksInPath())
        #expect(reply.stderr.contains("Window positions"))
        let archive = try SettingsBackup.read(Data(contentsOf: url))
        #expect(archive.settings["windowGap"] as? Double == 8)
        #expect(archive.settings[AutoTilingPreferencesStorage.key] as? Data == oldData)
        #expect(archive.settings["highlightActiveWindow"] == nil)
        #expect(app.windowGap == 12 && app.screenEdgeGap == 7)
        #expect(defaults.object(forKey: "screenEdgeGap") == nil)
        #expect(app.screenManager.currentGaps == ScreenManager.GapSettings(windowGap: 12, screenEdgeGap: 7))
        #expect(!app.highlightActiveWindow && !app.disableHighlightInDragSnapMode)
        #expect(app.autoTilingPreferences.maxWindows == 7)
        #expect(app.autoTilingPreferences.templateFor1Window == PredefinedTemplates.full.id)
        #expect(app.autoTilingPreferences.templateFor8Windows == PredefinedTemplates.columns4.id)
        #expect(app.autoTilingPreferences.templateFor3Windows == custom)
        #expect(app.autoTilingPreferences == AutoTilingPreferencesStorage.load(from: defaults))
        #expect(app.screenConfigurations == config)
        #expect(defaults.string(forKey: "hotkeyPresetType") == "rapto")
        #expect(defaults.object(forKey: "customHotkeyBindings") == nil)
        let repeatReply = await patch.apply(in: app)
        #expect(repeatReply.profileApplyV1 == .unchanged && repeatReply.stderr.isEmpty)
        #expect(try copies() == urls)
        #expect(patch.preview(in: app).stdout.contains("No differences."))
    }

    @Test("Highlight alone preserves legacy gaps, bytes and pending manual restores")
    func highlightOnly() async throws {
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        let layouts = try JSONEncoder().encode([PredefinedTemplates.centerFocus])
        try layouts.write(to: paths.templatesFile)
        let store = app.layoutManager.storageDefaults
        let data = Data(#"[{"id":42}]"#.utf8)
        for key in ["workspaces.v1", "customHotkeyBindings", "templateHotkeys"] { store.set(data, forKey: key) }
        store.set(Data([0x00, 0x80, 0xff]), forKey: "highlightColor")
        store.set(["desktop": "layout"], forKey: SettingsBackup.pendingManualLayoutsKey)
        app.windowGap = 6
        store.set(6.0, forKey: "windowGap")
        let before = store.dictionaryRepresentation()
        let patch = try ProfilePatch(["appearance.highlightActiveWindow": .boolean(false)])
        let reply = await patch.apply(in: app)
        try #require(reply.profileApplyV1 == .applied, "\(reply.stderr)")
        #expect(reply.stderr.isEmpty)
        #expect(!app.highlightActiveWindow && app.windowGap == 6)
        var after = store.dictionaryRepresentation()
        #expect(after.removeValue(forKey: "highlightActiveWindow") as? Bool == false)
        #expect((before as NSDictionary).isEqual(to: after))
        #expect(try Data(contentsOf: paths.templatesFile) == layouts)
    }

    @Test("A no-op and blocked requests need no folder or usable backup")
    func refused() async throws {
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        let same = try ProfilePatch(["appearance.windowGap": .integer(4)])
        let patch = try ProfilePatch(["appearance.windowGap": .integer(12)])
        #expect(await same.apply(in: app).profileApplyV1 == .unchanged)
        app.settingsImportState = .importing
        #expect(await patch.apply(in: app).profileApplyV1 == .rejected)
        app.settingsImportState = .awaitingRestart
        #expect(await patch.apply(in: app).profileApplyV1 == .rejected)
        let missing = root.appendingPathComponent("missing.json")
        let retry = RaptoCommandExecutor.execute(.configImport(path: missing.path), appState: app)
        // A JSON client still receives the original message. The matching
        // Debug CLI recognizes the app-specific message for profile requests.
        let jsonMessage = "Wait for the app to restart after importing settings.\n"
        #expect(retry.stderr == jsonMessage)
        #expect(RaptoCommandExecutor.execute(.configExport(path: nil), appState: app).stderr == jsonMessage)
        for command in [RaptoCommand.configDump, .configPreview(patch)] {
            let response = RaptoCommandExecutor.execute(command, appState: app)
            #expect(!response.ok && response.stderr == ProfilePatch.restartMessage + "\n")
        }
        let write = await RaptoCommandExecutor.handleCLI(arguments: try patch.arguments(writing: true), appState: app)
        #expect(write.profileApplyV1 == .rejected && write.stderr == ProfilePatch.restartMessage + "\n")
        app.settingsImportState = .idle
        app.isPaused = true
        for request in [same, patch] {
            #expect(await request.apply(in: app).stderr.contains("paused"))
        }
        #expect(!files.fileExists(atPath: root.path))
        #expect(app.windowGap == 4)
    }

    @Test("A broken layout or unwritable destination prevents every preference change")
    func failedPreparation() async throws {
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        let patch = try ProfilePatch(["appearance.windowGap": .integer(12), "appearance.highlightActiveWindow": .boolean(false)])
        try Data("[{}]".utf8).write(to: paths.templatesFile)
        #expect(await patch.apply(in: app).profileApplyV1 == .rejected)
        try Data("[]".utf8).write(to: paths.templatesFile)
        try Data("occupied".utf8).write(to: paths.safetyCopiesDirectory)
        #expect(await patch.apply(in: app).profileApplyV1 == .rejected)
        #expect(try Data(contentsOf: paths.safetyCopiesDirectory) == Data("occupied".utf8))
        #expect(app.windowGap == 4 && app.highlightActiveWindow)
        #expect(app.layoutManager.storageDefaults.object(forKey: "windowGap") == nil)
    }

    @Test("The main actor stays available during backup and a stale request cannot overwrite another edit")
    func duringBackup() async throws {
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        let patch = try ProfilePatch(["appearance.windowGap": .integer(12)])
        let other = try ProfilePatch(["appearance.screenEdgeGap": .integer(24)])
        let reply = await patch.apply(in: app) { url in
            #expect(files.fileExists(atPath: url.path))
            #expect(!app.isApplyingProfile)
            #expect(await other.apply(in: app).profileApplyV1 == .rejected)
            let missing = root.appendingPathComponent("missing.json")
            let json = RaptoCommandExecutor.execute(.configImport(path: missing.path), appState: app)
            #expect(json.stderr.contains(ProfilePatch.busyMessage))
            app.windowGap = 8
        }
        #expect(reply.profileApplyV1 == .rejected)
        #expect(app.windowGap == 8 && app.screenEdgeGap == 4)
        #expect(!app.profileApplyInProgress)
        #expect(try copies().isEmpty)

        let interrupted = await patch.apply(in: app) { _ in app.pauseGeneration &+= 1 }
        #expect(interrupted.profileApplyV1 == .rejected)
        let cancelled = await Task { @MainActor in
            await patch.apply(in: app) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }.value
        #expect(cancelled.profileApplyV1 == .rejected)
        let changed = await patch.apply(in: app) { _ in app.layoutManager.storageDefaults.set(false, forKey: "showsHints") }
        #expect(changed.profileApplyV1 == .rejected)
        #expect(try copies().isEmpty)
        let corrupt = await patch.apply(in: app) { url in try? Data("replacement".utf8).write(to: url, options: .atomic) }
        #expect(corrupt.profileApplyV1 == .rejected && corrupt.stderr.contains("Could not remove"))
        #expect(app.windowGap == 8)
        #expect(try copies().count == 1)
    }

    // A second UserDefaults instance in this process can see cached values.
    // Read the file first, then ask a fresh process for the same test domain.
    private func persistedValues(_ domain: TestDefaults) throws -> [String: Any] {
        func decode(_ data: Data) throws -> [String: Any] {
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            return try #require(plist as? [String: Any])
        }
        let file = URL(fileURLWithPath: domain.name + ".plist")
        let disk = try decode(Data(contentsOf: file))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = ["export", domain.name, "-"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        let fresh = try decode(data)
        #expect((disk as NSDictionary).isEqual(to: fresh))
        return fresh
    }

    @Test("An applied profile is readable outside the writer without another save",
          arguments: ["preferences", "shortcuts", "both"])
    func persistedProfile(_ section: String) async throws {
        let domain = TestDefaults(prefix: "profile-persist")
        defer { domain.remove() }
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        app.layoutManager.useTemporaryDefaults(domain.defaults, domain: domain.name)
        let keys = TestHotkeys()
        keys.install(.rapto, on: app.hotkeyManager)
        domain.defaults.set(4.0, forKey: "windowGap")
        let local = Data([0, 1, 255])
        domain.defaults.set(local, forKey: "highlightColor")
        var fields: [String: ProfilePatch.Value] = [:]
        if section != "shortcuts" {
            fields = ["appearance.windowGap": .integer(12), "appearance.screenEdgeGap": .integer(20),
                      "appearance.highlightActiveWindow": .boolean(false), "autoTiling.maxWindows": .integer(3)]
        }
        if section != "preferences" { fields["shortcuts.focus_left"] = .string("f18") }
        let args = try ProfilePatch(fields).arguments(writing: true)
        let reply = await RaptoCommandExecutor.handleCLI(arguments: args, appState: app)
        try #require(reply.ok && reply.profileApplyV1 == .applied, "\(reply.stderr)")
        let saved = try persistedValues(domain)
        #expect(saved["highlightColor"] as? Data == local)
        #expect(saved["windowGap"] as? Double == (section == "shortcuts" ? 4 : 12))
        let autoKey = AutoTilingPreferencesStorage.key
        if section == "shortcuts" {
            #expect(saved["screenEdgeGap"] == nil && saved["highlightActiveWindow"] == nil && saved[autoKey] == nil)
        } else {
            #expect(saved["screenEdgeGap"] as? Double == 20 && saved["highlightActiveWindow"] as? Bool == false)
            let data = try #require(saved[autoKey] as? Data)
            #expect(try JSONDecoder().decode(AutoTilingPreferences.self, from: data).maxWindows == 3)
        }
        if section == "preferences" {
            #expect(HotkeyPresetStorage.settingKeys.allSatisfy { saved[$0] == nil })
        } else {
            #expect(saved["hotkeyPresetType"] as? String == HotkeyPresetType.custom.rawValue)
            #expect(saved["hotkeyBasePresetType"] as? String == HotkeyPresetType.rapto.rawValue)
            let data = try #require(saved["customHotkeyBindings"] as? Data)
            let overrides = try JSONDecoder().decode([HotkeyAction: HotkeyBinding].self, from: data)
            let f18 = try #require(HotkeyBinding(profileName: "f18"))
            #expect(overrides == [.focusLeft: f18])
        }
    }

    @Test("An unidentified or replaced store cannot be verified against a different domain", arguments: [false, true])
    func unboundDomain(duringBackup: Bool) async throws {
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        let store = app.layoutManager.storageDefaults
        let patch = try ProfilePatch(["appearance.windowGap": .integer(12)])
        if !duringBackup { app.layoutManager.storageDefaults = store }
        let reply = await patch.apply(in: app) { _ in
            #expect(duringBackup)
            app.layoutManager.storageDefaults = store
        }
        #expect(reply.profileApplyV1 == .rejected && !app.profileRecoveryRequired)
        #expect(app.windowGap == 4 && store.object(forKey: "windowGap") == nil)
        if duringBackup { #expect(try copies().isEmpty) }
        else { #expect(!files.fileExists(atPath: root.path)) }
    }

    // The writer reads back its last edit even though a separate process
    // still sees the previous value. Synchronization reports success too.
    private final class CachedWrite: UserDefaults, @unchecked Sendable {
        var cachedKey = ""
        private var cached: Any?

        override func set(_ value: Any?, forKey key: String) {
            if key == cachedKey { cached = value }
            else { super.set(value, forKey: key) }
        }

        override func object(forKey key: String) -> Any? {
            if key == cachedKey, let cached { return cached }
            return super.object(forKey: key)
        }

        override func data(forKey key: String) -> Data? {
            if key == cachedKey, let cached { return cached as? Data }
            return super.data(forKey: key)
        }
    }

    @Test("An edit visible only in the writer cannot confirm an applied profile",
          arguments: [("autoTilingPreferences", false), ("autoTilingPreferences", true),
                      ("customHotkeyBindings", false), ("hotkeyBasePresetType", false), ("hotkeyPresetType", true)])
    func cachedWrite(key: String, mixed: Bool) async throws {
        let domain = TestDefaults(prefix: "profile-cached")
        defer { domain.remove() }
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        let store = try #require(CachedWrite(suiteName: domain.name))
        app.layoutManager.useTemporaryDefaults(store, domain: domain.name)
        store.set(4.0, forKey: "windowGap")
        AutoTilingPreferencesStorage.save(.default, to: store)
        let keys = TestHotkeys()
        keys.install(.rapto, on: app.hotkeyManager)
        let before = Set(keys.held.keys)
        store.cachedKey = key
        var fields: [String: ProfilePatch.Value] = [:]
        if mixed || key == AutoTilingPreferencesStorage.key {
            fields = ["appearance.windowGap": .integer(12), "autoTiling.maxWindows": .integer(3)]
        }
        if mixed || key != AutoTilingPreferencesStorage.key { fields["shortcuts.focus_left"] = .string("f18") }
        let patch = try ProfilePatch(fields)
        let reply = await patch.apply(in: app)
        #expect(reply.profileApplyV1 == .recoveryRequired && reply.exitCode == 1 && reply.stdout.isEmpty)
        #expect(app.profileRecoveryRequired && !app.isApplyingProfile && !app.profileApplyInProgress)
        #expect(app.profileRecoveryNotice == ProfilePatch.recoveryMessage)
        // This cache hides the failure until the entire write is verified.
        let attemptedPreferences = mixed || key == AutoTilingPreferencesStorage.key
        #expect(app.isLockedForRecovery(\.windowGap) == attemptedPreferences)
        #expect(app.isLockedForRecovery(\.autoTilingPreferences) == attemptedPreferences)
        #expect(!app.isLockedForRecovery(\.screenEdgeGap))
        #expect(app.windowGap == 4 && app.screenManager.windowGap == 4 && app.autoTilingPreferences == .default)
        #expect(app.activeHotkeyPreset == .rapto && app.hotkeyManager.directional.matches(.rapto))
        #expect(Set(keys.held.keys) == before)
        let backups = try copies()
        try #require(backups.count == 1)
        #expect(reply.stderr.contains(backups[0].lastPathComponent))
        let archive = try SettingsBackup.read(Data(contentsOf: backups[0]))
        #expect(archive.settings["windowGap"] as? Double == 4)
        #expect(await patch.apply(in: app).profileApplyV1 == .rejected)
        #expect(try copies() == backups)
    }

    // The first change reaches the file. The next one fails, and only the
    // in-process view accepts the attempt to put the old value back.
    private final class PartialWriteStore: UserDefaults, @unchecked Sendable {
        private(set) var savedGap: Double?
        private(set) var rejectedEdge = false

        override func set(_ value: Any?, forKey key: String) {
            if key == "screenEdgeGap", (value as? NSNumber)?.doubleValue == 20 {
                rejectedEdge = true
                return
            }
            if key == "windowGap", !rejectedEdge {
                savedGap = (value as? NSNumber)?.doubleValue
            }
            super.set(value, forKey: key)
        }
    }

    @Test("Cached values cannot confirm recovery after a partial profile write", arguments: [false, true])
    func partialWrite(withShortcuts: Bool) async throws {
        let domain = TestDefaults(prefix: "profile-partial")
        defer { domain.remove() }
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        let store = try #require(PartialWriteStore(suiteName: domain.name))
        app.layoutManager.useTemporaryDefaults(store, domain: domain.name)
        store.set(4.0, forKey: "windowGap")
        let keys = TestHotkeys()
        keys.install(.rapto, on: app.hotkeyManager)
        let originalKeys = Set(keys.held.keys)
        var fields: [String: ProfilePatch.Value] = [
            "appearance.windowGap": .integer(12), "appearance.screenEdgeGap": .integer(20)
        ]
        if withShortcuts { fields["shortcuts.focus_left"] = .string("f18") }
        let args = try ProfilePatch(fields).arguments(writing: true)
        let reply = await RaptoCommandExecutor.handleCLI(arguments: args, appState: app)

        try #require(store.rejectedEdge && store.savedGap == 12)
        #expect(store.double(forKey: "windowGap") == 4 && store.object(forKey: "screenEdgeGap") == nil)
        #expect(app.windowGap == 4 && app.screenEdgeGap == 4)
        #expect(app.screenManager.windowGap == 4 && app.screenManager.screenEdgeGap == 4)
        #expect(!app.isApplyingProfile && !app.profileApplyInProgress)
        #expect(app.activeHotkeyPreset == .rapto && app.hotkeyManager.directional.matches(.rapto))
        #expect(Set(keys.held.keys) == originalKeys)
        #expect(keys.releasedSinceInstall.isEmpty == !withShortcuts)
        #expect(!reply.ok && reply.exitCode == 1 && reply.stdout.isEmpty)
        #expect(reply.profileApplyV1 == .recoveryRequired)
        #expect(reply.stderr.contains("Could not verify recovery"))
        #expect(reply.stderr.contains("Restart Rapto Debug"))
        #expect(!reply.stderr.contains("Restored the previous settings"))
        let backups = try copies()
        try #require(backups.count == 1)
        let path = try #require(reply.stderr.components(separatedBy: "Safety copy: ").last)
        let reported = URL(fileURLWithPath: path.trimmingCharacters(in: .newlines))
        try #require(reported.resolvingSymlinksInPath() == backups[0].resolvingSymlinksInPath())
        let original = try SettingsBackup.read(Data(contentsOf: reported))
        #expect(original.settings["windowGap"] as? Double == 4)
        #expect(original.settings["screenEdgeGap"] == nil && original.settings["customHotkeyBindings"] == nil)

        // The stale value could make a second apply a no-op, or make a
        // restore report success without writing the original gap.
        let cached = try ProfilePatch(["appearance.windowGap": .integer(4)])
        let retry = await cached.apply(in: app)
        #expect(retry.profileApplyV1 == .rejected)
        let missing = root.appendingPathComponent("missing.json")
        let commands: [RaptoCommand] = [.configImport(path: missing.path), .configExport(path: nil),
                                        .configPreview(cached), .configDump]
        for response in [retry] + commands.map({ RaptoCommandExecutor.execute($0, appState: app) }) {
            #expect(!response.ok && response.exitCode == 1 && response.stdout.isEmpty)
            #expect(response.stderr.contains("Restart Rapto Debug"))
        }
        #expect(try copies() == backups)
        #expect(RaptoCommandExecutor.execute(.help, appState: app).ok)
        #expect(!isolatedApp().profileRecoveryRequired)
    }

    @Test("An unconfirmed write prevents another gap edit before restart")
    func gapEditAfterFailure() async throws {
        let domain = TestDefaults(prefix: "profile-edit")
        defer { domain.remove() }
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        let store = try #require(PartialWriteStore(suiteName: domain.name))
        app.layoutManager.useTemporaryDefaults(store, domain: domain.name)
        store.set(4.0, forKey: "windowGap")
        let patch = try ProfilePatch(["appearance.windowGap": .integer(12), "appearance.screenEdgeGap": .integer(20)])
        let response = await patch.apply(in: app)
        try #require(response.profileApplyV1 == .recoveryRequired && store.savedGap == 12)
        app.isPaused = true
        let before = app.pendingGapsBeforePause
        app.setWindowGap(20)
        app.setScreenEdgeGap(16)
        #expect(app.windowGap == 4 && app.screenEdgeGap == 4)
        #expect(app.screenManager.windowGap == 4 && app.screenManager.screenEdgeGap == 4)
        #expect(app.pendingGapsBeforePause == before)
        #expect(!app.canSetBothGaps && app.canReplayOnboarding)
        #expect(!app.canApplyStarterProfile(.manualAssignment) && !app.canApplyStarterProfile(.dragSnap))
        app.applyStarterProfile(.autoTiling)
        #expect(app.defaultModeForNewSpaces == .none && app.autoTilingPreferences == .default)
        #expect(app.pendingGapsBeforePause == before)
        #expect(app.profileRecoveryNotice == ProfilePatch.recoveryMessage)
        #expect(try copies().count == 1)
    }

    @Test("An open Settings control rechecks its field after a write failure")
    func delayedEdits() async throws {
        let domain = TestDefaults(prefix: "profile-settings")
        defer { domain.remove() }
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        let store = try #require(CachedWrite(suiteName: domain.name))
        app.layoutManager.useTemporaryDefaults(store, domain: domain.name)
        let highlight = app.settingsBinding(\.highlightActiveWindow)
        let snap = app.settingsBinding(\.disableHighlightInDragSnapMode)
        let mode = app.settingsBinding(\.defaultModeForNewSpaces)
        #expect(app.profileRecoveryNotice == nil)
        store.cachedKey = "highlightActiveWindow"
        let patch = try ProfilePatch([
            "appearance.highlightActiveWindow": .boolean(false),
            "appearance.disableHighlightInDragSnapMode": .boolean(true),
            "appearance.windowGap": .integer(12), "autoTiling.maxWindows": .integer(3)
        ])
        try #require(await patch.apply(in: app).profileApplyV1 == .recoveryRequired)
        app.isPaused = true
        let data = try Data(contentsOf: URL(fileURLWithPath: domain.name + ".plist"))
        var changed = app.autoTilingPreferences
        changed.maxWindows = 6
        changed.templateFor2Windows = PredefinedTemplates.halvesHorizontal.id
        app.editSetting(\.autoTilingPreferences, changed)
        highlight.wrappedValue = false
        app.setWindowGap(20)
        #expect(app.autoTilingPreferences == .default && app.highlightActiveWindow && app.windowGap == 4)
        #expect(!app.canSetBothGaps && !app.canReplayOnboarding)
        #expect(try Data(contentsOf: URL(fileURLWithPath: domain.name + ".plist")) == data)

        // The profile included the current Drag to Snap value. It never wrote
        // that key, so it remains editable along with the omitted settings.
        snap.wrappedValue = false
        mode.wrappedValue = .dragSnap
        app.setScreenEdgeGap(8)
        #expect(!app.disableHighlightInDragSnapMode && app.screenEdgeGap == 8)
        #expect(app.defaultModeForNewSpaces == .dragSnap)
        #expect(store.string(forKey: "defaultModeForNewSpaces") == TilingMode.dragSnap.rawValue)
        #expect(app.shortcutRecoveryState == nil)
        let fresh = isolatedApp()
        #expect(fresh.profileRecoveryNotice == nil && fresh.canReplayOnboarding && fresh.canSetBothGaps)
        #expect(fresh.canApplyStarterProfile(.autoTiling))
    }

    @Test("An uncertain Auto Tiling write protects only layouts referenced by that setting")
    func protectedLayout() throws {
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        let storage = try #require(app.customTemplateStorage)
        let used = GridTemplate(name: "Used", icon: "square", zones: PredefinedTemplates.halvesVertical.zones)
        let other = GridTemplate(name: "Other", icon: "square", zones: PredefinedTemplates.quarters.zones)
        app.customTemplates = [used, other]
        try storage.saveTemplates(app.customTemplates)
        app.autoTilingPreferences.templateFor2Windows = used.id
        app.unconfirmedProfileSettings = [\.autoTilingPreferences]
        app.profileRecoveryRequired = true
        #expect(!app.canApplyStarterProfile(.autoTiling))
        #expect(app.canApplyStarterProfile(.manualAssignment) && app.canApplyStarterProfile(.dragSnap))
        #expect(!app.deleteCustomTemplate(used))
        #expect(storage.loadTemplates() == [used, other] && app.customTemplates == [used, other])
        #expect(app.deleteCustomTemplate(other))
        #expect(storage.loadTemplates() == [used])
        #expect(app.autoTilingPreferences.templateFor2Windows == used.id)
    }

    @Test("Recovery covers the mode and Drag to Snap controls without locking unrelated fields")
    func protectedMode() {
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        let mode = app.settingsBinding(\.defaultModeForNewSpaces)
        app.unconfirmedProfileSettings = [\.defaultModeForNewSpaces, \.disableHighlightInDragSnapMode]
        app.profileRecoveryRequired = true
        mode.wrappedValue = .dragSnap
        app.settingsBinding(\.disableHighlightInDragSnapMode).wrappedValue = false
        #expect(app.defaultModeForNewSpaces == .none && app.disableHighlightInDragSnapMode)
        #expect(app.layoutManager.storageDefaults.object(forKey: "defaultModeForNewSpaces") == nil)
        #expect(!app.canReplayOnboarding && app.canSetBothGaps)
        #expect(!app.isLockedForRecovery(\.highlightActiveWindow))
        #expect(!app.isLockedForRecovery(\.autoTilingPreferences))
        #expect(!app.canApplyStarterProfile(.dragSnap) && !app.canApplyStarterProfile(.manualAssignment))
    }

    private final class FailingStore: UserDefaults, @unchecked Sendable {
        var failRecovery = false

        override func set(_ value: Any?, forKey key: String) {
            if key == "autoTilingPreferences", let bytes = value as? Data, data(forKey: key) != nil,
               failRecovery || (try? JSONDecoder().decode(AutoTilingPreferences.self, from: bytes))?.maxWindows == 3 {
                super.set(Data("[]".utf8), forKey: key)
                return
            }
            super.set(value, forKey: key)
        }
    }

    @Test("A lost write attempts to restore exact bytes and missing keys without promising recovery", arguments: [false, true])
    func writeFailure(recoveryFails: Bool) async throws {
        let domain = TestDefaults(prefix: "profile-write")
        defer { domain.remove() }
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        let store = try #require(FailingStore(suiteName: domain.name))
        app.layoutManager.useTemporaryDefaults(store, domain: domain.name)
        let previous = Data(#"{"maxWindows": 4}"#.utf8)
        store.set(previous, forKey: AutoTilingPreferencesStorage.key)
        store.failRecovery = recoveryFails
        let patch = try ProfilePatch([
            "appearance.screenEdgeGap": .integer(20), "autoTiling.maxWindows": .integer(3),
            "appearance.highlightActiveWindow": .boolean(false)
        ])
        let result = await patch.apply(in: app)
        #expect(result.profileApplyV1 == .recoveryRequired)
        #expect(result.stderr.contains("Could not verify recovery"))
        #expect(result.exitCode == 1 && result.stderr.contains("Safety copy:"))
        #expect(try copies().count == 1)
        #expect(!app.isApplyingProfile && !app.profileApplyInProgress)
        #expect(app.highlightActiveWindow && app.screenEdgeGap == 4)
        #expect(app.screenManager.screenEdgeGap == 4 && app.autoTilingPreferences == .default)
        #expect(store.object(forKey: "screenEdgeGap") == nil)
        #expect(store.object(forKey: "highlightActiveWindow") == nil)
        #expect((store.data(forKey: AutoTilingPreferencesStorage.key) == previous) == !recoveryFails)
    }

    @Test("Every display needs a saved mode on a confirmed desktop, including with shared Spaces")
    func modes() {
        let app = isolatedApp()
        let screens = [(id: "a", key: "P"), (id: "b", key: "P")]
        let desk = DisplaySpaceInfo(displayID: "P", spaceIDs: ["1"], currentSpaceID: "1", currentSpaceIndex: 1)
        let spaces = SpaceSnapshot(displayOrder: ["P"], displaySpaces: ["P": desk])
        func safe(_ separate: Bool = false) -> Bool {
            app.hasSavedProfileModes(screens: screens, spaces: spaces, cached: spaces.displaySpaces, separate: separate)
        }
        app.screenConfigurations[ConfigurationKey.make(spaceID: "1", screenID: "a")] = ScreenConfiguration(mode: .none)
        #expect(!safe())
        app.screenConfigurations[ConfigurationKey.make(spaceID: "1", screenID: "b")] = ScreenConfiguration(mode: .autoTiling)
        #expect(safe())
        #expect(!safe(true))
        #expect(!app.hasSavedProfileModes(screens: screens, spaces: spaces, cached: [:], separate: false))
        app.pendingResumeScreenIDs = ["b"]
        #expect(!safe())
    }

#if !RAPTO_HEADLESS_TESTS
    @Test("Changing the default leaves every explicit desktop mode intact")
    func currentDesktop() async throws {
        let app = isolatedApp()
        defer { try? files.removeItem(at: root) }
        let mapping = SpaceDisplayMapping.current
        let screens = app.screenManager.allScreens()
        try #require(!screens.isEmpty)
        var snapshot: [String: DisplaySpaceInfo] = [:]
        for screen in screens {
            let key = mapping.desktopOwner(for: app.screenManager.displayIdentifier(for: screen))
            snapshot[key] = DisplaySpaceInfo(displayID: key, spaceIDs: ["desk"], currentSpaceID: "desk", currentSpaceIndex: 1)
        }
        let spaces = SpaceSnapshot(displayOrder: Array(snapshot.keys), displaySpaces: snapshot)
        app.spaceManager.snapshotProvider = { spaces }
        _ = app.spaceManager.syncSpaces()
        let patch = try ProfilePatch(["general.defaultModeForNewSpaces": .string("manual"), "appearance.windowGap": .integer(8)])
        #expect(await patch.apply(in: app).profileApplyV1 == .rejected)
        #expect(app.windowGap == 4)
        #expect(!files.fileExists(atPath: root.path))
        for screen in screens {
            app.setConfiguration(ScreenConfiguration(mode: .dragSnap), forSpaceID: "desk",
                                 screenID: app.screenManager.identifier(for: screen))
        }
        let saved = app.screenConfigurations
        let stale = await patch.apply(in: app) { _ in app.spaceManager.snapshotProvider = { nil } }
        #expect(stale.profileApplyV1 == .rejected)
        app.spaceManager.snapshotProvider = { spaces }
        for mode in ["manual", "auto-tiling", "drag-to-snap", "none"] {
            let patch = try ProfilePatch(["general.defaultModeForNewSpaces": .string(mode)])
            #expect(await patch.apply(in: app).profileApplyV1 == .applied)
            #expect(app.screenConfigurations == saved)
            #expect(SettingsProfile(appState: app).defaultModeForNewSpaces.rawValue == mode)
            #expect(app.layoutManager.storageDefaults.string(forKey: "defaultModeForNewSpaces") == app.defaultModeForNewSpaces.rawValue)
        }
    }
#endif
}
#endif
