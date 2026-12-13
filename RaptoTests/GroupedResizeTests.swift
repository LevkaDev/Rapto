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
        var fakeElement: AXUIElement?
        var measuredFrame: ((WindowInfo) -> CGRect?)?
        var lookups: [(CGWindowID, CGRect)] = []

        override func getAXWindow(for window: WindowInfo, overrideFrame: CGRect? = nil,
                                  excludeElements: Set<ObjectIdentifier>? = nil) -> AXUIElement? {
            if let overrideFrame { lookups.append((window.windowID, overrideFrame)) }
            return fakeElement
        }

        override func getWindowFrame(_ window: WindowInfo) -> CGRect? { measuredFrame?(window) }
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

        init(sameApp: Bool = false, mover: WindowMover = WindowMover()) {
            layout = WindowLayoutManager(screenManager: screens)
            service = WindowResizeService(accessibilityService: ax, windowManager: windows, screenManager: screens, mover: mover)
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
    func finalResizeDoesNotPushTheNeighbourAcrossTheDisplayEdge(measurementAvailable: Bool) {
        let mover = WindowMover()
        let pid: pid_t = 91_001
        let element = AXUIElementCreateApplication(pid)
        let start = CGRect(x: 1922, y: 34, width: 1914, height: 1582)
        let target = CGRect(x: 1972, y: 34, width: 1864, height: 1582)
        let lock = NSLock()
        var frame = start
        var crossedEdge = false
        mover.disableEnhancedHandler = { _ in false }
        mover.frameHandler = { _ in lock.withLock { measurementAvailable ? frame : nil } }
        mover.setPositionHandler = { _, point in
            lock.withLock {
                frame.origin = point
                crossedEdge = crossedEdge || frame.maxX > 3840
            }
        }
        mover.setSizeHandler = { _, size in
            lock.withLock {
                // AppKit can silently refuse a shrink or clamp growth at the display edge.
                if frame.maxX <= 3840 { frame.size.width = min(size.width, 3840 - frame.minX) }
            }
        }
        for destination in [target, start] {
            mover.move(element, windowID: 901, app: pid, to: destination)
            mover.waitUntilDone()
            let (crossed, result) = lock.withLock { (crossedEdge, frame) }
            #expect(!crossed)
            #expect(result == destination)
        }
    }

    @Test
    func finalResizeMeasuresAfterTheLastLiveWrite() {
        let mover = WindowMover()
        let pid: pid_t = 91_001
        let element = AXUIElementCreateApplication(pid)
        let start = CGRect(x: 4, y: 122, width: 400, height: 900)
        let end = CGRect(x: 4, y: 172, width: 450, height: 850)
        let lock = NSLock()
        var steps: [String] = []
        mover.disableEnhancedHandler = { _ in false }
        mover.frameHandler = { _ in
            lock.withLock { steps.append("read") }
            return start
        }
        mover.setPositionHandler = { _, _ in lock.withLock { steps.append("move") } }
        mover.setSizeHandler = { _, size in lock.withLock { steps.append("\(Int(size.width))x\(Int(size.height))") } }
        // The app accepts the live writes but still reports the original frame on mouse up.
        mover.move(element, windowID: 901, app: pid, to: end, from: start)
        mover.waitUntilDone()
        mover.move(element, windowID: 901, app: pid, to: end)
        mover.waitUntilDone()
        let recorded = lock.withLock { steps }
        let expected = ["400x850", "move", "450x850"]
        #expect(recorded == expected + ["read"] + expected)
    }

    @Test
    func oneStaleMeasurementDoesNotLimitTheNextShortcut() {
        let f = Fixture()
        let right = f.right
        var stale = true
        f.ax.measuredFrame = { window in
            guard window.windowID == 101 else { return nil }
            defer { stale = false }
            return stale ? right.offsetBy(dx: 50, dy: 0) : right.insetBy(dx: 25, dy: 0).offsetBy(dx: 25, dy: 0)
        }
        #expect(f.service.resizeSlot(0, direction: .growWidth, step: 50, onScreen: f.screenID))
        f.expectDivider(at: f.right.minX + 50)
        f.ax.measuredFrame = nil
        #expect(f.service.resizeSlot(0, direction: .growWidth, step: 50, onScreen: f.screenID))
        f.expectDivider(at: f.right.minX + 100)
    }

    @Test(arguments: [false, true])
    func correctsAStaleFinalFrameEvenWhenTheWindowFits(wrongOrigin: Bool) {
        let mover = WindowMover()
        let f = Fixture(sameApp: true, mover: mover)
        let lock = NSLock()
        let right = f.right
        let target = right.insetBy(dx: 25, dy: 0).offsetBy(dx: 25, dy: 0)
        var requests: [CGRect] = []
        mover.disableEnhancedHandler = { _ in false }
        mover.applyHandler = { id, frame in
            if id == 102 { lock.withLock { requests.append(frame) } }
        }
        f.ax.fakeElement = AXUIElementCreateApplication(91_001)
        f.ax.measuredFrame = { window in
            guard window.windowID == 102, lock.withLock({ requests.count == 1 }) else { return nil }
            return wrongOrigin ? target.offsetBy(dx: 20, dy: 0) : target.insetBy(dx: 30, dy: 0)
        }
        #expect(f.service.resizeSlot(0, direction: .growWidth, step: 50, onScreen: f.screenID))
        let actual = lock.withLock { requests }
        #expect(actual == [target, target])
        f.expectDivider(at: target.minX)
    }

    @Test(arguments: [-2, 0, 20])
    func refusedShrinkRestoresTheWholeGroupAndOnlyLearnsAPartialLimit(shrink: Int) {
        let mover = WindowMover()
        let f = Fixture(sameApp: true, mover: mover)
        let lock = NSLock()
        var placed: [CGWindowID: [CGRect]] = [:]
        mover.disableEnhancedHandler = { _ in false }
        mover.applyHandler = { id, frame in lock.withLock { placed[id, default: []].append(frame) } }
        f.ax.fakeElement = AXUIElementCreateApplication(91_001)
        let right = f.right
        f.ax.measuredFrame = { window in
            guard window.windowID == 101 else { return nil }
            if lock.withLock({ (placed[101]?.count ?? 0) >= 3 }) {
                return lock.withLock { placed[101]?.last }
            }
            return CGRect(x: right.minX + 50, y: right.minY,
                          width: right.width - CGFloat(shrink), height: right.height)
        }
        let moved = f.service.resizeSlot(0, direction: .growWidth, step: 50, onScreen: f.screenID)
        #expect(moved == (shrink > 0))
        let slots = f.layout.state(forScreenID: f.screenID).slots
        #expect(slots[2].frame.minX == right.minX + CGFloat(max(0, shrink)))
        #expect(slots[2].frame.maxX == right.maxX)
        let actual = lock.withLock { placed }
        #expect(actual[101]?.count == 3)
        #expect(actual[102]?.count == 2)
        for slot in slots {
            for window in slot.windows {
                #expect(actual[window.windowID]?.last == slot.frame)
            }
        }
        f.ax.measuredFrame = nil
        let canMoveAgain = f.service.resizeSlot(0, direction: .growWidth, step: 50, onScreen: f.screenID)
        #expect(canMoveAgain == (shrink <= 0))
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
