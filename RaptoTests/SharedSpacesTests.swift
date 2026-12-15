import AppKit
import Testing
@testable import Rapto

@Suite("Shared desktops")
@MainActor
struct SharedSpacesTests {
    private let shared = SpaceDisplayMapping(displayIDs: ["D1", "D2"], screensHaveSeparateSpaces: false)
    private let separate = SpaceDisplayMapping(displayIDs: ["D1", "D2"], screensHaveSeparateSpaces: true)

    private func display(_ id: String, current: Int = 11) -> [String: Any] {
        [
            "Display Identifier": id,
            "Spaces": [
                ["id64": 11, "type": 0, "uuid": "A"],
                ["id64": 12, "type": 4, "pid": 42],
                ["id64": 13, "type": 0, "uuid": "B"]
            ],
            "Current Space": ["id64": current, "uuid": current == 11 ? "A" : "B"]
        ]
    }

    @Test("Only a display returning from a full-screen Space reports a full-screen exit")
    func fullScreenExit() {
        for mapping in [separate, shared] {
            let manager = SpaceManager(startMonitoring: false)
            var exits: [String] = []
            manager.onDisplaySpaceChanged = { id, _, fromFullScreen in
                if fromFullScreen { exits.append(id) }
            }
            func apply(_ current: Int) {
                var raw = display(mapping.screensHaveSeparateSpaces ? "D1" : "Main", current: current)
                raw["Current Space"] = ["id64": current]
                let displays = mapping.screensHaveSeparateSpaces ? [raw, display("D2")] : [raw]
                let snapshot = SpaceManager.parseLiveSpaceSnapshot(rawDisplays: displays, activeSpaceID: 11, mapping: mapping)
                _ = manager.applySnapshot(snapshot, notify: true)
            }
            apply(11)
            apply(13)
            apply(12)
            #expect(exits.isEmpty)
            apply(11)
            #expect(exits == (mapping.screensHaveSeparateSpaces ? ["D1"] : ["D1", "D2"]))
        }
    }

    @Test("One shared list has a physical owner even on a single-screen Mac")
    func sharedDisplayNames() {
        for ids in [["D1"], ["D1", "D2"]] {
            let mapping = SpaceDisplayMapping(displayIDs: ids, screensHaveSeparateSpaces: false)
            for name in ["Main", ""] {
                let raw = [display(name)]
                let snapshot = SpaceManager.parseLiveSpaceSnapshot(rawDisplays: raw, activeSpaceID: 11, mapping: mapping)
                #expect(snapshot.displayOrder == ["D1"])
                #expect(snapshot.displaySpaces["D1"]?.spaceIDs == ["A", "B"])
                #expect(Set(snapshot.displaySpaces.keys) == Set(ids))
                let visible = SpaceManager.visibleDesktops(in: raw, mapping: mapping)
                #expect(visible.spaceIDs == [11])
                #expect(visible.displayIDs == nil)
            }
        }
        var anonymous = display("Main")
        anonymous.removeValue(forKey: "Display Identifier")
        #expect(shared.normalized([anonymous]).first?["Display Identifier"] as? String == "D1")
        #expect(!MacOSSeparateSpaces.hasConflict(displayCount: 1, screensHaveSeparateSpaces: false))
        #expect(MacOSSeparateSpaces.hasConflict(displayCount: 2, screensHaveSeparateSpaces: false))
    }

    @Test("A missing primary UUID never turns a secondary screen into the primary")
    func unknownOrAmbiguousDisplay() {
        for ids in [[], ["", "D2"]] {
            let mapping = SpaceDisplayMapping(displayIDs: ids, screensHaveSeparateSpaces: false)
            #expect(mapping.normalized([display("Main")]).first?["Display Identifier"] as? String == "Main")
            #expect(mapping.desktopOwner(for: "D2") == "D2")
        }
        let both = separate.normalized([display("D2"), display("D1")])
        #expect(both.compactMap { $0["Display Identifier"] as? String } == ["D2", "D1"])
        let duplicate = separate.normalized([display("Main"), display("D1", current: 13)])
        #expect(duplicate.count == 1)
        #expect(SpaceManager.currentSpaceID64(forDisplayID: "D1", in: duplicate, screensHaveSeparateSpaces: true) == 13)
        #expect(SpaceManager.visibleDesktops(in: [display("D2")], mapping: separate).displayIDs == ["D2"])
        #expect(SpaceManager.visibleDesktops(in: [], mapping: shared).displayIDs == [])
        #expect(separate.normalized([display("")]).first?["Display Identifier"] as? String != "D1")
    }

