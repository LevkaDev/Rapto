//
//  WindowSwapService.swift
//  Rapto
//
//  Service for swapping window positions when dragging one window onto another.
//  Works in Auto-tiling and Manual modes (not in Drag-snap mode).
//

import Foundation
import AppKit
import Combine
import QuartzCore
import os.log

private let logger = Logger(subsystem: "app.rapto.mac", category: "WindowSwapService")

@MainActor
class WindowSwapService: ObservableObject {
    
    // MARK: - Properties
    
    @Published private(set) var isActive: Bool = false
    
    /// When true, mouse events are ignored (e.g., during overlay mode)
    var suppressMouseEvents: Bool = false {
        didSet { if suppressMouseEvents { cancelPendingMove() } }
    }

    private var pendingMoveTask: Task<Void, Never>?
    private(set) var pendingMoveWindowID: CGWindowID?
    private var pendingMoveScreenIDs: Set<String> = []
    var canRetryMove: ((Set<String>, Set<CGWindowID>) -> Bool)?

    func hasPendingMove(forScreenID screenID: String) -> Bool {
        pendingMoveScreenIDs.contains(screenID)
    }

    func cancelPendingMove(forScreenID screenID: String? = nil) {
        if let screenID, !pendingMoveScreenIDs.contains(screenID) { return }
        pendingMoveTask?.cancel()
        pendingMoveTask = nil
        pendingMoveWindowID = nil
        pendingMoveScreenIDs.removeAll()
    }
    
    /// The window currently under the cursor (potential swap target)
    @Published private(set) var targetWindow: WindowInfo?
    
    @Published private(set) var isSwapPending: Bool = false
    
    @Published private(set) var isMovePending: Bool = false
    
    private var targetEmptySlotIndex: Int?
    
    private var targetEmptySlotFrame: CGRect?
    
    private var targetEmptySlotScreenID: String?
    
    /// Cached AXUIElement for the target window (obtained when target is detected)
    /// Critical for same-app swaps where position-based lookup would fail
    private var targetWindowAXElement: AXUIElement?
    
    // MARK: - Dependencies
    
    private let accessibilityService: AccessibilityService
    private let windowManager: WindowManager
    
    // MARK: - Event Monitors
    
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    
    // MARK: - Drag State
    
    private var draggedWindow: WindowInfo?
    
    /// Cached AXUIElement for the dragged window (obtained at drag start before position changes)
    /// This is critical because position-based matching fails once the window is moved
    private var draggedWindowAXElement: AXUIElement?
    
    private var draggedWindowOriginalFrame: CGRect?
    
    private var targetCandidates: [WindowInfo]?
    
    private var dragStartPosition: CGPoint?
    
    private var isDragging: Bool = false
    
    /// The current drag doesn't move a window, so stop checking until mouse up
    private var isNotWindowDrag = false
    
    // MARK: - Configuration
    
    /// Minimum drag distance before checking for swap
    private let minimumDragDistance: CGFloat = 20
    
    /// Whether Control key must be held for swap to activate
    var requiresModifierKey: Bool = true
    
    var moveRequiresShift: Bool = true

    /// Whether in-action hint labels are drawn inside the preview highlight
    var showsHints: Bool = true

    /// Whether window grouping is enabled (controls the "Groups with …" detail phrase)
    var isGroupingEnabled: Bool = true
    
    /// Callback when a swap is about to be performed (to disable snap-back)
    var onSwapStarting: ((CGWindowID) -> Void)?

    /// Called with `true` right before a batch swap starts and `false` once it completes.
    var onLayoutTransition: ((Bool) -> Void)?
    
    /// Callback when a swap is performed (window1ID, window2ID)
    var onSwapPerformed: ((CGWindowID, CGWindowID) -> Void)?
    
    /// Callback when a move is performed (movedWindowID, targetSlotWindowID)
    var onMovePerformed: ((CGWindowID, CGWindowID) -> Void)?
    
    /// Callback when a move to empty slot is performed (movedWindowID, targetSlotIndex, screenID)
    var onMoveToEmptySlot: ((CGWindowID, Int, String) -> Void)?

    /// A locked window is neither dragged into another slot nor a drop target
    var isWindowLocked: ((CGWindowID) -> Bool)?

    /// Drops on this window's screen always swap. Auto Tiling keeps one window per slot,
    /// so a move would leave a slot empty. Drops on another screen follow the modifier settings.
    var swapsOnly: ((WindowInfo) -> Bool)?

    /// Windows of another Auto Tiling screen are no target for a move: the dragged window joins that screen.
    /// A swap still swaps with them
    var joinsScreenOf: ((_ dragged: WindowInfo, _ target: WindowInfo) -> Bool)?

    /// Frame of the slot that holds this window, when swaps should land exactly on slots
    var slotFrame: ((CGWindowID) -> CGRect?)?
    private var dragSwapsOnly = false
    
    private weak var layoutManager: WindowLayoutManager?
    private weak var screenManager: ScreenManager?
    
    private var swapPreviewWindow: SwapPreviewWindow?
    
