//
//  SwapSlotFrameTests.swift
//  RaptoTests
//
//  Where a swap puts the window that was not dragged.
//

import Testing
import ApplicationServices
import CoreGraphics
import Foundation
@testable import Rapto

@MainActor
struct SwapSlotFrameTests {

    private let slotFrame = CGRect(x: 8, y: 34, width: 1342, height: 753)

    private func state(holding windowID: CGWindowID) -> LayoutState {
        var slot = Slot(id: UUID(), index: 0, frame: slotFrame)
        // The window list shows the window where the drag has already taken it
        slot.addWindow(WindowInfo(
            windowID: windowID, ownerPID: 100, title: "", ownerName: "App", bundleIdentifier: "com.test.app",
            frame: CGRect(x: 380, y: 85, width: 1342, height: 753)
        ))
        var state = LayoutState()
        state.template = PredefinedTemplates.halvesVertical
        state.slots = [slot]
        return state
    }

    @Test("A swap lands on the slot's frame in the modes that keep windows in slots",
          arguments: [TilingMode.manualAssignment, .autoTiling])
    func slotFrameIsUsed(mode: TilingMode) {
        #expect(AppState.swapSlotFrame(holding: 7, on: [(mode: mode, state: state(holding: 7))]) == slotFrame)
    }

    @Test("Without slots the swap falls back to the windows' own frames",
          arguments: [TilingMode.none, .dragSnap])
    func noSlotFrameWithoutSlots(mode: TilingMode) {
        #expect(AppState.swapSlotFrame(holding: 7, on: [(mode: mode, state: state(holding: 7))]) == nil)
    }

    @Test("A window in no slot has no slot frame")
    func unknownWindow() {
        #expect(AppState.swapSlotFrame(holding: 9, on: [(mode: .manualAssignment, state: state(holding: 7))]) == nil)
        #expect(AppState.swapSlotFrame(holding: 7, on: [(mode: .manualAssignment, state: LayoutState())]) == nil)
    }

    // MARK: - A window dropped on another window

    private let otherSlot = CGRect(x: 9, y: 803, width: 1343, height: 786)
    /// Where a window sits that refused its slot's size
    private let strayFrame = CGRect(x: 1244, y: 40, width: 2192, height: 1396)

    @Test("A move goes to the target's slot, not to where the target window happens to sit")
    func moveUsesTheTargetSlot() {
        let frame = WindowSwapService.moveTargetFrame(draggedSlot: slotFrame, targetSlot: otherSlot, targetWindowFrame: strayFrame)
        #expect(frame == otherSlot)
    }

    @Test("A window that has a slot is not moved onto a window outside every slot")
    func moveOntoAWindowOutsideTheLayoutIsSkipped() {
        #expect(WindowSwapService.moveTargetFrame(draggedSlot: slotFrame, targetSlot: nil, targetWindowFrame: strayFrame) == nil)
    }

    @Test("Without slots a move takes the target window's frame, as before")
    func moveWithoutSlotsUsesTheWindowFrame() {
        #expect(WindowSwapService.moveTargetFrame(draggedSlot: nil, targetSlot: nil, targetWindowFrame: strayFrame) == strayFrame)
    }

    @Test("Successful writes cannot override a measured drop outside the slot")
    func aResizeWithoutAMoveIsNotSuccess() {
        let service = AccessibilityService(configureSystemTimeout: false)
        var frames = [
            CGRect(x: 688, y: 88, width: 1044, height: 1435),
            CGRect(x: 688, y: 88, width: 1322, height: 800),
            CGRect(x: 688, y: 88, width: 1342, height: 753)
        ]
        var retries = 0
        let placed = service.verifyFrameAfterWrite(
            slotFrame, windowID: 7, writesSucceeded: true,
            measure: { frames.removeFirst() }, retry: { _ in retries += 1 }
        )
        #expect(!placed)
        #expect(frames.isEmpty)
        #expect(retries == 2)
        #expect(service.expectedFrame(slotFrame, windowID: 7) == slotFrame)
    }

    @Test("A missing final sample cannot erase an earlier position mismatch")
    func missingLastMeasurement() {
        let service = AccessibilityService(configureSystemTimeout: false)
        var frames: [CGRect?] = [slotFrame.offsetBy(dx: 20, dy: 0), nil, nil]
        let placed = service.verifyFrameAfterWrite(
            slotFrame, windowID: 7, writesSucceeded: true,
            measure: { frames.removeFirst() }, retry: { _ in }
        )
        #expect(!placed)
    }

