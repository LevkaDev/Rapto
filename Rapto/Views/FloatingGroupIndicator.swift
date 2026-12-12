//
//  FloatingGroupIndicator.swift
//  Rapto
//
//  Floating indicator that shows on grouped windows.
//  Shows an app icon per window; click an icon to activate that window, scroll to move left/right.
//

import SwiftUI
import AppKit
import Combine

nonisolated enum GroupIndicatorPosition: String, CaseIterable, Identifiable {
    case left = "Left"
    case right = "Right"
    
    var id: String { rawValue }
}

nonisolated enum GroupIndicatorOrientation: String, CaseIterable, Identifiable {
    case horizontal = "Horizontal"
    case vertical = "Vertical"

    var id: String { rawValue }
}

nonisolated enum GroupIndicatorSize: String, CaseIterable, Identifiable {
    case small = "Small"
    case medium = "Medium"
    case large = "Large"
    
    var id: String { rawValue }
    
    var iconSize: CGFloat {
        switch self {
        case .small: return 18
        case .medium: return 24
        case .large: return 32
        }
    }

    /// Square tap-target and active-pill footprint for one window icon.
    var cellSize: CGFloat {
        switch self {
        case .small: return 26
        case .medium: return 34
        case .large: return 44
        }
    }

    var iconSpacing: CGFloat {
        switch self {
        case .small: return 2
        case .medium: return 4
        case .large: return 5
        }
    }

    /// Uniform inset between the outer capsule and the icon cells.
    var outerPadding: CGFloat {
        switch self {
        case .small: return 3
        case .medium: return 4
        case .large: return 5
        }
    }

    /// Length of the miniature active-window accent indicator along the primary axis.
    var activeBarLength: CGFloat {
        switch self {
        case .small: return 5
        case .medium: return 7
        case .large: return 9
        }
    }

    /// Length of the vertical side accent bar along the icon's edge.
    var verticalBarLength: CGFloat {
        switch self {
        case .small: return 7
        case .medium: return 9
        case .large: return 11
        }
    }

    /// Thickness of the miniature active-window accent indicator.
    var activeBarThickness: CGFloat {
        switch self {
        case .small: return 2.0
        case .medium: return 2.25
        case .large: return 2.5
        }
    }

    /// Inset of the active accent bar from the edge of its icon cell.
    var activeBarInset: CGFloat {
        switch self {
        case .small: return 1.0
        case .medium: return 1.25
        case .large: return 1.5
        }
    }

    /// Thickness of the capsule along its minor axis (`32 / 42 / 54 pt`).
    var capsuleThickness: CGFloat {
        cellSize + outerPadding * 2
    }
}

/// Pure geometry helpers for the floating group indicator, kept side-effect free for unit testing.
nonisolated enum GroupIndicatorGeometry {
    static let slotMargin: CGFloat = 8

    static func badgeSize(
        windowCount: Int,
        size: GroupIndicatorSize,
        orientation: GroupIndicatorOrientation
    ) -> CGSize {
        let count = max(1, windowCount)
        let primary = CGFloat(count) * size.cellSize
            + CGFloat(max(0, count - 1)) * size.iconSpacing
            + size.outerPadding * 2
        let cross = size.capsuleThickness
        switch orientation {
        case .horizontal:
            return CGSize(width: primary, height: cross)
        case .vertical:
            return CGSize(width: cross, height: primary)
        }
    }

    /// Computes the indicator window frame in AppKit coordinates (bottom-left origin)
    /// from a slot frame in CG coordinates (top-left origin).
    static func frame(
        forSlotCG slotFrame: CGRect,
        primaryScreenHeight: CGFloat,
        windowCount: Int,
        size: GroupIndicatorSize,
        position: GroupIndicatorPosition,
        orientation: GroupIndicatorOrientation
    ) -> NSRect {
        let badge = badgeSize(windowCount: windowCount, size: size, orientation: orientation)
        let xPos: CGFloat
        switch position {
        case .left:
            xPos = slotFrame.minX + slotMargin
        case .right:
            xPos = slotFrame.maxX - badge.width - slotMargin
        }

        let cgY: CGFloat
        switch orientation {
        case .horizontal:
            cgY = slotFrame.minY + slotMargin
        case .vertical:
            let centered = slotFrame.midY - badge.height / 2
            let minY = slotFrame.minY + slotMargin
            let maxY = max(minY, slotFrame.maxY - badge.height - slotMargin)
            cgY = min(max(centered, minY), maxY)
        }

        let appKitY = primaryScreenHeight - (cgY + badge.height)
        return NSRect(x: xPos.rounded(), y: appKitY.rounded(), width: badge.width, height: badge.height)
    }
}

