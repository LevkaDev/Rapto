import AppKit
import Testing
@testable import Rapto

@MainActor
struct DesktopCommandCompletionTests {
    @MainActor private final class Fixture {
        let state = AppState(startServices: false)
        var bar: SpaceBarController { state.spaceBarController }
        let displayID: String
        let window = SpaceBarWindowRef(windowID: 601, pid: 960, title: "", ownerName: "Example")
        var requests: [UInt64] = []
        var current = 1 { didSet { updateDisplay() } }
        var source = 1

        init() {
            displayID = state.screenManager.displayIdentifier(for: state.screenManager.activeScreen())
            setEnvironment(minor: 2)
            updateDisplay()
            bar.snapshotProvider = { [unowned self] in
                let glyph = SpaceBarGlyph(pid: window.pid, appName: window.ownerName, icon: NSImage(), windows: [window])
                let spaces = (1...3).map { n in
                    SpaceBarSpace(id: UInt64(100 + n), key: "space-\(n)", number: n,
                                  isCurrent: n == current, isFullScreen: false, glyphs: n == source ? [glyph] : [])
                }
                return [SpaceBarDisplay(id: displayID, spaces: spaces)]
            }
            bar.frontmostPIDProvider = { [window] in window.pid }
            bar.focusedWindowIDProvider = { [window] _ in window.windowID }
            bar.accessibilityTrustedProvider = { true }
            bar.isOnAllDesktopsProvider = { _ in false }
            bar.liveWindowResolver = { window, _, _, _ in window }
            bar.switchInitiator = { [weak self] id, _ in self?.requests.append(id) }
            bar.windowSpaceIDsProvider = { [weak self] _ in
                guard let self else { return [] }
                return [UInt64(100 + source)]
            }
            bar.moveInitiator = { [weak self] _, id, _, _, finish in
                self?.requests.append(id)
                DispatchQueue.main.async { finish(false) }
            }
        }

        var focusCalls: [CGWindowID] = []
        var foregroundPID: pid_t = 961
        var readingWindowID: CGWindowID = 701
        var otherSpace = 201
        var onDrag: (() -> Void)?

        func showDisplays() {
            let mapping = SpaceDisplayMapping(displayIDs: [displayID, "Other"], screensHaveSeparateSpaces: true)
            func display(_ name: String, _ id: Int, _ ids: [Int]) -> [String: Any] {
                ["Display Identifier": name, "Current Space": ["id64": id],
                 "Spaces": ids.map { ["id64": $0, "type": 0] }]
            }
            bar.managedDisplaysOverride = (mapping, [
                display(displayID, 100 + current, [101, 102, 103]),
                display("Other", otherSpace, [201, 202])
            ])
        }

        func prepareDrag() {
            showDisplays()
            bar.frontmostPIDProvider = { [weak self] in self?.foregroundPID }
            bar.focusedWindowIDProvider = { [weak self] pid in pid == 961 ? self?.readingWindowID : 601 }
            bar.windowSpaceIDsProvider = { [weak self] id in
                guard let self else { return [] }
                return id == 601 ? [UInt64(100 + source)] : [201]
            }
            bar.focusInitiator = { [weak self] window, space, display in
                #expect(window.pid == 961 && space == 201 && display == "Other")
                self?.focusCalls.append(window.windowID)
            }
            bar.switchInitiator = { [weak self] id, _ in
                self?.requests.append(id)
                self?.current = Int(id) - 100
                self?.foregroundPID = 960
                self?.showDisplays()
            }
            bar.moveInitiator = { [weak self] _, target, _, _, finish in
                guard let self else { return }
                foregroundPID = 960
                source = Int(target) - 100
                current = source
                showDisplays()
                onDrag?()
                finish(true)
            }
        }

        func setEnvironment(minor: Int, displays: Int = 1, separateSpaces: Bool = false) {
            bar.desktopMoveEnvironmentOverride = DesktopMoveEnvironment(
                version: .init(majorVersion: 27, minorVersion: minor, patchVersion: 1),
                displayCount: displays, separateSpaces: separateSpaces
            )
        }

