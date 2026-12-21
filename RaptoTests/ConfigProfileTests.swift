#if DEBUG && !RAPTO_HEADLESS_TESTS
import Darwin
import Foundation
import Testing
@testable import Rapto

@Suite("Bundled TOML commands")
struct ConfigProfileTests {
    private let tool = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rapto")

    private func call(_ args: [String], in folder: URL, status: Int32, socket: String? = nil,
                      executable: URL? = nil) throws -> (out: String, error: String) {
        let process = Process()
        process.executableURL = executable ?? tool
        process.currentDirectoryURL = folder
        process.arguments = ["config"] + args
        process.environment = ["RAPTO_SOCKET": socket ?? "/tmp/rapto-missing-\(UUID().uuidString).sock",
                               "LLVM_PROFILE_FILE": "/dev/null", "PATH": "/usr/bin:/bin"]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        let out = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let error = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == status)
        #expect(status == 0 ? !out.isEmpty : out.isEmpty && !error.isEmpty)
        return (out, error)
    }

    @Test("Both Debug help screens show the same shortcut and recovery guidance")
    func shortcutHelp() throws {
        let process = Process()
        process.executableURL = tool
        process.arguments = ["--help"]
        process.environment = ["LLVM_PROFILE_FILE": "/dev/null"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let help = RaptoControlRequest.settingsHelp
        #expect(text.contains(help))
        #expect(RaptoCommandParser.helpText.contains(help))
        #expect(help.contains("[shortcuts]") && help.contains("disabled"))
        #expect(help.contains("every action that shares a key"))
        #expect(help.contains("current shortcut is unavailable"))
        #expect(help.contains("shortcut conflicts") && help.contains("JSON backup"))
    }

    @Test("Validate locally and reject the entire document with a bounded diagnostic")
    func validate() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("my profile.toml")
        let name = file.lastPathComponent
        func check(_ input: Data, _ code: Int32) throws -> String {
            try input.write(to: file)
            let result = try call(["validate", name], in: dir, status: code)
            #expect(try Data(contentsOf: file) == input)
            #expect(result.error.count < 512)
            return result.error
        }
        let sample = "# \u{2603}\nschema = 1\nappearance = {\n windowGap = 0, highlightActiveWindow = false,\n}\n"
        #expect(try check(Data(sample.utf8), 0).isEmpty)
        let link = dir.appendingPathComponent("profile-link")
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        let command = dir.appendingPathComponent("rapto")
        try fm.createSymbolicLink(at: command, withDestinationURL: tool)
        _ = try call(["validate", link.path], in: dir, status: 0, executable: command)
        _ = try call(["apply", name, "--dry-run"], in: dir, status: 1)
        _ = try call(["apply", name], in: dir, status: 1)
        for args in [["apply", "--write"], ["apply", "--dry-run"], ["apply", name, "--json"],
                     ["validate"], ["validate", name, "--json"], ["validate", "--help"]] {
            _ = try call(args, in: dir, status: 2)
        }
        for section in ["[shortcuts]", "shortcuts = {}", "shortcuts.focus_left='disabled'", "[\"shortcuts\"]"] {
            let input = Data((sample + section).utf8)
            _ = try check(input, 0)
            #expect(try call(["apply", name], in: dir, status: 1).error.contains("Could not connect"))
            #expect(try Data(contentsOf: file) == input)
        }
        for path in [".", "missing", "/dev/null", name + "/"] {
            _ = try call(["validate", path], in: dir, status: 1)
        }
        let max = Data((sample + "#").utf8)
        let full = max + Data(repeating: 32, count: 65536 - max.count)
        #expect(try check(full, 0).isEmpty)
        #expect(try check(full + Data([32]), 2).contains("64 KiB"))
        #expect(try check(max + Data([255]), 2).contains("UTF-8"))
        let syntax = try check(Data("schema=1\nschema=1\n".utf8), 2)
        #expect(syntax.contains("line 2") && syntax.contains("column"))
        let duplicate = "schema=1\n[shortcuts]\nfocus_left='alt-h'\nfocus_right='alt-h'"
        #expect(try check(Data(duplicate.utf8), 2).contains("both use alt-h"))
        for name in SettingsProfile.reservedShortcuts {
            let reserved = "schema=1\nshortcuts.move_up='\(name)'"
            #expect(try check(Data(reserved.utf8), 2).contains("reserved system shortcut"))
        }
        for bad in ["", "schema=1", "schema=2\nappearance.windowGap=8", "schema=1.0\nappearance.windowGap=8",
                    sample + "[unknown]", sample + "shortcuts.focus_left='h'", sample + "autoTiling.layouts.01='full'",
                    sample + "autoTiling.MaxWindows=2", sample + "[[shortcuts]]", sample + "general.other=false",
                    "schema=1\n\"appearance.windowGap\"=8", "schema=1\n" + String(repeating: "a.", count: 160) + "b=2"] {
            _ = try check(Data(bad.utf8), 2)
        }
        for value in ["true", "8.0", "'8'", "8e0", "nan", "-inf", "6", "2026-01-01", "[8]", "{v=8}"] {
            let error = try check(Data("schema=1\nappearance.windowGap=\(value)".utf8), 2)
            #expect(error.contains("appearance.windowGap"))
        }
    }

    @Test("A paused preview receives only the specified values and detects local conflicts")
    func preview() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("local-only.toml")
        let path = "/tmp/rapto-config-\(UUID().uuidString).sock"
        let server = RaptoControlServer(socketPath: path) { request in
            #expect(!request.argv.joined().contains("local-only"))
            let app = AppState(startServices: false)
            app.isPaused = true
            app.windowGap = 4
            let reply = await RaptoCommandExecutor.handleCLI(arguments: request.argv, appState: app)
            #expect(app.isPaused && app.windowGap == 4)
            return reply
        }
        try #require(server.start())
        defer { server.stop() }
        func preview(_ body: String, _ code: Int32) throws -> (out: String, error: String) {
            let data = Data(("# local-only\nschema=1\n" + body).utf8)
            try data.write(to: file)
            let result = try call(["apply", file.lastPathComponent, "--dry-run"], in: dir, status: code, socket: path)
            #expect(try Data(contentsOf: file) == data)
            return result
        }
        let result = try preview("appearance.windowGap=0", 0)
        #expect(result.out == ProfilePatch.previewHeader + "appearance.windowGap: 4 → 0\n")
        #expect(result.error.contains("move or resize"))
        #expect(try preview("appearance.windowGap=4", 0).out.contains("No differences."))
        #expect(try preview("shortcuts.focus_left='ctrl-tab'", 2).error.contains("Cycle Group"))
        try Data("schema=1\nappearance.windowGap=0".utf8).write(to: file)
        #expect(try call(["apply", file.lastPathComponent], in: dir, status: 1, socket: path).error.contains("paused"))
    }

    @Test("The CLI names the current unavailable shortcut in both preview and rejection")
    func unavailableShortcut() throws {
        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: dir) }
        let file = dir.appendingPathComponent("profile.toml")
        try Data("schema=1\nshortcuts.focus_left='disabled'".utf8).write(to: file)
        let path = "/tmp/rapto-apply-\(UUID().uuidString).sock"
        let server = RaptoControlServer(socketPath: path) { request in
            let app = AppState(startServices: false)
            let keys = TestHotkeys()
            if let left = HotkeyPreset.rapto.bindings[.focusLeft] { keys.rejected.insert(left) }
            keys.install(.rapto, on: app.hotkeyManager)
            return await RaptoCommandExecutor.handleCLI(arguments: request.argv, appState: app)
        }
        try #require(server.start())
        defer { server.stop() }
        let args = ["apply", file.lastPathComponent]
        let preview = try call(args + ["--dry-run"], in: dir, status: 0, socket: path)
        let rejected = try call(args, in: dir, status: 1, socket: path)
        #expect(preview.out.contains("→ disabled"))
        #expect(rejected.error.contains("Focus Left (ctrl-alt-left)"))
        #expect(preview.error.contains(rejected.error))
    }

    @Test("Apply sends just typed settings to the selected Debug instance and checks the reply")
    func write() throws {
        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: dir) }
        let file = dir.appendingPathComponent("local-only.toml")
        let data = Data("# local-only\nschema=1\nappearance.highlightActiveWindow=false".utf8)
        try data.write(to: file)
        let path = "/tmp/rapto-apply-\(UUID().uuidString).sock"
        let server = RaptoControlServer(socketPath: path) { request in
            #expect(request.argv.starts(with: ProfilePatch.writePrefix))
            #expect(!request.argv.joined().contains("local-only"))
            let app = AppState(startServices: false, customTemplateStorage: CustomTemplateStorage(storageDirectory: dir))
            let reply = await RaptoCommandExecutor.handleCLI(arguments: request.argv, appState: app)
            #expect(!app.highlightActiveWindow)
            return reply
        }
        try #require(server.start())
        defer { server.stop() }
        let response = try call(["apply", file.lastPathComponent], in: dir, status: 0, socket: path)
        #expect(response.out.hasPrefix("Applied profile settings.\nappearance.highlightActiveWindow: true → false\nSafety copy: "))
        #expect(response.error.isEmpty)
        #expect(try Data(contentsOf: file) == data)

        let other = path + ".old"
        let old = RaptoControlServer(socketPath: other) { _ in .success("OK\n") }
        try #require(old.start())
        defer { old.stop() }
        let unknown = try call(["apply", file.lastPathComponent], in: dir, status: 1, socket: other)
        #expect(unknown.error.contains("--dry-run"))
    }

    @Test("Dump explains a pending restart and recovery without forwarding unknown errors")
    func dumpErrors() throws {
        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: dir) }

        func check(_ message: String, handler: @escaping RaptoControlServer.Handler) throws {
            let path = "/tmp/rapto-dump-\(UUID().uuidString).sock"
            let server = RaptoControlServer(socketPath: path, handler: handler)
            try #require(server.start())
            defer { server.stop() }
            for args in [["dump"], ["dump", "profile.toml"]] {
                let result = try call(args, in: dir, status: 1, socket: path)
                #expect(result.error == message + "\n")
            }
        }

        try check(ProfilePatch.restartMessage) { request in
            let app = AppState(startServices: false)
            app.settingsImportState = .awaitingRestart
            return await RaptoCommandExecutor.handleCLI(arguments: request.argv, appState: app)
        }
        try check(ProfilePatch.recoveryMessage) { request in
            let app = AppState(startServices: false)
            app.profileRecoveryRequired = true
            return await RaptoCommandExecutor.handleCLI(arguments: request.argv, appState: app)
        }
        try check(ProfileAppName.shortcutRecoveryMessage) { request in
            let app = AppState(startServices: false)
            app.shortcutRecoveryState = HotkeyPresetState(selecting: .rapto)
            return await RaptoCommandExecutor.handleCLI(arguments: request.argv, appState: app)
        }
        let fallback = "Could not read the settings profile. Check that the matching Rapto Debug is running."
        try check(fallback) { _ in .failure(ProfilePatch.restartMessage + "\nUnexpected detail") }
        #expect(try call(["dump"], in: dir, status: 1).error == fallback + "\n")
        #expect(try files.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test("A dump with reserved, inherited and duplicate shortcuts passes local validation unchanged")
    func dumpConflicts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = "/tmp/rapto-dump-\(UUID().uuidString).sock"
        let duplicate = try #require(HotkeyBinding(profileName: "alt-h"))
        let reserved = try #require(HotkeyBinding(profileName: "cmd-tab"))
        let server = RaptoControlServer(socketPath: path) { request in
            guard request.argv == SettingsProfile.request else { return .failure("Invalid request") }
            let app = AppState(startServices: false)
            let defaults = app.layoutManager.storageDefaults
            let store = HotkeyPresetStorage(userDefaults: defaults)
            store.savePresetType(.custom)
            store.saveBasePresetType(.vimStyle)
            store.saveCustomBindings([.focusRight: duplicate, .moveUp: reserved, .swapUp: .cleared, .swapDown: .cleared])
            app.activeHotkeyPreset = .custom
            let before = defaults.dictionaryRepresentation() as NSDictionary
            let response = RaptoCommandExecutor.execute(.configDump, appState: app)
            #expect(defaults.dictionaryRepresentation() as NSDictionary == before)
            return response
        }
        try #require(server.start())
        defer { server.stop() }
        let dump = try call(["dump"], in: dir, status: 0, socket: path)
        #expect(dump.error == "Skipped unavailable or unsupported settings: shortcuts.focus_left, shortcuts.focus_right, shortcuts.move_up.\n")
        #expect(!dump.out.contains("focus_left =") && !dump.out.contains("focus_right =") && !dump.out.contains("move_up ="))
        #expect(dump.out.contains("swap_up = \"disabled\"") && dump.out.contains("swap_down = \"disabled\""))
        #expect(dump.out.contains("focus_up = \"alt-k\""))
        let file = dir.appendingPathComponent("export.toml")
        try Data(dump.out.utf8).write(to: file)
        let validation = try call(["validate", file.lastPathComponent], in: dir, status: 0)
        #expect(validation.out.contains("Settings checked: 23") && validation.error.isEmpty)
        #expect(try String(contentsOf: file, encoding: .utf8) == dump.out)
    }

    @Test("Apply an entire Vim Style dump over Rapto and reject the reverse screen shortcut conflict")
    func fullProfile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = "/tmp/rapto-keys-\(UUID().uuidString).sock"
        let app = await MainActor.run {
            let state = AppState(startServices: false, customTemplateStorage: CustomTemplateStorage(storageDirectory: dir))
            TestHotkeys().install(.rapto, on: state.hotkeyManager)
            return state
        }
        let server = RaptoControlServer(socketPath: path) { request in
            await RaptoCommandExecutor.handleCLI(arguments: request.argv, appState: app)
        }
        try #require(server.start())
        defer { server.stop() }
        func run(_ args: [String], _ status: Int32 = 0) throws -> String {
            let result = try call(args, in: dir, status: status, socket: path)
            return status == 0 ? result.out : result.error
        }
        let rapto = try run(["dump"])
        try Data(rapto.utf8).write(to: dir.appendingPathComponent("rapto.toml"))
        await MainActor.run {
            let storage = HotkeyPresetStorage(userDefaults: app.layoutManager.storageDefaults)
            storage.savePresetType(.vimStyle)
            app.activeHotkeyPreset = .vimStyle
            app.hotkeyManager.directional.reset()
            TestHotkeys().install(.vimStyle, on: app.hotkeyManager)
        }
        let vim = try run(["dump"])
        #expect(vim.contains("alt-h") && vim != rapto)
        #expect(try run(["apply", "rapto.toml"], 2).contains("Move to Left Screen"))
        #expect(try run(["dump"]) == vim)
        try Data(vim.utf8).write(to: dir.appendingPathComponent("vim.toml"))
        await MainActor.run {
            let storage = HotkeyPresetStorage(userDefaults: app.layoutManager.storageDefaults)
            storage.savePresetType(.rapto)
            app.activeHotkeyPreset = .rapto
            app.hotkeyManager.directional.reset()
            TestHotkeys().install(.rapto, on: app.hotkeyManager)
        }
        #expect(try run(["validate", "vim.toml"]).contains("Settings checked: 26"))
        let preview = try run(["apply", "vim.toml", "--dry-run"])
        #expect(try run(["dump"]) == rapto)
        let result = try run(["apply", "vim.toml"])
        #expect(result.contains(preview.dropFirst(ProfilePatch.previewHeader.count)))
        #expect(try run(["dump"]) == vim)
        #expect(try run(["apply", "vim.toml"]).contains("No differences."))
        await MainActor.run {
            let state = HotkeyPresetStorage(userDefaults: app.layoutManager.storageDefaults).loadState()
            #expect(state.base == .rapto && state.type == .custom)
            #expect(state.overrides.count == 12)
            #expect(state.bindings[.resizeGrowWidth] == HotkeyPreset.rapto.bindings[.resizeGrowWidth])
            #expect(app.hotkeyManager.directional.matches(state.preset))
        }
    }
}
#endif
