import AppKit
import Foundation
import Testing
@testable import Rapto

@Suite("CLI snapshot")
@MainActor
struct RaptoSnapshotTests {
    private typealias Object = [String: Any]

    private func json(_ response: RaptoControlResponse) throws -> Object {
        try #require(response.ok, "Unexpected failure: \(response.stderr)")
        return try #require(JSONSerialization.jsonObject(with: Data(response.stdout.utf8)) as? Object)
    }

    private typealias Display = RaptoSnapshotState.Display

    private func screen(_ id: String, space: String = "space-37") -> Display {
        Display(id: id, visibleFrame: [-1200, 25, 1200, 800], scale: 2, desktop: 1, desktopID: space,
                mode: "manualAssignment", layoutID: nil, slots: [], windows: [])
    }

    private func reply(_ session: RaptoSnapshotSession, _ displays: [Display], only id: String? = nil,
                       gap: CGFloat = 4) -> RaptoControlResponse {
        let state = RaptoSnapshotState(paused: false, settings: .init(windowGap: gap, screenEdgeGap: 4), displays: displays)
        return session.response(to: state, displayID: id, version: "test", build: "1", bundleID: "test.app")
    }

    @Test("The full model owns the revision even for a filtered response")
    func revision() throws {
        let session = RaptoSnapshotSession()
        let a = screen("a")
        var b = screen("b")
        let first = try json(reply(session, [b, a]))
        #expect((first["displays"] as? [Object])?.compactMap { $0["id"] as? String } == ["a", "b"])
        #expect(first["revision"] as? Int == 1)
        let filtered = try json(reply(session, [a, b], only: "b"))
        #expect(filtered["revision"] as? Int == 1)
        #expect((filtered["displays"] as? [Object])?.count == 1)
        b.desktopID = "space-38"
        let changed = try json(reply(session, [a, b], only: "a"))
        #expect(changed["revision"] as? Int == 2)
        #expect(changed["sessionID"] as? String == first["sessionID"] as? String)
        #expect(try json(reply(session, [a, b], gap: 7))["revision"] as? Int == 3)
        let reset = try json(reply(RaptoSnapshotSession(), [a, b]))
        #expect(reset["revision"] as? Int == 1)
        #expect(reset["sessionID"] as? String != first["sessionID"] as? String)
    }

    @Test("A missing or ambiguous display cannot silently select another screen")
    func missingDisplay() throws {
        let session = RaptoSnapshotSession()
        for (displays, id, code) in [([screen("a")], "A", "notFound"),
                                    ([screen("a"), screen("a")], "a", "ambiguousTarget")] {
            let result = reply(session, displays, only: id)
            #expect(result.exitCode == 1)
            #expect(result.stdout.isEmpty)
            let error = try JSONDecoder().decode(RaptoJSONError.self, from: Data(result.stderr.utf8))
            #expect(error.code == code)
            #expect(error.displayID == id)
        }
    }

