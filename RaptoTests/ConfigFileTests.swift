import AppKit
import Testing
@testable import Rapto

#if !RAPTO_HEADLESS_TESTS
/// These parse with the command line tool inside the test app, as the app itself does.
@MainActor
@Suite("Settings file")
final class ConfigFileTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let app: AppState
    private let file: ConfigFile
    private var text: String {
        get { (try? String(contentsOf: file.url, encoding: .utf8)) ?? "" }
        set { try! newValue.write(to: file.url, atomically: true, encoding: .utf8) }
    }

    init() {
        app = AppState(startServices: false, customTemplateStorage: CustomTemplateStorage(storageDirectory: root.appendingPathComponent("support")))
        file = ConfigFile(app: app, url: root.appendingPathComponent("config/config.toml"))
        app.configFile = file
    }

    isolated deinit {
        file.turnOff()
        try? FileManager.default.removeItem(at: root)
    }

    private func replace(_ old: String, _ new: String) {
        #expect(text.contains(old))
        text = text.replacingOccurrences(of: old, with: new)
    }

    /// The same settings and preferences, as after a restart.
    private func relaunched() -> ConfigFile { ConfigFile(app: app, url: file.url) }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<100 where !condition() { try? await Task.sleep(for: .milliseconds(50)) }
        #expect(condition())
    }

    @Test("Nothing is written until the user creates the file")
    func off() async {
        file.start()
        app.windowGap = 8
        await file.syncNow()
        #expect(file.status == .off && !file.exists)
    }

    @Test("A new file holds every setting but the apps, and parses back")
    func creates() async throws {
        try file.create()
        #expect(file.status == .synced && file.isEnabled)
        #expect(text.contains("[appearance]") && text.contains("\nwindowGap = 4\n"))
        #expect(!text.contains("\nignored") && !text.contains("com.apple"))
        let before = text
        let next = relaunched()
        next.start()
        await next.syncNow()
        #expect(next.status == .synced && text == before)
        next.turnOff()
        #expect(next.status == .off && text == before)
    }

    @Test("An edit of the file changes the app, and a change in the app changes only its line")
    func bothWays() async throws {
        try file.create()
        replace("windowGap = 4", "windowGap = 12 # roomy")
        await file.syncNow()
        #expect(app.windowGap == 12 && file.status == .synced)

        let before = text
        app.showsHints = false
        await file.syncNow()
        #expect(text == before.replacingOccurrences(of: "showsHints = true", with: "showsHints = false"))
    }

    @Test("Edits are noticed without asking, in place, replaced and through a link")
    func watches() async throws {
        let dotfiles = root.appendingPathComponent("dotfiles")
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: file.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let target = dotfiles.appendingPathComponent("rapto.toml")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(at: file.url, withDestinationURL: target)
        try file.create()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.url.path) == target.path)

        let handle = try FileHandle(forWritingTo: target)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("appearance.windowGap = 9\n".utf8))
        try handle.close()
        await waitUntil { app.windowGap == 9 }
        try "appearance.windowGap = 10\n".write(to: target, atomically: true, encoding: .utf8)
        await waitUntil { app.windowGap == 10 }

        // Preferences are where the app notices its own changes
        app.windowGap = 11
        app.layoutManager.storageDefaults.set(11, forKey: "windowGap")
        await waitUntil { text == "appearance.windowGap = 11\n" }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.url.path) == target.path)
    }

    @Test("A broken file changes nothing, is not written to, and recovers")
    func broken() async throws {
        try file.create()
        for (bad, reason) in [("windowGap = = 9", "not valid TOML. Check line"), ("windowGap = 99", "must be a number"),
                              ("windowGapp = 9", "appearance.windowGapp is not a Rapto setting")] {
            let good = text
            replace("windowGap = 4", bad)
            replace("showsHints = true", "showsHints = false")
            let broken = text
            await file.syncNow()
            guard case .problem(let message) = file.status else { Issue.record("Accepted \(bad)"); continue }
            #expect(message.contains(reason), "\(message)")
            #expect(app.windowGap == 4 && app.showsHints)
            app.groupIndicatorsHidden.toggle()
            await file.syncNow()
            #expect(text == broken)
            text = good
            await file.syncNow()
            #expect(file.status == .synced && text.contains("hidden = \(app.groupIndicatorsHidden)"))
        }
    }

    @Test("Changing one line does not take back another setting changed in the app")
    func separateLines() async throws {
        try file.create()
        app.showsHints = false
        replace("windowGap = 4", "windowGap = 6")
        await file.syncNow()
        #expect(app.windowGap == 6 && !app.showsHints)
        #expect(text.contains("showsHints = false") && text.contains("windowGap = 6"))
    }

    @Test("After a restart an edited file wins, and an untouched one follows the app")
    func restart() async throws {
        try file.create()
        app.screenEdgeGap = 7
        let second = relaunched()
        second.start()
        await second.syncNow()
        #expect(app.screenEdgeGap == 7 && text.contains("screenEdgeGap = 7"))
        replace("screenEdgeGap = 7", "screenEdgeGap = 3")
        let third = relaunched()
        third.start()
        await third.syncNow()
        #expect(app.screenEdgeGap == 3)
    }

    @Test("A removed line leaves its setting alone and is not added again")
    func removedLine() async throws {
        try file.create()
        replace("windowGap = 4\n", "")
        await file.syncNow()
        app.windowGap = 9
        await file.syncNow()
        #expect(app.windowGap == 9 && !text.contains("windowGap") && file.status == .synced)
    }

    @Test("A paused app applies the file once it resumes")
    func paused() async throws {
        try file.create()
        app.isPaused = true
        replace("windowGap = 4", "windowGap = 5")
        await file.syncNow()
        guard case .waiting = file.status else { Issue.record("\(file.status)"); return }
        #expect(app.windowGap == 4)
        app.isPaused = false
        await waitUntil { app.windowGap == 5 }
    }

    @Test("A missing file keeps the settings, and its return is noticed")
    func missing() async throws {
        try file.create()
        let saved = text
        try FileManager.default.removeItem(at: file.url)
        app.windowGap = 6
        await file.syncNow()
        guard case .problem(let message) = file.status else { Issue.record("\(file.status)"); return }
        #expect(message.contains("was not found") && app.windowGap == 6 && !file.exists)
        text = saved
        await waitUntil { file.status == .synced }
        #expect(app.windowGap == 6 && text.contains("windowGap = 6"))
    }

    @Test("Another style in the file brings its shortcuts, a whole file from elsewhere keeps its own")
    func style() async throws {
        try file.create()
        replace("style = \"Rapto\"", "style = \"Vim Style\"")
        await file.syncNow()
        #expect(app.shortcutEditorState == HotkeyPresetState(selecting: .vimStyle))
        let vim = HotkeyPreset.vimStyle.bindings[.focusLeft]!.configName!
        #expect(text.contains("focus_left = \"\(vim)\"") && file.status == .synced)

        let own = text.replacingOccurrences(of: "focus_left = \"\(vim)\"", with: "focus_left = \"ctrl-alt-f13\"")
        file.turnOff()
        try ConfigSettings.apply(["shortcuts.style": .string("Rapto")], in: app)
        text = own
        await file.adopt()
        #expect(app.shortcutEditorState.base == .vimStyle && file.status == .synced)
        #expect(app.shortcutEditorState.bindings[.focusLeft]?.configName == "ctrl-alt-f13")
        #expect(app.shortcutEditorState.bindings[.focusRight] == HotkeyPreset.vimStyle.bindings[.focusRight])
    }

    @Test("The first edit makes one backup")
    func backup() async throws {
        try file.create()
        for gap in 5...7 {
            replace("windowGap = \(gap - 1)", "windowGap = \(gap)")
            await file.syncNow()
        }
        let folder = RaptoStoragePaths(directory: root.appendingPathComponent("support")).safetyCopiesDirectory
        let copies = try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".json") }
        #expect(app.windowGap == 7 && copies.count == 1)
    }

    @Test("Commands in Terminal")
    func commands() async throws {
        func run(_ words: String...) async -> RaptoControlResponse {
            await RaptoCommandExecutor.handleCLI(arguments: ["config"] + words, appState: app)
        }
        #expect(await run("status").stdout.contains("rapto config init"))
        #expect(await run("get", "appearance.windowGap").stdout == "4\n")
        #expect(await run("set", "appearance.windowGap", "8").stdout == "appearance.windowGap = 8\n")
        #expect(app.windowGap == 8 && !file.exists)
        #expect(await run("init").ok)
        #expect(text.contains("windowGap = 8"))
        #expect(await run("reset", "appearance.windowGap").ok)
        #expect(text.contains("windowGap = 4"))
        #expect(await run("list").stdout.contains("\nshortcuts.style = \"Rapto\"\n"))
        #expect(await run("set", "appearance.windowGap", "big").exitCode == 2)
        #expect(await run("set", "nothing", "1").exitCode == 2)
        #expect(await run("get").exitCode == 2)

        file.turnOff()
        text = "appearance.windowGap = 2\n"
        #expect(await run("init").stderr.contains("--use-existing"))
        #expect(app.windowGap == 4 && text == "appearance.windowGap = 2\n")
        #expect(await run("init", "--use-existing").ok)
        #expect(app.windowGap == 2)
        #expect(await run("init", "--replace").ok)
        #expect(text.contains("[shortcuts]"))

        app.isPaused = true
        #expect(await run("get", "appearance.windowGap").ok)
        #expect(await run("set", "appearance.windowGap", "3").ok == false)
        #expect(app.windowGap == 2)
    }

    @Test("A web link cannot change settings")
    func links() {
        #expect(!RaptoCommandExecutor.handleURL(URL(string: "rapto://config/set?appearance.windowGap=9")!, appState: app))
    }
}
#endif