class FloatingGroupIndicatorWindow: NSPanel {
    
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        
        self.isFloatingPanel = true
        self.level = .floating
        self.collectionBehavior = [.stationary, .fullScreenAuxiliary, .ignoresCycle]
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.ignoresMouseEvents = false
        self.acceptsMouseMovedEvents = true
    }
    
    /// Area (AppKit coordinates) the indicator may be dragged within
    var dragBounds: NSRect?
    /// Called with the new window origin when the user finishes dragging
    var onDragEnded: ((NSPoint) -> Void)?
    private(set) var isBeingDragged = false
    
    private let dragThreshold: CGFloat = 4
    private var pendingMouseDown: NSEvent?
    private var dragStartMouse: NSPoint = .zero
    private var dragStartOrigin: NSPoint = .zero
    
    // MARK: - Workaround: Delayed mouseDown to tell click from drag
    // SwiftUI's tap gesture would fire on mouseUp even after a drag, because the window moves with
    // the cursor. So mouseDown is held back and only delivered if the mouse is released without dragging.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            pendingMouseDown = event
            dragStartMouse = NSEvent.mouseLocation
            dragStartOrigin = frame.origin
            isBeingDragged = false
            return
            
        case .leftMouseDragged:
            guard pendingMouseDown != nil else { break }
            let mouse = NSEvent.mouseLocation
            let dx = mouse.x - dragStartMouse.x
            let dy = mouse.y - dragStartMouse.y
            if !isBeingDragged {
                guard hypot(dx, dy) >= dragThreshold else { return }
                isBeingDragged = true
                NSCursor.closedHand.push()
            }
            setFrameOrigin(clampedOrigin(NSPoint(x: dragStartOrigin.x + dx, y: dragStartOrigin.y + dy)))
            return
            
        case .leftMouseUp:
            guard let mouseDown = pendingMouseDown else { break }
            pendingMouseDown = nil
            if isBeingDragged {
                isBeingDragged = false
                NSCursor.pop()
                onDragEnded?(frame.origin)
                return
            }
            super.sendEvent(mouseDown)
            
        default:
            break
        }
        super.sendEvent(event)
    }
    
    // Indicators are rebuilt while a drag can be going on: give the cursor back, mouseUp won't come here
    override func orderOut(_ sender: Any?) {
        endDrag()
        super.orderOut(sender)
    }
    
    override func close() {
        endDrag()
        super.close()
    }
    
    private func endDrag() {
        pendingMouseDown = nil
        guard isBeingDragged else { return }
        isBeingDragged = false
        NSCursor.pop()
    }
    
    func clampedOrigin(_ origin: NSPoint) -> NSPoint {
        guard let bounds = dragBounds else { return origin }
        let x = min(max(origin.x, bounds.minX), max(bounds.minX, bounds.maxX - frame.width))
        let y = min(max(origin.y, bounds.minY), max(bounds.minY, bounds.maxY - frame.height))
        return NSPoint(x: x, y: y)
    }
}

/// Selecting an icon changes the slot's front window, but the icons must stay put.
/// Remember only IDs off desktop and use fresh window data whenever the group is visible.
struct GroupIconOrder {
    private var orders: [String: [CGWindowID]] = [:]

    mutating func update(key: String, assigned: [WindowInfo], visible: [WindowInfo]) -> [WindowInfo] {
        let byID = Dictionary(visible.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        let members = Set(assigned.map(\.windowID)).union(byID.keys)
        var ids = (orders[key] ?? []).filter { members.contains($0) }
        var seen = Set(ids)
        // Keep a member's place even if it is briefly missing during the desktop animation.
        for window in assigned + visible where seen.insert(window.windowID).inserted {
            ids.append(window.windowID)
        }
        orders[key] = ids
        return ids.compactMap { byID[$0] }
    }
}

@MainActor
class FloatingGroupIndicatorManager {
    
    /// Two desktops on the same display can share a layout and slot IDs.
    private typealias IndicatorKey = String
    
    private var indicatorWindows: [IndicatorKey: FloatingGroupIndicatorWindow] = [:]
    private var indicatorModels: [IndicatorKey: GroupIndicatorModel] = [:]
    private weak var appState: AppState?
    
    var indicatorSize: GroupIndicatorSize = .large {
        didSet {
            if oldValue != indicatorSize {
                // Force full refresh when size changes
                lastSlotState.removeAll()
            }
        }
    }
    
    /// Cache for app icons (keyed by bundle ID or PID string)
    private var iconCache: [String: NSImage] = [:]
    
    /// Cache for last slot state (to avoid unnecessary updates)
    private var lastSlotState: [IndicatorKey: SlotCacheEntry] = [:]
    
    private var iconOrder = GroupIconOrder()
    
    /// Windows shown in each indicator, in stable left-to-right icon order.
    /// Kept stable so icons don't jump around when a different window becomes active.
    private var orderedWindows: [IndicatorKey: [WindowInfo]] = [:]
    
    /// Window most recently activated from an indicator. Used for quick consecutive scrolls,
    /// before the window server reports the new z-order.
    private var pendingActive: [IndicatorKey: (windowID: CGWindowID, date: Date)] = [:]
    private let pendingActiveLifetime: TimeInterval = 0.6
    
    /// Indicators the user dragged aside: current window origin (AppKit coordinates)
    private var displacedOrigins: [IndicatorKey: NSPoint] = [:]
    /// Default frame of each indicator (AppKit coordinates), where a dragged indicator returns to
    private var homeFrames: [IndicatorKey: NSRect] = [:]
    /// When the cursor left the home area of a dragged indicator
    private var cursorAwaySince: [IndicatorKey: Date] = [:]
    private var returnTimer: Timer?
    /// How far around the home position the cursor still counts as "working there"
    private let homeAreaMargin: CGFloat = 60
    /// How long the cursor must stay away from the home area before the indicator returns
    private let returnDelay: TimeInterval = 2.0
    