    @Test("Both screens receive the switch once without duplicating desktop numbers")
    func sharedDesktopTransitions() {
        let manager = SpaceManager(startMonitoring: false)
        var switches: [String] = []
        var reorders: [String] = []
        manager.onDisplaySpaceChanged = { display, space, _ in switches.append("\(display):\(space)") }
        manager.onRegularSpacesOrderUpdated = { id, _ in reorders.append(id) }
        let first = SpaceManager.parseLiveSpaceSnapshot(rawDisplays: [display("Main")], activeSpaceID: 11, mapping: shared)
        let second = SpaceManager.parseLiveSpaceSnapshot(
            rawDisplays: [display("Main", current: 13)], activeSpaceID: 13, mapping: shared
        )
        _ = manager.applySnapshot(first, notify: true)
        #expect(reorders == ["D1"])
        switches.removeAll()
        #expect(manager.applySnapshot(second, notify: true))
        #expect(!manager.applySnapshot(second, notify: true))
        #expect(switches == ["D1:B", "D2:B"])
        #expect(reorders == ["D1"])
        #expect(manager.currentSpaceID(forDisplayID: "D2") == "B")
        #expect(manager.authoritativeSpaceID(forDisplayID: "D2", screensHaveSeparateSpaces: false) == "B")
        #expect(manager.globalSpaceIndex(forSpaceID: "B", onDisplay: "D2") == 2)
        #expect(manager.totalSpaces == 2)
    }

    @Test("An incomplete per-display snapshot cannot borrow the active Space of the missing display")
    func partialDisplayWithNoCurrentSpace() {
        var partial = display("D2")
        partial["Current Space"] = [String: Any]()
        partial["Spaces"] = [["id64": 13, "uuid": "B"]]
        let snapshot = SpaceManager.parseLiveSpaceSnapshot(rawDisplays: [partial], activeSpaceID: 11, mapping: separate)
        #expect(snapshot.displaySpaces["D2"] == nil)
    }

    @Test("A numeric current desktop keeps the same layout key as the shared bar")
    func sharedNumericDesktop() {
        var raw = display("Main")
        raw["Current Space"] = ["id64": 13]
        let snapshot = SpaceManager.parseLiveSpaceSnapshot(rawDisplays: [raw], activeSpaceID: 13, mapping: shared)
        #expect(snapshot.displaySpaces["D1"]?.currentSpaceID == "B")
        #expect(snapshot.displaySpaces["D2"]?.currentSpaceIndex == 2)
    }

    @Test("Window Flow and Manual moves stay on the physical screen of a shared desktop")
    func windowOnSecondaryDisplay() {
        let owner = shared.desktopOwner(for: "D2")
        #expect(owner == "D1")
        #expect(shared.windowDisplayID(desktopOwner: owner, containingWindow: "D2") == "D2")
        #expect(shared.windowDisplayID(desktopOwner: owner, containingWindow: nil) == "D1")
        #expect(separate.windowDisplayID(desktopOwner: "D1", containingWindow: "D2") == "D1")
    }

    #if !RAPTO_HEADLESS_TESTS
    @Test("The display reported by macOS for a shared desktop resolves to the screen that owns the bar")
    func sharedDesktopHasPhysicalScreen() throws {
        let screens = ScreenManager(startMonitoring: false)
        let primary = try #require(NSScreen.screens.first)
        let snapshot = SpaceManager.parseLiveSpaceSnapshot(
            rawDisplays: [display("Main")], activeSpaceID: 11, mapping: .forSnapshot([display("Main")])
        )
        let id = try #require(snapshot.displayOrder.first)
        #expect(id == screens.displayIdentifier(for: primary))
        #expect(screens.screen(forDisplayID: id) == primary)
        #expect(screens.screen(forDisplayID: "Main") == primary)
    }