    // MARK: - Initialization
    
    init(accessibilityService: AccessibilityService, windowManager: WindowManager) {
        self.accessibilityService = accessibilityService
        self.windowManager = windowManager
    }
    
    func setLayoutManager(_ manager: WindowLayoutManager) {
        self.layoutManager = manager
    }
    
    /// Set the screen manager reference (needed for empty slot detection)
    func setScreenManager(_ manager: ScreenManager) {
        self.screenManager = manager
    }
    
    // MARK: - Public Methods
    
    func start() {
        guard !isActive else {
            logger.debug("WindowSwapService already active")
            return
        }
        
        logger.info("Starting WindowSwapService")
        
        setupEventMonitors()
        isActive = true
    }
    
    func stop() {
        cancelPendingMove()
        guard isActive else { return }
        
        logger.info("Stopping WindowSwapService")
        
        removeEventMonitors()
        hidePreview()
        resetState()
        isActive = false
    }
    
    // MARK: - Event Monitor Setup
    
    private func setupEventMonitors() {
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .flagsChanged]
        ) { [weak self] event in
            Task { @MainActor in
                self?.handleMouseEvent(event)
            }
        }
        
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .flagsChanged]
        ) { [weak self] event in
            Task { @MainActor in
                self?.handleMouseEvent(event)
            }
            return event
        }
        
        logger.debug("Event monitors set up")
    }
    
    private func removeEventMonitors() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
        
        logger.debug("Event monitors removed")
    }
    
    // MARK: - Mouse Event Handling
    
    private func handleMouseEvent(_ event: NSEvent) {
        guard isActive else { return }
        if event.type == .leftMouseDown { cancelPendingMove() }
        // Skip event handling when overlay is visible (to prevent accidental window dragging)
        if suppressMouseEvents { return }
        // The Desktops Bar is moving a window with the mouse; this is not the user's drag
        if SpaceBarController.isDrivingMouse { return }
        
        switch event.type {
        case .leftMouseDown:
            handleMouseDown(event)
        case .leftMouseDragged:
            handleMouseDragged(event)
        case .leftMouseUp:
            handleMouseUp(event)
        case .flagsChanged:
            if isDragging {
                checkForSwapTarget(at: NSEvent.mouseLocation)
            }
        default:
            break
        }
    }
    
    private func handleMouseDown(_ event: NSEvent) {
        dragStartPosition = NSEvent.mouseLocation
        isNotWindowDrag = false
        
        identifyDraggedWindow()
        if let dragged = draggedWindow, isWindowLocked?(dragged.windowID) == true {
            debugLog("WindowSwapService", "'\(dragged.title)' is locked, no swap or move")
            draggedWindow = nil
            draggedWindowAXElement = nil
        }
    }
    
    private func handleMouseDragged(_ event: NSEvent) {
        guard let startPos = dragStartPosition,
              let dragged = draggedWindow else { 
            return 
        }
        
        let currentPos = NSEvent.mouseLocation
        let dragDistance = hypot(currentPos.x - startPos.x, currentPos.y - startPos.y)
        
        if dragDistance > minimumDragDistance && !isDragging && !isNotWindowDrag {
            if isWindowBeingDragged() {
                isDragging = true
                draggedWindowOriginalFrame = dragged.frame
                dragSwapsOnly = swapsOnly?(dragged) == true
                debugLog("WindowSwapService", "✅ Window drag detected for swap: '\(dragged.title)', swapsOnly=\(dragSwapsOnly)")
            } else if WindowManager.pointerMovedPastGiveUpDistance(from: startPos) {
                isNotWindowDrag = true
            }
        }
        
        if isDragging {
            checkForSwapTarget(at: currentPos)
        }
    }
    
    private func handleMouseUp(_ event: NSEvent) {
        guard isDragging,
              let dragged = draggedWindow,
              let originalFrame = draggedWindowOriginalFrame else {
            hidePreview()
            resetState()
            return
        }
        
        if isMovePending,
           let emptySlotIndex = targetEmptySlotIndex,
           let emptySlotFrame = targetEmptySlotFrame,
           let screenID = targetEmptySlotScreenID {
            logger.info("Move to empty slot: window \(dragged.windowID) to slot \(emptySlotIndex)")
            performMoveToEmptySlot(dragged: dragged, slotIndex: emptySlotIndex, slotFrame: emptySlotFrame, screenID: screenID)
            if moveRequiresShift && NSEvent.modifierFlags.contains(.shift) {
                HintKeyStore.recordCompletedUse(of: .moveKey)
            }
            hidePreview()
            resetState()
            return
        }
        
        guard let target = targetWindow else {
            hidePreview()
            resetState()
            return
        }
        
        if isMovePending {
            logger.info("Move operation: window \(dragged.windowID) to slot of window \(target.windowID)")
            performMove(dragged: dragged, target: target)
            if moveRequiresShift && NSEvent.modifierFlags.contains(.shift) {
                HintKeyStore.recordCompletedUse(of: .moveKey)
            }
        } else if isSwapPending {
            logger.info("Swap operation: window \(dragged.windowID) with window \(target.windowID)")
            performSwap(dragged: dragged, target: target, draggedOriginalFrame: originalFrame)
            let onDragStartScreen = dragStartPosition.map { start in
                NSScreen.screens.first { $0.frame.contains(start) } == NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            } ?? true
            if !(dragSwapsOnly && onDragStartScreen) && requiresModifierKey && NSEvent.modifierFlags.contains(.control) {
                HintKeyStore.recordCompletedUse(of: .swapKey)
            }
        }
        
        hidePreview()
        resetState()
    }
    
    // MARK: - Window Detection
    
    private func identifyDraggedWindow() {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              let mousePos = dragStartPosition else {
            return
        }
        
        let windows = windowManager.enumerateWindows()
        
        // Find the window under the cursor at mouse down position
        // This correctly identifies which window in a group is being dragged
        let screenHeight = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 0
        
        for window in windows {
            guard window.ownerPID == frontApp.processIdentifier else { continue }
            
            let windowFrameAppKit = CGRect(
                x: window.frame.origin.x,
                y: screenHeight - window.frame.origin.y - window.frame.height,
                width: window.frame.width,
                height: window.frame.height
            )
            
            if windowFrameAppKit.contains(mousePos) {
                draggedWindow = window
                draggedWindowOriginalFrame = window.frame
                // Cache AXUIElement NOW while window is still at original position
                // This prevents position-based matching failures during drag
                draggedWindowAXElement = accessibilityService.getAXWindow(for: window)
                debugLog("WindowSwapService", "Identified dragged window: '\(window.title)' (windowID=\(window.windowID)) at \(mousePos), AXElement cached: \(draggedWindowAXElement != nil)")
                return
            }
        }
        
        draggedWindow = windows.first { $0.ownerPID == frontApp.processIdentifier }
        if let window = draggedWindow {
            draggedWindowOriginalFrame = window.frame
            draggedWindowAXElement = accessibilityService.getAXWindow(for: window)
            debugLog("WindowSwapService", "Fallback: using first window '\(window.title)' (windowID=\(window.windowID)), AXElement cached: \(draggedWindowAXElement != nil)")
        }
    }
    
    private func isWindowBeingDragged() -> Bool {
        guard let originalWindow = draggedWindow else { 
            debugLog("WindowSwapService", "isWindowBeingDragged: no originalWindow")
            return false 
        }
        
        guard let layoutManager = layoutManager else {
            debugLog("WindowSwapService", "isWindowBeingDragged: no layoutManager")
            return false
        }
        
        let isManaged = layoutManager.screenStates.values.contains { screenState in
            screenState.slots.contains { slot in
                slot.windows.contains { $0.windowID == originalWindow.windowID }
            }
        }
        
        guard isManaged else {
            return false
        }
        
        // Now check if the window actually moved (CGWindow position changed)
        // Runs on every drag event until the window moves or the pointer passes the give-up distance
        guard let currentFrame = windowManager.frame(of: originalWindow.windowID) else {
            debugLog("WindowSwapService", "isWindowBeingDragged: window not found")
            return false
        }
        let currentWindow = originalWindow.with(frame: currentFrame)
        
        let positionChanged = currentWindow.frame.origin != originalWindow.frame.origin
        let sizeChanged = currentWindow.frame.size != originalWindow.frame.size

        // If size changed, it's a resize operation, not a drag
        if sizeChanged {
            return false
        }
        
        if positionChanged {
            draggedWindow = currentWindow
            return true
        }
        
        // FALLBACK: Use AX position for faster/more reliable movement detection
        if let axElement = draggedWindowAXElement {
            var positionRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axElement, kAXPositionAttribute as CFString, &positionRef) == .success,
               let posValue = positionRef {
                var axPosition = CGPoint.zero
                if AXValueGetValue(posValue as! AXValue, .cgPoint, &axPosition) {
                    let baseOrigin = draggedWindowOriginalFrame?.origin ?? originalWindow.frame.origin
                    let positionDeltaX = abs(axPosition.x - baseOrigin.x)
                    let positionDeltaY = abs(axPosition.y - baseOrigin.y)
                    let positionThreshold: CGFloat = 5
                    
                    if positionDeltaX > positionThreshold || positionDeltaY > positionThreshold {
                        debugLog("WindowSwapService", "isWindowBeingDragged: AX position changed (\(positionDeltaX), \(positionDeltaY))")
                        return true
                    }
                }
            }
        }
        
        return false
    }
    
    // MARK: - Swap Target Detection
    
    private func checkForSwapTarget(at mousePosition: CGPoint) {
        guard let dragged = draggedWindow else {
            targetWindow = nil
            isSwapPending = false
            isMovePending = false
            hidePreview()
            return
        }
        
        let onDragStartScreen = dragStartPosition.map { start in
            NSScreen.screens.first { $0.frame.contains(start) } == NSScreen.screens.first { $0.frame.contains(mousePosition) }
        } ?? true

        // Check if this is actually a resize operation, not a drag
        // If the window size has changed since drag started, cancel the swap/move detection.
        // On another screen macOS itself shrinks a window that doesn't fit, so that is still a drag
        if onDragStartScreen, let originalFrame = draggedWindowOriginalFrame {
            if let currentFrame = windowManager.frame(of: dragged.windowID) {
                let sizeChanged = currentFrame.size != originalFrame.size
                if sizeChanged {
                    debugLog("WindowSwapService", "checkForSwapTarget: size changed (resize detected), cancelling swap/move")
                    targetWindow = nil
                    isSwapPending = false
                    isMovePending = false
                    targetEmptySlotIndex = nil
                    targetEmptySlotFrame = nil
                    targetEmptySlotScreenID = nil
                    hidePreview()
                    isDragging = false
                    return
                }
            }
        }
        
        let controlPressed = NSEvent.modifierFlags.contains(.control)
        let shiftPressed = NSEvent.modifierFlags.contains(.shift)
        
        // At least one of requiresModifierKey or moveRequiresShift is always true (enforced by AppState)
        var swapActive = false
        var moveActive = false
        
        if requiresModifierKey && moveRequiresShift {
            swapActive = controlPressed
            moveActive = shiftPressed && !controlPressed
        } else if requiresModifierKey && !moveRequiresShift {
            swapActive = controlPressed
            moveActive = !controlPressed
        } else if !requiresModifierKey && moveRequiresShift {
            swapActive = !shiftPressed
            moveActive = shiftPressed
        }
        if dragSwapsOnly && moveActive && onDragStartScreen {
            swapActive = true
            moveActive = false
        }

        if !swapActive && !moveActive {
            if targetWindow != nil || targetEmptySlotIndex != nil {
                targetWindow = nil
                targetWindowAXElement = nil
                targetEmptySlotIndex = nil
                targetEmptySlotFrame = nil
                targetEmptySlotScreenID = nil
                isSwapPending = false
                isMovePending = false
                hidePreview()
            }
            return
        }
        
        // Other windows stay put during a drag, so list them once per drag
        let windows = targetCandidates ?? windowManager.enumerateWindows().filter { isWindowLocked?($0.windowID) != true }
        targetCandidates = windows
        
        // Find window under cursor (excluding the dragged window and same-slot windows)
        // Mouse position is in AppKit coordinates (bottom-left origin)
        // Window frames from CGWindowList are in CG coordinates (top-left origin)
        // Use PRIMARY screen height for coordinate conversion (CG coords are relative to primary)
        let screenHeight = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 0
        
        var foundTarget: WindowInfo? = nil
        
        for window in windows {
            guard window.windowID != dragged.windowID else { continue }
            
            if layoutManager?.areInSameSlot(dragged.windowID, window.windowID) == true {
                continue
            }
            
            let windowFrameAppKit = CGRect(
                x: window.frame.origin.x,
                y: screenHeight - window.frame.origin.y - window.frame.height,
                width: window.frame.width,
                height: window.frame.height
            )
            
            if windowFrameAppKit.contains(mousePosition) {
                if swapActive || joinsScreenOf?(dragged, window) != true {
                    foundTarget = window
                }
                break
            }
        }
        
        let operationChanged = (moveActive && isSwapPending) || (swapActive && isMovePending)
        if foundTarget?.windowID != targetWindow?.windowID || operationChanged {
            targetWindow = foundTarget
            isSwapPending = swapActive && foundTarget != nil
            isMovePending = moveActive && foundTarget != nil
            
            // Cache AXUIElement for target window NOW while it's still at its original position
            // This is essential for same-app swaps (e.g., two Cursor windows) where:
            // 1. _AXWindowID is not available (Electron apps)
            // 2. Window titles may be empty
            // 3. Position-based matching would fail after dragged window moves
            if let target = foundTarget {
                targetWindowAXElement = accessibilityService.getAXWindow(for: target)
                if targetWindowAXElement != nil {
                    debugLog("WindowSwapService", "Cached AXElement for target window '\(target.title)' (windowID=\(target.windowID))")
                } else {
                    debugLog("WindowSwapService", "⚠️ Failed to cache AXElement for target window '\(target.title)'")
                }
            } else {
                targetWindowAXElement = nil
            }
            
            if foundTarget != nil {
                targetEmptySlotIndex = nil
                targetEmptySlotFrame = nil
                targetEmptySlotScreenID = nil
            }
            
            if let target = foundTarget {
                let isSwapOnlyTarget = dragSwapsOnly && onDragStartScreen
                let sameApp = target.ownerPID == dragged.ownerPID ||
                    (target.bundleIdentifier != nil && target.bundleIdentifier == dragged.bundleIdentifier)
                let hint = DragHint.swapOrMove(
                    showsHints: showsHints,
                    target: isSwapOnlyTarget
                        ? .swapOnlyWindow
                        : .window(ownerName: target.ownerName, sameApp: sameApp),
                    requiresControlForSwap: requiresModifierKey,
                    moveRequiresShift: moveRequiresShift,
                    controlPressed: controlPressed,
                    shiftPressed: shiftPressed,
                    isGroupingEnabled: isGroupingEnabled,
                    learnedKeys: HintKeyStore.learnedKeys()
                )
                showPreview(for: target, isMove: moveActive, hint: hint)
            } else {
                hidePreview()
            }
        }
        
        if foundTarget == nil && moveActive {
            checkForEmptySlotTarget(at: mousePosition, dragged: dragged)
        } else if foundTarget != nil || !moveActive {
            if targetEmptySlotIndex != nil {
                targetEmptySlotIndex = nil
                targetEmptySlotFrame = nil
                targetEmptySlotScreenID = nil
                hidePreview()
            }
        }
    }
    
    // MARK: - Empty Slot Detection
    
    private func checkForEmptySlotTarget(at mousePosition: CGPoint, dragged: WindowInfo) {
        guard let layoutManager = layoutManager,
              screenManager != nil else {
            return
        }
        
        guard let mouseScreen = NSScreen.screens.first(where: { $0.frame.contains(mousePosition) }) else {
            return
        }
        
        let screenID = ScreenIdentifier.identifier(for: mouseScreen)
        let screenState = layoutManager.state(forScreenID: screenID)
        
        guard screenState.isActive else {
            if targetEmptySlotIndex != nil {
                targetEmptySlotIndex = nil
                targetEmptySlotFrame = nil
                targetEmptySlotScreenID = nil
                hidePreview()
            }
            return
        }
        
        let draggedSlotIndex = screenState.slotIndex(for: dragged.windowID)
        
        let screenHeight = NSScreen.screens.first?.frame.height ?? mouseScreen.frame.height
        
        var foundEmptySlotIndex: Int? = nil
        var foundEmptySlotFrame: CGRect? = nil
        
        for (index, slot) in screenState.slots.enumerated() {
            guard slot.isEmpty else { continue }
            
            if let draggedSlot = draggedSlotIndex, draggedSlot == index {
                continue
            }
            
            let slotFrameAppKit = CGRect(
                x: slot.frame.origin.x,
                y: screenHeight - slot.frame.origin.y - slot.frame.height,
                width: slot.frame.width,
                height: slot.frame.height
            )
            
            if slotFrameAppKit.contains(mousePosition) {
                foundEmptySlotIndex = index
                foundEmptySlotFrame = slotFrameAppKit
                break
            }
        }
        
        if foundEmptySlotIndex != targetEmptySlotIndex {
            targetEmptySlotIndex = foundEmptySlotIndex
            targetEmptySlotFrame = foundEmptySlotFrame
            targetEmptySlotScreenID = foundEmptySlotIndex != nil ? screenID : nil
            
            if let frame = foundEmptySlotFrame {
                let hint = DragHint.swapOrMove(
                    showsHints: showsHints,
                    target: .emptySlot,
                    requiresControlForSwap: requiresModifierKey,
                    moveRequiresShift: moveRequiresShift,
                    controlPressed: NSEvent.modifierFlags.contains(.control),
                    shiftPressed: NSEvent.modifierFlags.contains(.shift),
                    isGroupingEnabled: isGroupingEnabled,
                    learnedKeys: HintKeyStore.learnedKeys()
                )
                showPreviewForFrame(frame, isMove: true, hint: hint)
                isMovePending = true
                debugLog("WindowSwapService", "Found empty slot \(foundEmptySlotIndex ?? -1) at \(mousePosition)")
            } else {
                hidePreview()
                // Don't set isMovePending to false here - it might be set for a window target
            }
        }
    }
    
    // MARK: - Swap Execution
    
    func performSwap(dragged: WindowInfo, target: WindowInfo, draggedOriginalFrame: CGRect) {
        logger.info("Swapping window \(dragged.windowID) with window \(target.windowID)")

        onSwapStarting?(dragged.windowID)

        let sourceSlot = slotFrame?(dragged.windowID)
        let targetSlot = slotFrame?(target.windowID)
        let swapped = accessibilityService.swapWindowFrames(
            source: dragged, target: target,
            sourceFrame: sourceSlot ?? draggedOriginalFrame, targetFrame: targetSlot ?? target.frame,
            sourceAX: draggedWindowAXElement, targetAX: targetWindowAXElement,
            sourceWasDragged: true, recoverUnresponsiveTarget: sourceSlot != nil && targetSlot != nil,
            transition: onLayoutTransition
        )
        guard swapped else {
            logger.warning("Swap cancelled for windows \(dragged.windowID) and \(target.windowID)")
            return
        }
        logger.info("Successfully swapped windows")
        onSwapPerformed?(dragged.windowID, target.windowID)
    }

    /// Where a window dropped on another window goes, or nil when the drop is not a move.
    /// On a screen that keeps windows in slots it is the target's slot, not the target window's
    /// own frame: a window that does not fit its slot (an app that refuses the size) sits
    /// elsewhere, and the dragged window would follow it out of the layout. A target outside
    /// every slot is no place for a window that has one. Without slots it is the target's frame.
    static func moveTargetFrame(draggedSlot: CGRect?, targetSlot: CGRect?, targetWindowFrame: CGRect) -> CGRect? {
        if let targetSlot { return targetSlot }
        return draggedSlot == nil ? targetWindowFrame : nil
    }

    private func performMove(dragged: WindowInfo, target: WindowInfo) {
        logger.info("Moving window \(dragged.windowID) to slot of window \(target.windowID)")
        
        guard let targetFrame = Self.moveTargetFrame(
            draggedSlot: slotFrame?(dragged.windowID),
            targetSlot: slotFrame?(target.windowID),
            targetWindowFrame: target.frame
        ) else {
            // Snap-back returns the dragged window to its slot
            debugLog("WindowSwapService", "Move skipped: '\(target.title)' is not in a slot")
            return
        }
        
        placeDroppedWindow(dragged, at: targetFrame, destination: .occupied(target.windowID))
    }

    private func performMoveToEmptySlot(dragged: WindowInfo, slotIndex: Int, slotFrame: CGRect, screenID: String) {
        guard let screenManager else { return }
        let frame = screenManager.convertToCGCoordinates(frame: slotFrame, for: screenManager.screen(for: screenID))
        placeDroppedWindow(dragged, at: frame, destination: .empty(screenID, slotIndex))
    }

    enum MoveDestination {
        case occupied(CGWindowID)
        case empty(String, Int)
    }

    private struct DropSlot: Equatable {
        let screenID: String
        let spaceID: String?
        let layoutID: UUID
        let slotID: UUID
        let frame: CGRect
    }

    private func dropSlot(_ destination: MoveDestination) -> DropSlot? {
        guard let layoutManager else { return nil }
        let screenID: String
        let index: Int
        switch destination {
        case .occupied(let id):
            guard let location = layoutManager.findWindowAcrossScreens(id) else { return nil }
            (screenID, index) = (location.screenID, location.slotIndex)
        case .empty(let screen, let slot):
            (screenID, index) = (screen, slot)
        }
        let state = layoutManager.state(forScreenID: screenID)
        guard let layout = state.template, let slot = state.slot(at: index) else { return nil }
        if case .empty = destination, !slot.isEmpty { return nil }
        return DropSlot(screenID: screenID, spaceID: state.spaceID, layoutID: layout.id, slotID: slot.id, frame: slot.frame)
    }

    private func recordMove(_ id: CGWindowID, to destination: MoveDestination) {
        switch destination {
        case .occupied(let other): onMovePerformed?(id, other)
        case .empty(let screen, let index): onMoveToEmptySlot?(id, index, screen)
        }
    }

    private func placeDroppedWindow(_ window: WindowInfo, at frame: CGRect, destination: MoveDestination) {
        let id = window.windowID
        onSwapStarting?(id)
        // The drag changed the coordinates used to look up some windows. Keep the original
        // AX element for the write, but always check the exact window number on screen.
        accessibilityService.applySlotDrop(window, frame: frame, cached: draggedWindowAXElement)
        let expected = accessibilityService.expectedFrame(frame, windowID: id)
        if let actual = windowManager.existingWindowBounds(id), Self.matchesDrop(actual, target: frame, expected: expected) {
            debugLog("WindowSwapService", "Drop verified windowID=\(id) actual=\(actual) target=\(frame)")
            recordMove(id, to: destination)
            return
        }

        guard let source = dropSlot(.occupied(id)), let target = dropSlot(destination),
              AccessibilityService.framesMatch(target.frame, frame) else {
            debugLog("WindowSwapService", "Drop unverified outside a managed layout windowID=\(id)")
            return
        }
        var ids: Set<CGWindowID> = [id]
        if case .occupied(let other) = destination { ids.insert(other) }
        let screens: Set<String> = [source.screenID, target.screenID]
        debugLog("WindowSwapService", "Drop pending windowID=\(id) target=\(frame)")
        cancelPendingMove()
        pendingMoveWindowID = id
        pendingMoveScreenIDs = screens
        pendingMoveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.pendingMoveTask = nil
                    self.pendingMoveWindowID = nil
                    self.pendingMoveScreenIDs.removeAll()
                }
            }
            await self.finishDrop(
                windowID: id, destination: destination, target: frame, original: source.frame,
                currentWindow: {
                    guard self.isActive, !self.suppressMouseEvents, !SpaceBarController.isDrivingMouse,
                          NSEvent.pressedMouseButtons == 0,
                          self.canRetryMove?(screens, ids) == true, !Task.isCancelled,
                          self.dropSlot(.occupied(id)) == source, self.dropSlot(destination) == target else { return nil }
                    let visible = self.windowManager.enumerateWindows()
                    guard ids.isSubset(of: visible.map(\.windowID)),
                          let current = visible.first(where: { $0.windowID == id && $0.ownerPID == window.ownerPID }) else { return nil }
                    return current
                }
            )
        }
    }

    private static func matchesDrop(_ actual: CGRect, target: CGRect, expected: CGRect) -> Bool {
        AccessibilityService.framesMatch(actual, target, tolerance: 10)
            || AccessibilityService.framesMatch(actual, expected, tolerance: 10)
    }

    // MARK: - Workaround: Window still resizing on mouse up
    // Cause: An app can accept the resize while ignoring position writes during the animation.
    // Context: Let it settle before correcting the position, then verify once more before
    //          changing either group. A superseded drag must never move a window later.
    func finishDrop(
        windowID: CGWindowID, destination: MoveDestination, target: CGRect, original: CGRect,
        currentWindow: () -> WindowInfo?,
        wait: () async -> Void = { try? await Task.sleep(for: .milliseconds(230)) }
    ) async {
        func read() -> WindowInfo? {
            guard !Task.isCancelled, let window = currentWindow(), !Task.isCancelled,
                  window.windowID == windowID else { return nil }
            return window
        }
        func commitIfPlaced(_ window: WindowInfo) -> Bool {
            let expected = accessibilityService.expectedFrame(target, windowID: windowID)
            guard Self.matchesDrop(window.frame, target: target, expected: expected) else { return false }
            debugLog("WindowSwapService", "Drop verified windowID=\(windowID) actual=\(window.frame) target=\(target)")
            recordMove(windowID, to: destination)
            return true
        }

        await wait()
        guard let window = read(), !commitIfPlaced(window) else { return }
        debugLog("WindowSwapService", "Drop retry windowID=\(windowID) actual=\(window.frame) target=\(target)")
        accessibilityService.applySlotDrop(window, frame: target, learnMinimum: true)

        // Record an immediate correction before the next click. Animated windows get
        // one last check before we try to return them to their original slot.
        guard let afterWrite = read(), !commitIfPlaced(afterWrite) else { return }
        await wait()
        guard let final = read(), !commitIfPlaced(final) else { return }
        debugLog("WindowSwapService", "Drop failed windowID=\(windowID) actual=\(final.frame) target=\(target), keeping original slot")
        if !AccessibilityService.framesMatch(final.frame, original, tolerance: 10) {
            accessibilityService.applySlotDrop(final, frame: original)
        }
    }

    // MARK: - Preview
    
    private func showPreview(for window: WindowInfo, isMove: Bool = false, hint: DragHint? = nil) {
        // Convert to AppKit coordinates for preview
        // Use PRIMARY screen height for coordinate conversion (CG coords are relative to primary)
        let screenHeight = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 0
        let frameAppKit = CGRect(
            x: window.frame.origin.x,
            y: screenHeight - window.frame.origin.y - window.frame.height,
            width: window.frame.width,
            height: window.frame.height
        )
        
        if swapPreviewWindow == nil {
            swapPreviewWindow = SwapPreviewWindow()
        }
        
        swapPreviewWindow?.showPreview(frame: frameAppKit, isMove: isMove, hint: hint)
    }
    
    /// Show preview for a frame (used for empty slots where frame is already in AppKit coordinates)
    private func showPreviewForFrame(_ frame: CGRect, isMove: Bool = false, hint: DragHint? = nil) {
        if swapPreviewWindow == nil {
            swapPreviewWindow = SwapPreviewWindow()
        }
        
        swapPreviewWindow?.showPreview(frame: frame, isMove: isMove, hint: hint)
    }
    
    private func hidePreview() {
        swapPreviewWindow?.hidePreview()
    }
    
    // MARK: - State Reset
    
    private func resetState() {
        isDragging = false
        draggedWindow = nil
        draggedWindowAXElement = nil
        draggedWindowOriginalFrame = nil
        dragStartPosition = nil
        targetWindow = nil
        targetWindowAXElement = nil
        targetEmptySlotIndex = nil
        targetEmptySlotFrame = nil
        targetEmptySlotScreenID = nil
        isSwapPending = false
        isMovePending = false
        targetCandidates = nil
        isNotWindowDrag = false
        dragSwapsOnly = false
    }
}