    private struct SlotCacheEntry: Equatable {
        let orderedWindowIDs: [CGWindowID]
        let activeWindowID: CGWindowID?
        let frame: CGRect
        let size: GroupIndicatorSize
        let orientation: GroupIndicatorOrientation
        let position: GroupIndicatorPosition
        /// Their icons are dimmed
        let notRespondingWindowIDs: [CGWindowID]
    }
    
    init(appState: AppState) {
        self.appState = appState
    }
    
    func updateIndicators() {
        guard let appState = appState else { 
            debugLog("FloatingIndicator", "⚠️ updateIndicators() - appState is nil!")
            return 
        }

        if appState.isPaused {
            hideAll()
            return
        }
        
        // Indicator windows are .stationary and would float over the Mission Control thumbnails
        if MissionControlWatcher.shared.isOpen {
            hideAll()
            return
        }

        if !appState.isGroupingEnabled || appState.groupIndicatorsHidden {
            hideAll()
            return
        }
        
        let hasFloatingWindows = !(appState.floatingWindowService?.getFloatingWindowIDs().isEmpty ?? true)
        if hasFloatingWindows {
            hideAll()
            return
        }
        
        // The focused window is expanded and indicators would obscure it
        let screensWithFocus = appState.focusModeService?.screensShowingFocusedWindow() ?? []
        
        let allWindowsInZOrder = getAllWindowsInZOrder()
        
        let windowFramesByID = Dictionary(
            allWindowsInZOrder.map { ($0.windowID, $0.frame) },
            uniquingKeysWith: { first, _ in first }
        )
        
        let windowLevel: NSWindow.Level = .floating
        
        // Collect slots from ALL screens with active layouts, not just the active screen
        // This ensures indicators appear on all monitors
        // Store (slot, screenID) pairs to know which screen each slot belongs to
        // Drag to Snap groups have no layout slot: their windows are the ones snapped to the zone (memberIDs)
        var allSlotsWithScreen: [(slot: Slot, screenID: String, key: IndicatorKey, memberIDs: Set<CGWindowID>?)] = []
        for (screenID, screenState) in appState.layoutManager.screenStates where !appState.isScreenPendingResume(screenID) {
            if screenState.isActive {
                let space = screenState.spaceID ?? appState.screenManager.screen(for: screenID).map { appState.spaceID(for: $0) }
                for slot in screenState.slots {
                    let key = "\(screenID)|\(space ?? "")|\(slot.id.uuidString)"
                    allSlotsWithScreen.append((slot: slot, screenID: screenID, key: key, memberIDs: nil))
                }
            }
        }
        for group in appState.dragSnapService?.snapGroups(windowFrames: windowFramesByID) ?? [] {
            // Inset, so a window snapped right next to the zone doesn't count as covering it
            let slot = Slot(id: UUID(), index: -1, frame: group.frame.insetBy(dx: 2, dy: 2))
            allSlotsWithScreen.append((slot: slot, screenID: group.screenID, key: group.key, memberIDs: group.windowIDs))
        }
        
        let allVisibleWindows = appState.windowManager.enumerateWindows()
        
        // For each slot, find the windows physically inside the slot area, using CGWindowList positions
        // instead of slot.windows (which can be stale). The slot supplies order and identifies small members.
        let visibleSlots = allSlotsWithScreen.map { item -> (slot: Slot, screenID: String, key: IndicatorKey, visibleCount: Int, visibleWindows: [WindowInfo]) in
            let assignedIDs = Set(item.slot.windows.map(\.windowID))
            let visibleWindows = allVisibleWindows.filter { window in
                if let memberIDs = item.memberIDs { return memberIDs.contains(window.windowID) }
                guard let actualFrame = windowFramesByID[window.windowID] else { return false }
                // Use center-point check instead of intersects to prevent false positives
                // from windows barely overlapping adjacent slots or crossing monitor boundaries
                let windowCenter = CGPoint(x: actualFrame.midX, y: actualFrame.midY)
                guard item.slot.frame.contains(windowCenter) else { return false }
                // A small window of an app over the slot, like a browser's new tab bar, is not part of the group
                let fillsSlot = actualFrame.width >= item.slot.frame.width * 0.8
                    && actualFrame.height >= item.slot.frame.height * 0.8
                if fillsSlot || assignedIDs.contains(window.windowID) { return true }
                return false
            }
            return (slot: item.slot, screenID: item.screenID, key: item.key, visibleCount: visibleWindows.count, visibleWindows: visibleWindows)
        }
        
        let slotsWithVisibleGroups = visibleSlots.filter { $0.visibleCount >= 2 && !screensWithFocus.contains($0.screenID) }
        let currentKeys = Set(slotsWithVisibleGroups.map(\.key))
        
        let existingSlotKeys = Set(allSlotsWithScreen.map(\.key))
        orderedWindows = orderedWindows.filter { existingSlotKeys.contains($0.key) }
        pendingActive = pendingActive.filter { existingSlotKeys.contains($0.key) }
        for key in displacedOrigins.keys where !currentKeys.contains(key) {
            clearDisplacement(for: key)
        }
        
        
        for key in indicatorWindows.keys {
            if !currentKeys.contains(key) {
                debugLog("FloatingIndicator", " 🔴 Closing indicator for key: \(key) (slot no longer has 2+ visible windows)")
                indicatorWindows[key]?.close()
                indicatorWindows.removeValue(forKey: key)
                indicatorModels.removeValue(forKey: key)
                lastSlotState.removeValue(forKey: key)
            }
        }
        
        for slotData in slotsWithVisibleGroups {
            let slot = slotData.slot
            let screenID = slotData.screenID
            let visibleWindowCount = slotData.visibleCount
            let visibleWindows = slotData.visibleWindows
            let indicatorKey = slotData.key
            
            let slotWindowIDs = Set(visibleWindows.map { $0.windowID })
            let hasOverlay = hasOverlayingWindows(slot: slot, slotWindowIDs: slotWindowIDs, allWindows: allWindowsInZOrder)

            if hasOverlay {
                if let existingWindow = indicatorWindows[indicatorKey] {
                    existingWindow.close()
                    indicatorWindows.removeValue(forKey: indicatorKey)
                    indicatorModels.removeValue(forKey: indicatorKey)
                    lastSlotState.removeValue(forKey: indicatorKey)
                }
                continue
            }
            
            let size = indicatorSize
            let indicatorPosition = appState.groupIndicatorPosition
            let indicatorOrientation = appState.groupIndicatorOrientation

            // Use primary screen height for CG to AppKit coordinate conversion
            // NSScreen.main changes based on active window, but CG coordinates are always
            // relative to primary screen (top-left origin)
            let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 1440
            let indicatorFrame = GroupIndicatorGeometry.frame(
                forSlotCG: slot.frame,
                primaryScreenHeight: primaryScreenHeight,
                windowCount: visibleWindowCount,
                size: size,
                position: indicatorPosition,
                orientation: indicatorOrientation
            )

            let slotAppKitFrame = NSRect(
                x: slot.frame.minX,
                y: primaryScreenHeight - slot.frame.maxY,
                width: slot.frame.width,
                height: slot.frame.height
            )
            homeFrames[indicatorKey] = indicatorFrame
            
            // A dragged-aside indicator stays where the user put it until it returns home
            var targetFrame = indicatorFrame
            if let displacedOrigin = displacedOrigins[indicatorKey] {
                targetFrame.origin.x = min(max(displacedOrigin.x, slotAppKitFrame.minX), max(slotAppKitFrame.minX, slotAppKitFrame.maxX - targetFrame.width))
                targetFrame.origin.y = min(max(displacedOrigin.y, slotAppKitFrame.minY), max(slotAppKitFrame.minY, slotAppKitFrame.maxY - targetFrame.height))
            }
            
            // visibleWindows is in z-order (front to back), so the first one is the active window
            let stableWindows: [WindowInfo]
            if slot.index == -1, let snap = appState.dragSnapService {
                let ids = snap.snapGroupOrder(groupKey: indicatorKey, memberIDsInZOrder: visibleWindows.map(\.windowID))
                let byID = Dictionary(visibleWindows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
                stableWindows = ids.compactMap { byID[$0] }
            } else {
                stableWindows = iconOrder.update(key: indicatorKey, assigned: slot.windows, visible: visibleWindows)
            }
            orderedWindows[indicatorKey] = stableWindows
            let activeWindowID = visibleWindows.first?.windowID
            let notRespondingFlags = stableWindows.map { !AppResponsiveness.isResponding($0.ownerPID) }
            
            let cacheEntry = SlotCacheEntry(
                orderedWindowIDs: stableWindows.map { $0.windowID },
                activeWindowID: activeWindowID,
                frame: slot.frame,
                size: size,
                orientation: indicatorOrientation,
                position: indicatorPosition,
                notRespondingWindowIDs: zip(stableWindows, notRespondingFlags).compactMap { $1 ? $0.windowID : nil }
            )
            
            // An indicator left on a different desktop needs to be made again here.
            if let staleWindow = indicatorWindows[indicatorKey], staleWindow.isVisible, !staleWindow.isOnActiveSpace {
                debugLog("FloatingIndicator", "Indicator for \(indicatorKey) is on another desktop, making it again")
                staleWindow.close()
                indicatorWindows.removeValue(forKey: indicatorKey)
                indicatorModels.removeValue(forKey: indicatorKey)
                lastSlotState.removeValue(forKey: indicatorKey)
            }

            if let existingWindow = indicatorWindows[indicatorKey] {
                configureDrag(for: existingWindow, key: indicatorKey, slotFrame: slotAppKitFrame)
                // Update position - use display: false to avoid triggering SwiftUI update conflicts
                // The window will redraw on the next display cycle automatically
                if !existingWindow.isBeingDragged {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    existingWindow.setFrame(targetFrame, display: false)
                    CATransaction.commit()
                }
                existingWindow.level = windowLevel
                
                if lastSlotState[indicatorKey] != cacheEntry {
                    let grewGroup = cacheEntry.orderedWindowIDs.count > (lastSlotState[indicatorKey]?.orderedWindowIDs.count ?? 0)
                    // Defer content update to next run loop to avoid AttributeGraph conflicts
                    let windowRef = existingWindow
                    let slotIndex = slot.index
                    let screenIDCopy = screenID
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self, self.appState?.isPaused != true else { return }
                        guard self.indicatorWindows.values.contains(where: { $0 === windowRef }) else { return }
                        self.updateContent(for: windowRef, key: indicatorKey, slotIndex: slotIndex, screenID: screenIDCopy, windows: stableWindows, activeWindowID: activeWindowID)
                        if grewGroup {
                            self.appState?.didShowGroupBadge(frame: windowRef.frame, screenID: screenIDCopy)
                        }
                    }
                    lastSlotState[indicatorKey] = cacheEntry
                }
            } else {
                // Create new indicator - defer to next run loop to avoid AttributeGraph conflicts
                let window = FloatingGroupIndicatorWindow(contentRect: targetFrame)
                window.level = windowLevel
                configureDrag(for: window, key: indicatorKey, slotFrame: slotAppKitFrame)
                indicatorWindows[indicatorKey] = window
                lastSlotState[indicatorKey] = cacheEntry
                
                let slotIndex = slot.index
                let screenIDCopy = screenID
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.appState?.isPaused != true else { return }
                    // Verify this indicator wasn't closed by hideAll()/cleanup before async executed
                    guard self.indicatorWindows.values.contains(where: { $0 === window }) else { return }
                    self.updateContent(for: window, key: indicatorKey, slotIndex: slotIndex, screenID: screenIDCopy, windows: stableWindows, activeWindowID: activeWindowID)
                    window.orderFront(nil)
                    self.appState?.didShowGroupBadge(frame: window.frame, screenID: screenIDCopy)
                }
            }
        }
    }
    
