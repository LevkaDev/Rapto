import AppKit
import Testing
@testable import Rapto

@MainActor
struct SingleWindowDesktopMoveTests {
    private let screen = CGSize(width: 1710, height: 1107)
    private var primary: CGRect { CGRect(origin: .zero, size: screen) }
    private let external = CGRect(x: -2560, y: -100, width: 2560, height: 1080)
    private let id = "com.example.Document"
    private let regular = CGRect(x: 120, y: 80, width: 540, height: 400)

    @Test func selectsTheMethodBySystemVersionAndDisplayConfiguration() {
        func method(
            _ major: Int, _ minor: Int, _ patch: Int, displays: Int = 1, separateSpaces: Bool = false
        ) -> DesktopMoveEnvironment.Method {
            DesktopMoveEnvironment(
                version: .init(majorVersion: major, minorVersion: minor, patchVersion: patch),
                displayCount: displays, separateSpaces: separateSpaces
            ).method
        }
        for patch in [0, 1, 12] {
            for minor in 0...12 { #expect(method(26, minor, patch) == .window) }
            for minor in 0...2 { #expect(method(27, minor, patch) == .window) }
            #expect(method(27, 3, patch) == .process)
            #expect(method(27, 3, patch, displays: 0) == .window)
            #expect(method(27, 3, patch, displays: 2) == .window)
            #expect(method(27, 3, patch, displays: 2, separateSpaces: true) == .process)
            #expect(method(27, 3, patch, displays: 3, separateSpaces: true) == .window)
            #expect(method(26, 3, patch, displays: 2, separateSpaces: true) == .window)
            #expect(method(27, 2, patch, displays: 2, separateSpaces: true) == .window)
            #expect(method(27, 4, patch, displays: 2, separateSpaces: true) == .window)
            #expect(method(27, 4, patch) == .window)
            #expect(method(28, 3, patch) == .window)
        }
    }

    private func row(_ number: Int, _ frame: CGRect, pid: Int = 51, level: Int = 0, visible: Bool = false) -> [String: Any] {
        ["kCGWindowOwnerPID": pid, "kCGWindowLayer": level, "kCGWindowNumber": number,
         "kCGWindowBounds": frame.dictionaryRepresentation, "kCGWindowIsOnscreen": visible]
    }

    private func single(
        _ rows: [[String: Any]]?, others: [UInt64]? = [], ordered: Bool = false, displays: [CGRect]? = nil
    ) -> Bool {
        SingleWindowDesktopMove.siblingsOnTarget(
            of: 7, pid: 51, selectedSpace: 11, target: 12, rows: rows, displays: displays ?? [primary],
            ordered: { $0 == 7 || ordered }, spaces: { $0 == 7 ? [11] : others }
        ) != nil
    }

    @Test func acceptsOnlyAConfirmedDocument() {
        let target = row(7, regular)
        #expect(single([target, row(8, regular, pid: 82)]))
        #expect(!single(nil))
        #expect(!single([]))
        #expect(!single([row(7, regular, pid: 82)]))
        #expect(!single([target, ["kCGWindowOwnerPID": 51]]))
        #expect(!single([target, target]))
    }

    @Test func joinsOpenWindowsAlreadyOnTheDestination() {
        let rows = [row(7, regular), row(8, regular), row(9, regular)]
        #expect(single(rows, others: [12], ordered: true))
        #expect(!single(rows, others: [11], ordered: true))
        #expect(!single(rows, others: [13], ordered: true))
        #expect(!single(rows, others: [11, 12], ordered: true))
        #expect(!single(rows, others: nil, ordered: true))
        #expect(!single([rows[0], row(9, regular, level: 3)], others: [12], ordered: true))
    }

    @Test func assignmentOnlyConsidersTheSelectedProcessAndRechecksSiblings() {
        let rows = [row(7, regular), row(8, regular, pid: 52), row(9, regular), row(10, regular)]
        func check(_ list: [[String: Any]], selectedSpace: UInt64 = 11, last: UInt64 = 12) -> Set<CGWindowID>? {
            SingleWindowDesktopMove.siblingsOnTarget(
                of: 7, pid: 51, selectedSpace: selectedSpace, target: 12, rows: list, displays: [primary],
                ordered: { $0 != 8 }, spaces: { number in
                    #expect(number != 8)
                    if number == 7 { return [selectedSpace] }
                    return number == 10 ? [last] : [12]
                }
            )?.siblings
        }
        #expect(check(Array(rows.prefix(2))) == [])
        let siblings = check(rows)
        #expect(siblings == [9, 10])
        #expect(check(rows, selectedSpace: 12) == siblings)
        #expect(check(rows, last: 13) == nil)
        #expect(check(rows, last: 11) == nil)
        #expect(check(rows + [row(11, regular)], selectedSpace: 12) != siblings)
        #expect(check(Array(rows.dropLast()), selectedSpace: 12) != siblings)
        #expect(check(Array(rows.dropLast()) + [row(10, regular, pid: 52)], selectedSpace: 12) != siblings)
    }

    @Test func accessibilityCanOmitOnlyWindowsOnHiddenDesktops() {
        func matches(_ ids: Set<CGWindowID>, current: UInt64) -> Bool {
            SingleWindowDesktopMove.matchesAccessibility(
                ids, selected: 7, siblings: [8, 9], source: 11, target: 12, current: current
            )
        }
        #expect(matches([7], current: 11))
        #expect(matches([7, 8, 9], current: 11))
        #expect(!matches([8, 9], current: 11))
        #expect(matches([8, 9], current: 12))
        #expect(!matches([7, 9], current: 12))
        #expect(matches([], current: 13))
        #expect(!matches([7, 8, 9, 10], current: 13))
    }

    @Test func hiddenMinimizedFloatingAndOtherDesktopSiblingsBlockAssignment() {
        let target = row(7, regular)
        for level in [0, 3, 8] {
            let pair = [target, row(9, regular, level: level)]
            #expect(!single(pair, others: [12]))
            #expect(!single(pair, others: [11, 12]))
            #expect(!single(pair))
            #expect(!single(pair, others: nil))
        }
    }

    @Test func onlyUnmappedOffscreenAppKitSurfacesAreIgnored() {
        let target = row(7, regular)
        for frame in [CGRect(x: 0, y: 0, width: 1710, height: 34),
                      CGRect(x: 0, y: 607, width: 500, height: 500),
                      CGRect(x: 0, y: 607, width: 64, height: 64)] {
            let pair = [target, row(8, frame)]
            #expect(single(pair))
            #expect(!single(pair, others: [12]))
            #expect(!single(pair, ordered: true))
            #expect(!single(pair, others: nil))
            #expect(!single([target, row(8, frame, visible: true)]))
        }
    }

    private nonisolated static let pathFinder = "com.cocoatech.PathFinder-setapp"
    private var parkedPanel: CGRect { CGRect(x: 0, y: screen.height - 400, width: 400, height: 400) }

    private func pathFinderSnapshot(
        _ extra: [[String: Any]], bundleID: String? = SingleWindowDesktopMoveTests.pathFinder,
        panelSpaces: [UInt64]? = [], ordered: Bool = false, onExternal: Bool = true, space: UInt64 = 11
    ) -> SingleWindowDesktopMove.WindowSnapshot? {
        let frame = onExternal ? regular.offsetBy(dx: external.minX, dy: external.minY) : regular
        let menu = CGRect(x: 0, y: 0, width: screen.width, height: 34)
        return SingleWindowDesktopMove.siblingsOnTarget(
            of: 7, pid: 51, selectedSpace: space, target: 12, rows: extra + [row(7, frame), row(19, menu)],
            displays: onExternal ? [external, primary] : [primary], bundleID: bundleID,
            ordered: { $0 == 7 || ($0 == 8 && ordered) },
            spaces: { $0 == 7 ? [space] : ($0 == 8 ? panelSpaces : []) }
        )
    }

    @Test func pathFinderKeepsOneInactivePanelOnThePrimaryDisplay() {
        var panel = row(8, parkedPanel, level: 3)
        panel.removeValue(forKey: "kCGWindowIsOnscreen")
        let before = pathFinderSnapshot([panel])
        #expect(before?.siblings == [])
        #expect(before == pathFinderSnapshot([panel], space: 12))
        #expect(before != pathFinderSnapshot([], space: 12))
        #expect(before != pathFinderSnapshot([row(9, parkedPanel, level: 3)], space: 12))
        #expect(pathFinderSnapshot([panel], onExternal: false) != nil)
    }

    @Test func pathFinderExceptionRequiresExactOwnerFrameAndLayer() {
        let panel = row(8, parkedPanel, level: 3)
        for bundle in [nil, id, Self.pathFinder + ".helper"] {
            #expect(pathFinderSnapshot([panel], bundleID: bundle) == nil)
        }
        for level in [0, 2, 4] {
            #expect(pathFinderSnapshot([row(8, parkedPanel, level: level)]) == nil)
        }
        for frame in [parkedPanel.offsetBy(dx: 1, dy: 0), parkedPanel.offsetBy(dx: 0, dy: -1),
                      CGRect(x: 0, y: screen.height - 399, width: 400, height: 399),
                      CGRect(x: external.minX, y: external.maxY - 400, width: 400, height: 400)] {
            #expect(pathFinderSnapshot([row(8, frame, level: 3)]) == nil)
        }
        #expect(pathFinderSnapshot([panel, row(9, parkedPanel, level: 3)]) == nil)
    }

    @Test func pathFinderRejectsVisibleMinimizedOrAmbiguousWindows() {
        let panel = row(8, parkedPanel, level: 3)
        #expect(pathFinderSnapshot([row(8, parkedPanel, level: 3, visible: true)]) == nil)
        #expect(pathFinderSnapshot([panel], ordered: true) == nil)
        #expect(pathFinderSnapshot([panel], panelSpaces: nil) == nil)
        #expect(pathFinderSnapshot([panel], panelSpaces: [11]) == nil)
        #expect(pathFinderSnapshot([panel], panelSpaces: [12]) == nil)
        #expect(pathFinderSnapshot([panel, row(9, regular)]) == nil)
        #expect(pathFinderSnapshot([row(9, parkedPanel, level: 3), row(8, regular)], panelSpaces: [11]) == nil)
        #expect(pathFinderSnapshot([row(9, parkedPanel, level: 3), row(8, regular)],
                                   panelSpaces: [21], ordered: true) == nil)
        #expect(!SingleWindowDesktopMove.matchesAccessibility(
            [7, 8], selected: 7, siblings: [], source: 11, target: 12, current: 11
        ))
    }

    @Test func pathFinderConfirmationRechecksPanelAndAccessibility() throws {
        let panel = row(8, parkedPanel, level: 3)
        let before = try #require(pathFinderSnapshot([panel]))
        let after = pathFinderSnapshot([panel], space: 12)
        #expect(before.auxiliaryPanel == 8)
        #expect(before.confirms(after, selected: 7, readAX: { [] }))
        #expect(before.confirms(after, selected: 7, readAX: { [7] }))
        #expect(!before.confirms(after, selected: 7, readAX: { [7, 8] }))
        #expect(!before.confirms(after, selected: 7, readAX: { [9] }))
        #expect(!before.confirms(after, selected: 7, readAX: { nil }))
        #expect(!before.confirms(pathFinderSnapshot([]), selected: 7, readAX: { [] }))
        #expect(!before.confirms(pathFinderSnapshot([panel], panelSpaces: [12]), selected: 7, readAX: { [] }))
        let ordinary = try #require(pathFinderSnapshot([]))
        #expect(ordinary.confirms(ordinary, selected: 7, readAX: {
            Issue.record("An ordinary move does not require a second AX query")
            return nil
        }))
    }

    private let orcaPanel = CGRect(x: 318, y: 932, width: 84, height: 77)

    private func orcaSnapshot(
        _ extra: [[String: Any]], bundleID: String? = "com.stablyai.orca",
        panelSpaces: [UInt64]? = [], ordered: Bool = false, space: UInt64 = 11
    ) -> SingleWindowDesktopMove.WindowSnapshot? {
        let tooltip = CGRect(x: 484, y: 990, width: 111, height: 21)
        let menu = CGRect(x: external.minX, y: external.minY, width: external.width, height: 30)
        return SingleWindowDesktopMove.siblingsOnTarget(
            of: 7, pid: 51, selectedSpace: space, target: 12,
            rows: extra + [row(7, regular), row(18, tooltip, level: 103), row(19, menu)],
            displays: [primary, external], bundleID: bundleID,
            ordered: { $0 == 7 || ($0 == 8 && ordered) },
            spaces: { $0 == 7 ? [space] : ($0 == 8 ? panelSpaces : []) }
        )
    }

    @Test func orcaConfirmsTheSameHiddenPanelAndChecksAccessibilityAgain() throws {
        var panel = row(8, orcaPanel, level: 3)
        panel.removeValue(forKey: "kCGWindowIsOnscreen")
        let before = try #require(orcaSnapshot([panel]))
        let after = orcaSnapshot([panel], space: 12)
        #expect(before.siblings.isEmpty)
        #expect(before.auxiliaryPanel == 8)
        #expect(before.confirms(after, selected: 7, readAX: { [] }))
        #expect(!before.confirms(after, selected: 7, readAX: { [7, 8] }))
        #expect(!before.confirms(after, selected: 7, readAX: { nil }))
        #expect(before != orcaSnapshot([], space: 12))
        #expect(before != orcaSnapshot([row(9, orcaPanel, level: 3)], space: 12))
        let shifted = row(8, orcaPanel.offsetBy(dx: 1, dy: 0), level: 3)
        #expect(before != orcaSnapshot([shifted], space: 12))
    }

    @Test func orcaRequiresOneExactUnmappedPanelOnTheSelectedDisplay() {
        let panel = row(8, orcaPanel, level: 3)
        #expect(orcaSnapshot([panel]) != nil)
        for bundle in [nil, id, Self.pathFinder, "com.stablyai.orca.helper"] {
            #expect(orcaSnapshot([panel], bundleID: bundle) == nil)
        }
        for level in [0, 2, 4] {
            #expect(orcaSnapshot([row(8, orcaPanel, level: level)]) == nil)
        }
        for frame in [orcaPanel.insetBy(dx: 1, dy: 0), orcaPanel.insetBy(dx: 0, dy: 1),
                      orcaPanel.offsetBy(dx: external.minX, dy: external.minY),
                      orcaPanel.offsetBy(dx: -320, dy: 0)] {
            #expect(orcaSnapshot([row(8, frame, level: 3)]) == nil)
        }
        #expect(orcaSnapshot([row(8, orcaPanel, level: 3, visible: true)]) == nil)
        #expect(orcaSnapshot([panel], ordered: true) == nil)
        #expect(orcaSnapshot([panel], panelSpaces: nil) == nil)
        #expect(orcaSnapshot([panel], panelSpaces: [11]) == nil)
        #expect(orcaSnapshot([panel], panelSpaces: [12]) == nil)
        #expect(orcaSnapshot([panel, row(9, orcaPanel, level: 3)]) == nil)
        #expect(orcaSnapshot([panel, row(9, regular)]) == nil)
    }

    @Test func ignoresOnlyTheCompleteUnmappedOverlayGroup() {
        let target = row(7, regular)
        let full = CGRect(origin: .zero, size: screen)
        let panel = CGRect(x: 502, y: 285, width: 707, height: 474)
        let lower = row(94, full, level: 2)
        let center = row(93, panel, level: 3)
        let upper = row(95, full, level: 4)
        let group = [upper, lower, center, target]
        #expect(single(group))
        #expect(single([target, center, upper, lower, row(5, CGRect(x: 0, y: 0, width: 1710, height: 34))]))
        for index in 0..<3 {
            var incomplete = group
            incomplete.remove(at: index)
            #expect(!single(incomplete))
        }
        #expect(!single(group, ordered: true))
        #expect(!single(group, others: [11]))
        #expect(!single(group, others: [12]))
        #expect(!single(group, others: nil))
        #expect(!single(group + [row(100, regular)]))
        #expect(!single(group + [row(101, panel, level: 3)]))
        #expect(!single([target, upper, lower, row(94, panel, level: 3)]))
        #expect(!single([target, upper, lower, row(93, panel, pid: 82, level: 3)]))
        #expect(!single([target, upper, lower, row(93, panel, level: 3, visible: true)]))
        #expect(!single([target, upper, lower, row(93, regular, level: 3)]))
        #expect(!single([target, upper, lower, row(93, panel, level: 0)]))
        #expect(!single([target, upper, center, row(94, regular, level: 2)]))
    }

    @Test func allDocumentsMustFitOnTheRequestedDisplay() {
        let displays = [external, primary]
        let document = regular.offsetBy(dx: external.minX, dy: external.minY)
        let selected = row(7, document)
        let straddling = regular.offsetBy(dx: -200, dy: 0)
        #expect(single([selected], displays: displays))
        #expect(single([selected, row(8, regular, pid: 52)], displays: displays))
        #expect(single([selected, row(8, document)], others: [12], ordered: true, displays: displays))
        #expect(!single([selected], displays: [primary, external]))
        #expect(!single([row(7, straddling)], displays: displays))
        for frame in [regular, straddling] {
            #expect(!single([selected, row(8, frame)], others: [12], ordered: true, displays: displays))
        }
        let pair = [selected, row(8, regular)]
        #expect(!single(pair, others: [21], ordered: true, displays: displays))
        #expect(!single(pair, others: [21], displays: displays))
        #expect(!single(pair, displays: displays))
        #expect(!single(pair, others: nil, displays: displays))
        for layer in [9, 20, 103] {
            #expect(!single([selected, row(8, regular, level: layer)], others: [21], displays: displays))
        }
        let tooltip = CGRect(x: -1250, y: 120, width: 120, height: 21)
        #expect(single([selected, row(8, tooltip, level: 103)], others: [11], displays: displays))
        #expect(!single([selected, row(8, tooltip, level: 103, visible: true)], displays: displays))
        #expect(!single([selected, row(8, tooltip.offsetBy(dx: 1600, dy: 0), level: 103)], displays: displays))
    }

    @Test func dualDisplaySnapshotTracksChangesToEitherWindowFrame() {
        func read(_ first: CGRect, _ second: CGRect, _ desktop: UInt64) -> SingleWindowDesktopMove.WindowSnapshot? {
            SingleWindowDesktopMove.siblingsOnTarget(
                of: 7, pid: 51, selectedSpace: desktop, target: 12, rows: [row(7, first), row(8, second)],
                displays: [primary, external], ordered: { _ in true }, spaces: { $0 == 7 ? [desktop] : [12] }
            )
        }
        let before = read(regular, regular, 11)
        let moved = regular.offsetBy(dx: 4, dy: 0)
        #expect(before?.siblings == [8])
        #expect(before == read(regular, regular, 12))
        #expect(before != read(moved, regular, 12))
        #expect(before != read(regular, moved, 12))
    }

    @Test func dualLayoutRequiresTwoDistinctDisplaysAndUnambiguousDesktops() {
        func display(_ name: String, current: Int, ids: [Int], fullScreen: Int? = nil) -> [String: Any] {
            ["Display Identifier": name, "Current Space": ["id64": current],
             "Spaces": ids.map { ["id64": $0, "type": $0 == fullScreen ? 4 : 0] }]
        }
        let main = display("A", current: 1, ids: [1, 2, 3])
        let second = display("B", current: 11, ids: [11, 12])
        func layout(_ rows: [[String: Any]], frame: CGRect? = nil) -> DualDesktopLayout? {
            DualDesktopLayout(frames: [("A", primary), ("B", frame ?? external)], raw: rows,
                              displayID: "B", source: 11, target: 12, current: 11)
        }
        let valid = layout([main, second])
        #expect(valid?.bounds == [external, primary])
        #expect(valid == layout([second, main]))
        #expect(valid != layout([display("A", current: 1, ids: [1, 3, 2]), second]))
        #expect(valid != layout([main, second], frame: external.offsetBy(dx: -10, dy: 0)))
        #expect(layout([main, second], frame: primary) == nil)
        #expect(layout([second]) == nil)
        #expect(layout([second, second]) == nil)
        #expect(layout([display("Main", current: 1, ids: [1]), second]) == nil)
        #expect(layout([display("A", current: 1, ids: [1, 12]), second]) == nil)
        #expect(layout([display("A", current: 5, ids: [1, 2]), second]) == nil)
        #expect(layout([main, display("B", current: 12, ids: [11, 12])]) == nil)
        #expect(layout([main, display("B", current: 11, ids: [11, 12], fullScreen: 12)]) == nil)
        #expect(layout([display("A", current: 1, ids: [1, 12]), display("B", current: 11, ids: [11])]) == nil)
    }

    @Test func inactiveAppKitSurfacesUseLocalDisplayCoordinates() {
        let displays = [primary, external]
        let selected = row(7, regular)
        let menu = CGRect(x: external.minX, y: external.minY, width: external.width, height: 30)
        let utility = CGRect(x: external.minX, y: external.maxY - 500, width: 500, height: 500)
        #expect(single([selected, row(8, menu), row(9, utility)], displays: displays))
        #expect(!single([selected, row(8, menu)], others: [21], displays: displays))
        #expect(!single([selected, row(8, menu, visible: true)], displays: displays))
        #expect(!single([selected, row(8, utility.offsetBy(dx: 1, dy: 0))], displays: displays))
    }

    @Test func inactiveOverlayOnTwoDisplaysRequiresExactlyOnePanelAndBothBackings() {
        let displays = [primary, external]
        let selected = row(7, regular)
        let mainPair = [row(8, primary, level: 2), row(9, primary, level: 4)]
        let externalPair = [row(10, external, level: 2), row(11, external, level: 4)]
        let mainPanel = row(12, CGRect(x: 502, y: 285, width: 707, height: 474), level: 3)
        let externalPanel = row(13, CGRect(x: -1660, y: 170, width: 760, height: 480), level: 3)
        let backings = [selected] + mainPair + externalPair
        #expect(single(externalPair + [selected, externalPanel], displays: displays))
        #expect(single(backings + [mainPanel], displays: displays))
        #expect(single(backings + [externalPanel], displays: displays))
        #expect(!single(externalPair + [selected], displays: displays))
        #expect(!single(backings, displays: displays))
        #expect(!single(backings + [mainPanel, externalPanel], displays: displays))
        #expect(!single(mainPair + [selected, mainPanel, externalPair[0]], displays: displays))
        #expect(!single(backings + [mainPanel, row(14, external, level: 2)], displays: displays))
    }

    @Test func dockAssignmentMustBeKnownAndAbsent() {
        #expect(SingleWindowDesktopMove.unbound(id, bindings: ["other": "A"]))
        #expect(!SingleWindowDesktopMove.unbound(id, bindings: nil))
        #expect(!SingleWindowDesktopMove.unbound(id, bindings: "unreadable"))
        #expect(!SingleWindowDesktopMove.unbound("", bindings: [:] as [String: String]))
        #expect(!SingleWindowDesktopMove.unbound(id, bindings: [id: "A"]))
        #expect(!SingleWindowDesktopMove.unbound(id, bindings: [id.lowercased(): "AllSpaces"]))
    }

    @Test func assignsAndReleasesOnlyTheSelectedProcess() {
        var requests: [UInt64] = []
        SingleWindowDesktopMove.send(pid: 51, target: 17) { pid, space in
            #expect(pid == 51)
            requests.append(space)
        }
        #expect(requests == [17, 0])
    }
}