        func connectSecondDisplay(otherCurrent: Int = 201, includeOther: Bool = true) {
            setEnvironment(minor: 3, displays: 2, separateSpaces: true)
            let mapping = SpaceDisplayMapping(displayIDs: ["Other", displayID], screensHaveSeparateSpaces: true)
            var screen = bar.managedDisplaysOverride!.displays[0]
            screen["Display Identifier"] = displayID
            let other: [String: Any] = [
                "Display Identifier": "Other", "Current Space": ["id64": otherCurrent],
                "Spaces": [201, 202].map { ["id64": $0, "type": 0] }
            ]
            bar.managedDisplaysOverride = (mapping, includeOther ? [screen, other] : [screen])
            bar.desktopMoveFramesOverride = [
                ("Other", CGRect(x: 0, y: 0, width: 1440, height: 900)),
                (displayID, CGRect(x: 1440, y: 0, width: 1920, height: 1080))
            ]
        }

        func updateDisplay() {
            let mapping = SpaceDisplayMapping(displayIDs: [displayID, "Other"], screensHaveSeparateSpaces: false)
            let raw: [String: Any] = [
                "Display Identifier": "Main", "Current Space": ["id64": 100 + current],
                "Spaces": (1...3).map { ["id64": 100 + $0, "type": 0, "uuid": "space-\($0)"] as [String: Any] }
            ]
            bar.managedDisplaysOverride = (mapping, [raw])
        }

        func run(_ args: String...) async -> RaptoControlResponse {
            await RaptoCommandExecutor.handleCLI(arguments: args, appState: state)
        }
    }

    @Test("A fallback drag with stay restores the exact window on the other display", arguments: [1, 2, 3])
    func dragStayRestoresFocus(home: Int) async {
        let f = Fixture()
        f.current = home
        f.prepareDrag()
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(reply.ok && f.source == 2 && f.current == home)
        #expect(f.focusCalls == [701])
    }

    @Test("The bar and the CLI both preserve focus after a fallback drag")
    func barDragRestoresFocus() async throws {
        let f = Fixture()
        f.prepareDrag()
        let glyph = SpaceBarGlyph(pid: f.window.pid, appName: f.window.ownerName, icon: NSImage(), windows: [f.window])
        f.bar.move(glyph, from: 101, to: 102, displayID: f.displayID, follow: false)
        for _ in 0..<150 where f.focusCalls.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(f.current == 1 && f.source == 2)
        #expect(f.focusCalls == [701])
    }

    @Test("A new selection on the other display takes priority over saved focus")
    func dragStayRespectsNewSelection() async {
        let f = Fixture()
        f.current = 2
        f.prepareDrag()
        f.onDrag = { [unowned f] in
            f.foregroundPID = 961
            f.readingWindowID = 702
        }
        let result = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(result.ok && f.focusCalls.isEmpty)
    }

    @Test("Following a drag never restores the old focus")
    func dragFollowLeavesFocusAlone() async {
        let f = Fixture()
        f.prepareDrag()
        let reply = await f.run("move-to-space", "2", "--window", "601", "--follow")
        #expect(reply.ok && f.current == 2)
        #expect(f.focusCalls.isEmpty)
    }

    @Test("A drag cannot restore a closed window, use a sibling or switch another display",
          arguments: ["closed", "sibling", "otherDesktop", "untrusted", "sticky"])
    func dragStayRejectsInvalidFocus(change: String) async {
        let f = Fixture()
        f.prepareDrag()
        f.onDrag = { [unowned f] in
            switch change {
            case "closed":
                f.bar.liveWindowResolver = { _, _, _, _ in nil }
            case "sibling":
                f.bar.liveWindowResolver = { _, pid, _, _ in
                    SpaceBarWindowRef(windowID: 702, pid: pid, title: "", ownerName: "Sibling")
                }
            case "otherDesktop":
                f.otherSpace = 202
            case "untrusted":
                f.bar.accessibilityTrustedProvider = { false }
            default:
                f.bar.windowSpaceIDsProvider = { id in id == 601 ? [102] : [201, 202] }
            }
        }
        let result = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(result.ok == (change != "untrusted"))
        #expect(f.focusCalls.isEmpty)
    }

    @Test
    func directStayMovesOnlyTheWindowEvenWhenBothDesktopsAreHidden() async {
        let f = Fixture()
        f.current = 3
        var placements: [String] = []
        f.bar.onDidMoveWindow = { id, key, display in
            #expect(id == 601 && display == f.displayID)
            placements.append(key)
        }
        f.bar.directMoveInitiator = { [weak f] id, target in
            #expect(id == 601 && target == 102)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { f?.source = 2 }
            return true
        }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(reply == .success("Moved Example to Desktop 2\n"))
        #expect(f.current == 3 && f.source == 2 && f.requests.isEmpty)
        #expect(placements == ["space-2"])
        f.bar.onDidMoveWindow = nil
    }