    @Test("The bar, CLI and Workspaces share desktop numbers, keys and the primary navigation target")
    func sharedBarNavigation() throws {
        let bar = SpaceBarController()
        var switches: [String] = []
        bar.accessibilityTrustedProvider = { true }
        bar.switchInitiator = { switches.append("\($1):\($0)") }
        for name in ["Main", ""] {
            bar.managedDisplaysOverride = (shared, [display(name)])
            #expect(bar.noteCurrentSpaces() == ["D1": 11])
            for id in ["D1", "D2"] {
                let summary = try #require(bar.desktopSummary(forDisplayID: id))
                #expect(summary.currentNumber == 1)
                #expect(summary.totalCount == 2)
                #expect(bar.currentDesktopID(on: id) == 11)
                #expect(bar.spaceKey(forDesktopID: 13, on: id) == "B")
                #expect(bar.emptyDesktop(on: id)?.id == 13)
                #expect(bar.emptyDesktop(on: id)?.number == 2)
                #expect(bar.switchDesktop(to: .next, onDisplayID: id))
            }
        }
        #expect(switches == Array(repeating: "D1:13", count: 4))

        bar.managedDisplaysOverride = (shared, [display("Main", current: 13)])
        try #require(bar.currentDesktopID(on: "D2") == 13)
        var landed: String?
        bar.perform(on: 13, displayID: "D2", handle: nil) { outcome in
            if case .completed(let key) = outcome { landed = key }
        }
        #expect(landed == "B")
        #expect(bar.emptyDesktop(on: "D2")?.id == 11)
        let swapped = SpaceDisplayMapping(displayIDs: ["D2", "D1"], screensHaveSeparateSpaces: false)
        bar.managedDisplaysOverride = (swapped, [display("Main", current: 13)])
        #expect(bar.noteCurrentSpaces() == ["D2": 13])
        #expect(bar.currentDesktopID(on: "D1") == 13)
    }

    @Test("Every swipe phase and companion targets the requested display on both event formats")
    func swipeEventLocations() {
        for modern in [false, true] {
            for point in [CGPoint(x: -1700, y: 460), CGPoint(x: 5200, y: -640)] {
                var events: [CGEvent] = []
                DockSpaceSwipe.send(towardHigherIndex: modern, count: 2, at: point, modern: modern) {
                    events.append($0)
                }
                #expect(events.count == 12)
                #expect(events.allSatisfy { $0.location == point })
            }
        }
    }

    @Test("Do not retry after a neighbor switches or the target desktops change order", arguments: [false, true])
    func stopAfterDesktopChange(reorder: Bool) async {
        let bar = SpaceBarController()
        let second: [String: Any] = [
            "Display Identifier": "D2",
            "Spaces": [["id64": 21, "type": 0], ["id64": 22, "type": 0]],
            "Current Space": ["id64": 21]
        ]
        bar.managedDisplaysOverride = (separate, [display("D1"), second])
        bar.accessibilityTrustedProvider = { true }
        var attempts = 0
        bar.switchInitiator = { [weak bar] id, target in
            #expect(id == 22 && target == "D2")
            attempts += 1
            if reorder {
                var changed = second
                changed["Spaces"] = [["id64": 22, "type": 0], ["id64": 21, "type": 0]]
                bar?.managedDisplaysOverride = (separate, [display("D1"), changed])
            } else {
                bar?.managedDisplaysOverride = (separate, [display("D1", current: 13), second])
            }
        }
        let outcome = await withCheckedContinuation { continuation in
            bar.perform(on: 22, displayID: "D2", handle: nil) { continuation.resume(returning: $0) }
        }
        #expect(outcome == .failed(reason: "desktop state changed during switch"))
        #expect(attempts == 1)
    }

    @Test("A partial snapshot with separate Spaces cannot redirect D2 commands to D1")
    func strictBarNavigation() {
        let bar = SpaceBarController()
        bar.managedDisplaysOverride = (separate, [display("D1")])
        bar.accessibilityTrustedProvider = { true }
        bar.switchInitiator = { _, _ in Issue.record("Unexpected switch") }
        #expect(bar.desktopSummary(forDisplayID: "D2") == nil)
        #expect(bar.currentDesktopID(on: "D2") == nil)
        #expect(bar.emptyDesktop(on: "D2") == nil)
        #expect(bar.spaceKey(forDesktopID: 13, on: "D2") == nil)
        #expect(!bar.switchDesktop(to: .next, onDisplayID: "D2"))
    }
    #endif
}
