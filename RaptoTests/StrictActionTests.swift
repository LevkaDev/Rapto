import AppKit
import Foundation
import Testing
@testable import Rapto

@Suite("Strict CLI actions")
@MainActor
struct StrictActionTests {
    private let session = UUID()

    private var prefix: [String] {
        ["--strict", "--json", "--if-session", session.uuidString, "--display", "screen-B", "--if-desktop", "space-37"]
    }

    @Test("Only guarded mode changes and layout IDs are accepted")
    func syntax() throws {
        for args in [["mode", "manual"], ["mode", "auto"], ["mode", "snap"], ["mode", "off"],
                     ["layout", UUID().uuidString]] {
            let command = try RaptoCommandParser.parse(cliArguments: prefix + args).get()
            #expect(!command.isAllowedWhilePaused)
        }
        let invalid = [["mode", "cycle"], ["mode", "next"], ["mode", "unknown"], ["layout", "restore"],
                       ["layout", "Two Columns"], ["layout", "apply", UUID().uuidString], ["focus", "right"],
                       ["mode", "manual", "--json"], ["--display", "second", "mode", "off"]]
        for args in invalid {
            if case .success = RaptoCommandParser.parse(cliArguments: prefix + args) {
                Issue.record("Accepted unsupported strict command")
            }
        }
        for index in [0, 2, 3, 4, 5, 6, 7] {
            var args = prefix
            args.remove(at: index)
            if case .success = RaptoCommandParser.parse(cliArguments: args + ["mode", "snap"]) {
                Issue.record("Missing guard at index \(index)")
            }
        }
    }

    @Test("Existing layout and workspace names can include option-like words")
    func legacyNames() {
        let name = ["Work", "--strict", "--json", "--display", "left"]
        #expect(RaptoCommandParser.parse(cliArguments: ["layout"] + name) == .success(.applyLayout(query: name.joined(separator: " "))))
        #expect(RaptoCommandParser.parse(cliArguments: ["workspace"] + name) == .success(.openWorkspace(query: name.joined(separator: " "))))
        if case .success = RaptoCommandParser.parse(url: URL(string: "rapto://--strict/mode/manual")!) {
            Issue.record("Strict actions are CLI only")
        }
    }

    @Test("Reject invalid, duplicate, or misplaced options and malformed IDs")
    func options() throws {
        for option in ["--strict", "--json", "--unknown", "--if-session", "--if-desktop", "--display"] {
            let args = prefix + [option, "mode", "manual"]
            #expect(throws: RaptoCommandError.self) { try StrictAction.parse(args).get() }
        }
        for (index, bad) in [(3, "session"), (5, ""), (5, " screen-B"), (7, " "), (7, "--json")] {
            var args = prefix + ["mode", "auto"]
            args[index] = bad
            #expect(throws: RaptoCommandError.self) { try StrictAction.parse(args).get() }
        }
        let plain = try StrictAction.parse(prefix.filter { $0 != "--json" } + ["mode", "manual"]).get()
        #expect(!plain.json)
        #expect(plain.operation == .mode("manualAssignment"))
        let reordered = ["--json", "--display", "screen-B", "--strict", "--if-session", session.uuidString,
                         "--if-desktop", "space-37", "mode", "manual"]
        #expect(try RaptoCommandParser.parse(cliArguments: reordered).get() == .strict(StrictAction.parse(reordered).get()))
        #expect(RaptoControlRequest(argv: reordered).additionalWait == 0)
        #expect(!RaptoControlRequest(argv: ["workspace", "--strict", "--json"]).isStrictJSON)
    }