    @Test
    func directStayOntoCurrentDesktopDoesNotFocusOrSwitch() async {
        let f = Fixture()
        f.current = 2
        f.bar.directMoveInitiator = { [weak f] _, _ in f?.source = 2; return true }
        f.bar.focusInitiator = { _, _, _ in Issue.record("Stay must not activate a window") }
        let reply = await f.run("move-to-space", "2", "--app", "Example", "--stay")
        #expect(reply.ok && f.source == 2 && f.requests.isEmpty)
    }

    @Test
    func directFollowSkipsTheSourceAndFocusesAfterArrival() async {
        let f = Fixture()
        f.current = 3
        f.bar.directMoveInitiator = { [weak f] _, _ in f?.source = 2; return true }
        f.bar.switchInitiator = { [weak f] target, _ in
            #expect(f?.source == 2)
            f?.requests.append(target)
            f?.current = Int(target) - 100
        }
        var focused: [CGWindowID] = []
        f.bar.focusInitiator = { window, _, _ in focused.append(window.windowID) }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--follow")
        #expect(reply.ok && f.current == 2 && f.requests == [102])
        #expect(focused == [601])
    }

    @Test
    func directMoveCancelledByPauseCannotFallBackOrCompleteLater() async {
        let f = Fixture()
        f.bar.directMoveInitiator = { [weak f] _, _ in
            DispatchQueue.main.async { f?.bar.setPaused(true); f?.bar.setPaused(false) }
            return true
        }
        f.bar.onDidMoveWindow = { _, _, _ in Issue.record("Cancelled placement") }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(!reply.ok && f.requests.isEmpty)
        f.bar.directMoveInitiator = { [weak f] _, _ in f?.source = 2; return true }
        f.bar.onDidMoveWindow = nil
        let retry = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(retry.ok && f.requests.isEmpty)
    }

    @Test
    func directMoveFallsBackOnlyWhenTheOriginalWindowStaysPut() async {
        let f = Fixture()
        f.bar.directMoveInitiator = { _, _ in true }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(!reply.ok && f.requests == [102])
    }

    @Test
    func directMoveWithAmbiguousLandingDoesNotStartADrag() async {
        let f = Fixture()
        f.bar.directMoveInitiator = { [weak f] _, _ in
            f?.bar.windowSpaceIDsProvider = { _ in [101, 102] }
            return true
        }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(!reply.ok && f.requests.isEmpty)
    }

    @Test
    func directMoveDoesNotOverrideNewNavigation() async {
        let f = Fixture()
        f.bar.directMoveInitiator = { [weak f] _, _ in
            f?.current = 3
            return true
        }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--follow")
        #expect(!reply.ok && f.current == 3 && f.requests.isEmpty)
    }

    private static let accepted = SingleWindowDesktopMove.Assignment(siblings: []) { _ in true }

    @Test(arguments: [false, true])
    func rejectedWindowRequestNeverAssignsTheProcess(submitted: Bool) async {
        let f = Fixture()
        f.bar.directMoveInitiator = { _, _ in submitted }
        var assignments = 0
        f.bar.singleWindowMoveInitiator = { _, _ in assignments += 1; return nil }
        f.bar.moveInitiator = { [weak f] _, target, _, _, finish in
            f?.requests.append(target)
            f?.source = 2
            finish(true)
        }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(reply.ok && f.requests == [102])
        #expect(assignments == 0)
    }