    @Test("Sort slots and windows, preserve group order and reject stale layout ownership")
    func layoutMembership() throws {
        let frame = CGRect(x: -999.5, y: 34, width: 800, height: 600)
        let windows = [31, 12].map {
            WindowInfo(windowID: CGWindowID($0), ownerPID: 41, title: "Test secret", ownerName: "Example", frame: frame)
        }
        let empty = Slot(id: UUID(), index: 0, frame: frame)
        let group = Slot(id: UUID(), index: 1, frame: frame, windows: windows)
        let config = ScreenConfiguration(mode: .autoTiling)
        var state = LayoutState(template: PredefinedTemplates.halvesVertical, slots: [group, empty])
        var display = screen("b")
        display.mode = config.mode.rawValue
        display.slots = nil
        display.windows = nil
        display.readLayout(state, configuration: config, floating: [:])
        #expect(display.slots == nil)
        state.observedSpaceID = "space-37"
        state.spaceID = "old"
        display.readLayout(state, configuration: config, floating: [:])
        #expect(display.slots == nil)
        state.spaceID = nil
        display.readLayout(state, configuration: config, floating: [12: 51])
        #expect(display.slots?.map(\.number) == [1, 2])
        #expect(display.slots?.last?.frame == [-999.5, 34, 800, 600])
        #expect(display.slots?.last?.windowIDs == [31, 12])
        #expect(display.slots?.last?.primaryWindowID == 31)
        #expect(display.windows?.map(\.windowID) == [12, 31])
        #expect(display.windows?.first?.floating == false)
        let session = RaptoSnapshotSession()
        let result = reply(session, [screen("a"), display], only: "b")
        let root = try json(result)
        let object = try #require((root["displays"] as? [Object])?.first)
        let slots = try #require(object["slots"] as? [Object])
        #expect(slots.first?["primaryWindowID"] is NSNull)
        #expect(slots.first?["windowIDs"] as? [Int] == [])
        let unknown = try #require(root["unknown"] as? [String])
        #expect(unknown.contains("focusedWindowID"))
        #expect(unknown.contains("displays[0].windows[0].bundleID"))
        #expect(!unknown.contains("displays[0].slots[0].primaryWindowID"))
        #expect(!result.stdout.contains("Test secret"))
        state.slots[0].windows.reverse()
        display.readLayout(state, configuration: config, floating: [:])
        #expect(try json(reply(session, [screen("a"), display]))["revision"] as? Int == 2)
    }

    @Test("A calculated snap zone does not imply membership or focus")
    func unknownFields() throws {
        var display = screen("snap")
        display.mode = "dragSnap"
        display.slots = [.init(number: 1, frame: [0, 25, 600, 800], windowIDs: nil, primaryWindowID: nil)]
        display.windows = nil
        let root = try json(reply(RaptoSnapshotSession(), [display]))
        let unknown = try #require(root["unknown"] as? [String])
        #expect(unknown.contains("displays[0].slots[0].windowIDs"))
        #expect(unknown.contains("displays[0].slots[0].primaryWindowID"))
        #expect(unknown.contains("displays[0].windows"))
        let object = try #require((root["displays"] as? [Object])?.first)
        #expect(object["windows"] is NSNull)
        #expect((object["slots"] as? [Object])?.first?["windowIDs"] is NSNull)
    }

    @Test("Encoding failure or an oversized reply leaves no partial output")
    func invalidPayload() throws {
        let session = RaptoSnapshotSession()
        let invalid = reply(session, [screen("x")], gap: .nan)
        #expect(!invalid.ok)
        #expect(invalid.stdout.isEmpty)
        let big = screen(String(repeating: "x", count: RaptoControlClient.maxResponseBytes))
        let oversized = reply(session, [big])
        #expect(!oversized.ok)
        #expect(oversized.stdout.isEmpty)
        #expect(oversized.stderr.contains("responseTooLarge"))
        #expect(try json(reply(session, []))["revision"] as? Int == 1)
    }

    @Test("An incomplete desktop list has no inferred number or global fallback")
    func incompleteDesktop() {
        let mapping = SpaceDisplayMapping(displayIDs: ["d"], screensHaveSeparateSpaces: true)
        let raw: [[String: Any]] = [["Display Identifier": "d", "Spaces": [] as [[String: Any]],
                                    "Current Space": ["ManagedSpaceID": 42]]]
        let strict = SpaceManager.parseLiveSpaceSnapshot(rawDisplays: raw, activeSpaceID: 42, mapping: mapping,
                                                        allowFallback: false)
        #expect(strict.displaySpaces["d"]?.spaceIDs == [])
        let previous = SpaceManager.parseLiveSpaceSnapshot(rawDisplays: raw, activeSpaceID: 42, mapping: mapping)
        #expect(previous.displaySpaces["d"]?.spaceIDs == ["space-42"])
    }

