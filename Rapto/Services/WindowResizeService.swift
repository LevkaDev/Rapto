//
//  WindowResizeService.swift
//  Rapto
//
//  Service for auto-resizing adjacent slots when one slot is resized.
//  Works with slot-based architecture: resize affects all windows in affected slots.
//  Detects resizes from mouse events; a timer runs only while a resize is in progress.
//

import Foundation
import AppKit
import Combine
import os.log

private let logger = Logger(subsystem: "app.rapto.mac", category: "WindowResizeService")

@MainActor
class WindowResizeService: ObservableObject {
    
    @Published private(set) var isActive: Bool = false
    
    // MARK: - Dependencies
    
    private let accessibilityService: AccessibilityService
    private let windowManager: WindowManager
    private weak var screenManager: ScreenManager?
    private weak var layoutManager: WindowLayoutManager?
    
    // MARK: - Resize State
    
    private var slotFramesOnMouseDown: [Int: CGRect] = [:]
    
    /// Each possible target keeps its own mouse-down frame. Group members can differ by a few points.
    private var resizeTarget: WindowInfo?
    private var alternateTargets: [WindowInfo] = []
    private var resizeContext: (spaceID: String?, templateID: UUID?, slotID: UUID, onHandle: Bool)?
    
    private var resizingSlotIndex: Int?
    
    /// That window's AX element, found by its exact frame on mouse down. A later lookup can land on
    /// another window of the app once this one is closed (Finder matches its desktop by empty title).
    private var resizingAXWindow: AXUIElement?
    
    private var resizingScreenID: String?
    
    // MARK: - Event Monitoring
    
    private var mouseDownMonitor: Any?
    private var mouseDragMonitor: Any?
    private var mouseUpMonitor: Any?
    
    private(set) var resizeInProgress: Bool = false
    var isLeftMouseButtonDown: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    
    /// Pointer location at mouse down; nil once the drag is known not to be a resize
    private var mouseDownLocation: CGPoint?
    private var groupSizeRetryDeadline: CFTimeInterval?
    
    /// Windows of each slot at mouse down, front window first
    private var slotWindows: [Int: [WindowInfo]] = [:]

    /// Frames the slots were given while following the drag
    private var liveFrames: [Int: CGRect] = [:]

    /// Drives the neighbours while a resize is in progress. Mouse events arrive before the app has
    /// resized its window and stop when the pointer stops, which left the neighbours a step behind.
    private var liveFollowTimer: DispatchSourceTimer?

    /// The dragged window's frame the neighbours were last lined up with
    private var lastFollowedFrame: CGRect?

    /// Frames the hidden group windows of each slot were given while following the drag
    private var hiddenFrames: [Int: CGRect] = [:]

    private let mover: WindowMover

    /// Accessibility elements of the windows moved during this drag
    private var axElements: [CGWindowID: AXUIElement] = [:]

    // MARK: - Configuration
    
    /// Minimum slot size (pixels)
    private let minimumSlotSize: CGFloat = 100
    
    /// Minimum size change to trigger adjacent resize (pixels)
    private let minimumSizeChange: CGFloat = 8

    /// macOS also accepts a press just outside a window's edge.
    private let resizeHandleWidth: CGFloat = 6

    /// How often the dragged window's frame is checked while neighbours follow it (seconds)
    private let liveFollowInterval: TimeInterval = 1.0 / 120

    /// Hidden group windows are kept this far (pixels) inside a border that moves towards them, so
    /// they are out of the way long before the slot's front window gets there
    private let hiddenWindowMargin: CGFloat = 240

    /// A hidden window closer than this to such a border is pulled in again
    private let hiddenWindowGuard: CGFloat = 60
    
    // MARK: - Callbacks
    
    /// Called when mouse down on a managed window (to disable snap-back early)
    var onManagedWindowMouseDown: (() -> Void)?
    
    /// Called when a resize operation is detected (before adjustments)
    var onResizeStarted: (() -> Void)?

    /// A locked window doesn't resize its neighbouring slots
    var isWindowLocked: ((CGWindowID) -> Bool)?
    
    var onResizeCompleted: ((_ updatedSlotFrames: [Int: CGRect], _ screenID: String) -> Void)?
    
    // MARK: - Initialization
    
    init(accessibilityService: AccessibilityService, windowManager: WindowManager, screenManager: ScreenManager? = nil,
         mover: WindowMover = WindowMover()) {
        self.accessibilityService = accessibilityService
        self.windowManager = windowManager
        self.screenManager = screenManager
        self.mover = mover
    }
    
    // MARK: - Public Methods
    
    func setLayoutManager(_ manager: WindowLayoutManager) {
        self.layoutManager = manager
    }
    
    func start() {
        guard !isActive else {
            logger.debug("WindowResizeService already active")
            return
        }
        
        debugLog("WindowResizeService"," Started (Option+drag to sync slots)")
        logger.info("Starting WindowResizeService (slot-based)")
        setupEventMonitors()
        isActive = true
    }
    
    /// Return the interrupted display to the caller taking the Pause snapshot.
    @discardableResult
    func stop() -> String? {
        guard isActive || resizeTarget != nil else { return nil }
        
        logger.info("Stopping WindowResizeService")
        removeEventMonitors()
        let interrupted = interruptedResizeScreenID()
        if let interrupted, let spaceID = resizeContext?.spaceID, !spaceID.isEmpty {
            markDesktopNeedsRealignAfterAbort(screenID: interrupted, spaceID: spaceID)
        }
        resetResizeState(cancelQueuedMoves: true)
        isActive = false
        return interrupted
    }
    
    /// Does nothing: the service reads slots from layoutManager. Kept for existing callers
    func setManagedLayout(windows: [WindowInfo]) {
        logger.debug("setManagedLayout called (ignored in slot-based mode)")
    }
    
    func swapManagedWindows(window1ID: CGWindowID, window2ID: CGWindowID) {
        // Handled by layoutManager
    }

    /// The two mouse-up observers can run in either order. If a drop acts first, its own
    /// resize must not change the source slot or push that slot's neighbours.
    func ignoreDropResize(of windowID: CGWindowID) {
        guard !resizeInProgress,
              resizeTarget?.windowID == windowID || alternateTargets.contains(where: { $0.windowID == windowID }) else { return }
        resetResizeState()
    }
    
    // MARK: - Event Monitoring
    
    private func setupEventMonitors() {
        mouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            let pointer = event.cgEvent?.location
            Task { @MainActor in
                guard let self, self.isActive, !SpaceBarController.isDrivingMouse else { return }
                self.captureStateOnMouseDown(eventLocation: pointer)
            }
        }
        
        mouseDragMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
            Task { @MainActor in
                guard !SpaceBarController.isDrivingMouse else { return }
                self?.checkForResizeDuringDrag()
            }
        }
        
        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            Task { @MainActor in
                guard !SpaceBarController.isDrivingMouse else { return }
                self?.checkForResizeAndAdjust()
            }
        }
        
        logger.debug("Event monitors set up")
    }
    
    private func removeEventMonitors() {
        if let monitor = mouseDownMonitor {
            NSEvent.removeMonitor(monitor)
            mouseDownMonitor = nil
        }
        if let monitor = mouseDragMonitor {
            NSEvent.removeMonitor(monitor)
            mouseDragMonitor = nil
        }
        if let monitor = mouseUpMonitor {
            NSEvent.removeMonitor(monitor)
            mouseUpMonitor = nil
        }
    }
    
    // MARK: - Resize Detection
    
    private func captureStateOnMouseDown(eventLocation: CGPoint?) {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.bundleIdentifier != Bundle.main.bundleIdentifier || TourSandboxWindows.hasActiveWindows,
              let screenManager else {
            resetResizeState()
            return
        }
        let pointer = eventLocation ?? screenManager.convertToCGCoordinates(frame: CGRect(origin: NSEvent.mouseLocation, size: .zero)).origin
        captureStateOnMouseDown(at: pointer, frontPID: frontApp.processIdentifier)
    }

    func captureStateOnMouseDown(at pointer: CGPoint, frontPID: pid_t) {
        resetResizeState()
        guard let layoutManager, let screenManager else { return }
        let windows = windowManager.enumerateWindows()

        // Right after a desktop switch the app of the previous desktop is still frontmost, while the
        // pointer is on a window of this one. The edge a resize starts from is just outside the window.
        let underPointer = windows.first { $0.frame.contains(pointer) }
            ?? windows.first { $0.frame.insetBy(dx: -resizeHandleWidth, dy: -resizeHandleWidth).contains(pointer) }

        guard let hit = underPointer ?? windows.first(where: { $0.ownerPID == frontPID }) else {
            debugLog("WindowResizeService"," Mouse down - no front window")
            return
        }
        if isWindowLocked?(hit.windowID) == true {
            debugLog("WindowResizeService"," Mouse down - window \(hit.windowID) is locked")
            return
        }
        
        let windowScreen = screenManager.screen(for: hit)
        let screenID = screenManager.identifier(for: windowScreen)
        
        let screenState = layoutManager.state(forScreenID: screenID)
        guard screenState.isActive else {
            debugLog("WindowResizeService"," Mouse down - no active layout on screen \(screenID)")
            return
        }
        
        guard let slotIndex = screenState.slotIndex(for: hit.windowID) else {
            debugLog("WindowResizeService"," Mouse down - not on managed window")
            return
        }
        
        for (index, slot) in screenState.slots.enumerated() {
            slotFramesOnMouseDown[index] = slot.frame
            let slotIDs = Set(slot.windows.map(\.windowID))
            slotWindows[index] = windows.filter { slotIDs.contains($0.windowID) }
        }

        // An exact hit identifies the slot, not necessarily the window. A background window can
        // extend under the front window's resize handle. Only consider edges in this same group.
        var target = hit
        if let group = slotWindows[slotIndex], group.count > 1 {
            let nearby = group.filter { $0.frame.insetBy(dx: -resizeHandleWidth, dy: -resizeHandleWidth).contains(pointer) }
            func onEdge(_ window: WindowInfo) -> Bool {
                !window.frame.insetBy(dx: resizeHandleWidth, dy: resizeHandleWidth).contains(pointer)
            }
            if let first = nearby.first, onEdge(first) {
                guard isWindowLocked?(first.windowID) != true else { return }
                target = first
                alternateTargets = nearby.dropFirst().filter { onEdge($0) }
            }
        }
        resizingScreenID = screenID
        let onHandle = target.frame.insetBy(dx: -resizeHandleWidth, dy: -resizeHandleWidth).contains(pointer)
            && !target.frame.insetBy(dx: resizeHandleWidth, dy: resizeHandleWidth).contains(pointer)
        resizeContext = (screenState.spaceID, screenState.template?.id, screenState.slots[slotIndex].id, onHandle)
        resizingSlotIndex = slotIndex
        track(target, currentFrame: target.frame, slotIndex: slotIndex)
        mouseDownLocation = screenManager.convertFromCGCoordinates(frame: CGRect(origin: pointer, size: .zero)).origin
        debugLog("WindowResizeService"," Captured slot \(slotIndex) window=\(target.windowID) hit=\(hit.windowID) alternatives=\(alternateTargets.count)")
        onManagedWindowMouseDown?()
    }

    private func track(_ window: WindowInfo, currentFrame: CGRect, slotIndex: Int) {
        resizeTarget = window
        resizingAXWindow = accessibilityService.getAXWindow(for: window, overrideFrame: currentFrame)
        // Only change the live drag order. The layout's group order belongs to window cycling.
        if var members = slotWindows[slotIndex],
           let index = members.firstIndex(where: { $0.windowID == window.windowID }), index != 0 {
            members.remove(at: index)
            members.insert(window, at: 0)
            slotWindows[slotIndex] = members
        }
    }

    private func sizeChanged(from original: CGRect, to current: CGRect) -> Bool {
        abs(current.width - original.width) > minimumSizeChange || abs(current.height - original.height) > minimumSizeChange
    }

    private func capturedSlot() -> Slot? {
        guard let screenID = resizingScreenID, let index = resizingSlotIndex,
              let context = resizeContext, let state = layoutManager?.state(forScreenID: screenID),
              state.spaceID == context.spaceID, state.template?.id == context.templateID,
              let slot = state.slot(at: index), slot.id == context.slotID else { return nil }
        return slot
    }

    /// Pause can precede both the first live resize and the mouse-up size check.
    /// Keep the committed slots even if drag detection gave up on a stale window list.
    private func interruptedResizeScreenID() -> String? {
        guard let target = resizeTarget, let screenID = resizingScreenID, let slot = capturedSlot() else { return nil }
        if resizeInProgress { return screenID }
        var heldEdge = resizeContext?.onHandle == true && isLeftMouseButtonDown()
        for window in [target] + alternateTargets {
            guard slot.contains(windowID: window.windowID), isWindowLocked?(window.windowID) != true,
                  let frame = windowManager.frame(of: window.windowID) else { continue }
            if sizeChanged(from: window.frame, to: frame) { return screenID }
            // A title bar drag can start inside the top resize handle.
            if frame.size == window.frame.size && frame.origin != window.frame.origin { heldEdge = false }
        }
        // The app may not report the first size change until after Pause.
        guard heldEdge, slot.contains(windowID: target.windowID),
              isWindowLocked?(target.windowID) != true else { return nil }
        return screenID
    }

    /// Until the first resize, let the actual size change settle an ambiguous hit. Once following
    /// starts, Rapto itself resizes hidden members and they must never take over the drag.
    private func resolveTarget(frameOf: (WindowInfo) -> CGRect?) -> (WindowInfo, CGRect)? {
        guard let target = resizeTarget, let index = resizingSlotIndex, let slot = capturedSlot(),
              slot.contains(windowID: target.windowID), isWindowLocked?(target.windowID) != true,
              let frame = frameOf(target) else { return nil }
        if !resizeInProgress && !sizeChanged(from: target.frame, to: frame) {
            for other in alternateTargets {
                guard slot.contains(windowID: other.windowID), isWindowLocked?(other.windowID) != true,
                      let current = frameOf(other), sizeChanged(from: other.frame, to: current) else { continue }
                debugLog("WindowResizeService", " Resize on slot \(index) changed target \(target.windowID) -> \(other.windowID)")
                track(other, currentFrame: current, slotIndex: index)
                return (other, current)
            }
        }
        return (target, frame)
    }

    func checkForResizeDuringDrag(
        pastGiveUpDistance: @MainActor (CGPoint) -> Bool = WindowManager.pointerMovedPastGiveUpDistance(from:)
    ) {
        // Once a resize is known, the timer follows it
        guard !resizeInProgress, let mouseDown = mouseDownLocation,
              let (target, currentFrame) = resolveTarget(frameOf: { windowManager.frame(of: $0.windowID) }) else { return }
        let originalWindowFrame = target.frame
        var resized = sizeChanged(from: originalWindowFrame, to: currentFrame)
        let givingUp = !resized && pastGiveUpDistance(mouseDown)
        // On a quick drag the window list still has the old size when the pointer is past the give-up
        // distance; the app already knows the new one
        if givingUp, groupSizeRetryDeadline == nil, let element = resizingAXWindow,
           let axFrame = accessibilityService.getWindowFrame(axWindow: element) {
            resized = sizeChanged(from: originalWindowFrame, to: axFrame)
        }

        if resized {
            resizeInProgress = true
            ResizeEchoGate.shared.isClosed = true
            debugLog("WindowResizeService"," Resize detected: \(Int(originalWindowFrame.width))x\(Int(originalWindowFrame.height)) -> \(Int(currentFrame.width))x\(Int(currentFrame.height))")
            onResizeStarted?()
            followResizeLive(windowID: target.windowID)
            startLiveFollowTimer()
        } else if givingUp {
            // AX only describes the first candidate. Give the other members a few frames to
            // report a fast resize through CG without making AX calls for the whole group.
            if !alternateTargets.isEmpty {
                let now = CACurrentMediaTime()
                let deadline = groupSizeRetryDeadline ?? (now + 0.050)
                groupSizeRetryDeadline = deadline
                if now < deadline { return }
            }
            // Not a resize (moving the window or selecting text); mouse up still checks
            mouseDownLocation = nil
        }
    }
    
    private func startLiveFollowTimer() {
        liveFollowTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now() + liveFollowInterval, repeating: liveFollowInterval, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                // After the button is released the mouse-up handler places everything
                guard let self, self.resizeInProgress, let windowID = self.resizeTarget?.windowID,
                      self.isLeftMouseButtonDown() else { return }
                self.followResizeLive(windowID: windowID)
            }
        }
        timer.resume()
        liveFollowTimer = timer
    }

    func checkForResizeAndAdjust() {
        // The final frames are placed below; a tick in between would race with them
        liveFollowTimer?.cancel()
        liveFollowTimer = nil

        guard let slotIndex = resizingSlotIndex,
              let originalSlotFrame = slotFramesOnMouseDown[slotIndex] else {
            debugLog("WindowResizeService"," Mouse up - no tracked resize (slot=\(resizingSlotIndex as Any), frames=\(slotFramesOnMouseDown.count))")
            resetResizeState()
            return
        }
        
        let windows = windowManager.enumerateWindows()
        guard let (target, currentFrame) = resolveTarget(frameOf: { candidate in
            windows.first { $0.windowID == candidate.windowID && $0.ownerPID == candidate.ownerPID }?.frame
        }) else {
            debugLog("WindowResizeService"," Mouse up - window not found")
            resetResizeState()
            return
        }
        
        let windowID = target.windowID
        let originalWindowFrame = target.frame
        let currentWindow = target.with(frame: currentFrame)
        let newSlotFrame: CGRect
        if let element = resizingAXWindow {
            // The element stops answering once the window is closed, e.g. by its close button
            guard let frame = accessibilityService.getWindowFrame(axWindow: element) else {
                debugLog("WindowResizeService"," Mouse up - window closed")
                resetResizeState()
                return
            }
            newSlotFrame = frame
        } else {
            newSlotFrame = accessibilityService.getWindowFrame(currentWindow) ?? currentWindow.frame
        }
        
        // An element matched to the wrong window (Firefox's 16x16 tab drag image after a tab was torn off)
        // reports a size the window doesn't have and would squeeze every slot
        if abs(newSlotFrame.width - currentWindow.frame.width) > 100 || abs(newSlotFrame.height - currentWindow.frame.height) > 100 {
            debugLog("WindowResizeService", "Mouse up - AX frame \(newSlotFrame) doesn't match window \(windowID) at \(currentWindow.frame), ignored")
            accessibilityService.clearAXCache(for: windowID)
            placeSlotWindows(slotFramesOnMouseDown.filter { liveFrames[$0.key] != nil }, except: windowID)
            resetResizeState()
            return
        }

        // No window of a slot reaches past the screen's working area, over the menu bar or the Dock
        if let screenManager, let screenID = resizingScreenID, let screen = screenManager.screen(for: screenID) {
            let workArea = screenManager.convertToCGCoordinates(frame: screenManager.visibleFrame(for: screen), for: screen)
            if !workArea.insetBy(dx: -20, dy: -20).contains(newSlotFrame) {
                debugLog("WindowResizeService"," Mouse up - frame \(newSlotFrame) is outside the screen's working area, ignored")
                placeSlotWindows(slotFramesOnMouseDown.filter { liveFrames[$0.key] != nil }, except: windowID)
                resetResizeState()
                return
            }
        }
        
        // Compare with WINDOW frame on mouse down (not slot frame) to detect actual resize
        let widthChange = abs(newSlotFrame.width - originalWindowFrame.width)
        let heightChange = abs(newSlotFrame.height - originalWindowFrame.height)
        let positionChange = hypot(newSlotFrame.origin.x - originalWindowFrame.origin.x,
                                   newSlotFrame.origin.y - originalWindowFrame.origin.y)
        
        let isResize = sizeChanged(from: originalWindowFrame, to: newSlotFrame)
        let isPureMove = widthChange < minimumSizeChange && heightChange < minimumSizeChange && positionChange > 20
        
        debugLog("WindowResizeService"," Mouse up - slot \(slotIndex): resize=\(isResize), move=\(isPureMove), dW=\(Int(widthChange)), dH=\(Int(heightChange))")
        
        if isResize && !isPureMove {
            logger.info("Slot resize detected for slot \(slotIndex): \(Int(originalSlotFrame.width))x\(Int(originalSlotFrame.height)) -> \(Int(newSlotFrame.width))x\(Int(newSlotFrame.height))")
            
            if !resizeInProgress {
                onResizeStarted?()
            }
            
            // Apply immediately on mouse up - no debounce needed since resize is complete
            // Pass slot frames (original and new) for proper adjacent slot calculation
            applyResizeAdjustment(
                resizedSlotIndex: slotIndex,
                originalSlotFrame: originalSlotFrame,
                newSlotFrame: newSlotFrame,
                windowID: windowID,
                savedSlotSnapshots: slotFramesOnMouseDown
            )
        } else {
            // Dragged back to where it was: slots that followed go back too
            placeSlotWindows(slotFramesOnMouseDown.filter { liveFrames[$0.key] != nil }, except: windowID)
        }
        
        resetResizeState()
    }
    
    // MARK: - Slot-Based Adjacent Adjustment

    /// A border between slots that moves with the resized window. Slots on its near side end at
    /// `position`, slots on its far side start `gap` after it.
    private struct Divider {
        let isVertical: Bool
        let originalPosition: CGFloat
        var position: CGFloat
        /// The space the border had before the drag; layouts can have their own on top of the gap setting
        let gap: CGFloat
        let nearSlots: [Int]
        let farSlots: [Int]

        // An oversized group member must never push the divider past its starting point.
        mutating func limitTravel(toward requested: CGFloat) {
            let start = min(originalPosition, requested)
            let end = max(originalPosition, requested)
            position = min(end, max(start, position))
        }
    }

    /// The widest space between two slots still taken as one border
    nonisolated static let maximumBorderGap: CGFloat = 60

    /// Borders of the resized slot that moved and have slots on both sides.
    /// Every slot on the border moves with it, so the grid stays lined up.
    private func movedDividers(originalSlotFrame original: CGRect, newSlotFrame new: CGRect, slotFrames: [Int: CGRect]) -> [Divider] {
        func minEdge(_ frame: CGRect, _ isVertical: Bool) -> CGFloat { isVertical ? frame.minX : frame.minY }
        func maxEdge(_ frame: CGRect, _ isVertical: Bool) -> CGFloat { isVertical ? frame.maxX : frame.maxY }

        /// The resized slot's edge moved from `from` to `to`; `resizedIsNear` when it's the slot's right (or bottom) edge
        func divider(isVertical: Bool, from: CGFloat, to: CGFloat, resizedIsNear: Bool) -> Divider? {
            // Slots on one border can drift apart (a layout rebuilt for one slot only); taking them all
            // as one border moves them together, which lines the border up again
            let sameSide = slotFrames.filter {
                abs((resizedIsNear ? maxEdge($0.value, isVertical) : minEdge($0.value, isVertical)) - from) < Self.maximumBorderGap
            }
            func space(_ frame: CGRect) -> CGFloat {
                resizedIsNear ? minEdge(frame, isVertical) - from : from - maxEdge(frame, isVertical)
            }
            let otherSide = slotFrames.filter {
                space($0.value) > -Self.maximumBorderGap && space($0.value) < Self.maximumBorderGap
            }
            guard !sameSide.isEmpty, !otherSide.isEmpty else { return nil }
            let gap = otherSide.values.map(space).filter { $0 >= 0 }.min() ?? 0
            let near = resizedIsNear ? sameSide : otherSide
            let far = resizedIsNear ? otherSide : sameSide
            let requested = resizedIsNear ? to : to - gap
            var result = Divider(
                isVertical: isVertical,
                originalPosition: resizedIsNear ? from : from - gap,
                position: requested,
                gap: gap,
                nearSlots: Array(near.keys),
                farSlots: Array(far.keys)
            )
            // Only the slot floor is known before placement. A window that stopped
            // shrinking during an earlier drag may accept a smaller size now.
            for frame in near.values {
                result.position = max(result.position, minEdge(frame, isVertical) + minimumSlotSize)
            }
            for frame in far.values {
                result.position = min(result.position, maxEdge(frame, isVertical) - gap - minimumSlotSize)
            }
            result.limitTravel(toward: requested)
            return result
        }

        var dividers: [Divider?] = []
        if abs(new.maxX - original.maxX) > minimumSizeChange {
            dividers.append(divider(isVertical: true, from: original.maxX, to: new.maxX, resizedIsNear: true))
        }
        if abs(new.minX - original.minX) > minimumSizeChange {
            dividers.append(divider(isVertical: true, from: original.minX, to: new.minX, resizedIsNear: false))
        }
        if abs(new.maxY - original.maxY) > minimumSizeChange {
            dividers.append(divider(isVertical: false, from: original.maxY, to: new.maxY, resizedIsNear: true))
        }
        if abs(new.minY - original.minY) > minimumSizeChange {
            dividers.append(divider(isVertical: false, from: original.minY, to: new.minY, resizedIsNear: false))
        }
        return dividers.compactMap { $0 }
    }

    /// Where the slots go once the dividers moved: the resized slot and every slot that changed
    private func targetFrames(dividers: [Divider], resizedSlotIndex: Int, newSlotFrame: CGRect, slotFrames: [Int: CGRect]) -> [Int: CGRect] {
        var frames = slotFrames
        frames[resizedSlotIndex] = newSlotFrame
        for divider in dividers {
            for index in divider.nearSlots {
                guard var frame = frames[index] else { continue }
                if divider.isVertical {
                    frame.size.width = divider.position - frame.minX
                } else {
                    frame.size.height = divider.position - frame.minY
                }
                frames[index] = frame
            }
            for index in divider.farSlots {
                guard var frame = frames[index] else { continue }
                let start = divider.position + divider.gap
                if divider.isVertical {
                    frame.size.width = frame.maxX - start
                    frame.origin.x = start
                } else {
                    frame.size.height = frame.maxY - start
                    frame.origin.y = start
                }
                frames[index] = frame
            }
        }
        return frames.filter { index, frame in index == resizedSlotIndex || frame != slotFrames[index] }
    }

    /// Moves the front windows of neighbouring slots while the user drags
    private func followResizeLive(windowID: CGWindowID) {
        guard let slotIndex = resizingSlotIndex,
              let original = slotFramesOnMouseDown[slotIndex],
              let current = windowManager.frame(of: windowID) else { return }

        guard current != lastFollowedFrame else { return }
        lastFollowedFrame = current
        let dividers = movedDividers(originalSlotFrame: original, newSlotFrame: current, slotFrames: slotFramesOnMouseDown)
        let targets = targetFrames(dividers: dividers, resizedSlotIndex: slotIndex, newSlotFrame: current, slotFrames: slotFramesOnMouseDown)
        // Slots that followed earlier but no longer move go back to where they were
        for index in Set(targets.keys).union(liveFrames.keys) {
            guard let frame = targets[index] ?? slotFramesOnMouseDown[index] else { continue }
            let previous = liveFrames[index] ?? slotFramesOnMouseDown[index]
            guard previous != frame else { continue }
            liveFrames[index] = frame
            keepHiddenWindowsInside(slot: index, frame: frame, except: windowID)
            // Only the window the user sees follows the border exactly
            if let front = slotWindows[index]?.first, front.windowID != windowID {
                move(front, to: frame, from: previous)
            }
        }
        // The slots take this step together
        mover.flush()
    }

    /// Hidden group windows of a slot that gets smaller would show next to its front window: each app
    /// resizes at its own pace, and a hidden window slower than the front one is seen for a moment.
    /// Nobody sees their size, so they are shrunk well ahead of the border and then left alone until
    /// it gets close again. On mouse up they get the slot's frame.
    private func keepHiddenWindowsInside(slot index: Int, frame: CGRect, except skippedID: CGWindowID) {
        guard let windows = slotWindows[index], windows.count > 1,
              let start = slotFramesOnMouseDown[index] else { return }
        let hidden = hiddenFrames[index] ?? start
        let marginX = min(hiddenWindowMargin, frame.width / 4)
        let marginY = min(hiddenWindowMargin, frame.height / 4)
        var minX = hidden.minX, maxX = hidden.maxX, minY = hidden.minY, maxY = hidden.maxY

        /// `space` is how far the hidden windows are inside the border
        func needsPull(space: CGFloat, borderMovedIn: Bool) -> Bool {
            space < 0 || (borderMovedIn && space < hiddenWindowGuard)
        }
        if needsPull(space: frame.maxX - maxX, borderMovedIn: frame.maxX < start.maxX) { maxX = frame.maxX - marginX }
        if needsPull(space: minX - frame.minX, borderMovedIn: frame.minX > start.minX) { minX = frame.minX + marginX }
        if needsPull(space: frame.maxY - maxY, borderMovedIn: frame.maxY < start.maxY) { maxY = frame.maxY - marginY }
        if needsPull(space: minY - frame.minY, borderMovedIn: frame.minY > start.minY) { minY = frame.minY + marginY }

        let pulled = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        guard pulled != hidden, pulled.width > 0, pulled.height > 0 else { return }
        hiddenFrames[index] = pulled
        for window in windows.dropFirst() where window.windowID != skippedID {
            move(window, to: pulled, from: hidden, first: true)
        }
    }

    /// Live steps supply a frame. Final placement reads the window after queued steps finish.
    /// The move starts with the next `mover.flush()`. `first` puts it before the app's other windows.
    private func move(_ window: WindowInfo, to frame: CGRect, from previous: CGRect? = nil,
                      first: Bool = false, retryingShrink: Bool = false) {
        if TourSandboxWindows.contains(window.windowID) {
            _ = TourSandboxWindows.shared.setCGFrame(frame, for: window.windowID)
            return
        }
        guard let element = axElements[window.windowID] ?? accessibilityService.getAXWindow(for: window) else { return }
        axElements[window.windowID] = element
        mover.move(element, windowID: window.windowID, app: window.ownerPID, to: frame,
                   from: previous, first: first, retryingShrink: retryingShrink)
    }

    /// Moves every window of the given slots, hidden group windows too
    private func placeSlotWindows(_ frames: [Int: CGRect], except skippedID: CGWindowID, visibleWindowIDs: Set<CGWindowID>? = nil) {
        for (index, frame) in frames {
            guard let windows = slotWindows[index] else { continue }
            for window in windows where window.windowID != skippedID && (visibleWindowIDs?.contains(window.windowID) ?? true) {
                move(window, to: frame)
            }
        }
        mover.flush()
    }

    /// An app can acknowledge a write while still reporting its previous frame.
    /// Retry misplaced windows together, including smaller hidden group members.
    private func verifyPlacement(_ targets: [Int: CGRect], except skippedID: CGWindowID,
                                 visibleWindowIDs: Set<CGWindowID>, canAdjust: Bool) -> [CGWindowID: CGSize] {
        func oversized(_ frame: CGRect, for target: CGRect) -> Bool {
            frame.width > target.width + 1 || frame.height > target.height + 1
        }

        var retries: [(window: WindowInfo, target: CGRect, beforeInset: CGRect?)] = []
        for (index, target) in targets {
            for window in slotWindows[index] ?? [] {
                guard window.windowID != skippedID, visibleWindowIDs.contains(window.windowID),
                      let first = accessibilityService.getWindowFrame(window),
                      !AccessibilityService.framesMatch(first, target, tolerance: 1) else { continue }
                let retryShrink = canAdjust && oversized(first, for: target)
                retries.append((window, target, retryShrink ? first : nil))
                move(window, to: target, retryingShrink: retryShrink)
            }
        }
        guard !retries.isEmpty else { return [:] }
        mover.waitUntilDone()
        guard canAdjust else { return [:] }
        // Allow one settle interval for the batch, regardless of the number of neighbours.
        usleep(20_000)

        var refused: [CGWindowID: CGSize] = [:]
        var needsFlush = false
        for (window, target, beforeInset) in retries {
            // If AX stops answering after a refused shrink, check the live bounds
            // before giving the neighbour space the window may still occupy.
            guard let actual = accessibilityService.getWindowFrame(window)
                ?? beforeInset.map({ windowManager.frame(of: window.windowID) ?? $0 }) else { continue }
            if oversized(actual, for: target) {
                // A live drag can stop partway even when the app has no minimum there.
                // Fit the whole group to this measurement for this adjustment only.
                refused[window.windowID] = actual.size
            } else if beforeInset != nil, !AccessibilityService.framesMatch(actual, target, tolerance: 1) {
                // The app accepted the inset but missed the final grow. Restore
                // the requested frame once, without another inset.
                move(window, to: target)
                needsFlush = true
            }
        }
        if needsFlush { mover.waitUntilDone() }
        return refused
    }

    /// Keep every member of a group inside its slot, including the windows behind the front one.
    private func fitDividersToWindows(_ dividers: inout [Divider], targets: [Int: CGRect],
                                      refused: [CGWindowID: CGSize]) -> Bool {
        var moved = false
        for i in dividers.indices {
            let requested = dividers[i].position
            let isVertical = dividers[i].isVertical
            for index in dividers[i].nearSlots {
                guard let target = targets[index] else { continue }
                for window in slotWindows[index] ?? [] {
                    guard let size = refused[window.windowID] else { continue }
                    let end = isVertical ? target.minX + size.width : target.minY + size.height
                    if end > dividers[i].position + 1 {
                        dividers[i].position = end
                    }
                }
            }
            for index in dividers[i].farSlots {
                guard let target = targets[index] else { continue }
                for window in slotWindows[index] ?? [] {
                    guard let size = refused[window.windowID] else { continue }
                    let start = isVertical ? target.maxX - size.width : target.maxY - size.height
                    if start - dividers[i].gap < dividers[i].position - 1 {
                        dividers[i].position = start - dividers[i].gap
                    }
                }
            }
            dividers[i].limitTravel(toward: requested)
            if dividers[i].position != requested { moved = true }
        }
        return moved
    }

    /// Apply resize adjustment using slot frames (not individual window frames)
    @discardableResult
    private func applyResizeAdjustment(
        resizedSlotIndex: Int,
        originalSlotFrame: CGRect,
        newSlotFrame: CGRect,
        windowID: CGWindowID,
        savedSlotSnapshots: [Int: CGRect]
    ) -> Bool {
        guard let layoutManager = layoutManager,
              let screenID = resizingScreenID else { return false }

        var dividers = movedDividers(originalSlotFrame: originalSlotFrame, newSlotFrame: newSlotFrame, slotFrames: savedSlotSnapshots)
        var targets = targetFrames(dividers: dividers, resizedSlotIndex: resizedSlotIndex, newSlotFrame: newSlotFrame, slotFrames: savedSlotSnapshots)
        debugLog("WindowResizeService", " Slot \(resizedSlotIndex) resized: \(dividers.count) borders moved, \(targets.count - 1) neighbouring slots follow")

        let visibleWindowIDs = Set(windowManager.enumerateWindows().map(\.windowID))
        // A shortcut has no live frames. Its first placement can still move a
        // neighbour that drops out of targets when the divider returns to its start.
        let touchedSlots = Set(targets.keys).union(liveFrames.keys)
        func place(canAdjust: Bool) -> [CGWindowID: CGSize] {
            var frames = targets
            for index in touchedSlots where frames[index] == nil {
                frames[index] = savedSlotSnapshots[index]
            }
            // Only reposition the window under the pointer if the divider held it back.
            let skippedID = frames[resizedSlotIndex] == newSlotFrame ? windowID : 0
            placeSlotWindows(frames, except: skippedID, visibleWindowIDs: visibleWindowIDs)
            mover.waitUntilDone()
            // Some apps finish resizing a moment after they answer.
            if canAdjust { usleep(50_000) }
            return verifyPlacement(frames, except: skippedID, visibleWindowIDs: visibleWindowIDs, canAdjust: canAdjust)
        }
        let refused = place(canAdjust: true)
        if fitDividersToWindows(&dividers, targets: targets, refused: refused) {
            targets = targetFrames(dividers: dividers, resizedSlotIndex: resizedSlotIndex, newSlotFrame: newSlotFrame, slotFrames: savedSlotSnapshots)
            debugLog("WindowResizeService", " A window can't get that small, moved the border to fit it")
            _ = place(canAdjust: false)
        }

        guard targets.contains(where: { $0.value != savedSlotSnapshots[$0.key] }) else { return false }
        for (index, frame) in targets {
            layoutManager.updateSlotFrame(index, frame: frame, forScreenID: screenID)
            debugLog("WindowResizeService", " Updated slot \(index): pos=(\(Int(frame.origin.x)),\(Int(frame.origin.y))) size=\(Int(frame.width))x\(Int(frame.height))")
        }

        // Mark layout as manually modified to preserve on Space return
        layoutManager.markAsManuallyModified(forScreenID: screenID)

        onResizeCompleted?(targets, screenID)
        NotificationCenter.default.post(name: .raptoTourDidResizeSlot, object: nil)

        logger.info("Slot-based resize adjustment completed, updated \(targets.count) slots, marked as manually modified")
        return true
    }

    // MARK: - Resizing by Shortcut

    /// The slot's frame after one shortcut step, or nil when the slot has no neighbour on that axis.
    /// A shortcut moves a border the slot shares with another slot: the right (or bottom) one, and
    /// the left (or top) one when nothing is on that side. An edge at the screen's edge stays put,
    /// so a slot never grows past the screen or leaves a hole next to it.
    static func steppedFrame(
        ofSlot index: Int,
        direction: HotkeyManager.ResizeDirection,
        step: CGFloat,
        slotFrames: [Int: CGRect]
    ) -> CGRect? {
        guard let frame = slotFrames[index] else { return nil }
        let isVertical = direction == .shrinkWidth || direction == .growWidth
        let grows = direction == .growWidth || direction == .growHeight
        func minEdge(_ frame: CGRect) -> CGFloat { isVertical ? frame.minX : frame.minY }
        func maxEdge(_ frame: CGRect) -> CGFloat { isVertical ? frame.maxX : frame.maxY }
        // The same test `movedDividers` uses to tell which slots are on a border
        func isBorder(_ space: CGFloat) -> Bool { space > -maximumBorderGap && space < maximumBorderGap }

        let others = slotFrames.filter { $0.key != index }.values
        var result = frame
        if others.contains(where: { isBorder(minEdge($0) - maxEdge(frame)) }) {
            let change = grows ? step : -step
            if isVertical { result.size.width += change } else { result.size.height += change }
        } else if others.contains(where: { isBorder(minEdge(frame) - maxEdge($0)) }) {
            let change = grows ? -step : step
            if isVertical {
                result.origin.x += change
                result.size.width -= change
            } else {
                result.origin.y += change
                result.size.height -= change
            }
        } else {
            return nil
        }
        return result
    }

    /// Resizes a slot one shortcut step; its neighbours follow the way they do when its border is
    /// dragged, with the same gaps and minimum sizes. Returns false when nothing moved: no
    /// neighbour on that axis, a window that can't get smaller, a locked window or a drag under way.
    func resizeSlot(_ slotIndex: Int, direction: HotkeyManager.ResizeDirection, step: CGFloat, onScreen screenID: String) -> Bool {
        // A drag keeps its own snapshot of the slots in the same state
        guard let layoutManager, !resizeInProgress, NSEvent.pressedMouseButtons & 1 == 0 else { return false }
        let screenState = layoutManager.state(forScreenID: screenID)
        guard screenState.isActive, screenState.slots.indices.contains(slotIndex) else { return false }
        let slot = screenState.slots[slotIndex]
        if slot.windows.contains(where: { isWindowLocked?($0.windowID) == true }) {
            debugLog("WindowResizeService", " Shortcut resize - slot \(slotIndex) holds a locked window")
            return false
        }

        resetResizeState()
        defer { resetResizeState() }

        let windows = windowManager.enumerateWindows()
        var snapshots: [Int: CGRect] = [:]
        for (index, slot) in screenState.slots.enumerated() {
            snapshots[index] = slot.frame
            let slotIDs = Set(slot.windows.map(\.windowID))
            slotWindows[index] = windows.filter { slotIDs.contains($0.windowID) }
        }

        guard let newFrame = Self.steppedFrame(ofSlot: slotIndex, direction: direction, step: step, slotFrames: snapshots) else {
            debugLog("WindowResizeService", " Shortcut resize - slot \(slotIndex) has no neighbour that way")
            return false
        }
        // The dividers stop at the smallest size the slots on them can take
        let dividers = movedDividers(originalSlotFrame: slot.frame, newSlotFrame: newFrame, slotFrames: snapshots)
        let targets = targetFrames(dividers: dividers, resizedSlotIndex: slotIndex, newSlotFrame: newFrame, slotFrames: snapshots)
        guard !dividers.isEmpty, targets.contains(where: { $0.value != snapshots[$0.key] }) else {
            debugLog("WindowResizeService", " Shortcut resize - slot \(slotIndex) can't change any further")
            return false
        }

        resizingScreenID = screenID
        ResizeEchoGate.shared.isClosed = true
        // No window is held by the pointer, so every window of the slot is placed: window 0 doesn't exist
        return applyResizeAdjustment(
            resizedSlotIndex: slotIndex,
            originalSlotFrame: slot.frame,
            newSlotFrame: newFrame,
            windowID: 0,
            savedSlotSnapshots: snapshots
        )
    }

    // MARK: - State Reset
    
    /// Desktops (`"\(spaceID)|\(screenID)"`) where a resize was interrupted by `stop()`,
    /// so returning to that specific desktop realigns any half-resized neighbors or shrunk hidden group windows.
    private(set) var desktopsNeedingRealignAfterAbort: Set<String> = []

    static func desktopRealignKey(screenID: String, spaceID: String) -> String {
        "\(spaceID)|\(screenID)"
    }

    func markDesktopNeedsRealignAfterAbort(screenID: String, spaceID: String) {
        desktopsNeedingRealignAfterAbort.insert(Self.desktopRealignKey(screenID: screenID, spaceID: spaceID))
    }

    func needsRealignAfterAbort(forScreenID screenID: String, spaceID: String) -> Bool {
        desktopsNeedingRealignAfterAbort.contains(Self.desktopRealignKey(screenID: screenID, spaceID: spaceID))
    }

    func consumeNeedsRealignAfterAbort(forScreenID screenID: String, spaceID: String) -> Bool {
        desktopsNeedingRealignAfterAbort.remove(Self.desktopRealignKey(screenID: screenID, spaceID: spaceID)) != nil
    }

    private func resetResizeState(cancelQueuedMoves: Bool = false) {
        mouseDownLocation = nil
        groupSizeRetryDeadline = nil
        slotFramesOnMouseDown.removeAll()
        resizeTarget = nil
        alternateTargets.removeAll()
        resizeContext = nil
        resizingSlotIndex = nil
        resizingAXWindow = nil
        resizingScreenID = nil
        resizeInProgress = false
        liveFollowTimer?.cancel()
        liveFollowTimer = nil
        lastFollowedFrame = nil
        slotWindows.removeAll()
        axElements.removeAll()
        liveFrames.removeAll()
        hiddenFrames.removeAll()
        if cancelQueuedMoves {
            mover.cancel()
        } else {
            mover.finish()
        }
        ResizeEchoGate.shared.isClosed = false
    }
}