    @Test(arguments: [true, false])
    func explicitWindowSelectsOnlyItsOwnerWhenTwoInstancesShareABundle(join: Bool) async {
        let f = Fixture()
        f.setEnvironment(minor: 3)
        f.current = join ? 2 : 1
        let bundle = "com.example.Document"
        let other = SpaceBarWindowRef(windowID: 608, pid: 980, title: "", ownerName: "Example")
        let sibling = SpaceBarWindowRef(windowID: 609, pid: 960, title: "", ownerName: "Example")
        f.bar.snapshotProvider = { [unowned f] in
            let spaces = (1...3).map { n in
                var windows = n == 1 ? [other] : []
                if f.source == n { windows.append(f.window) }
                if join && n == 2 { windows.append(sibling) }
                let glyphs = windows.map {
                    SpaceBarGlyph(pid: $0.pid, bundleIdentifier: bundle, appName: $0.ownerName, icon: NSImage(), windows: [$0])
                }
                return SpaceBarSpace(id: UInt64(100 + n), key: "space-\(n)", number: n,
                                     isCurrent: n == f.current, isFullScreen: false, glyphs: glyphs)
            }
            return [SpaceBarDisplay(id: f.displayID, spaces: spaces)]
        }
        f.bar.windowSpaceIDsProvider = { [unowned f] id in
            if id == 608 { return [101] }
            if id == 609 { return [102] }
            return [UInt64(100 + f.source)]
        }
        f.bar.directMoveInitiator = { _, _ in false }
        var placed: [CGWindowID] = []
        f.bar.singleWindowMoveInitiator = { [unowned f] window, target in
            #expect(window.windowID == 601 && window.pid == 960 && target == 102)
            f.source = 2
            return SingleWindowDesktopMove.Assignment(siblings: join ? [609] : []) { $0 == .landed }
        }
        f.bar.onDidMoveWindow = { id, _, _ in placed.append(id) }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(reply.ok && placed == [601] && f.requests.isEmpty)
        #expect(f.current == (join ? 2 : 1))
    }

    @Test(arguments: [true, false])
    func changedSiblingsPreventPlacementAndReplay(landed: Bool) async {
        let f = Fixture()
        f.setEnvironment(minor: 3)
        f.bar.directMoveInitiator = { _, _ in false }
        var checked = false
        f.bar.singleWindowMoveInitiator = { [weak f] _, _ in
            if landed { f?.source = 2 }
            return SingleWindowDesktopMove.Assignment(siblings: [602]) { outcome in
                #expect(outcome == (landed ? .landed : .unchanged))
                checked = true
                return false
            }
        }
        f.bar.onDirectTransfer = { _, _, _, _ in Issue.record("Ambiguous transfer") }
        f.bar.onDidMoveWindow = { _, _, _ in Issue.record("Ambiguous placement") }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--follow")
        #expect(checked && !reply.ok && f.current == 1 && f.requests.isEmpty)
    }

    @Test(arguments: [true, false], [true, false])
    func processRouteSkipsWindowRequestButStillChecksLanding(eligible: Bool, dual: Bool) async {
        let f = Fixture()
        f.setEnvironment(minor: 3)
        if dual { f.connectSecondDisplay() }
        f.bar.directMoveInitiator = { _, _ in
            Issue.record("The rejected bridge must not be sent")
            return false
        }
        var submissions = 0
        var completions = 0
        f.bar.singleWindowMoveInitiator = { [weak f] window, target in
            #expect(window.windowID == 601 && target == 102)
            submissions += 1
            guard eligible else { return nil }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { f?.source = 2 }
            return Self.accepted
        }
        f.bar.onDidMoveWindow = { [weak f] _, _, display in
            #expect(f?.source == 2)
            #expect(f?.displayID == display)
            completions += 1
        }
        let result = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(submissions == 1 && result.ok == eligible && f.current == 1)
        #expect(completions == (eligible ? 1 : 0))
        #expect(f.requests == (eligible ? [] : [102]))
    }

    @Test func partialDisplaySnapshotNeverAssignsTheProcess() async {
        let f = Fixture()
        f.connectSecondDisplay(includeOther: false)
        f.bar.directMoveInitiator = { _, _ in Issue.record("Unexpected window request"); return false }
        f.bar.singleWindowMoveInitiator = { _, _ in Issue.record("Missing display"); return nil }
        let result = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(!result.ok && f.requests == [102])
    }

    @Test(arguments: [true, false])
    func changeOnOtherDisplayDuringAssignmentPreventsPlacementOrReplay(landed: Bool) async {
        let f = Fixture()
        f.connectSecondDisplay()
        var submissions = 0
        f.bar.directMoveInitiator = { _, _ in Issue.record("Unexpected window request"); return false }
        f.bar.singleWindowMoveInitiator = { [weak f] _, _ in
            submissions += 1
            if landed { f?.source = 2 }
            f?.connectSecondDisplay(otherCurrent: 202)
            return Self.accepted
        }
        f.bar.onDidMoveWindow = { _, _, _ in Issue.record("Stale placement") }
        f.bar.onDirectTransfer = { _, _, _, _ in Issue.record("Stale transfer") }
        let result = await f.run("move-to-space", "2", "--window", "601", "--follow")
        #expect(!result.ok && submissions == 1 && f.requests.isEmpty)
    }