    @Test("Select the exact display only when fresh and cached desktop identities agree")
    func targets() throws {
        let request = try StrictAction.parse(prefix + ["mode", "off"]).get()
        let info = DisplaySpaceInfo(displayID: "B", spaceIDs: ["space-37"], currentSpaceID: "space-37", currentSpaceIndex: 1)
        let other = DisplaySpaceInfo(displayID: "A", spaceIDs: ["space-1"], currentSpaceID: "space-1", currentSpaceIndex: 1)
        let screens = [("screen-A", "A"), ("screen-B", "B")]
        let spaces = SpaceSnapshot(displayOrder: ["A", "B"], displaySpaces: ["A": other, "B": info])
        func result(_ ids: [(String, String)], live: SpaceSnapshot?, cached: [String: DisplaySpaceInfo],
                    separate: Bool = true) -> Result<Int, StrictAction.TargetError> {
            request.resolve(screens: ids, spaces: live, cached: cached, separate: separate)
        }
        let cached = spaces.displaySpaces
        #expect(result(screens, live: spaces, cached: cached) == .success(1))
        #expect(result([screens[0]], live: spaces, cached: cached) == .failure(.notFound))
        #expect(result(screens + [screens[1]], live: spaces, cached: cached) == .failure(.ambiguousTarget))
        #expect(result([("screen-A", "B"), screens[1]], live: spaces, cached: cached) == .failure(.ambiguousTarget))
        #expect(result(screens, live: nil, cached: cached) == .failure(.staleState))
        #expect(result(screens, live: spaces, cached: ["A": info]) == .failure(.staleState))
        #expect(result(screens, live: spaces, cached: ["B": other]) == .failure(.staleState))
        let duplicate = SpaceSnapshot(displayOrder: ["B", "B"], displaySpaces: cached)
        #expect(result(screens, live: duplicate, cached: cached) == .failure(.ambiguousTarget))
        let shared = SpaceSnapshot(displayOrder: ["Main"], displaySpaces: ["Main": info, "B": info])
        #expect(result(screens, live: shared, cached: cached, separate: false) == .success(1))
        var full = info
        full.isFullScreen = true
        let fullscreen = SpaceSnapshot(displayOrder: ["B"], displaySpaces: ["B": full])
        #expect(result(screens, live: fullscreen, cached: cached) == .failure(.staleState))
    }

    #if !RAPTO_HEADLESS_TESTS
    private typealias Object = [String: Any]

    private func json(_ reply: RaptoControlResponse, exit: Int32 = 0) throws -> Object {
        #expect(reply.exitCode == exit)
        #expect(reply.ok == (exit == 0))
        #expect((exit == 0 ? reply.stderr : reply.stdout).isEmpty)
        let data = Data((exit == 0 ? reply.stdout : reply.stderr).utf8)
        let value = try #require(JSONSerialization.jsonObject(with: data) as? Object)
        #expect(value["schemaVersion"] as? Int == 1)
        return value
    }

    @Test("The current snapshot authorizes one display and desktop only")
    func explicitTarget() async throws {
        let app = AppState(startServices: false)
        app.windowAccessReader = { .full }
        let screen = try #require(app.screenManager.allScreens().first)
        let id = app.screenManager.identifier(for: screen)
        let key = app.screenManager.displayIdentifier(for: screen)
        let space = "space-37"
        func source(_ current: String) -> SpaceSnapshot {
            let info = DisplaySpaceInfo(displayID: key, spaceIDs: [space, "space-24"], currentSpaceID: current,
                                        currentSpaceIndex: current == space ? 1 : 2)
            return SpaceSnapshot(displayOrder: [key], displaySpaces: [key: info])
        }
        let original = source(space)
        _ = app.spaceManager.applySnapshot(original, notify: false)
        app.spaceManager.snapshotProvider = { original }
        app.setConfiguration(ScreenConfiguration(mode: .none), forSpaceID: space, screenID: id)
        let snapshot = try json(await RaptoCommandExecutor.handleCLI(arguments: ["snapshot", "--json"], appState: app))
        let sessionID = try #require(snapshot["sessionID"] as? String)
        let flags = ["--strict", "--json", "--if-session", sessionID, "--display", id, "--if-desktop", space]
        func run(_ args: [String], exit: Int32 = 0) async throws -> Object {
            try json(await RaptoCommandExecutor.handleCLI(arguments: flags + args, appState: app), exit: exit)
        }
        let mode = try await run(["mode", "snap"])
        #expect(mode["status"] as? String == "completed")
        #expect(mode["displayID"] as? String == id)
        #expect(mode["desktopID"] as? String == space)
        #expect(mode["sessionID"] as? String == sessionID)
        #expect(app.mode(for: screen) == .dragSnap)
        let layout = PredefinedTemplates.halvesVertical.id
        let applied = try await run(["layout", layout.uuidString])
        #expect(applied["status"] as? String == "completed")
        #expect(app.configuration(forSpaceID: space, screenID: id).dragSnapTemplateID == layout)
        let again = try await run(["layout", layout.uuidString])
        #expect(again["status"] as? String == "unchanged")
        let moved = source("space-24")
        app.spaceManager.snapshotProvider = { moved }
        let stale = try await run(["mode", "off"], exit: 1)
        #expect(stale["code"] as? String == "staleState")
        #expect(app.mode(for: screen) == .dragSnap)
        #expect(app.spaceManager.displaySpaces[key]?.currentSpaceID == space)
        app.spaceManager.snapshotProvider = { original }
        app.activeWindowsProvider = { [] }
        let manual = try await run(["mode", "manual"])
        #expect(manual["status"] as? String == "accepted")
        let manualLayout = try await run(["layout", layout.uuidString])
        #expect(manualLayout["status"] as? String == "accepted")
        let slots = app.layoutManager.state(forScreenID: id).slots
        #expect(slots.count == 2)
        let repeatedMode = try await run(["mode", "manual"])
        let repeatedLayout = try await run(["layout", layout.uuidString])
        #expect(repeatedMode["status"] as? String == "unchanged")
        #expect(repeatedLayout["status"] as? String == "unchanged")
        #expect(app.layoutManager.state(forScreenID: id).slots == slots)

        // A desktop may have an active grid inherited from the default, with no explicit entry.
        app.screenConfigurations.removeValue(forKey: ConfigurationKey.make(spaceID: space, screenID: id))
        app.defaultModeForNewSpaces = .manualAssignment
        let inherited = try await run(["mode", "manual"])
        #expect(inherited["status"] as? String == "unchanged")
        #expect(app.layoutManager.state(forScreenID: id).slots == slots)
        #expect(app.screenConfigurations[ConfigurationKey.make(spaceID: space, screenID: id)] == nil)

        // If the screen vanishes after dispatch, the caller cannot assume nothing happened.
        var reads = 0
        app.spaceManager.snapshotProvider = {
            reads += 1
            return reads == 1 ? original : nil
        }
        let lost = try await run(["mode", "off"], exit: 1)
        #expect(lost["code"] as? String == "outcomeUnknown")
        #expect(app.mode(for: screen) == .none)
        #expect(reads == 2)
    }

