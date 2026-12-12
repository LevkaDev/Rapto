import AppKit
import Testing
@testable import Rapto

@MainActor
@Suite(.serialized)
struct GroupedResizeTests {
    private final class Windows: WindowManager {
        var visible: [WindowInfo] = []

        override func enumerateWindows(includeIgnored: Bool = false) -> [WindowInfo] { visible }
        override func frame(of windowID: CGWindowID) -> CGRect? {
            visible.first { $0.windowID == windowID }?.frame
        }
    }

    private final class Accessibility: AccessibilityService {
        var lookups: [(CGWindowID, CGRect)] = []

        override func getAXWindow(for window: WindowInfo, overrideFrame: CGRect? = nil,
                                  excludeElements: Set<ObjectIdentifier>? = nil) -> AXUIElement? {
            if let overrideFrame { lookups.append((window.windowID, overrideFrame)) }
            return nil
        }

        override func getWindowFrame(_ window: WindowInfo) -> CGRect? { nil }
    }

    @MainActor
    private final class Fixture {
        let screens = ScreenManager(startMonitoring: false)
        let windows = Windows()
        let ax = Accessibility(configureSystemTimeout: false, allowsWindowControl: false)
        let layout: WindowLayoutManager
        let service: WindowResizeService
        let screenID: String
        let right: CGRect
        var edge: CGPoint { CGPoint(x: right.minX - 1, y: right.midY) }
        var result: [Int: CGRect] = [:]

        init(sameApp: Bool = false) {
            layout = WindowLayoutManager(screenManager: screens)
            service = WindowResizeService(accessibilityService: ax, windowManager: windows, screenManager: screens)
            let screen = screens.activeScreen()
            screenID = screens.identifier(for: screen)
            let area = screens.visibleCGFrame(for: screen).insetBy(dx: 20, dy: 20)
            right = CGRect(x: area.midX + 4, y: area.minY, width: area.width / 2 - 4, height: area.height)
            let left = CGRect(x: area.minX, y: area.minY, width: right.width, height: area.height / 2 - 4)
            let bottom = left.offsetBy(dx: 0, dy: left.height + 8)
            func window(_ id: CGWindowID, _ frame: CGRect) -> WindowInfo {
                WindowInfo(windowID: id, ownerPID: sameApp ? 100 : pid_t(id), title: "", ownerName: "Test",
                           bundleIdentifier: "com.example.test", frame: frame)
            }
            let front = window(101, right)
            let behind = window(102, right.insetBy(dx: -1, dy: -1).offsetBy(dx: -1, dy: 1))
            let top = window(103, left)
            let lower = window(104, bottom)
            windows.visible = [front, behind, top, lower]
            // Saved cycling order and actual front-to-back order can differ.
            let template = PredefinedTemplates.onePlusTwoRight
            layout.setLayoutWithSlots(template: template, slots: [
                Slot(id: template.zones[0].id, index: 0, frame: left, windows: [top]),
                Slot(id: template.zones[1].id, index: 1, frame: bottom, windows: [lower]),
                Slot(id: template.zones[2].id, index: 2, frame: right, windows: [behind, front])
            ], forScreenID: screenID, spaceID: "original")
            service.setLayoutManager(layout)
            service.onResizeCompleted = { [weak self] frames, _ in self?.result = frames }
        }

        func dragLeft(_ index: Int, by distance: CGFloat = 32) {
            let window = windows.visible[index]
            var frame = window.frame
            frame.origin.x -= distance
            frame.size.width += distance
            windows.visible[index] = window.with(frame: frame)
        }

        func expectDivider(at x: CGFloat) {
            #expect(result[2]?.minX == x)
            #expect(result[0]?.maxX == x - 8)
            #expect(result[1]?.maxX == x - 8)
            #expect(layout.state(forScreenID: screenID).slots[2].windows.map(\.windowID) == [102, 101])
        }
    }

    @Test(arguments: [false, true])
    func firstDragFollowsTheFrontEdgeEvenWhenAnotherWindowSticksOut(sameApp: Bool) {
        let f = Fixture(sameApp: sameApp)
        f.service.captureStateOnMouseDown(at: f.edge, frontPID: 999)
        #expect(f.ax.lookups.first?.0 == 101)
        f.dragLeft(0)
        f.service.checkForResizeDuringDrag()
        #expect(f.service.resizeInProgress)
        f.service.checkForResizeAndAdjust()
        f.expectDivider(at: f.right.minX - 32)
    }