    @Test(arguments: [false, true])
    func staySubmitsOnlyTheSelectedMethod(useProcess: Bool) async {
        let f = Fixture()
        f.setEnvironment(minor: useProcess ? 3 : 2)
        f.current = 3
        var events: [String] = []
        f.bar.directMoveInitiator = { [weak f] _, _ in
            events.append("direct")
            f?.source = 2
            return true
        }
        f.bar.singleWindowMoveInitiator = { [weak f] window, target in
            #expect(window.windowID == 601 && window.pid == 960 && target == 102)
            events.append("single")
            f?.source = 2
            return Self.accepted
        }
        f.bar.onDirectTransfer = { window, from, to, _ in
            #expect(window.windowID == 601 && from == "space-1" && to == "space-2")
            events.append("transfer")
        }
        f.bar.onDidMoveWindow = { _, _, _ in events.append("placed") }
        f.bar.focusInitiator = { _, _, _ in Issue.record("Stay must not activate a window") }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(reply == .success("Moved Example to Desktop 2\n"))
        #expect(f.current == 3 && f.source == 2 && f.requests.isEmpty)
        #expect(events == [useProcess ? "single" : "direct", "transfer", "placed"])
    }

    @Test
    func disconnectDuringWindowRequestCannotStartAnotherMethod() async {
        let f = Fixture()
        f.setEnvironment(minor: 3, displays: 2)
        var submissions = 0
        f.bar.directMoveInitiator = { [weak f] _, _ in
            submissions += 1
            f?.setEnvironment(minor: 3)
            return true
        }
        f.bar.singleWindowMoveInitiator = { _, _ in
            Issue.record("The original display configuration changed")
            return nil
        }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(!reply.ok && submissions == 1 && f.requests.isEmpty)
    }

    @Test
    func singleWindowFollowWaitsForArrivalBeforeSwitchingAndFocusing() async {
        let f = Fixture()
        f.setEnvironment(minor: 3)
        f.current = 3
        f.bar.directMoveInitiator = { _, _ in false }
        var events: [String] = []
        f.bar.singleWindowMoveInitiator = { [weak f] _, _ in
            events.append("submitted")
            var reads = 0
            f?.bar.windowSpaceIDsProvider = { [weak f] _ in
                reads += 1
                if reads == 1 { return [101] }
                if reads == 2 {
                    f?.source = 2
                    events.append("arrived")
                }
                return [102]
            }
            return Self.accepted
        }
        f.bar.switchInitiator = { [weak f] target, _ in
            events.append("switch")
            f?.requests.append(target)
            f?.current = Int(target) - 100
        }
        f.bar.focusInitiator = { window, destination, _ in
            #expect(window.windowID == 601 && destination == 102)
            events.append("focus")
        }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--follow")
        #expect(reply.ok && f.current == 2 && f.requests == [102])
        #expect(events == ["submitted", "arrived", "switch", "focus"])
    }

    @Test(arguments: [false, true])
    func declinedOrUnchangedSingleWindowMoveDragsOnce(submitted: Bool) async {
        let f = Fixture()
        f.setEnvironment(minor: 3)
        f.bar.directMoveInitiator = { _, _ in false }
        var attempts = 0
        f.bar.singleWindowMoveInitiator = { _, _ in
            attempts += 1
            return submitted ? Self.accepted : nil
        }
        f.bar.moveInitiator = { [weak f] window, target, _, _, finish in
            #expect(window.windowID == 601)
            f?.requests.append(target)
            f?.source = 2
            finish(true)
        }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(reply.ok && attempts == 1 && f.requests == [102] && f.current == 1)
    }

    @Test
    func pauseCancelsSingleWindowVerificationAndAllowsANewMove() async {
        let f = Fixture()
        f.setEnvironment(minor: 3)
        f.bar.directMoveInitiator = { _, _ in false }
        var attempts = 0
        f.bar.singleWindowMoveInitiator = { [weak f] _, _ in
            attempts += 1
            DispatchQueue.main.async { f?.bar.setPaused(true); f?.bar.setPaused(false) }
            return Self.accepted
        }
        f.bar.onDidMoveWindow = { _, _, _ in Issue.record("Cancelled placement") }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(!reply.ok && attempts == 1 && f.requests.isEmpty)
        f.bar.onDidMoveWindow = nil
        f.setEnvironment(minor: 3, displays: 2)
        f.bar.directMoveInitiator = { [weak f] _, _ in f?.source = 2; return true }
        let retry = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(retry.ok && attempts == 1 && f.requests.isEmpty)
    }