    private func updateContent(for window: FloatingGroupIndicatorWindow, key: IndicatorKey, slotIndex: Int, screenID: String, windows: [WindowInfo], activeWindowID: CGWindowID?) {
        guard let appState = appState else { return }

        let items: [GroupIndicatorItem] = windows.map { win in
            let frozen = !AppResponsiveness.isResponding(win.ownerPID)
            return GroupIndicatorItem(
                id: win.windowID,
                icon: getAppIcon(for: win),
                isNotResponding: frozen
            )
        }
        let resolvedActiveID = activeWindowID ?? windows.first?.windowID

        let onSelect: (Int) -> Void = { [weak self] index in
            guard let self = self, let windows = self.orderedWindows[key], index < windows.count else { return }
            debugLog("FloatingIndicator", "=== SELECT icon \(index) === slot \(slotIndex) on screen \(screenID)")
            self.activateWindow(windows[index].windowID, key: key, slotIndex: slotIndex, screenID: screenID)
        }
        let onStep: (Int) -> Void = { [weak self] offset in
            debugLog("FloatingIndicator", "=== STEP \(offset) === slot \(slotIndex) on screen \(screenID)")
            self?.stepActiveWindow(by: offset, key: key, slotIndex: slotIndex, screenID: screenID)
        }

        if let model = indicatorModels[key],
           let hostingView = window.contentView as? ScrollWheelHostingView<GroupIndicatorBadge> {
            let geometryChanged = model.items.count != items.count
                || model.size != indicatorSize
                || model.orientation != appState.groupIndicatorOrientation
            model.update(
                items: items,
                activeWindowID: resolvedActiveID,
                size: indicatorSize,
                orientation: appState.groupIndicatorOrientation,
                position: appState.groupIndicatorPosition,
                isScrollEnabled: appState.enableScrollToSwitch,
                onSelect: onSelect,
                onStep: onStep
            )
            hostingView.isScrollEnabled = appState.enableScrollToSwitch
            hostingView.onScrollUp = { [weak model] in model?.onStep(-1) }
            hostingView.onScrollDown = { [weak model] in model?.onStep(1) }
            if geometryChanged {
                window.invalidateShadow()
            }
            return
        }

        let model = GroupIndicatorModel(
            items: items,
            activeWindowID: resolvedActiveID,
            size: indicatorSize,
            orientation: appState.groupIndicatorOrientation,
            position: appState.groupIndicatorPosition,
            isScrollEnabled: appState.enableScrollToSwitch,
            onSelect: onSelect,
            onStep: onStep
        )
        indicatorModels[key] = model
        let hostingView = ScrollWheelHostingView(rootView: GroupIndicatorBadge(model: model))
        hostingView.isScrollEnabled = appState.enableScrollToSwitch
        hostingView.onScrollUp = { [weak model] in model?.onStep(-1) }
        hostingView.onScrollDown = { [weak model] in model?.onStep(1) }
        window.contentView = hostingView
        window.invalidateShadow()
    }
    