    @Test("Snapshot errors keep the socket path private")
    func unavailable() throws {
        let response = RaptoControlClient.send(arguments: ["snapshot", "--json"], candidatePaths: [],
                                               notRunningMessage: "Socket at private-location")
        #expect(response.exitCode == 1)
        #expect(response.stdout.isEmpty)
        #expect(!response.stderr.contains("private-location"))
        let error = try JSONDecoder().decode(RaptoJSONError.self, from: Data(response.stderr.utf8))
        #expect(error.code == "unavailable")
    }

    @Test("A cached window cannot overwrite a slot or inherit a Float from another process")
    func cachedWindows() throws {
        let glyph = SpaceBarGlyph(pid: 31, bundleIdentifier: "org.example.desktop", appName: "Hidden name",
                                  icon: NSImage(), windows: [1, 2, 3].map {
            SpaceBarWindowRef(windowID: CGWindowID($0), pid: 31, title: "Hidden title", ownerName: "Hidden owner")
        })
        let cache = SpaceBarSpace(id: 37, key: "space-37", number: 1, isCurrent: true, isFullScreen: false, glyphs: [glyph])
        var screens = [screen("left"), screen("right")]
        screens[1].windows = [.init(windowID: 1, pid: 42, bundleID: nil, floating: false)]
        RaptoSnapshotState.addCachedWindows(to: &screens, desktops: ["left": cache], floating: [2: 31, 3: 99])
        #expect(screens[0].windows?.map(\.windowID) == [2, 3])
        #expect(screens[0].windows?.map(\.floating) == [true, false])
        #expect(screens[1].windows?.first?.pid == 42)
        #expect(screens.allSatisfy { $0.partialWindows })
        let output = reply(RaptoSnapshotSession(), screens)
        #expect(!output.stdout.contains("Hidden"))
        let unknown = try #require(try json(output)["unknown"] as? [String])
        #expect(unknown.contains("displays[0].windows"))
        var duplicate = [screen("left"), screen("right")]
        RaptoSnapshotState.addCachedWindows(to: &duplicate, desktops: ["left": cache, "right": cache], floating: [:])
        #expect(duplicate.allSatisfy { $0.partialWindows && $0.windows == [] })
    }

    #if !RAPTO_HEADLESS_TESTS
    @Test("None, Drag to Snap, Auto Tiling on pause and missing desktop information stay distinct")
    func modes() async throws {
        let app = AppState(startServices: false)
        let screen = try #require(app.screenManager.allScreens().first)
        let id = app.screenManager.identifier(for: screen)
        let key = app.screenManager.displayIdentifier(for: screen)
        let info = DisplaySpaceInfo(displayID: key, spaceIDs: ["space-42"], currentSpaceID: "space-42", currentSpaceIndex: 1)
        let spaces = SpaceSnapshot(displayOrder: [key], displaySpaces: [key: info])
        _ = app.spaceManager.applySnapshot(spaces, notify: false)
        app.spaceManager.snapshotProvider = { spaces }
        app.showsSpaceBar = false
        app.isPaused = true
        func sample(_ mode: TilingMode, template: UUID? = nil) throws -> Display {
            var config = ScreenConfiguration(mode: mode)
            config.dragSnapTemplateID = template
            app.setConfiguration(config, forSpaceID: info.currentSpaceID, screenID: id)
            return try #require(app.snapshotState().displays.first { $0.id == id })
        }
        let none = try sample(.none)
        #expect(none.slots == [])
        let snap = try sample(.dragSnap, template: PredefinedTemplates.halvesVertical.id)
        #expect(snap.slots?.count == 2)
        #expect(snap.slots?.first?.windowIDs == nil)
        #expect(snap.slots?.first?.frame.count == 4)
        #expect(try sample(.dragSnap, template: UUID()).slots == nil)
        #expect(try sample(.autoTiling).slots == nil)
        app.spaceManager.snapshotProvider = { nil }
        let missing = try sample(.manualAssignment)
        #expect(missing.desktopID == nil)
        #expect(missing.mode == nil)
        #expect(missing.slots == nil)
        let error = await RaptoCommandExecutor.handleCLI(arguments: ["snapshot", "--json", "--display"], appState: app)
        #expect(error.exitCode == 2)
        #expect(error.stderr.contains("invalidArguments"))
    }