    @Test(arguments: [false, true])
    func unconfirmedSingleWindowMoveCannotDragOrUpdateSlots(movedElsewhere: Bool) async {
        let f = Fixture()
        f.setEnvironment(minor: 3)
        f.bar.directMoveInitiator = { _, _ in false }
        var attempts = 0
        f.bar.singleWindowMoveInitiator = { [weak f] _, _ in
            attempts += 1
            f?.bar.windowSpaceIDsProvider = { _ in movedElsewhere ? [103] : [101, 102] }
            return Self.accepted
        }
        f.bar.onDirectTransfer = { _, _, _, _ in Issue.record("Unconfirmed transfer") }
        f.bar.onDidMoveWindow = { _, _, _ in Issue.record("Unconfirmed placement") }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--follow")
        #expect(!reply.ok && attempts == 1 && f.current == 1 && f.requests.isEmpty)
    }

    @Test(arguments: [false, true])
    func changedSourceOwnerBlocksSingleWindowMoveAndDrag(directSubmitted: Bool) async {
        let f = Fixture()
        f.bar.directMoveInitiator = { [weak f] _, _ in
            // Membership still reports the source, but the window number now belongs to another process.
            f?.bar.liveWindowResolver = { _, _, _, _ in
                SpaceBarWindowRef(windowID: 601, pid: 961, title: "", ownerName: "Other")
            }
            return directSubmitted
        }
        f.bar.singleWindowMoveInitiator = { _, _ in
            Issue.record("The original window no longer exists")
            return nil
        }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(!reply.ok && f.requests.isEmpty)
    }