    /// Activate the neighbour of the current active window in icon order (-1 = left, +1 = right), wrapping around
    private func stepActiveWindow(by offset: Int, key: IndicatorKey, slotIndex: Int, screenID: String) {
        guard let windows = orderedWindows[key], windows.count > 1 else { return }
        
        let currentID: CGWindowID?
        if let pending = pendingActive[key], Date().timeIntervalSince(pending.date) < pendingActiveLifetime {
            currentID = pending.windowID
        } else {
            let ids = Set(windows.map { $0.windowID })
            currentID = getAllWindowsInZOrder().first(where: { ids.contains($0.windowID) })?.windowID
        }
        
        let currentIndex = windows.firstIndex(where: { $0.windowID == currentID }) ?? 0
        let nextIndex = ((currentIndex + offset) % windows.count + windows.count) % windows.count
        activateWindow(windows[nextIndex].windowID, key: key, slotIndex: slotIndex, screenID: screenID)
    }
    
    private func activateWindow(_ windowID: CGWindowID, key: IndicatorKey, slotIndex: Int, screenID: String) {
        guard let appState = appState, !appState.isPaused else { return }
        guard let cached = orderedWindows[key]?.first(where: { $0.windowID == windowID }) else { return }
        let window = appState.windowManager.refreshWindowInfo(for: windowID) ?? cached
        
        // Raising it would wait for an answer that does not come
        guard AppResponsiveness.isResponding(window.ownerPID) else {
            appState.showNotRespondingNotice(for: window.ownerPID)
            return
        }
        
        let screenState = appState.layoutManager.state(forScreenID: screenID)
        if slotIndex >= 0, slotIndex < screenState.slots.count, screenState.slots[slotIndex].contains(windowID: windowID) {
            appState.layoutManager.setActiveWindow(windowID, in: slotIndex, forScreenID: screenID)
        }
        
        // Same-app windows stacked at one position can't be told apart by position, so raise by z-order
        let hasSameAppSiblings = (orderedWindows[key] ?? []).contains { $0.windowID != windowID && $0.ownerPID == window.ownerPID }
        debugLog("FloatingIndicator", "Activating window \(windowID) (\(window.ownerName)), hasSameAppSiblings=\(hasSameAppSiblings)")
        
        if hasSameAppSiblings {
            appState.accessibilityService.raiseWindowByZOrder(window)
        } else {
            appState.accessibilityService.raiseWindow(window)
        }
        
        activateAppIfStillBehind(window)
        pendingActive[key] = (windowID, Date())
        NotificationCenter.default.post(name: .raptoTourDidCycleGroup, object: nil)
        updateIndicators()
        // The window server may report the new z-order with a delay
        let capturedPauseGen = appState.pauseGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self,
                  let appState = self.appState,
                  !appState.isPaused,
                  appState.pauseGeneration == capturedPauseGen else { return }
            self.updateIndicators()
        }
    }
    
    // MARK: - Workaround: a locked 1Password keeps the focus
    // Its lock screen turns on secure input, and then macOS ignores the request to make another app frontmost.
    private func activateAppIfStillBehind(_ window: WindowInfo) {
        guard let appState, !appState.isPaused else { return }
        let capturedPauseGen = appState.pauseGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self,
                  let appState = self.appState,
                  !appState.isPaused,
                  appState.pauseGeneration == capturedPauseGen else { return }
            let front = NSWorkspace.shared.frontmostApplication
            guard front?.processIdentifier != window.ownerPID,
                  let target = NSRunningApplication(processIdentifier: window.ownerPID) else { return }
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            let securePID = session?["kCGSSessionSecureInputPID"] as? Int ?? 0
            debugLog("FloatingIndicator", "'\(window.ownerName)' is still behind '\(front?.localizedName ?? "?")' (secure input PID \(securePID)), activating again")
            if #available(macOS 14.0, *) {
                target.activate(from: .current, options: [])
            } else {
                target.activate(options: [])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                let now = NSWorkspace.shared.frontmostApplication
                debugLog("FloatingIndicator", "After activating again, frontmost is '\(now?.localizedName ?? "?")'")
            }
        }
    }

    // MARK: - Dragging aside
    
    private func configureDrag(for window: FloatingGroupIndicatorWindow, key: IndicatorKey, slotFrame: NSRect) {
        window.dragBounds = slotFrame
        window.onDragEnded = { [weak self] origin in
            guard let self = self else { return }
            debugLog("FloatingIndicator", "Indicator \(key) dragged aside to \(origin)")
            self.displacedOrigins[key] = origin
            self.cursorAwaySince[key] = nil
            self.startReturnTimerIfNeeded()
        }
    }
    
    private func startReturnTimerIfNeeded() {
        guard returnTimer == nil else { return }
        returnTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkDisplacedIndicators()
            }
        }
    }
    
    /// Send a dragged-aside indicator home once the cursor has stayed away from its home area for a while
    private func checkDisplacedIndicators() {
        if appState?.isPaused == true {
            hideAll()
            return
        }
        let mouse = NSEvent.mouseLocation
        let now = Date()
        
        for key in Array(displacedOrigins.keys) {
            guard let window = indicatorWindows[key], let home = homeFrames[key] else {
                clearDisplacement(for: key)
                continue
            }
            let cursorNearby = window.isBeingDragged
                || window.frame.contains(mouse)
                || home.insetBy(dx: -homeAreaMargin, dy: -homeAreaMargin).contains(mouse)
            if cursorNearby {
                cursorAwaySince[key] = nil
                continue
            }
            guard let awaySince = cursorAwaySince[key] else {
                cursorAwaySince[key] = now
                continue
            }
            if now.timeIntervalSince(awaySince) >= returnDelay {
                debugLog("FloatingIndicator", "Indicator \(key) returning home")
                clearDisplacement(for: key)
                window.setFrame(home, display: true, animate: true)
            }
        }
    }
    
    private func clearDisplacement(for key: IndicatorKey) {
        displacedOrigins.removeValue(forKey: key)
        cursorAwaySince.removeValue(forKey: key)
        if displacedOrigins.isEmpty {
            returnTimer?.invalidate()
            returnTimer = nil
        }
    }
    
    private func getAppIcon(for window: WindowInfo) -> NSImage? {
        let cacheKey = window.bundleIdentifier ?? "pid-\(window.ownerPID)"
        
        if let cachedIcon = iconCache[cacheKey] {
            return cachedIcon
        }
        
        if let bundleID = window.bundleIdentifier,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
           let icon = app.icon {
            iconCache[cacheKey] = icon
            return icon
        }
        
        if let app = NSRunningApplication(processIdentifier: window.ownerPID),
           let icon = app.icon {
            iconCache[cacheKey] = icon
            return icon
        }
        
        return nil
    }
    
    func hideAll() {
        for window in indicatorWindows.values {
            window.close()
        }
        indicatorWindows.removeAll()
        indicatorModels.removeAll()
        lastSlotState.removeAll()
        for key in Array(displacedOrigins.keys) {
            clearDisplacement(for: key)
        }
    }
    
    /// Force refresh all indicators by clearing cache
    /// Use this when slot data has changed and indicators need to be rebuilt
    func forceRefresh() {
        debugLog("FloatingIndicator", "🔄 forceRefresh() - clearing cache and updating")
        lastSlotState.removeAll()
        updateIndicators()
    }
    
    /// Get all windows in z-order (front to back) using CGWindowListCopyWindowInfo
    private func getAllWindowsInZOrder() -> [(windowID: CGWindowID, frame: CGRect)] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        
        let ownPID = ProcessInfo.processInfo.processIdentifier
        
        return windowList.compactMap { dict -> (CGWindowID, CGRect)? in
            guard let windowID = dict[kCGWindowNumber as String] as? CGWindowID,
                  let ownerPID = dict[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = dict[kCGWindowLayer as String] as? Int else {
                return nil
            }
            
            // Only normal windows (layer == 0)
            guard layer == 0 else { return nil }
            
            guard ownerPID != ownPID else { return nil }
            
            guard let boundsDict = dict[kCGWindowBounds as String] as? [String: CGFloat] else {
                return nil
            }
            
            let frame = CGRect(
                x: boundsDict["X"] ?? 0,
                y: boundsDict["Y"] ?? 0,
                width: boundsDict["Width"] ?? 0,
                height: boundsDict["Height"] ?? 0
            )
            
            // Skip tiny windows (tooltips, popovers, menu items) to avoid false overlay detection
            guard frame.width > 100 && frame.height > 100 else { return nil }
            
            return (windowID, frame)
        }
    }
    
    private func hasOverlayingWindows(slot: Slot, slotWindowIDs: Set<CGWindowID>, allWindows: [(windowID: CGWindowID, frame: CGRect)]) -> Bool {
        // Slot frames are in CG coordinates (top-left origin), like the CGWindowList bounds
        let slotFrameCG = slot.frame

        // Windows are in z-order (front to back)
        // We only care about windows that appear BEFORE any slot window in the list,
        // meaning they are above the slot windows in z-order
        
        for (windowID, windowFrame) in allWindows {
            if slotWindowIDs.contains(windowID) {
                // Once we hit a slot window, all windows after it are below it
                // So we can stop checking
                break
            }
            
            if slotFrameCG.intersects(windowFrame) {
                debugLog("FloatingIndicator", "  Window \(windowID) overlaps slot from above! windowFrame=\(windowFrame)")
                return true
            }
        }
        
        return false
    }
    
}