    @Test("An app with a minimum size still belongs at the correct slot origin")
    func minimumSizeAtSlotOrigin() {
        let service = AccessibilityService(configureSystemTimeout: false)
        let larger = CGRect(x: 8, y: 34, width: 1342, height: 800)
        let placed = service.verifyFrameAfterWrite(
            slotFrame, windowID: 7, writesSucceeded: true, measure: { larger }, retry: { _ in }
        )
        #expect(placed)
        #expect(service.expectedFrame(slotFrame, windowID: 7) == larger)
    }

    private final class DropAccess: AccessibilityService {
        var positions: [CGPoint] = []
        var frames: [CGRect] = []

        override func applySlotDrop(
            _ window: WindowInfo, frame: CGRect, cached: AXUIElement?, learnMinimum: Bool
        ) {
            if window.frame.size == frame.size {
                positions.append(frame.origin)
            } else {
                frames.append(frame)
            }
        }
    }

    private func testWindow(_ id: CGWindowID, _ frame: CGRect) -> WindowInfo {
        WindowInfo(windowID: id, ownerPID: 100, title: "", ownerName: "App", frame: frame)
    }

    @Test("A delayed position correction commits the group only after a fresh measurement",
          arguments: [true, false])
    func verifyPositionBeforeGrouping(corrected: Bool) async {
        let access = DropAccess(configureSystemTimeout: false)
        let service = WindowSwapService(accessibilityService: access, windowManager: WindowManager())
        let manager = WindowLayoutManager(screenManager: ScreenManager())
        manager.existingWindowIDs = { [7, 9] }
        let source = CGRect(x: 2845, y: 34, width: 995, height: 1544)
        let dragged = testWindow(7, source)
        manager.setLayout(template: PredefinedTemplates.halvesVertical, windows: [testWindow(9, slotFrame), dragged])
        var commits = 0
        service.onMovePerformed = { id, other in
            commits += 1
            manager.moveWindowToSlot(windowID: id, targetWindowID: other, forScreenID: manager.activeScreenID)
        }
        var reads = 0
        let misplaced = CGRect(x: 688, y: 88, width: 1342, height: 753)
        await service.finishDrop(
            windowID: 7, destination: .occupied(9), target: slotFrame, original: source,
            currentWindow: {
                #expect(manager.state.slotIndex(for: 7) == 1)
                reads += 1
                return dragged.with(frame: reads == 2 && corrected ? slotFrame : misplaced)
            },
            wait: {}
        )
        #expect(reads == (corrected ? 2 : 3))
        #expect(access.positions == [slotFrame.origin])
        #expect(access.frames == (corrected ? [] : [source]))
        #expect(commits == (corrected ? 1 : 0))
        #expect(manager.state.slotIndex(for: 7) == (corrected ? 0 : 1))
        #expect(manager.state.slots[0].windows.map(\.windowID) == (corrected ? [7, 9] : [9]))
    }

    @Test("An empty slot accepts a late arrival without rewriting the frame")
    func arrivedDuringSettle() async {
        let access = DropAccess(configureSystemTimeout: false)
        let service = WindowSwapService(accessibilityService: access, windowManager: WindowManager())
        var commits = 0
        service.onMoveToEmptySlot = { id, index, screen in
            #expect(id == 7 && index == 1 && screen == "D")
            commits += 1
        }
        await service.finishDrop(
            windowID: 7, destination: .empty("D", 1), target: slotFrame, original: otherSlot,
            currentWindow: { testWindow(7, slotFrame) }, wait: {}
        )
        #expect(commits == 1)
        #expect(access.positions.isEmpty && access.frames.isEmpty)
    }

    @Test("A stale drop cannot commit, retry or restore after its context changes",
          arguments: [1, 2, 3])
    func contextChanged(beforeRead: Int) async {
        let access = DropAccess(configureSystemTimeout: false)
        let service = WindowSwapService(accessibilityService: access, windowManager: WindowManager())
        service.onMovePerformed = { _, _ in Issue.record("Unexpected move") }
        var reads = 0
        await service.finishDrop(
            windowID: 7, destination: .occupied(9), target: slotFrame, original: otherSlot,
            currentWindow: {
                reads += 1
                return reads == beforeRead ? nil : testWindow(7, strayFrame)
            },
            wait: {}
        )
        #expect(access.frames == (beforeRead == 1 ? [] : [slotFrame]))
        #expect(access.positions.isEmpty)
    }

    @Test("An initial drop cannot learn an animation as a minimum size")
    func minimumSizeLearningWaitsForSettle() {
        let access = AccessibilityService(configureSystemTimeout: false)
        let larger = CGRect(x: 8, y: 34, width: 1342, height: 920)
        let placed = access.verifyFrameAfterWrite(
            slotFrame, windowID: 7, writesSucceeded: true, learnMinimum: false,
            measure: { larger }, retry: { _ in }
        )
        #expect(!placed)
        #expect(access.expectedFrame(slotFrame, windowID: 7) == slotFrame)
    }