    @Test
    func draggingAnIconDoesNotVisitEitherHiddenDesktop() async throws {
        let f = Fixture()
        f.current = 3
        let glyph = try #require(f.bar.snapshotProvider?().first?.spaces.first?.glyphs.first)
        var placements: [String] = []
        f.bar.onDidMoveWindow = { _, key, _ in placements.append(key) }
        f.bar.directMoveInitiator = { [weak f] id, target in
            #expect(id == 601 && target == 102)
            f?.source = 2
            return true
        }
        f.bar.move(glyph, from: 101, to: 102, displayID: f.displayID, follow: false)
        let busy = await f.run("move-to-space", "1", "--window", "601", "--stay")
        #expect(!busy.ok)
        for _ in 0..<50 where placements.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.current == 3 && f.source == 2 && f.requests.isEmpty)
        #expect(placements == ["space-2"])
    }

    @Test
    func missingDestinationDoesNotStartEitherMethod() throws {
        let f = Fixture()
        let glyph = try #require(f.bar.snapshotProvider?().first?.spaces.first?.glyphs.first)
        f.bar.directMoveInitiator = { _, _ in Issue.record("Missing desktop"); return false }
        f.bar.move(glyph, from: 101, to: 104, displayID: f.displayID, follow: false)
        #expect(f.requests.isEmpty)
    }

    @Test
    func unavailableOperationUsesTheExistingDragAndConfirmation() async {
        let f = Fixture()
        f.bar.directMoveInitiator = { _, _ in false }
        f.bar.moveInitiator = { [weak f] window, target, _, _, done in
            #expect(window.windowID == 601)
            f?.requests.append(target)
            f?.source = 2
            done(true)
        }
        let reply = await f.run("move-to-space", "2", "--stay")
        #expect(reply.ok && f.requests == [102] && f.current == 1)
    }

    @Test
    func cancellingDirectCommandDuringVerificationDoesNotStartAFallback() async throws {
        let f = Fixture()
        var submitted = false
        f.bar.directMoveInitiator = { _, _ in submitted = true; return true }
        let operation = Task { await f.run("move-to-space", "2", "--window", "601", "--follow") }
        for _ in 0..<30 where !submitted { try await Task.sleep(for: .milliseconds(5)) }
        #expect(submitted)
        operation.cancel()
        let reply = await operation.value
        #expect(!reply.ok)
        f.bar.directMoveInitiator = { [weak f] _, _ in f?.source = 2; return true }
        let retry = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(retry.ok && f.requests.isEmpty)
    }

    @Test
    func transientMembershipSettlesWithoutReplayingTheMove() async {
        let f = Fixture()
        var reads = 0
        f.bar.directMoveInitiator = { [weak f] _, _ in
            f?.bar.windowSpaceIDsProvider = { _ in
                reads += 1
                switch reads {
                case 1: return []
                case 2: return [101, 102]
                default: return [102]
                }
            }
            return true
        }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(reply.ok && reads > 3 && f.requests.isEmpty)
    }

    @Test
    func testHostCannotSubmitRealMoves() {
        #expect(!DirectDesktopMove.submit(windowID: 0, target: 0))
    }

    @Test
    func switchWaitsForTheRequestedDesktop() async {
        let f = Fixture()
        f.bar.switchInitiator = { [weak f] id, _ in
            f?.requests.append(id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { f?.current = 2 }
        }
        let reply = await f.run("space", "next")
        #expect(f.current == 2)
        #expect(f.requests == [102])
        #expect(reply == .success("Switched to Desktop 2\n"))
    }

    @Test
    func switchInterruptedByPauseFails() async {
        let f = Fixture()
        f.bar.switchInitiator = { [weak f] _, _ in
            DispatchQueue.main.async { f?.bar.setPaused(true) }
        }
        let reply = await f.run("desktop", "2")
        #expect(!reply.ok && reply.exitCode == 1 && reply.stdout.isEmpty)
    }

    @Test
    func moveInterruptedByPauseFails() async {
        let f = Fixture()
        f.bar.moveInitiator = { [weak f] _, _, _, _, _ in
            DispatchQueue.main.async { f?.bar.setPaused(true) }
        }
        let reply = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(!reply.ok && reply.exitCode == 1 && reply.stdout.isEmpty)
    }

    @Test
    func losingTheChosenWindowDoesNotMoveItsSibling() async {
        let f = Fixture()
        f.bar.liveWindowResolver = { _, pid, _, _ in
            SpaceBarWindowRef(windowID: 602, pid: pid, title: "", ownerName: "Example")
        }
        let reply = await f.run("move-to-desktop", "2", "--window", "601")
        #expect(!reply.ok && reply.exitCode == 1)
        #expect(f.requests.isEmpty)
    }
    @Test
    func bothDroppedSwipesFailInBundledCLI() async throws {
        let f = Fixture()
        let path = "/tmp/rapto-space-\(UUID().uuidString).sock"
        let server = RaptoControlServer(socketPath: path) { request in
            await RaptoCommandExecutor.handleCLI(arguments: request.argv, appState: f.state)
        }
        try #require(server.start())
        defer { server.stop() }
        let binary = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rapto")
        let result = try await Task.detached {
            let process = Process()
            process.executableURL = binary
            process.arguments = ["space", "2"]
            process.environment = ["RAPTO_SOCKET": path, "LLVM_PROFILE_FILE": "/dev/null"]
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            let output = Pipe()
            let error = Pipe()
            process.standardOutput = output
            process.standardError = error
            try process.run()
            process.waitUntilExit()
            return (process.terminationStatus, output.fileHandleForReading.readDataToEndOfFile(),
                    String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }.value
        #expect(result.0 == 1 && result.1.isEmpty)
        #expect(result.2.contains("desktop switch timed out"))
        #expect(f.requests == [102, 102])
    }

    @Test
    func movesWaitForWindowAndFinalDesktop() async {
        let f = Fixture()
        f.current = 3
        f.bar.switchInitiator = { [weak f] id, _ in
            f?.requests.append(id)
            f?.current = Int(id) - 100
        }
        f.bar.moveInitiator = { [weak f] window, target, _, _, finish in
            #expect(window.windowID == 601)
            f?.requests.append(target)
            DispatchQueue.main.async {
                f?.current = Int(target) - 100
                f?.source = Int(target) - 100
                finish(true)
            }
        }
        let stay = await f.run("move-to-desktop", "2", "--window", "601", "--stay")
        #expect(stay == .success("Moved Example to Desktop 2\n"))
        #expect(f.current == 3 && f.source == 2)
        #expect(f.requests == [101, 102, 103])
        f.current = 2
        let follow = await f.run("move-to-space", "prev", "--follow")
        #expect(follow == .success("Moved Example to Desktop 1\n"))
        #expect(f.current == 1 && f.source == 1)
    }

    @Test
    func refusedDragAndUnconfirmedMovesFail() async {
        let f = Fixture()
        let refused = await f.run("move-to-space", "2", "--follow")
        #expect(!refused.ok && refused.stdout.isEmpty)
        f.bar.moveInitiator = { _, _, _, _, finish in finish(true) }
        let unchanged = await f.run("move-to-space", "2", "--follow")
        #expect(!unchanged.ok && unchanged.stdout.isEmpty)
        f.bar.windowSpaceIDsProvider = { _ in [101, 102] }
        let sticky = await f.run("move-to-space", "2", "--follow")
        #expect(!sticky.ok)
        f.bar.windowSpaceIDsProvider = { _ in [102] }
        let notFollowed = await f.run("move-to-space", "2", "--follow")
        #expect(!notFollowed.ok && notFollowed.stderr.contains("follow"))
    }

    @Test
    func failedReturnReportsPartialSuccess() async {
        let f = Fixture()
        f.bar.moveInitiator = { [weak f] _, _, _, _, finish in
            f?.source = 2
            f?.current = 2
            f?.bar.accessibilityTrustedProvider = { false }
            finish(true)
        }
        let reply = await f.run("move-to-space", "2", "--stay")
        #expect(!reply.ok && reply.stderr.contains("return to the original desktop"))
    }

    @Test
    func timeoutCancelsOnlyThePendingMoveAndAllowsRetry() async throws {
        let f = Fixture()
        f.bar.moveInitiator = { [weak f] _, id, _, _, _ in f?.requests.append(id) }
        let path = "/tmp/rapto-move-\(UUID().uuidString).sock"
        let server = RaptoControlServer(socketPath: path, handlerTimeout: 0.3) { request in
            await RaptoCommandExecutor.handleCLI(arguments: request.argv, appState: f.state)
        }
        try #require(server.start())
        defer { server.stop() }
        let reply = await Task.detached {
            RaptoControlClient.send(arguments: ["move-to-space", "2", "--follow"], to: .explicitSocket(path))
        }.value
        #expect(!reply.ok && reply.stderr.contains("Timed out"))
        await Task.yield()
        f.bar.moveInitiator = { [weak f] _, id, _, _, finish in
            f?.requests.append(id)
            f?.current = 2
            f?.source = 2
            finish(true)
        }
        let retry = await f.run("move-to-space", "2", "--follow")
        #expect(retry.ok && f.requests == [102, 102])
    }

    @Test
    func noOpAndInvalidTargetsDoNotStartGestures() async {
        let f = Fixture()
        let same = await f.run("desktop", "1")
        let sameWindow = await f.run("move-to-space", "1", "--window", "601")
        let missing = await f.run("space", "8")
        #expect(same.ok && sameWindow.ok && !missing.ok)
        #expect(f.requests.isEmpty)
        #expect(RaptoControlRequest(argv: ["space", "next"]).additionalWait == 0)
        #expect(RaptoControlRequest(argv: ["move-to-desktop", "2"]).additionalWait >= 10)
    }

    @Test
    func followAlreadyPlacedWindowSwitchesWithoutDragging() async {
        let f = Fixture()
        f.current = 3
        f.bar.switchInitiator = { [weak f] id, _ in
            f?.requests.append(id)
            f?.current = Int(id) - 100
        }
        let stay = await f.run("move-to-space", "1", "--window", "601", "--stay")
        #expect(stay.ok && f.current == 3 && f.requests.isEmpty)
        let follow = await f.run("move-to-space", "1", "--window", "601", "--follow")
        #expect(follow.ok && f.current == 1 && f.requests == [101])
    }

    @Test
    func losingWindowOnRemoteDesktopReturnsHomeWithoutMovingItsSibling() async {
        let f = Fixture()
        f.current = 3
        f.bar.switchInitiator = { [weak f] id, _ in
            f?.requests.append(id)
            f?.current = Int(id) - 100
        }
        f.bar.liveWindowResolver = { [weak f] preferred, pid, _, _ in
            guard f?.current == 1 else { return preferred }
            return SpaceBarWindowRef(windowID: 602, pid: pid, title: "", ownerName: "Example")
        }
        let result = await f.run("move-to-space", "2", "--window", "601", "--stay")
        #expect(!result.ok && f.current == 3 && f.requests == [101, 103])
    }
}