struct GroupIndicatorItem: Identifiable {
    let id: CGWindowID
    let icon: NSImage?
    let isNotResponding: Bool
}

@MainActor
final class GroupIndicatorModel: ObservableObject {
    @Published var items: [GroupIndicatorItem]
    @Published var activeWindowID: CGWindowID?
    @Published var size: GroupIndicatorSize
    @Published var orientation: GroupIndicatorOrientation
    @Published var position: GroupIndicatorPosition
    @Published var isScrollEnabled: Bool
    var onSelect: (Int) -> Void
    var onStep: (Int) -> Void

    init(
        items: [GroupIndicatorItem],
        activeWindowID: CGWindowID?,
        size: GroupIndicatorSize,
        orientation: GroupIndicatorOrientation,
        position: GroupIndicatorPosition,
        isScrollEnabled: Bool,
        onSelect: @escaping (Int) -> Void,
        onStep: @escaping (Int) -> Void
    ) {
        self.items = items
        self.activeWindowID = activeWindowID
        self.size = size
        self.orientation = orientation
        self.position = position
        self.isScrollEnabled = isScrollEnabled
        self.onSelect = onSelect
        self.onStep = onStep
    }

    func update(
        items: [GroupIndicatorItem],
        activeWindowID: CGWindowID?,
        size: GroupIndicatorSize,
        orientation: GroupIndicatorOrientation,
        position: GroupIndicatorPosition,
        isScrollEnabled: Bool,
        onSelect: @escaping (Int) -> Void,
        onStep: @escaping (Int) -> Void
    ) {
        self.items = items
        self.activeWindowID = activeWindowID
        self.size = size
        self.orientation = orientation
        self.position = position
        self.isScrollEnabled = isScrollEnabled
        self.onSelect = onSelect
        self.onStep = onStep
    }
}