    @Test("Failures leave settings and layouts untouched, including during resume")
    func rejected() async throws {
        let app = AppState(startServices: false)
        app.windowAccessReader = { .full }
        let screen = try #require(app.screenManager.allScreens().first)
        let id = app.screenManager.identifier(for: screen)
        let key = app.screenManager.displayIdentifier(for: screen)
        let space = "space-37"
        let info = DisplaySpaceInfo(displayID: key, spaceIDs: [space], currentSpaceID: space, currentSpaceIndex: 1)
        let spaces = SpaceSnapshot(displayOrder: [key], displaySpaces: [key: info])
        _ = app.spaceManager.applySnapshot(spaces, notify: false)
        app.spaceManager.snapshotProvider = { spaces }
        app.activeWindowsProvider = { Issue.record("Rejected action scanned windows"); return [] }
        app.setConfiguration(ScreenConfiguration(mode: .none), forSpaceID: space, screenID: id)
        let flags = ["--strict", "--json", "--if-session", app.snapshotSession.id.uuidString,
                     "--display", id, "--if-desktop", space]
        func reject(_ action: [String], _ code: String, replacing: Int? = nil, with value: String = "") async throws {
            var args = flags + action
            if let replacing { args[replacing] = value }
            let saved = app.screenConfigurations
            let layout = app.layoutManager.state(forScreenID: id)
            let reply = await RaptoCommandExecutor.handleCLI(arguments: args, appState: app)
            let error = try json(reply, exit: code == "invalidArguments" ? 2 : 1)
            #expect(error["code"] as? String == code)
            if code != "invalidArguments" { #expect(error["displayID"] as? String == args[5]) }
            #expect(app.screenConfigurations == saved)
            #expect(app.layoutManager.state(forScreenID: id).slots == layout.slots)
        }
        let mode = ["mode", "manual"]
        let layout = ["layout", PredefinedTemplates.halvesVertical.id.uuidString]
        try await reject(["mode", "cycle"], "invalidArguments")
        try await reject(["layout", "left"], "invalidArguments")
        try await reject(layout, "unsupported")
        try await reject(mode, "staleState", replacing: 3, with: UUID().uuidString)
        try await reject(mode, "notFound", replacing: 5, with: "absent")
        try await reject(mode, "staleState", replacing: 7, with: "space-1")
        try await reject(["layout", UUID().uuidString], "notFound")
        app.customTemplates = [PredefinedTemplates.halvesVertical]
        try await reject(layout, "ambiguousTarget")
        app.customTemplates = []
        app.windowAccessReader = { .denied }
        try await reject(mode, "permissionDenied")
        app.windowAccessReader = { .full }
        app.isPaused = true
        try await reject(mode, "paused")
        try await reject(layout, "paused")
        app.isPaused = false
        app.pendingResumeScreenIDs.insert(id)
        try await reject(mode, "staleState")
        app.pendingResumeScreenIDs.remove(id)
        app.setConfiguration(ScreenConfiguration(mode: .manualAssignment), forSpaceID: space, screenID: id)
        app.layoutManager.setLayoutWithSlots(template: PredefinedTemplates.halvesVertical,
                                             slots: [], forScreenID: id, spaceID: "space-24")
        try await reject(mode, "staleState")
        try await reject(layout, "staleState")
    }
    #endif
}