// MARK: - Swap Preview Window

@MainActor
class SwapPreviewWindow {

    private var window: NSWindow?
    private var overlayView: LiquidGlassPreviewOverlayView?
    private var isVisible: Bool = false
    private var currentIsMove: Bool = false
    private var targetFrame: CGRect?
    private var hostScreenFrame: CGRect?
    private var currentHint: DragHint?

    private let swapAccentColor = NSColor.systemOrange
    private let moveAccentColor = NSColor.systemTeal

    private var xSpring = DragSnapSpring(0)
    private var ySpring = DragSnapSpring(0)
    private var widthSpring = DragSnapSpring(0)
    private var heightSpring = DragSnapSpring(0)
    private var alphaSpring = DragSnapSpring(0, stiffness: 520, damping: 42, settleEpsilon: 0.008)

    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var reduceTransparencyObserver: NSObjectProtocol?

    init() {
        reduceTransparencyObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.overlayView?.refreshAccessibilityStyle()
            }
        }
    }

    deinit {
        displayLink?.invalidate()
        if let observer = reduceTransparencyObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    // MARK: - Workaround: a hidden .canJoinAllSpaces window ends up on one desktop
    // Same as DragSnapLayoutPicker: when a temporary space goes away, macOS leaves a hidden all-desktops
    // window on one desktop, and the preview then shows only there. So every show creates a new window
    // and the end of the fade-out drops it.
    private func makeWindow() -> (NSWindow, LiquidGlassPreviewOverlayView) {
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let view = LiquidGlassPreviewOverlayView()
        view.setAccentTint(swapAccentColor)
        window.contentView = view

        return (window, view)
    }

    func showPreview(frame: CGRect, isMove: Bool = false, hint: DragHint? = nil) {
        let resolvedScreenFrame = NSScreen.screens.first(where: { $0.frame.intersects(frame) })?.frame ?? frame

        let wasVisible = isVisible && window?.isVisible == true
        if window == nil || overlayView == nil {
            let (newWindow, newOverlay) = makeWindow()
            window = newWindow
            overlayView = newOverlay
            currentIsMove = !isMove // force accent update
            hostScreenFrame = nil
        }

        guard let window, let overlayView else { return }

        if isMove != currentIsMove || !wasVisible {
            currentIsMove = isMove
            overlayView.setAccentTint(isMove ? moveAccentColor : swapAccentColor)
        }

        if currentHint != hint {
            currentHint = hint
            overlayView.updateHint(hint)
        }

        let screenChanged = hostScreenFrame != resolvedScreenFrame
        guard !wasVisible || targetFrame != frame || screenChanged else { return }

        targetFrame = frame
        hostScreenFrame = resolvedScreenFrame

        if screenChanged || window.frame != resolvedScreenFrame {
            window.setFrame(resolvedScreenFrame, display: false)
        }

        let targetLocal = frame.offsetBy(dx: -resolvedScreenFrame.minX, dy: -resolvedScreenFrame.minY)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if !wasVisible || screenChanged {
            let initial = DragSnapPreviewGeometry.initialLocalFrame(
                targetLocalFrame: targetLocal,
                startLocalFrame: nil,
                screenBounds: CGRect(origin: .zero, size: resolvedScreenFrame.size),
                reduceMotion: reduceMotion
            )
            xSpring.jump(to: initial.minX)
            ySpring.jump(to: initial.minY)
            widthSpring.jump(to: initial.width)
            heightSpring.jump(to: initial.height)
            if !wasVisible {
                alphaSpring.jump(to: 0)
            }
            overlayView.apply(previewFrame: initial, alpha: alphaSpring.value)
        }

        isVisible = true
        if !window.isVisible {
            window.orderFront(nil)
        }

        if reduceMotion {
            xSpring.jump(to: targetLocal.minX)
            ySpring.jump(to: targetLocal.minY)
            widthSpring.jump(to: targetLocal.width)
            heightSpring.jump(to: targetLocal.height)
        } else {
            xSpring.target = targetLocal.minX
            ySpring.target = targetLocal.minY
            widthSpring.target = targetLocal.width
            heightSpring.target = targetLocal.height
        }
        alphaSpring.target = 1

        startDisplayLinkIfNeeded()
    }

    func hidePreview() {
        guard let window, isVisible else { return }

        isVisible = false
        targetFrame = nil

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaSpring.target = 0
            startDisplayLinkIfNeeded()
            return
        }

        let current = CGRect(x: xSpring.value, y: ySpring.value, width: widthSpring.value, height: heightSpring.value)
        let inset = min(6, min(current.width, current.height) * 0.03)
        let settled = current.insetBy(dx: inset, dy: inset)
        xSpring.target = settled.minX
        ySpring.target = settled.minY
        widthSpring.target = settled.width
        heightSpring.target = settled.height
        alphaSpring.target = 0

        if window.isVisible {
            startDisplayLinkIfNeeded()
        }
    }

    // MARK: - Animation Loop

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil, let window else { return }
        lastTimestamp = 0
        let proxy = DisplayLinkProxy { [weak self] link in
            self?.stepAnimation(link)
        }
        let link = window.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastTimestamp = 0
    }

    private func stepAnimation(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt: TimeInterval
        if lastTimestamp == 0 {
            dt = 1.0 / 120.0
        } else {
            dt = min(max(now - lastTimestamp, 1.0 / 240.0), 0.05)
        }
        lastTimestamp = now

        xSpring.step(dt)
        ySpring.step(dt)
        widthSpring.step(dt)
        heightSpring.step(dt)
        alphaSpring.step(dt)

        let rect = CGRect(
            x: xSpring.value,
            y: ySpring.value,
            width: max(4, widthSpring.value),
            height: max(4, heightSpring.value)
        )
        let alpha = min(max(alphaSpring.value, 0), 1)
        overlayView?.apply(previewFrame: rect, alpha: alpha)

        let settled = xSpring.isSettled
            && ySpring.isSettled
            && widthSpring.isSettled
            && heightSpring.isSettled
            && alphaSpring.isSettled

        if settled {
            stopDisplayLink()
            if !isVisible {
                window?.orderOut(nil)
                window?.contentView = nil
                window = nil
                overlayView = nil
                hostScreenFrame = nil
                currentHint = nil
            }
        }
    }
}