struct GroupIndicatorBadge: View {
    @ObservedObject var model: GroupIndicatorModel

    @ObservedObject private var themeManager = ThemeManager.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var activeNamespace

    @State private var isBarHovered = false
    @State private var hoveredID: CGWindowID?

    private var isNeumorphic: Bool { themeManager.current.isNeumorphic }
    private var isDark: Bool { colorScheme == .dark }
    private var palette: ThemePalette { themeManager.current.palette }

    private var indicatorAccent: Color {
        if isNeumorphic {
            return palette.resolvedAccentColor(isDark: isDark)
        }
        return isDark ? Color.white.opacity(0.92) : Color.accentColor
    }

    var body: some View {
        Group {
            if model.orientation == .vertical {
                VStack(spacing: model.size.iconSpacing) {
                    itemButtons
                }
            } else {
                HStack(spacing: model.size.iconSpacing) {
                    itemButtons
                }
            }
        }
        .padding(model.size.outerPadding)
        .raptoGlass(in: Capsule(), interactive: true, reduceTransparency: reduceTransparency)
        .animation(
            reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.80),
            value: model.activeWindowID
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hoveredID)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isBarHovered)
        .onHover { hovering in
            isBarHovered = hovering
            if !hovering {
                hoveredID = nil
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private var itemButtons: some View {
        ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
            let isActive = item.id == model.activeWindowID
            let isItemHovered = hoveredID == item.id

            ZStack {
                if isActive {
                    activeCellBackground
                        .matchedGeometryEffect(id: "activeCell", in: activeNamespace)
                }

                iconView(item.icon)
                    .frame(width: model.size.iconSize, height: model.size.iconSize)
                    .opacity(iconOpacity(isActive: isActive, isHovered: isItemHovered, isNotResponding: item.isNotResponding))
                    .scaleEffect(isItemHovered && !item.isNotResponding ? 1.08 : 1.0)
                    .offset(
                        x: (model.orientation == .vertical && isItemHovered && !item.isNotResponding)
                            ? (model.position == .right ? -1.0 : 1.0)
                            : 0,
                        y: (model.orientation == .horizontal && isItemHovered && !item.isNotResponding)
                            ? -1.0
                            : 0
                    )

                if isActive {
                    activeAccentIndicator
                        .matchedGeometryEffect(id: "activeDot", in: activeNamespace)
                }
            }
            .frame(width: model.size.cellSize, height: model.size.cellSize)
            .contentShape(Circle())
            .onHover { inside in
                if inside {
                    hoveredID = item.id
                } else if hoveredID == item.id {
                    hoveredID = nil
                }
            }
            .onTapGesture {
                model.onSelect(index)
            }
        }
    }

    @ViewBuilder
    private var activeCellBackground: some View {
        if isNeumorphic {
            NeuSurface(shape: Circle(), level: .inset(.small))
        } else {
            Circle()
                .fill(Color.primary.opacity(isDark ? 0.17 : 0.10))
                .overlay(
                    Circle()
                        .strokeBorder(
                            Color.white.opacity(isDark ? 0.22 : 0.65),
                            lineWidth: 0.5
                        )
                )
        }
    }

    @ViewBuilder
    private var activeAccentIndicator: some View {
        if model.orientation == .vertical {
            let alignment: Alignment = model.position == .right ? .trailing : .leading
            Capsule()
                .fill(indicatorAccent)
                .frame(width: model.size.activeBarThickness, height: model.size.verticalBarLength)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                .padding(.horizontal, model.size.activeBarInset)
        } else {
            Capsule()
                .fill(indicatorAccent)
                .frame(width: model.size.activeBarLength, height: model.size.activeBarThickness)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, model.size.activeBarInset)
        }
    }

    private func iconOpacity(isActive: Bool, isHovered: Bool, isNotResponding: Bool) -> Double {
        if isNotResponding { return 0.22 }
        if isActive { return 1.0 }
        if isHovered { return 0.92 }
        return isBarHovered ? 0.68 : 0.50
    }
    
    @ViewBuilder
    private func iconView(_ icon: NSImage?) -> some View {
        if let icon = icon {
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else {
            Image(systemName: "macwindow")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .foregroundStyle(.primary)
                .padding(model.size.iconSize * 0.15)
        }
    }
}