    @Test(arguments: [false, true])
    func actualResizingMemberWinsEvenIfOnlyMouseUpSeesTheChange(duringDrag: Bool) {
        let f = Fixture(sameApp: true)
        f.service.captureStateOnMouseDown(at: CGPoint(x: f.right.minX + 1, y: f.right.midY), frontPID: 100)
        f.dragLeft(1)
        if duringDrag {
            f.service.checkForResizeDuringDrag()
            #expect(f.service.resizeInProgress)
        }
        f.service.checkForResizeAndAdjust()
        #expect(f.ax.lookups.last?.0 == 102)
        #expect(f.ax.lookups.last?.1 == f.windows.visible[1].frame)
        f.expectDivider(at: f.right.minX - 34)
    }

    @Test
    func fastDragOutrunsFirstWindowListUpdate() {
        let f = Fixture()
        f.service.captureStateOnMouseDown(at: f.edge, frontPID: 101)
        f.service.checkForResizeDuringDrag { _ in true }
        #expect(!f.service.resizeInProgress)
        f.dragLeft(1, by: 50)
        f.service.checkForResizeDuringDrag { _ in true }
        #expect(f.service.resizeInProgress)
        f.service.checkForResizeAndAdjust()
        f.expectDivider(at: f.right.minX - 52)
    }

    @Test
    func hiddenMembersCannotTakeOverAfterLiveResizeStarts() {
        let f = Fixture()
        f.service.captureStateOnMouseDown(at: f.edge, frontPID: 101)
        f.dragLeft(0, by: -32)
        f.service.checkForResizeDuringDrag()
        #expect(f.service.resizeInProgress)
        // The user returns to the start while Rapto has pulled a hidden member in.
        f.dragLeft(0, by: 32)
        f.dragLeft(1, by: -80)
        f.service.checkForResizeAndAdjust()
        #expect(f.result.isEmpty)
        #expect(f.ax.lookups.last?.0 == 101)
    }

    @Test
    func dropOfAnAlternateCancelsTrackingBeforeProgrammaticResize() {
        let f = Fixture()
        f.service.captureStateOnMouseDown(at: f.edge, frontPID: 101)
        f.service.ignoreDropResize(of: 102)
        f.dragLeft(1)
        f.service.checkForResizeAndAdjust()
        #expect(f.result.isEmpty)
    }

    @Test
    func onlyOriginalGroupEdgesCanTakeOver() {
        let f = Fixture()
        f.service.captureStateOnMouseDown(at: CGPoint(x: f.right.midX, y: f.right.midY), frontPID: 101)
        f.dragLeft(1)
        f.service.checkForResizeAndAdjust()
        #expect(f.result.isEmpty)

        f.service.captureStateOnMouseDown(at: f.edge, frontPID: 101)
        f.dragLeft(2)
        f.service.checkForResizeAndAdjust()
        #expect(f.result.isEmpty)
    }

    @Test
    func exactHitOnAnotherSlotOrUnmanagedWindowTakesPriority() {
        let f = Fixture()
        let neighbor = f.windows.visible[2]
        let overlap = f.right.offsetBy(dx: -f.right.width, dy: 0)
        f.windows.visible.insert(neighbor.with(frame: overlap), at: 0)
        f.windows.visible.remove(at: 3)
        f.service.captureStateOnMouseDown(at: f.edge, frontPID: 101)
        #expect(f.ax.lookups.last?.0 == neighbor.windowID)
        f.service.checkForResizeAndAdjust()
        let overlay = WindowInfo(windowID: 999, ownerPID: 999, title: "", ownerName: "Overlay",
                                 bundleIdentifier: nil, frame: overlap)
        f.windows.visible.insert(overlay, at: 0)
        f.ax.lookups.removeAll()
        f.service.captureStateOnMouseDown(at: f.edge, frontPID: 101)
        #expect(f.ax.lookups.isEmpty)
    }

    @Test
    func lockedMemberAndSmallChangesCannotTriggerResize() {
        let f = Fixture()
        f.service.captureStateOnMouseDown(at: f.edge, frontPID: 101)
        f.dragLeft(1, by: 8)
        f.service.checkForResizeAndAdjust()
        #expect(f.result.isEmpty)
        f.dragLeft(1, by: -8)
        f.service.captureStateOnMouseDown(at: f.edge, frontPID: 101)
        f.service.isWindowLocked = { $0 == 102 }
        f.dragLeft(1)
        f.service.checkForResizeAndAdjust()
        #expect(f.result.isEmpty)
    }

    @Test
    func desktopChangeDoesNotApplyAnOldDragToTheNewLayout() {
        let f = Fixture()
        f.service.captureStateOnMouseDown(at: f.edge, frontPID: 101)
        let slots = f.layout.state(forScreenID: f.screenID).slots
        f.layout.setLayoutWithSlots(template: PredefinedTemplates.onePlusTwoRight, slots: slots,
                                    forScreenID: f.screenID, spaceID: "different")
        f.dragLeft(1)
        f.service.checkForResizeAndAdjust()
        #expect(f.result.isEmpty)
    }
}