/// Moves windows off the main thread with one queue per app, so a hung app doesn't hold up the others.
///
/// Windows move in rounds: a round gives every window its latest frame and the next one starts when
/// all apps have answered. Left to themselves a quick app takes sixty steps a second and a slow one
/// ten, and two slots on the same border visibly resize at different speeds; in rounds they take the
/// same steps. An app that doesn't answer in time is left out until it does.
nonisolated final class WindowMover: @unchecked Sendable {
    private struct Job {
        let element: AXUIElement
        let windowID: CGWindowID
        let app: pid_t
        let frame: CGRect
        /// A live step's starting frame. A final step has to measure the window.
        let from: CGRect?
        let first: Bool
        let retryingShrink: Bool
    }

    /// Test seam overriding AX writes in `apply(_:appliedGeneration:cancelGeneration:)` as a single step when set.
    var applyHandler: ((CGWindowID, CGRect) -> Void)?
    var frameHandler: ((CGWindowID) -> CGRect?)?
    /// Optional test seams overriding individual AX position/size writes in `apply(...)` when set.
    var setPositionHandler: ((CGWindowID, CGPoint) -> Void)?
    var setSizeHandler: ((CGWindowID, CGSize) -> Void)?
    /// Test seam overriding AXEnhancedUserInterface disable in `turnOffEnhancedUserInterface(of:cancelGeneration:)` when set.
    /// Return `true` to record that AXEnhancedUserInterface was disabled for `pid`.
    var disableEnhancedHandler: ((pid_t) -> Bool)?
    /// Test seam overriding AXEnhancedUserInterface restore in `finish()` / `cancel()` when set.
    var restoreEnhancedHandler: ((pid_t) -> Void)?

    /// Guards everything below; signalled when an app is done with its windows
    private let state = NSCondition()
    /// The latest frame asked for each window, until a round takes it
    private var waiting: [CGWindowID: Job] = [:]
    private var queues: [pid_t: DispatchQueue] = [:]
    /// Apps still moving their windows
    private var busyApps: Set<pid_t> = []
    /// Apps the running round waits for
    private var roundApps: Set<pid_t> = []
    private var roundRunning = false
    private var round = 0
    /// Frames the windows were last given, to tell what the next frame changes
    private var applied: [CGWindowID: CGRect] = [:]
    /// Goes up with every `finish` or `cancel`, so a move still queued from the drag before doesn't leave its frame in `applied`
    private var appliedGeneration = 0
    /// Goes up only on `cancel()`, aborting queued or in-flight AX writes immediately without disrupting normal `finish()`
    private var cancelGeneration = 0
    /// Apps asked about AXEnhancedUserInterface since the last `finish` or `cancel`
    private var preparedApps: Set<pid_t> = []
    /// Apps it was turned off for
    private var enhancedApps: Set<pid_t> = []

    private let rounds = DispatchQueue(label: "app.rapto.resize.rounds", qos: .userInteractive)

    /// How long a round waits for a slow app before the others go on without it (seconds)
    private let roundTimeout: TimeInterval = 0.08

    private static let enhancedAttribute = "AXEnhancedUserInterface" as CFString

    /// Asks for a window's frame; nothing moves until `flush`
    func move(_ element: AXUIElement, windowID: CGWindowID, app pid: pid_t, to frame: CGRect,
              from: CGRect? = nil, first: Bool = false, retryingShrink: Bool = false) {
        state.lock()
        waiting[windowID] = Job(element: element, windowID: windowID, app: pid, frame: frame,
                                from: from, first: first, retryingShrink: retryingShrink)
        state.unlock()
    }

    /// Starts moving the windows asked for, unless a round is running; then they go with the next one
    func flush() {
        state.lock()
        startRound()
        state.unlock()
    }

    /// Call with `state` locked
    private func startRound() {
        guard !roundRunning else { return }
        let jobs = waiting.values.filter { !busyApps.contains($0.app) }
        guard !jobs.isEmpty else { return }
        for job in jobs {
            waiting[job.windowID] = nil
        }
        roundRunning = true
        round += 1
        let round = round
        let appliedGen = appliedGeneration
        let cancelGen = cancelGeneration
        let byApp = Dictionary(grouping: jobs, by: \.app)
        roundApps = Set(byApp.keys)
        busyApps.formUnion(byApp.keys)

        for (pid, appJobs) in byApp {
            let queue = queues[pid] ?? DispatchQueue(label: "app.rapto.resize.\(pid)", qos: .userInteractive)
            queues[pid] = queue
            let prepare = preparedApps.insert(pid).inserted
            queue.async { [self] in
                if prepare, isCancelGenerationCurrent(cancelGen) {
                    turnOffEnhancedUserInterface(of: pid, cancelGeneration: cancelGen)
                }
                for job in appJobs.sorted(by: { $0.first && !$1.first }) {
                    apply(job, appliedGeneration: appliedGen, cancelGeneration: cancelGen)
                }
                state.lock()
                busyApps.remove(pid)
                roundApps.remove(pid)
                if roundRunning, self.round == round, roundApps.isEmpty {
                    roundRunning = false
                }
                startRound()
                state.broadcast()
                state.unlock()
            }
        }
        rounds.asyncAfter(deadline: .now() + roundTimeout) { [self] in
            state.lock()
            if roundRunning, self.round == round {
                roundRunning = false
                startRound()
            }
            state.unlock()
        }
    }

    private func isCancelGenerationCurrent(_ target: Int) -> Bool {
        state.lock()
        let matches = (self.cancelGeneration == target)
        state.unlock()
        return matches
    }

    /// While it is on (turned on by assistive apps), the app animates every frame change and its
    /// windows trail behind the drag
    private func turnOffEnhancedUserInterface(of pid: pid_t, cancelGeneration: Int) {
        guard isCancelGenerationCurrent(cancelGeneration) else { return }
        if let disableEnhancedHandler {
            if disableEnhancedHandler(pid) {
                state.lock()
                enhancedApps.insert(pid)
                state.unlock()
            }
            return
        }
        guard WindowAccess.canControl(pid: pid), AppResponsiveness.isResponding(pid) else { return }
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, Self.enhancedAttribute, &value) == .success,
              (value as? Bool) == true else { return }
        // Re-check immediately before mutating AX state in case `cancel()` arrived while reading the attribute.
        guard isCancelGenerationCurrent(cancelGeneration) else { return }
        AXUIElementSetAttributeValue(app, Self.enhancedAttribute, kCFBooleanFalse)
        state.lock()
        enhancedApps.insert(pid)
        state.unlock()
    }

    private func apply(_ job: Job, appliedGeneration: Int, cancelGeneration: Int) {
        state.lock()
        guard cancelGeneration == self.cancelGeneration else {
            state.unlock()
            return
        }
        let liveFrame = job.from.map { applied[job.windowID] ?? $0 }
        state.unlock()

        if let applyHandler {
            applyHandler(job.windowID, job.frame)
        } else {
            guard WindowAccess.canControl(pid: job.app) else { return }
            // The drag owns the app's animation setting until finish/cancel. Don't
            // toggle it per frame, and keep checking for Pause before every write.
            func setPosition(_ origin: CGPoint) {
                guard isCancelGenerationCurrent(cancelGeneration) else { return }
                if let setPositionHandler {
                    setPositionHandler(job.windowID, origin)
                } else {
                    WindowFrameWriter.setPosition(origin, of: job.element)
                }
            }
            func setSize(_ size: CGSize) {
                guard isCancelGenerationCurrent(cancelGeneration) else { return }
                if let setSizeHandler {
                    setSizeHandler(job.windowID, size)
                } else {
                    WindowFrameWriter.setSize(size, of: job.element)
                }
            }

            // MARK: - Workaround: Resizing at a display edge
            // Cause: Moving a wide window across the edge can make macOS silently ignore the shrink.
            // Context: Measure final moves on the app's queue, after any live writes. A requested
            // frame in 'applied' might never have reached the window. Keep live steps free of reads.
            let current: CGRect?
            if let liveFrame {
                current = liveFrame
            } else if let frameHandler {
                current = frameHandler(job.windowID)
            } else {
                current = WindowFrameWriter.frame(of: job.element)
            }
            if current == nil {
                // Without a measurement, allow a shrink before moving and a grow afterwards.
                setSize(job.frame.size)
            }
            WindowFrameWriter.apply(from: current, to: job.frame,
                                    threshold: job.retryingShrink ? 1 : .leastNonzeroMagnitude,
                                    retryingShrink: job.retryingShrink, position: setPosition, size: setSize)
        }

        state.lock()
        if appliedGeneration == self.appliedGeneration && cancelGeneration == self.cancelGeneration {
            applied[job.windowID] = job.frame
        }
        state.unlock()
    }

    /// Ends a normal drag: turns AXEnhancedUserInterface back on once the final moves asked for are done
    func finish() {
        state.lock()
        appliedGeneration += 1
        applied.removeAll()
        let apps = preparedApps
        preparedApps.removeAll()
        state.unlock()
        guard !apps.isEmpty else { return }

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            waitUntilDone()
            state.lock()
            let enhanced = enhancedApps.intersection(apps)
            enhancedApps.subtract(apps)
            state.unlock()
            restoreEnhancedUserInterface(for: enhanced)
        }
    }

    /// Immediately aborts all queued neighbor moves (e.g. when Rapto pauses mid-resize) without
    /// starting further rounds, while still restoring AXEnhancedUserInterface once in-flight work finishes.
    func cancel() {
        state.lock()
        appliedGeneration += 1
        cancelGeneration += 1
        waiting.removeAll()
        applied.removeAll()
        roundRunning = false
        roundApps.removeAll()
        round += 1
        let apps = preparedApps
        preparedApps.removeAll()
        state.broadcast()
        state.unlock()
        guard !apps.isEmpty else { return }

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            waitUntilBusyAppsIdle()
            state.lock()
            let enhanced = enhancedApps.intersection(apps)
            enhancedApps.subtract(apps)
            state.unlock()
            restoreEnhancedUserInterface(for: enhanced)
        }
    }

    private func restoreEnhancedUserInterface(for pids: Set<pid_t>) {
        for pid in pids {
            if let restoreEnhancedHandler {
                restoreEnhancedHandler(pid)
            } else if WindowAccess.canControl(pid: pid) {
                AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), Self.enhancedAttribute, kCFBooleanTrue)
            }
        }
    }

    /// Blocks until every window got its latest frame, or an app has not answered for two seconds
    func waitUntilDone() {
        let deadline = Date().addingTimeInterval(2)
        state.lock()
        startRound()
        while !(waiting.isEmpty && busyApps.isEmpty) {
            if !state.wait(until: deadline) { break }
        }
        state.unlock()
    }

    /// Waits for already-running per-app work to drain without starting any new rounds.
    private func waitUntilBusyAppsIdle() {
        let deadline = Date().addingTimeInterval(2)
        state.lock()
        while !busyApps.isEmpty {
            if !state.wait(until: deadline) { break }
        }
        state.unlock()
    }
}

/// Closed while neighbours follow a resize. Every window Rapto moves answers with a moved and a resized
/// notification, some ninety a second; the AX observer drops them before they reach the main actor.
final class ResizeEchoGate: @unchecked Sendable {
    static let shared = ResizeEchoGate()

    private let lock = NSLock()
    private var closed = false

    var isClosed: Bool {
        get { lock.withLock { closed } }
        set { lock.withLock { closed = newValue } }
    }
}