/// Hosts the SwiftUI indicator directly while intercepting scroll wheel events to cycle grouped windows.
final class ScrollWheelHostingView<Content: View>: NSHostingView<Content> {
    var onScrollUp: (() -> Void)?
    var onScrollDown: (() -> Void)?
    var isScrollEnabled: Bool = true

    private var lastScrollTime: Date = .distantPast
    private let scrollDebounce: TimeInterval = 0.15

    override func scrollWheel(with event: NSEvent) {
        guard isScrollEnabled else {
            super.scrollWheel(with: event)
            return
        }

        let now = Date()
        guard now.timeIntervalSince(lastScrollTime) > scrollDebounce else { return }

        let deltaY = event.scrollingDeltaY
        if deltaY > 0.5 {
            lastScrollTime = now
            onScrollUp?()
        } else if deltaY < -0.5 {
            lastScrollTime = now
            onScrollDown?()
        }
    }
}

#if DEBUG
struct GroupIndicatorBadge_Previews: PreviewProvider {
    static var previews: some View {
        let items = [
            GroupIndicatorItem(id: 1, icon: nil, isNotResponding: false),
            GroupIndicatorItem(id: 2, icon: nil, isNotResponding: false),
            GroupIndicatorItem(id: 3, icon: nil, isNotResponding: false)
        ]
        VStack(spacing: 20) {
            GroupIndicatorBadge(model: GroupIndicatorModel(
                items: items,
                activeWindowID: 2,
                size: .medium,
                orientation: .horizontal,
                position: .right,
                isScrollEnabled: true,
                onSelect: { _ in },
                onStep: { _ in }
            ))
            GroupIndicatorBadge(model: GroupIndicatorModel(
                items: items,
                activeWindowID: 1,
                size: .medium,
                orientation: .vertical,
                position: .right,
                isScrollEnabled: true,
                onSelect: { _ in },
                onStep: { _ in }
            ))
        }
        .padding()
        .background(Color.gray)
        .frame(width: 240, height: 240)
    }
}
#endif