    @Test("A late position change during the second wait commits exactly once")
    func delayedPositionUpdate() async {
        let access = DropAccess(configureSystemTimeout: false)
        let service = WindowSwapService(accessibilityService: access, windowManager: WindowManager())
        var commits = 0
        service.onMovePerformed = { _, _ in commits += 1 }
        var waits = 0
        await service.finishDrop(
            windowID: 7, destination: .occupied(9), target: slotFrame, original: otherSlot,
            currentWindow: { testWindow(7, waits == 1 ? slotFrame.offsetBy(dx: 20, dy: 0) : slotFrame) },
            wait: {
                #expect(commits == 0)
                waits += 1
            }
        )
        #expect(waits == 2 && commits == 1)
        #expect(access.positions == [slotFrame.origin] && access.frames.isEmpty)
    }

    @Test("Cancelling a pending move during the wait prevents all later writes and commits")
    func cancelledDrop() async {
        let access = DropAccess(configureSystemTimeout: false)
        let service = WindowSwapService(accessibilityService: access, windowManager: WindowManager())
        service.onMovePerformed = { _, _ in Issue.record("Unexpected move") }
        let task = Task { @MainActor in
            await service.finishDrop(
                windowID: 7, destination: .occupied(9), target: slotFrame, original: otherSlot,
                currentWindow: { Issue.record("Unexpected read"); return nil },
                wait: { withUnsafeCurrentTask { $0?.cancel() } }
            )
        }
        await task.value
        #expect(access.frames.isEmpty && access.positions.isEmpty)
    }

    @Test("A growing window must leave the screen edge before getting larger")
    func dropAtScreenEdge() {
        let target = CGRect(x: 1374, y: 34, width: 2461, height: 1544)
        var live = CGRect(x: 2004, y: 116, width: 1342, height: 753)
        var enhanced = true
        var events: [String] = []
        WindowFrameWriter.withoutAnimations(enhanced: enhanced, setEnhanced: { enabled in
            enhanced = enabled
            events.append(enabled ? "restore" : "disable")
            // Some apps change the attribute even when the write reports an error.
            return false
        }) {
            WindowFrameWriter.apply(
                from: live, to: target,
                position: { point in
                    events.append("position")
                    if !enhanced { live.origin = point }
                },
                size: { size in
                    events.append("size")
                    live.size = CGSize(width: min(size.width, 3840 - live.minX), height: min(size.height, 1620 - live.minY))
                }
            )
        }
        #expect(events == ["disable", "position", "size", "restore"])
        #expect(live == target)
        #expect(enhanced)
    }

    @Test("A large window shrinks before moving and the app's original setting stays off")
    func shrinkBeforeMoving() {
        var events: [String] = []
        WindowFrameWriter.withoutAnimations(enhanced: false, setEnhanced: { _ in Issue.record("Unexpected setting change"); return false }) {
            WindowFrameWriter.apply(
                from: strayFrame, to: slotFrame,
                position: { _ in events.append("position") },
                size: { _ in events.append("size") }
            )
        }
        #expect(events == ["size", "position"])
    }

    @Test("A mixed resize shrinks one dimension, then moves, then grows the other")
    func resizeInOppositeDirections() {
        let start = CGRect(x: 2845, y: 34, width: 995, height: 1544)
        var events: [String] = []
        WindowFrameWriter.withoutAnimations(enhanced: true, setEnhanced: { enabled in events.append(enabled ? "restore" : "disable"); return true }) {
            WindowFrameWriter.apply(
                from: start, to: slotFrame,
                position: { _ in events.append("position") },
                size: { events.append("\(Int($0.width))x\(Int($0.height))") }
            )
        }
        #expect(events == ["disable", "995x753", "position", "1342x753", "restore"])
    }

    @Test("Correcting position alone does not restart a completed fractional resize")
    func moveRoundedFrame() {
        let target = CGRect(x: 8.23, y: 34, width: 1341.74, height: 752.66)
        let current = CGRect(x: 688, y: 88, width: 1342, height: 753)
        var positions: [CGPoint] = []
        var changes: [Bool] = []
        WindowFrameWriter.withoutAnimations(enhanced: true, setEnhanced: { changes.append($0); return false }) {
            WindowFrameWriter.apply(
                from: current, to: target,
                position: { positions.append($0) },
                size: { _ in Issue.record("Unexpected resize") }
            )
        }
        #expect(positions == [target.origin])
        #expect(changes == [false, true])
    }