    @Test("The CLI reads a paused model with a hidden Desktops Bar without syncing or scanning windows")
    func pausedModel() async throws {
        let app = AppState(startServices: false)
        app.showsSpaceBar = false
        app.isPaused = true
        let screen = try #require(app.screenManager.allScreens().first)
        let id = app.screenManager.identifier(for: screen)
        let display = app.screenManager.displayIdentifier(for: screen)
        let space = "space-37"
        let info = DisplaySpaceInfo(displayID: display, spaceIDs: ["space-24", space],
                                    currentSpaceID: space, currentSpaceIndex: 2)
        let spaces = SpaceSnapshot(displayOrder: [display], displaySpaces: [display: info])
        _ = app.spaceManager.applySnapshot(spaces, notify: false)
        var reads = 0
        app.spaceManager.snapshotProvider = { reads += 1; return spaces }
        app.spaceManager.onAuthoritativeSpaceSync = { Issue.record("Snapshot must not sync desktops") }
        app.activeWindowsProvider = { Issue.record("Snapshot must not scan windows"); return [] }
        let template = PredefinedTemplates.halvesVertical
        app.setConfiguration(ScreenConfiguration(mode: .manualAssignment, templateID: template.id),
                             forSpaceID: space, screenID: id)
        let frame = CGRect(x: 0, y: 25, width: 900, height: 600)
        let window = WindowInfo(windowID: 45, ownerPID: 345, title: "Test secret", ownerName: "Private app",
                                bundleIdentifier: "org.example.test", frame: frame)
        let slot = Slot(id: UUID(), index: 0, frame: frame, windows: [window])
        app.layoutManager.setLayoutWithSlots(template: template, slots: [slot], forScreenID: id, spaceID: space)
        let args = ["snapshot", "--display", id, "--json"]
        let reply = await RaptoCommandExecutor.handleCLI(arguments: args, appState: app)
        let root = try json(reply)
        #expect(reads == 1)
        #expect(root["schemaVersion"] as? Int == 1)
        #expect(root["paused"] as? Bool == true)
        #expect(root["revision"] as? Int == 1)
        #expect(root["focusedWindowID"] is NSNull)
        #expect(!reply.stdout.contains("Test secret"))
        #expect(!reply.stdout.contains("Private app"))
        let screens = try #require(root["displays"] as? [Object])
        #expect(screens.count == 1)
        let result = try #require(screens.first)
        #expect(result["id"] as? String == id)
        #expect(result["desktopID"] as? String == space)
        #expect(result["desktop"] as? Int == 2)
        #expect(result["layoutID"] as? String == template.id.uuidString)
        let slots = try #require(result["slots"] as? [Object])
        #expect(slots.first?["windowIDs"] as? [Int] == [45])
        let repeated = await RaptoCommandExecutor.handleCLI(arguments: args, appState: app)
        #expect(repeated == reply)
        #expect(app.isPaused)
        #expect(app.layoutManager.state(forScreenID: id).slots == [slot])

        let moved = DisplaySpaceInfo(displayID: display, spaceIDs: info.spaceIDs,
                                     currentSpaceID: "space-24", currentSpaceIndex: 1)
        app.spaceManager.snapshotProvider = { SpaceSnapshot(displayOrder: [display], displaySpaces: [display: moved]) }
        let transition = try json(await RaptoCommandExecutor.handleCLI(arguments: args, appState: app))
        let changed = try #require((transition["displays"] as? [Object])?.first)
        #expect(changed["slots"] is NSNull)
        #expect(transition["revision"] as? Int == 2)
        #expect(app.spaceManager.displaySpaces[display] == info)
    }
    #endif
}