    @Test("Live resize shrinks and moves a neighbour before expanding across the other axis")
    func mixedLiveResize() {
        let mover = WindowMover()
        let lock = NSLock()
        var steps: [String] = []
        let pid: pid_t = 91_001
        mover.disableEnhancedHandler = { _ in false }
        mover.setSizeHandler = { _, size in lock.withLock { steps.append("\(Int(size.width))x\(Int(size.height))") } }
        mover.setPositionHandler = { _, _ in lock.withLock { steps.append("position") } }
        mover.move(
            AXUIElementCreateApplication(pid), windowID: 901, app: pid, to: slotFrame,
            from: CGRect(x: 2845, y: 34, width: 995, height: 1544)
        )
        mover.waitUntilDone()
        let recorded = lock.withLock { steps }
        #expect(recorded == ["995x753", "position", "1342x753"])
    }

    @Test("An app rejecting a resize does not establish a minimum or finish a placement")
    func refusedSizeIsNotAMinimum() {
        let access = AccessibilityService(configureSystemTimeout: false)
        let larger = CGRect(x: 8, y: 34, width: 1400, height: 950)
        let placed = access.verifyFrameAfterWrite(
            slotFrame, windowID: 7, writesSucceeded: false, measure: { larger }, retry: { _ in }
        )
        #expect(!placed)
        #expect(access.expectedFrame(slotFrame, windowID: 7) == slotFrame)
        #expect(access.verifyFrameAfterWrite(
            slotFrame, windowID: 7, writesSucceeded: false, measure: { slotFrame }, retry: { _ in }
        ))
    }

    private final class SwapAccess: AccessibilityService {
        var unresolved: CGWindowID?
        var batches: [[CGWindowID: CGRect]] = []
        var lookups: [CGWindowID] = []
        var results: [CGWindowID: Bool] = [:]
        override func getAXWindow(
            for window: WindowInfo, overrideFrame: CGRect?, excludeElements: Set<ObjectIdentifier>?
        ) -> AXUIElement? {
            lookups.append(window.windowID)
            if unresolved == window.windowID { return nil }
            return AXUIElementCreateApplication(pid_t(91_000 + window.windowID))
        }
        override func batchSetWindowFrames(
            _ targets: [BatchFrameTarget], onWillMove: (() -> Void)?
        ) -> [CGWindowID: Bool] {
            onWillMove?()
            batches.append(Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, $0.frame) }))
            return batches.count == 1 ? results : [7: true, 9: true]
        }
    }

    @Test("An unresolved target only sends an already dragged window home", arguments: [false, true])
    func unresolvedTarget(dragged: Bool) {
        let access = SwapAccess(configureSystemTimeout: false)
        access.unresolved = 9
        let swapped = access.swapWindowFrames(
            source: testWindow(7, strayFrame), target: testWindow(9, otherSlot),
            sourceFrame: slotFrame, targetFrame: otherSlot, sourceWasDragged: dragged
        )
        #expect(!swapped)
        let expected: [[CGWindowID: CGRect]] = dragged ? [[7: slotFrame]] : []
        #expect(access.batches == expected)
    }

    @Test("An empty slot only needs a confirmed move of its one participant", arguments: [false, true])
    func swapWithEmptySlot(emptySource: Bool) {
        let access = SwapAccess(configureSystemTimeout: false)
        access.results = [7: true]
        let window = testWindow(7, strayFrame)
        let swapped = access.swapWindowFrames(
            source: emptySource ? nil : window, target: emptySource ? window : nil,
            sourceFrame: slotFrame, targetFrame: otherSlot
        )
        #expect(swapped)
        #expect(access.batches == [[7: emptySource ? slotFrame : otherSlot]])
    }

    @Test("A mouse swap commits once or restores both slots with the same window references",
          arguments: [7, 9, 0])
    func recoverMouseSwap(failed: Int) {
        let access = SwapAccess(configureSystemTimeout: false)
        access.results = [7: failed != 7, 9: failed != 9]
        let service = WindowSwapService(accessibilityService: access, windowManager: WindowManager())
        let source = slotFrame
        let destination = CGRect(x: 1374, y: 34, width: 2461, height: 1544)
        service.slotFrame = { $0 == 7 ? source : destination }
        var commits = 0
        var transitions: [Bool] = []
        service.onLayoutTransition = { transitions.append($0) }
        service.onSwapPerformed = { _, _ in commits += 1 }
        service.performSwap(dragged: testWindow(7, strayFrame), target: testWindow(9, strayFrame),
                            draggedOriginalFrame: strayFrame)
        #expect(access.lookups == [7, 9])
        #expect(transitions == [true, false])
        #expect(commits == (failed == 0 ? 1 : 0))
        var expected: [[CGWindowID: CGRect]] = [[7: destination, 9: source]]
        if failed != 0 { expected.append([7: source, 9: destination]) }
        #expect(access.batches == expected)
    }
}
