//
//  DragSnapService.swift
//  Rapto
//
//  Handles drag-to-snap functionality for window management.
//  Detects when windows are dragged to screen edges and snaps them to predefined zones.
//

import Foundation
import AppKit
import CoreGraphics
import Combine
import os.log

private let logger = Logger(subsystem: "app.rapto.mac", category: "DragSnapService")

extension Notification.Name {
    static let dragSnapDidSnap = Notification.Name("RaptoDragSnapDidSnap")
    static let dragSnapGroupsDidChange = Notification.Name("RaptoDragSnapGroupsDidChange")
}

/// Windows snapped to the same zone that are still where they were put
struct SnapGroup {
    /// Stable while the zone stays the same
    let key: String
    let screenID: String
    /// Zone frame (CG coordinates)
    let frame: CGRect
    let windowIDs: Set<CGWindowID>
}

enum SnapEdge: Equatable {
    case left
    case right
    case top
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
    case bottomLeftThird
    case bottomCenterThird
    case bottomRightThird
    /// A zone of the layout chosen for Drag to Snap on the desktop
    case layoutZone(Int)
    /// A zone of a small layout in the picker at the top of the screen
    case pickerZone(layout: Int, zone: Int)
    case none
}

struct SnapZone: Equatable {
    let edge: SnapEdge
    
    /// The resulting frame as relative coordinates (0.0-1.0)
    let resultFrame: CGRect
    
    var displayName: String {
        switch edge {
        case .left: return "Left Half"
        case .right: return "Right Half"
        case .top: return "Full Screen"
        case .topLeft: return "Top Left Quarter"
        case .topRight: return "Top Right Quarter"
        case .bottomLeft: return "Bottom Left Quarter"
        case .bottomRight: return "Bottom Right Quarter"
        case .bottomLeftThird: return "Left Third"
        case .bottomCenterThird: return "Center Third"
        case .bottomRightThird: return "Right Third"
        case .layoutZone(let index): return "Layout Zone \(index + 1)"
        case .pickerZone(let layout, let zone): return "Picker Layout \(layout + 1) Zone \(zone + 1)"
        case .none: return "None"
        }
    }
}

@MainActor
class DragSnapService: ObservableObject {
    
    // MARK: - Properties
    
    @Published private(set) var isActive: Bool = false
    
    /// When true, mouse events are ignored (e.g., during overlay mode)
    var suppressMouseEvents: Bool = false

    /// Whether in-action hint labels are drawn inside snap previews and above the layout picker
    var showsHints: Bool = true
    
    /// Zones (relative frames) of the layout chosen for the desktop on this screen; empty for the standard zones
    var layoutZones: ((NSScreen) -> [CGRect])?

    /// Custom layouts (each an array of relative zone frames) pinned to the top Drag to Snap bar
    var pickerCustomLayouts: (() -> [[CGRect]])?
    
    private var activeScreens: Set<String> = []
    
    @Published private(set) var currentSnapZone: SnapZone?
    
    private(set) var currentDragScreenID: String?
    
    @Published private(set) var isDragging: Bool = false
    
    /// The current drag doesn't move a window, so stop checking until mouse up
    private var isNotWindowDrag = false
    
    // MARK: - Dependencies
    
    private let accessibilityService: AccessibilityService
    private let screenManager: ScreenManager
    private let windowManager: WindowManager
    
    // MARK: - Event Monitors
    
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    
    // MARK: - Drag State
    
    /// Window under the cursor when the button went down, with its frame at that moment (CG coordinates)
    private var pressedWindow: (windowID: CGWindowID, pid: pid_t, frame: CGRect)?
    
    /// Size the dragged window had before it was snapped, when the drag gave that size back
    private var sizeBeforeSnap: CGSize?
    
    private var dragStartPosition: CGPoint?
    
    /// A window this service snapped (frames in CG coordinates)
    private struct SnappedWindow {
        /// Frame the window actually took
        var snappedFrame: CGRect
        let sizeBefore: CGSize
        var axWindow: AXUIElement?
        let pid: pid_t
        /// Frame of the zone it was snapped to: windows with the same zone form a group
        var zoneFrame: CGRect
        /// Relative zone (0...1, AppKit origin) used to recompute the frame when gaps or resolution change;
        /// cleared after a manual group resize so gap changes do not overwrite custom dimensions
        var relativeFrame: CGRect?
        let screenID: String
    }

    /// Persisted record of a snapped window so Drag to Snap remembers snapped windows across Rapto restarts.
    nonisolated struct SavedSnappedWindow: Codable, Equatable, Sendable {
        let windowID: CGWindowID
        let pid: pid_t
        let screenID: String
        let zoneFrame: CGRect
        let snappedFrame: CGRect
        let sizeBefore: CGSize
        let relativeFrame: CGRect?
        let visibleFrame: CGRect
        /// Set to `true` when the display resolution changed while this window sat on an inactive desktop
        /// so a restart before returning to that desktop still applies the deferred move.
        let pendingRescale: Bool?

        init(
            windowID: CGWindowID,
            pid: pid_t,
            screenID: String,
            zoneFrame: CGRect,
            snappedFrame: CGRect,
            sizeBefore: CGSize,
            relativeFrame: CGRect?,
            visibleFrame: CGRect,
            pendingRescale: Bool? = nil
        ) {
            self.windowID = windowID
            self.pid = pid
            self.screenID = screenID
            self.zoneFrame = zoneFrame
            self.snappedFrame = snappedFrame
            self.sizeBefore = sizeBefore
            self.relativeFrame = relativeFrame
            self.visibleFrame = visibleFrame
            self.pendingRescale = pendingRescale
        }
    }

    private static let persistedSnappedKey = "dragSnapSnappedWindows_v1"

    private var snappedWindows: [CGWindowID: SnappedWindow] = [:]
    /// Snapped windows on inactive desktops whose zoneFrame was rescaled during a display resolution change
    /// and that must be moved once the user switches back to their desktop.
    private var pendingRescaleWindowIDs = Set<CGWindowID>()
    /// Stable ring order per Drag to Snap group key so forward and backward cycling walk all 3+ windows
    /// deterministically and opposite directions are exact inverses even though raising only moves a window to z-index 0.
    private var groupCycleOrders: [String: [CGWindowID]] = [:]
    var spaceIDForScreen: ((String) -> String?)?
    /// A successful snap takes over the original size from Focus Mode.
    var onDidSnapWindow: ((CGWindowID) -> CGSize?)?
    private var pendingGroupCycles: [String: (fromWindowID: CGWindowID, toWindowID: CGWindowID, date: Date)] = [:]
    nonisolated static let pendingCycleLifetime: TimeInterval = 0.35
    
    private var isResizingWindow = false
    private let observeMouseEvents: Bool

    /// Optional test seams for exercising pending rescale enforcement offline.
    var enumerateWindowsProvider: (() -> [WindowInfo])?
    var setFrameHandler: ((CGWindowID, CGRect) -> Void)?
    
    /// Window frames may differ from the requested ones by a point or two after rounding
    private let frameTolerance: CGFloat = 4
    
    // MARK: - Configuration
    
    /// Distance from a screen edge that triggers a snap. Holding a window right at the edge
    /// makes macOS move it to the next desktop, so the zone has to show up before the edge.
    private let edgeTriggerDistance: CGFloat = 40
    
    /// Length of the corner part of each edge, measured from the corner
    private let cornerLength: CGFloat = 100
    
    /// On the left and right edges the corner parts take this share of the screen height
    private let sideCornerFraction: CGFloat = 0.2
    
    /// Minimum drag distance before checking for snap zones
    private let minimumDragDistance: CGFloat = 10
    
    // MARK: - Predefined Snap Zones
    
    private let snapZones: [SnapZone] = [
        SnapZone(edge: .left, resultFrame: CGRect(x: 0, y: 0, width: 0.5, height: 1.0)),
        SnapZone(edge: .right, resultFrame: CGRect(x: 0.5, y: 0, width: 0.5, height: 1.0)),
        SnapZone(edge: .top, resultFrame: CGRect(x: 0, y: 0, width: 1.0, height: 1.0)),
        
        SnapZone(edge: .topLeft, resultFrame: CGRect(x: 0, y: 0.5, width: 0.5, height: 0.5)),
        SnapZone(edge: .topRight, resultFrame: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)),
        SnapZone(edge: .bottomLeft, resultFrame: CGRect(x: 0, y: 0, width: 0.5, height: 0.5)),
        SnapZone(edge: .bottomRight, resultFrame: CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)),
        
        SnapZone(edge: .bottomLeftThird, resultFrame: CGRect(x: 0, y: 0, width: 1.0 / 3, height: 1.0)),
        SnapZone(edge: .bottomCenterThird, resultFrame: CGRect(x: 1.0 / 3, y: 0, width: 1.0 / 3, height: 1.0)),
        SnapZone(edge: .bottomRightThird, resultFrame: CGRect(x: 2.0 / 3, y: 0, width: 1.0 / 3, height: 1.0)),
    ]
    
    // MARK: - Preview Window
    
    private var previewWindow: DragSnapPreviewWindow?
    
    /// Outlines of all layout zones during a drag
    private var zonesWindow: DragSnapZonesWindow?
    
    private var spaceChangeObserver: NSObjectProtocol?

    /// Small layouts to drop the window on, while no layout is chosen for the desktop
    private lazy var layoutPicker = DragSnapLayoutPicker()
    
    // MARK: - Initialization
    
    init(
        accessibilityService: AccessibilityService,
        screenManager: ScreenManager,
        windowManager: WindowManager,
        observeMouseEvents: Bool = true
    ) {
        self.accessibilityService = accessibilityService
        self.screenManager = screenManager
        self.windowManager = windowManager
        self.observeMouseEvents = observeMouseEvents
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            loadPersistedSnappedWindows()
        }
    }
    
    // MARK: - Public Methods
    
    func start(forScreenID screenID: String) {
        guard !activeScreens.contains(screenID) else {
            logger.debug("DragSnapService already active for screen \(screenID)")
            return
        }
        
        logger.info("Starting DragSnapService for screen \(screenID)")
        
        activeScreens.insert(screenID)
        
        if !isActive {
            if observeMouseEvents {
                setupEventMonitors()
            }
            isActive = true
        }
    }
    
    func stop() {
        guard isActive else { return }
        
        logger.info("Stopping DragSnapService for all screens")
        
        removeEventMonitors()
        hidePreview()
        discardOverlayWindows()
        layoutPicker.hide()
        resetDragState()
        activeScreens.removeAll()
        // Visiting a desktop in another mode also stops this service. Keep the saved rings.
        pendingGroupCycles.removeAll()
        isActive = false
    }
    
    func stop(forScreenID screenID: String) {
        guard activeScreens.contains(screenID) else { return }
        
        logger.info("Stopping DragSnapService for screen \(screenID)")
        activeScreens.remove(screenID)
        
        if activeScreens.isEmpty {
            stop()
        }
    }
    
    func isActive(forScreenID screenID: String) -> Bool {
        return activeScreens.contains(screenID)
    }
    
    // MARK: - Groups
    
    /// Groups of 2+ windows snapped to one zone. A window that was moved or resized since is not counted.
    /// - Parameter windowFrames: current frames of the windows on screen (CG coordinates)
    func snapGroups(windowFrames: [CGWindowID: CGRect]) -> [SnapGroup] {
        let inPlace = snappedWindows.filter { windowID, snapped in
            guard activeScreens.contains(snapped.screenID), let frame = windowFrames[windowID] else { return false }
            return isClose(frame, snapped.snappedFrame)
        }
        let byZone = Dictionary(grouping: inPlace) { groupKey(of: $0.value) }
        return byZone.compactMap { key, members in
            guard members.count >= 2, let first = members.first?.value else { return nil }
            let spaceID = spaceIDForScreen?(first.screenID) ?? ""
            return SnapGroup(key: "snap|\(spaceID)|\(key)", screenID: first.screenID, frame: first.zoneFrame, windowIDs: Set(members.map(\.key)))
        }
    }

    /// The indicator, scroll wheel and keyboard all use the same order.
    func snapGroupOrder(groupKey: String, memberIDsInZOrder: [CGWindowID]) -> [CGWindowID] {
        let liveSet = Set(memberIDsInZOrder)
        // A window can disappear from the list for part of a desktop animation.
        // Keep its place in the ring but skip it until it becomes visible again.
        var order = (groupCycleOrders[groupKey] ?? []).filter {
            liveSet.contains($0) || stillSnapped($0, in: groupKey)
        }
        let existing = Set(order)
        order.append(contentsOf: memberIDsInZOrder.filter { !existing.contains($0) })
        groupCycleOrders[groupKey] = order
        return order.filter(liveSet.contains)
    }

    /// Selects the next window in a Drag to Snap group in `direction` using a stable ring order,
    /// handling 3+ windows cleanly in both directions and rapid consecutive presses before CG z-order updates.
    func nextWindowInSnapGroup(
        groupKey: String,
        memberIDsInZOrder: [CGWindowID],
        currentWindowID: CGWindowID,
        direction: CycleDirection,
        now: Date = Date()
    ) -> CGWindowID? {
        guard memberIDsInZOrder.count > 1 else {
            groupCycleOrders.removeValue(forKey: groupKey)
            pendingGroupCycles.removeValue(forKey: groupKey)
            return nil
        }

        let order = snapGroupOrder(groupKey: groupKey, memberIDsInZOrder: memberIDsInZOrder)

        var anchorID = currentWindowID
        if let pending = pendingGroupCycles[groupKey],
           now.timeIntervalSince(pending.date) < Self.pendingCycleLifetime,
           order.contains(pending.toWindowID),
           currentWindowID == pending.fromWindowID {
            anchorID = pending.toWindowID
        }

        let currentIndex = order.firstIndex(of: anchorID) ?? 0
        let nextIndex: Int
        switch direction {
        case .forward:
            nextIndex = (currentIndex + 1) % order.count
        case .backward:
            nextIndex = (currentIndex - 1 + order.count) % order.count
        }
        let nextID = order[nextIndex]
        pendingGroupCycles[groupKey] = (fromWindowID: currentWindowID, toWindowID: nextID, date: now)
        return nextID
    }

    func pruneSnapGroupCycleOrders(activeKeys: Set<String>) {
        groupCycleOrders = groupCycleOrders.filter { key, ids in
            activeKeys.contains(key) || ids.contains { stillSnapped($0, in: key) }
        }
        pendingGroupCycles = pendingGroupCycles.filter { activeKeys.contains($0.key) }
    }

    private func stillSnapped(_ windowID: CGWindowID, in key: String) -> Bool {
        guard let snapped = snappedWindows[windowID] else { return false }
        // The desktop prefix is for the visible group. A hidden member only knows its zone.
        return key.hasSuffix("|\(groupKey(of: snapped))")
    }
    
    private func groupKey(of snapped: SnappedWindow) -> String {
        let zone = snapped.zoneFrame.integral
        return "\(snapped.screenID)|\(Int(zone.minX)),\(Int(zone.minY)),\(Int(zone.width)),\(Int(zone.height))"
    }
    
    private func isClose(_ a: CGRect, _ b: CGRect) -> Bool {
        Self.framesClose(a, b, tolerance: frameTolerance)
    }

    nonisolated static func framesClose(_ a: CGRect, _ b: CGRect, tolerance: CGFloat) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }
    
    /// Resizing a window of a group gives the same frame to the other windows of the group
    private func resizeGroup(ofResized pressed: (windowID: CGWindowID, pid: pid_t, frame: CGRect)) {
        guard let resized = snappedWindows[pressed.windowID],
              isClose(pressed.frame, resized.snappedFrame),
              let newFrame = windowManager.frame(of: pressed.windowID) else { return }
        
        let key = groupKey(of: resized)
        let mates = snappedWindows.filter { windowID, snapped in
            guard windowID != pressed.windowID, groupKey(of: snapped) == key,
                  let frame = windowManager.frame(of: windowID) else { return false }
            return isClose(frame, snapped.snappedFrame)
        }
        guard !mates.isEmpty else { return }
        
        debugLog("DragSnapService", "Resizing group of \(mates.count + 1) windows to \(newFrame)")
        snappedWindows[pressed.windowID]?.snappedFrame = newFrame
        snappedWindows[pressed.windowID]?.zoneFrame = newFrame
        snappedWindows[pressed.windowID]?.relativeFrame = nil
        let liveByID = Dictionary(
            windowManager.enumerateWindows().map { ($0.windowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for (windowID, mate) in mates {
            guard let axWin = resolveAXWindow(for: windowID, snapped: mate, liveByID: liveByID) else { continue }
            guard accessibilityService.setWindowFrame(axWindow: axWin, frame: newFrame, windowID: windowID) else { continue }
            snappedWindows[windowID]?.axWindow = axWin
            snappedWindows[windowID]?.snappedFrame = frame(of: axWin) ?? newFrame
            snappedWindows[windowID]?.zoneFrame = newFrame
            snappedWindows[windowID]?.relativeFrame = nil
        }
        persistSnappedWindows()
        NotificationCenter.default.post(name: .dragSnapGroupsDidChange, object: nil)
    }
    
    /// Filters persisted snapped-window records down to windows that still exist with the same PID
    /// (dropping closed windows or records from before a reboot).
    nonisolated static func livePersistedSnappedWindows(
        _ saved: [SavedSnappedWindow],
        liveWindowPIDs: [CGWindowID: pid_t]
    ) -> [SavedSnappedWindow] {
        saved.filter { liveWindowPIDs[$0.windowID] == $0.pid }
    }

    private func resolveAXWindow(
        for windowID: CGWindowID,
        snapped: SnappedWindow,
        liveByID: [CGWindowID: WindowInfo]? = nil
    ) -> AXUIElement? {
        guard WindowAccess.canControl(pid: snapped.pid) else { return nil }
        if let live = liveByID?[windowID] ?? windowManager.enumerateWindows().first(where: { $0.windowID == windowID }),
           let fresh = accessibilityService.getAXWindow(for: live) {
            return fresh
        }
        return snapped.axWindow
    }

    private func recomputedZoneFrame(
        for snapped: SnappedWindow,
        onScreenID screenID: String,
        from old: CGRect,
        to new: CGRect
    ) -> CGRect {
        if let rel = snapped.relativeFrame, let screen = screenManager.screen(for: screenID) {
            let visible = screenManager.visibleFrame(for: screen)
            let absolute = screenManager.calculateAbsoluteFrame(relativeFrame: rel, in: visible)
            return screenManager.convertToCGCoordinates(frame: absolute, for: screen)
        }
        return screenManager.rescale(snapped.zoneFrame, from: old, to: new)
    }

    func serializedSnappedWindows(visibleByScreen: [String: CGRect]) -> [SavedSnappedWindow] {
        snappedWindows.compactMap { windowID, snapped in
            guard let visible = visibleByScreen[snapped.screenID] else { return nil }
            return SavedSnappedWindow(
                windowID: windowID,
                pid: snapped.pid,
                screenID: snapped.screenID,
                zoneFrame: snapped.zoneFrame,
                snappedFrame: snapped.snappedFrame,
                sizeBefore: snapped.sizeBefore,
                relativeFrame: snapped.relativeFrame,
                visibleFrame: visible,
                pendingRescale: pendingRescaleWindowIDs.contains(windowID) ? true : nil
            )
        }
    }

    @discardableResult
    func restorePersistedSnappedWindows(
        _ saved: [SavedSnappedWindow],
        liveWindowPIDs: [CGWindowID: pid_t],
        visibleByScreen: [String: CGRect]
    ) -> Bool {
        let alive = Self.livePersistedSnappedWindows(saved, liveWindowPIDs: liveWindowPIDs)
        var needsResave = alive.count != saved.count
        for item in alive {
            var snapped = SnappedWindow(
                snappedFrame: item.snappedFrame,
                sizeBefore: item.sizeBefore,
                axWindow: nil,
                pid: item.pid,
                zoneFrame: item.zoneFrame,
                relativeFrame: item.relativeFrame,
                screenID: item.screenID
            )
            if let currentVisible = visibleByScreen[item.screenID], currentVisible != item.visibleFrame {
                snapped.zoneFrame = recomputedZoneFrame(
                    for: snapped,
                    onScreenID: item.screenID,
                    from: item.visibleFrame,
                    to: currentVisible
                )
                pendingRescaleWindowIDs.insert(item.windowID)
                needsResave = true
            } else if item.pendingRescale == true {
                pendingRescaleWindowIDs.insert(item.windowID)
            }
            snappedWindows[item.windowID] = snapped
        }
        return needsResave
    }

    private func persistSnappedWindows() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        let visibleByScreen: [String: CGRect] = Dictionary(
            screenManager.allScreens().map { (screenManager.identifier(for: $0), screenManager.visibleCGFrame(for: $0)) },
            uniquingKeysWith: { first, _ in first }
        )
        let records = serializedSnappedWindows(visibleByScreen: visibleByScreen)
        if records.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.persistedSnappedKey)
            return
        }
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: Self.persistedSnappedKey)
        }
    }

    private func loadPersistedSnappedWindows() {
        guard let data = UserDefaults.standard.data(forKey: Self.persistedSnappedKey),
              let saved = try? JSONDecoder().decode([SavedSnappedWindow].self, from: data),
              !saved.isEmpty else { return }
        let rawList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        var livePIDs: [CGWindowID: pid_t] = [:]
        livePIDs.reserveCapacity(rawList.count)
        for info in rawList {
            if let num = info[kCGWindowNumber as String] as? CGWindowID,
               let pid = info[kCGWindowOwnerPID as String] as? pid_t {
                livePIDs[num] = pid
            }
        }
        let visibleByScreen: [String: CGRect] = Dictionary(
            screenManager.allScreens().map { (screenManager.identifier(for: $0), screenManager.visibleCGFrame(for: $0)) },
            uniquingKeysWith: { first, _ in first }
        )
        let needsResave = restorePersistedSnappedWindows(
            saved,
            liveWindowPIDs: livePIDs,
            visibleByScreen: visibleByScreen
        )
        if needsResave {
            persistSnappedWindows()
        }
        debugLog("DragSnapService", "Restored \(snappedWindows.count) persisted snapped window(s) (\(pendingRescaleWindowIDs.count) pending rescale)")
    }

    /// Partitions snapped windows on a screen into currently visible windows (move immediately
    /// only when the screen's active desktop is in Drag to Snap mode) and hidden-desktop windows
    /// (defer move until the user switches back to their Drag to Snap desktop).
    nonisolated static func partitionRescaleTargets(
        snappedWindowIDs: Set<CGWindowID>,
        visibleWindowIDs: Set<CGWindowID>,
        isDragSnapActiveOnScreen: Bool = true
    ) -> (immediate: Set<CGWindowID>, deferred: Set<CGWindowID>) {
        let deferred = snappedWindowIDs.subtracting(visibleWindowIDs)
        let immediate = isDragSnapActiveOnScreen ? snappedWindowIDs.intersection(visibleWindowIDs) : []
        return (immediate, deferred)
    }

    func hasPendingRescales(forScreenID screenID: String) -> Bool {
        pendingRescaleWindowIDs.contains { snappedWindows[$0]?.screenID == screenID }
    }

    /// Moves the windows snapped on a screen to the same zones after its visible area changed (CG coordinates).
    /// Windows on inactive desktops have their target zone rescaled now and their frame applied on space return.
    func rescaleSnappedWindows(forScreenID screenID: String, from old: CGRect, to new: CGRect) {
        let onScreen = snappedWindows.filter { $0.value.screenID == screenID }
        guard !onScreen.isEmpty else { return }
        let liveWindows = enumerateWindowsProvider?() ?? windowManager.enumerateWindows()
        let liveByID = Dictionary(liveWindows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        let split = Self.partitionRescaleTargets(
            snappedWindowIDs: Set(onScreen.keys),
            visibleWindowIDs: Set(liveByID.keys),
            isDragSnapActiveOnScreen: activeScreens.contains(screenID)
        )
        for (windowID, snapped) in onScreen {
            guard split.immediate.contains(windowID) || split.deferred.contains(windowID) else { continue }
            let zone = recomputedZoneFrame(for: snapped, onScreenID: screenID, from: old, to: new)
            snappedWindows[windowID]?.zoneFrame = zone
            if split.immediate.contains(windowID),
               let axWin = resolveAXWindow(for: windowID, snapped: snapped, liveByID: liveByID),
               accessibilityService.setWindowFrame(axWindow: axWin, frame: zone, windowID: windowID) {
                snappedWindows[windowID]?.axWindow = axWin
                snappedWindows[windowID]?.snappedFrame = frame(of: axWin) ?? zone
                pendingRescaleWindowIDs.remove(windowID)
            } else {
                pendingRescaleWindowIDs.insert(windowID)
            }
        }
        persistSnappedWindows()
        debugLog("DragSnapService", "Rescaled \(onScreen.count) snapped window(s) on \(screenID) (\(split.immediate.count) immediate, \(split.deferred.count) deferred) from \(old) to \(new)")
        NotificationCenter.default.post(name: .dragSnapGroupsDidChange, object: nil)
    }

    /// Seeds a snapped window already awaiting a deferred resolution rescale (for unit tests).
    func seedPendingRescaleForTesting(window: WindowInfo, zoneFrame: CGRect, screenID: String) {
        snappedWindows[window.windowID] = SnappedWindow(
            snappedFrame: window.frame,
            sizeBefore: window.frame.size,
            axWindow: nil,
            pid: window.ownerPID,
            zoneFrame: zoneFrame,
            relativeFrame: nil,
            screenID: screenID
        )
        pendingRescaleWindowIDs.insert(window.windowID)
    }

    /// Seeds a snapped window with a known relative zone frame (for unit tests verifying gap reapply).
    func seedSnappedWindowForTesting(window: WindowInfo, relativeFrame: CGRect, zoneFrame: CGRect, screenID: String) {
        snappedWindows[window.windowID] = SnappedWindow(
            snappedFrame: window.frame,
            sizeBefore: window.frame.size,
            axWindow: nil,
            pid: window.ownerPID,
            zoneFrame: zoneFrame,
            relativeFrame: relativeFrame,
            screenID: screenID
        )
    }

    /// Applies deferred resolution rescales to snapped windows that are now visible on `screenID`,
    /// retrying once after Space transition settles if any windows on `screenID` are still pending.
    func applyPendingRescales(forScreenID screenID: String, allowDelayedRetry: Bool = true) {
        guard activeScreens.contains(screenID), !pendingRescaleWindowIDs.isEmpty else { return }
        let liveWindows = enumerateWindowsProvider?() ?? windowManager.enumerateWindows()
        let liveByID = Dictionary(
            liveWindows.map { ($0.windowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var movedCount = 0
        for windowID in Array(pendingRescaleWindowIDs) {
            guard let snapped = snappedWindows[windowID] else {
                pendingRescaleWindowIDs.remove(windowID)
                continue
            }
            guard snapped.screenID == screenID, liveByID[windowID] != nil else { continue }
            if let setFrameHandler {
                setFrameHandler(windowID, snapped.zoneFrame)
                snappedWindows[windowID]?.snappedFrame = snapped.zoneFrame
                pendingRescaleWindowIDs.remove(windowID)
                movedCount += 1
                continue
            }
            guard let axWin = resolveAXWindow(for: windowID, snapped: snapped, liveByID: liveByID) else { continue }
            guard accessibilityService.setWindowFrame(axWindow: axWin, frame: snapped.zoneFrame, windowID: windowID) else { continue }
            snappedWindows[windowID]?.axWindow = axWin
            snappedWindows[windowID]?.snappedFrame = frame(of: axWin) ?? snapped.zoneFrame
            pendingRescaleWindowIDs.remove(windowID)
            movedCount += 1
        }
        if movedCount > 0 {
            if observeMouseEvents {
                persistSnappedWindows()
            }
            debugLog("DragSnapService", "Applied deferred resolution rescale to \(movedCount) snapped window(s) on \(screenID)")
            NotificationCenter.default.post(name: .dragSnapGroupsDidChange, object: nil)
        }
        if allowDelayedRetry && hasPendingRescales(forScreenID: screenID) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, self.activeScreens.contains(screenID) else { return }
                self.applyPendingRescales(forScreenID: screenID, allowDelayedRetry: false)
            }
        }
    }

    nonisolated struct SnappedGapCandidate: Equatable {
        let windowID: CGWindowID
        let screenID: String
        let snappedFrame: CGRect
        let zoneFrame: CGRect
        let relativeFrame: CGRect?
    }

    nonisolated struct SnappedGapUpdate: Equatable {
        let windowID: CGWindowID
        let targetFrame: CGRect
    }

    /// Plans which snapped windows on `screenID` should be repositioned after gap settings change.
    /// Windows that are off-screen (including on other desktops), manually moved/resized, or
    /// already at the target frame are skipped.
    nonisolated static func gapRepositionTargets(
        forScreenID screenID: String,
        snapped: [SnappedGapCandidate],
        visibleFrames: [CGWindowID: CGRect],
        frameTolerance: CGFloat = 4,
        targetFrame: (CGRect) -> CGRect
    ) -> [SnappedGapUpdate] {
        snapped.compactMap { candidate in
            guard candidate.screenID == screenID,
                  let relativeFrame = candidate.relativeFrame,
                  let currentFrame = visibleFrames[candidate.windowID],
                  framesClose(currentFrame, candidate.snappedFrame, tolerance: frameTolerance) else {
                return nil
            }
            let updatedFrame = targetFrame(relativeFrame)
            guard !framesClose(updatedFrame, candidate.zoneFrame, tolerance: 0.5) else {
                return nil
            }
            return SnappedGapUpdate(windowID: candidate.windowID, targetFrame: updatedFrame)
        }
    }

    /// Recomputes and applies frames for visible snapped windows on `screenID` after gap settings change.
    func reapplyGaps(forScreenID screenID: String) {
        guard activeScreens.contains(screenID),
              let screen = screenManager.screen(for: screenID) else { return }

        let liveWindows = enumerateWindowsProvider?() ?? windowManager.enumerateWindows()
        let visibleFrames = Dictionary(
            liveWindows.map { ($0.windowID, $0.frame) },
            uniquingKeysWith: { first, _ in first }
        )
        let screenFrame = screenManager.visibleFrame(for: screen)
        let candidates = snappedWindows.map { windowID, snapped in
            SnappedGapCandidate(
                windowID: windowID,
                screenID: snapped.screenID,
                snappedFrame: snapped.snappedFrame,
                zoneFrame: snapped.zoneFrame,
                relativeFrame: snapped.relativeFrame
            )
        }
        let updates = Self.gapRepositionTargets(
            forScreenID: screenID,
            snapped: candidates,
            visibleFrames: visibleFrames,
            frameTolerance: frameTolerance
        ) { relativeFrame in
            let absoluteFrame = screenManager.calculateAbsoluteFrame(relativeFrame: relativeFrame, in: screenFrame)
            return screenManager.convertToCGCoordinates(frame: absoluteFrame, for: screen)
        }
        guard !updates.isEmpty else { return }

        let liveByID = Dictionary(
            liveWindows.map { ($0.windowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var movedCount = 0
        for update in updates {
            guard let snapped = snappedWindows[update.windowID] else { continue }
            if let setFrameHandler {
                setFrameHandler(update.windowID, update.targetFrame)
                snappedWindows[update.windowID]?.zoneFrame = update.targetFrame
                snappedWindows[update.windowID]?.snappedFrame = update.targetFrame
                movedCount += 1
                continue
            }
            guard WindowAccess.canControl(pid: snapped.pid), AppResponsiveness.isResponding(snapped.pid),
                  let axWin = resolveAXWindow(for: update.windowID, snapped: snapped, liveByID: liveByID) else { continue }
            guard accessibilityService.setWindowFrame(axWindow: axWin, frame: update.targetFrame, windowID: update.windowID) else { continue }
            snappedWindows[update.windowID]?.axWindow = axWin
            snappedWindows[update.windowID]?.zoneFrame = update.targetFrame
            snappedWindows[update.windowID]?.snappedFrame = frame(of: axWin) ?? update.targetFrame
            movedCount += 1
        }
        guard movedCount > 0 else { return }
        if observeMouseEvents {
            persistSnappedWindows()
        }
        debugLog("DragSnapService", "Reapplied gaps to \(movedCount) snapped window(s) on \(screenID)")
        NotificationCenter.default.post(name: .dragSnapGroupsDidChange, object: nil)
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
        
        spaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.discardOverlayWindows()
            }
        }
        
        logger.debug("Event monitors set up")
    }
    
    // MARK: - Workaround: the preview and zone outlines stay on the desktop where they were first shown
    // Their windows are .stationary without .canJoinAllSpaces, so macOS keeps them on that desktop:
    // hiding and showing them again on another desktop leaves them invisible there.
    // WindowHighlightService.recreateForNewSpace() does the same for the active window border.
    /// Drops the windows on a desktop change. The next drag creates new ones on the current desktop.
    private func discardOverlayWindows() {
        previewWindow?.remove()
        previewWindow = nil
        zonesWindow?.hide()
        zonesWindow = nil
    }
    
    private func removeEventMonitors() {
        if let observer = spaceChangeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            spaceChangeObserver = nil
        }
        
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
            // Pressing or releasing ⌥ without moving the mouse turns the zones off or on right away
            if isDragging {
                updateSnapZone(for: NSEvent.mouseLocation)
            }
        default:
            break
        }
    }
    
    private func handleMouseDown(_ event: NSEvent) {
        dragStartPosition = NSEvent.mouseLocation
        isNotWindowDrag = false
        pressedWindow = windowUnderCursor()
    }
    
    private func handleMouseDragged(_ event: NSEvent) {
        guard let startPos = dragStartPosition else { return }
        
        let currentPos = NSEvent.mouseLocation
        let dragDistance = hypot(currentPos.x - startPos.x, currentPos.y - startPos.y)
        
        if dragDistance > minimumDragDistance && !isDragging && !isNotWindowDrag {
            switch windowDragState() {
            case .moved(let frame):
                beginDrag(currentFrame: frame)
            case .resized:
                isNotWindowDrag = true
                isResizingWindow = true
            case .still:
                if pressedWindow == nil || WindowManager.pointerMovedPastGiveUpDistance(from: startPos) {
                    isNotWindowDrag = true
                }
            }
        }
        
        if isDragging {
            updateSnapZone(for: currentPos)
        }
    }
    
    private func handleMouseUp(_ event: NSEvent) {
        if isDragging, let zone = currentSnapZone, let pressed = pressedWindow,
           let window = windowManager.enumerateWindows().first(where: { $0.windowID == pressed.windowID }) {
            applySnap(window: window, to: zone)
            if case .pickerZone = zone.edge {
                var shown = Set(UserDefaults.standard.stringArray(forKey: "shownHints") ?? [])
                if shown.insert(DragSnapLayoutPicker.pickerHintID).inserted {
                    UserDefaults.standard.set(Array(shown).sorted(), forKey: "shownHints")
                }
            }
        } else if isDragging, currentSnapZone == nil, NSEvent.modifierFlags.contains(.option) {
            HintKeyStore.recordCompletedUse(of: .snapFreeKey)
        } else if isResizingWindow, let pressed = pressedWindow {
            resizeGroup(ofResized: pressed)
        }
        
        hidePreview()
        layoutPicker.hide()
        resetDragState()
    }
    
    // MARK: - Window Detection
    
    /// The topmost normal window under the cursor. Works for inactive windows too:
    /// when the button goes down on them, their app is not frontmost yet.
    private func windowUnderCursor() -> (windowID: CGWindowID, pid: pid_t, frame: CGRect)? {
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }
        let mouse = NSEvent.mouseLocation
        let point = CGPoint(x: mouse.x, y: primaryHeight - mouse.y)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  pid != ownPID || TourSandboxWindows.contains(windowID),
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.contains(point) else { continue }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0 { continue }
            return (windowID, pid, frame)
        }
        return nil
    }
    
    private enum WindowDragState {
        case still
        case moved(CGRect)
        case resized
    }
    
    /// Compares the pressed window with its frame at mouse down.
    /// Dragging a window edge moves its origin too, so a changed size means a resize, not a drag.
    private func windowDragState() -> WindowDragState {
        guard let pressed = pressedWindow,
              let currentFrame = windowManager.frame(of: pressed.windowID) else { return .still }
        
        let sizeChanged = abs(currentFrame.width - pressed.frame.width) > 1
            || abs(currentFrame.height - pressed.frame.height) > 1
        if sizeChanged { return .resized }
        if currentFrame.origin != pressed.frame.origin { return .moved(currentFrame) }
        return .still
    }
    
    /// Kept cheap: it runs in the middle of the drag, and the preview must follow right away.
    /// The window details and its AX element are looked up only when the window is dropped.
    private func beginDrag(currentFrame: CGRect) {
        guard let pressed = pressedWindow else { return }
        guard WindowAccess.canControl(pid: pressed.pid) else {
            isNotWindowDrag = true
            return
        }
        if let bundleID = AppBundleLookup.bundleIdentifier(for: NSRunningApplication(processIdentifier: pressed.pid)),
           windowManager.ignoredBundleIdentifiers.contains(bundleID) {
            isNotWindowDrag = true
            return
        }
        
        isDragging = true
        logger.debug("Window drag detected: windowID=\(pressed.windowID)")
        
        restoreSizeIfSnapped(windowID: pressed.windowID, currentFrame: currentFrame)
    }
    
    /// A snapped window that is dragged away gets back the size it had before the snap.
    /// The point under the cursor stays at the same place in the title bar.
    private func restoreSizeIfSnapped(windowID: CGWindowID, currentFrame: CGRect) {
        pendingRescaleWindowIDs.remove(windowID)
        guard let snapped = snappedWindows.removeValue(forKey: windowID) else { return }
        persistSnappedWindows()
        NotificationCenter.default.post(name: .dragSnapGroupsDidChange, object: nil)
        let stillSnapped = abs(currentFrame.width - snapped.snappedFrame.width) <= 2
            && abs(currentFrame.height - snapped.snappedFrame.height) <= 2
        guard stillSnapped,
              let pid = pressedWindow?.pid,
              let primaryHeight = NSScreen.screens.first?.frame.height,
              let axWindow = resolveAXWindow(for: windowID, snapped: snapped) else { return }
        
        let mouse = NSEvent.mouseLocation
        let cursor = CGPoint(x: mouse.x, y: primaryHeight - mouse.y)
        let fraction = currentFrame.width > 0 ? (cursor.x - currentFrame.minX) / currentFrame.width : 0.5
        let size = snapped.sizeBefore
        let origin = CGPoint(x: cursor.x - fraction * size.width, y: currentFrame.minY)
        
        logger.debug("Restoring size \(size.width)x\(size.height) after unsnap")
        sizeBeforeSnap = size
        // The pointer is still moving. Don't wait for a stationary frame here.
        guard accessibilityService.allowsWindowControl, WindowAccess.canControl(pid: pid), AppResponsiveness.isResponding(pid) else { return }
        _ = WindowFrameWriter.withoutAnimations(pid: pid) {
            WindowFrameWriter.write(axWindow, from: currentFrame, to: CGRect(origin: origin, size: size))
        }
    }
    
    // MARK: - Snap Zone Detection
    
    /// Returns true whenever the active snap target changed in screen, edge, or relative coordinates,
    /// so crossing directly from Zone 1 on Display 1 into a differently sized Zone 1 on Display 2
    /// always updates `currentSnapZone` before mouse-up.
    nonisolated static func shouldUpdateCurrentSnapZone(
        previousZone: SnapZone?,
        previousScreenID: String?,
        newZone: SnapZone,
        newScreenID: String
    ) -> Bool {
        previousScreenID != newScreenID || previousZone != newZone
    }

    func applyDetectedSnapZone(_ newZone: SnapZone?, onScreenID screenID: String, previewScreen: NSScreen? = nil) {
        let previousScreenID = currentDragScreenID
        currentDragScreenID = screenID

        if let zone = newZone {
            if Self.shouldUpdateCurrentSnapZone(
                previousZone: currentSnapZone,
                previousScreenID: previousScreenID,
                newZone: zone,
                newScreenID: screenID
            ) {
                logger.debug("Snap zone detected on screen \(screenID): \(zone.displayName)")
                currentSnapZone = zone
            }
            if let previewScreen {
                showPreview(for: zone, on: previewScreen)
            }
        } else {
            if currentSnapZone != nil {
                logger.debug("Left snap zone on screen \(screenID)")
                hidePreview()
            }
            currentSnapZone = nil
        }
    }

    private func updateSnapZone(for mousePosition: CGPoint) {
        // NSEvent.mouseLocation returns AppKit coordinates (bottom-left origin)
        guard let screen = screenManager.screenAppKit(at: mousePosition) else {
            currentSnapZone = nil
            currentDragScreenID = nil
            hidePreview()
            layoutPicker.hide()
            return
        }
        
        let screenID = screenManager.identifier(for: screen)
        
        guard activeScreens.contains(screenID) else {
            currentSnapZone = nil
            currentDragScreenID = nil
            hidePreview()
            layoutPicker.hide()
            return
        }
        
        // ⌥ moves the window freely. With a layout chosen, the zone under the cursor takes the window, as in Manual.
        let newZone: SnapZone?
        if NSEvent.modifierFlags.contains(.option) {
            zonesWindow?.hide()
            layoutPicker.hide()
            newZone = nil
        } else if let zones = layoutZones?(screen), !zones.isEmpty {
            layoutPicker.hide()
            newZone = layoutZone(at: mousePosition, zones: zones, on: screen)
        } else {
            zonesWindow?.hide()
            let showsPickerCaption = showsHints &&
                !(UserDefaults.standard.stringArray(forKey: "shownHints") ?? []).contains(DragSnapLayoutPicker.pickerHintID)
            let extraLayouts = pickerCustomLayouts?() ?? []
            layoutPicker.show(in: screenManager.visibleFrame(for: screen), extraLayouts: extraLayouts, showsCaption: showsPickerCaption)
            if layoutPicker.contains(mousePosition) {
                newZone = layoutPicker.pick(at: mousePosition).map {
                    SnapZone(edge: .pickerZone(layout: $0.layout, zone: $0.zone), resultFrame: $0.relativeFrame)
                }
            } else {
                _ = layoutPicker.pick(at: mousePosition)
                let detectedEdge = detectEdge(mousePosition: mousePosition, screen: screen)
                newZone = snapZones.first { $0.edge == detectedEdge }
            }
        }
        
        applyDetectedSnapZone(newZone, onScreenID: screenID, previewScreen: screen)
    }
    
    /// The layout zone under the cursor, or the nearest one when the cursor is in a gap.
    /// Shows the outlines of all zones, so it is clear where the window can go.
    private func layoutZone(at mousePosition: CGPoint, zones: [CGRect], on screen: NSScreen) -> SnapZone? {
        let visible = screenManager.visibleFrame(for: screen)
        let frames = zones.map { screenManager.calculateAbsoluteFrame(relativeFrame: $0, in: visible) }
        
        let zonesWindow = self.zonesWindow ?? DragSnapZonesWindow()
        self.zonesWindow = zonesWindow
        
        let containing = frames.indices.filter { frames[$0].contains(mousePosition) }
        let index = containing.min { frames[$0].width * frames[$0].height < frames[$1].width * frames[$1].height }
            ?? frames.indices.min {
                hypot(frames[$0].midX - mousePosition.x, frames[$0].midY - mousePosition.y)
                    < hypot(frames[$1].midX - mousePosition.x, frames[$1].midY - mousePosition.y)
            }
        zonesWindow.show(zones: frames, on: screen.frame, activeIndex: index)
        guard let index else { return nil }
        return SnapZone(edge: .layoutZone(index), resultFrame: zones[index])
    }
    
    /// Uses the full screen frame: the pointer can reach the menu bar and the Dock,
    /// while the snapped window still goes into the visible frame.
    private func detectEdge(mousePosition: CGPoint, screen: NSScreen) -> SnapEdge {
        let frame = screen.frame
        let x = mousePosition.x
        let y = mousePosition.y
        
        let fromLeft = x - frame.minX
        let fromRight = frame.maxX - x
        let fromTop = frame.maxY - y
        let fromBottom = y - frame.minY
        
        let nearLeft = fromLeft <= edgeTriggerDistance
        let nearRight = fromRight <= edgeTriggerDistance
        let nearTop = fromTop <= edgeTriggerDistance
        let nearBottom = fromBottom <= edgeTriggerDistance
        
        // Corners on the side edges are measured from the visible frame: the Dock and the menu bar
        // would otherwise eat most of them, and the bottom corner could only be hit at the very bottom
        if nearLeft || nearRight {
            let visible = screenManager.visibleFrame(for: screen)
            let sideCorner = max(cornerLength, visible.height * sideCornerFraction)
            if visible.maxY - y <= sideCorner { return nearLeft ? .topLeft : .topRight }
            if y - visible.minY <= sideCorner { return nearLeft ? .bottomLeft : .bottomRight }
            return nearLeft ? .left : .right
        }
        
        if nearTop {
            if fromLeft <= cornerLength { return .topLeft }
            if fromRight <= cornerLength { return .topRight }
            return .top
        }
        
        if nearBottom {
            if fromLeft <= cornerLength { return .bottomLeft }
            if fromRight <= cornerLength { return .bottomRight }
            let third = frame.width / 3
            if fromLeft < third { return .bottomLeftThird }
            if fromLeft < 2 * third { return .bottomCenterThird }
            return .bottomRightThird
        }
        
        return .none
    }
    
    // MARK: - Preview Window
    
    private func showPreview(for zone: SnapZone, on screen: NSScreen) {
        let screenFrame = screenManager.visibleFrame(for: screen)
        let absoluteFrame = screenManager.calculateAbsoluteFrame(
            relativeFrame: zone.resultFrame,
            in: screenFrame
        )
        
        let preview = previewWindow ?? DragSnapPreviewWindow()
        previewWindow = preview
        let hint = DragHint.dragSnap(showsHints: showsHints, learnedKeys: HintKeyStore.learnedKeys())
        preview.showPreview(
            frame: absoluteFrame,
            on: screen.frame,
            growingFrom: preview.isShowing ? nil : draggedWindowFrameAppKit(),
            hint: hint
        )
    }
    
    private func draggedWindowFrameAppKit() -> CGRect? {
        guard let windowID = pressedWindow?.windowID,
              let frame = windowManager.frame(of: windowID),
              let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }
        return CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }
    
    private func hidePreview() {
        previewWindow?.hidePreview()
        zonesWindow?.hide()
    }
    
    // MARK: - Snap Application
    
    private func applySnap(window: WindowInfo, to zone: SnapZone) {
        let targetScreen: NSScreen
        if let screenID = currentDragScreenID,
           let screen = screenManager.screen(for: screenID) {
            targetScreen = screen
        } else {
            targetScreen = screenManager.activeScreen()
        }
        
        let screenID = screenManager.identifier(for: targetScreen)
        logger.info("Applying snap: window \(window.windowID) to \(zone.displayName) on screen \(screenID)")
        
        let screenFrame = screenManager.visibleFrame(for: targetScreen)
        let absoluteFrame = screenManager.calculateAbsoluteFrame(
            relativeFrame: zone.resultFrame,
            in: screenFrame
        )
        let cgFrame = screenManager.convertToCGCoordinates(frame: absoluteFrame, for: targetScreen)

        let isPickerSnap: Bool
        if case .pickerZone = zone.edge {
            isPickerSnap = true
        } else {
            isPickerSnap = false
        }

        if TourSandboxWindows.contains(window.windowID) {
            _ = TourSandboxWindows.shared.setCGFrame(cgFrame, for: window.windowID)
            NotificationCenter.default.post(name: .dragSnapDidSnap, object: nil, userInfo: ["fromPicker": isPickerSnap])
            if isPickerSnap {
                NotificationCenter.default.post(name: .dragSnapDidSnapFromPicker, object: nil)
            }
            return
        }
        
        guard let axWindow = accessibilityService.getAXWindow(for: window) else {
            logger.warning("Failed to snap window: no AX element")
            return
        }
        
        guard accessibilityService.setWindowFrame(axWindow: axWindow, frame: cgFrame, windowID: window.windowID) else { return }
        let beforeFocus = onDidSnapWindow?(window.windowID)
        let sizeBefore = sizeBeforeSnap ?? beforeFocus ?? pressedWindow?.frame.size ?? window.frame.size
        
        let actualFrame = frame(of: axWindow) ?? cgFrame
        let snapped = SnappedWindow(
            snappedFrame: actualFrame, sizeBefore: sizeBefore, axWindow: axWindow,
            pid: window.ownerPID, zoneFrame: cgFrame, relativeFrame: zone.resultFrame, screenID: screenID
        )
        snappedWindows[window.windowID] = snapped
        pendingRescaleWindowIDs.remove(window.windowID)
        if snappedWindows.count > 200 {
            snappedWindows = snappedWindows.filter { windowManager.frame(of: $0.key) != nil }
            pendingRescaleWindowIDs.formIntersection(snappedWindows.keys)
        }
        persistSnappedWindows()
        let sameZone = snappedWindows.values.filter { groupKey(of: $0) == groupKey(of: snapped) }.count
        debugLog("DragSnapService", "Snapped window \(window.windowID) (\(window.ownerName)) to \(zone.displayName) \(cgFrame) on \(screenID), got \(actualFrame); \(sameZone) snapped window(s) in this zone")
        NotificationCenter.default.post(name: .dragSnapDidSnap, object: nil, userInfo: ["fromPicker": isPickerSnap])
        if isPickerSnap {
            NotificationCenter.default.post(name: .dragSnapDidSnapFromPicker, object: nil)
        }
        NotificationCenter.default.post(name: .dragSnapGroupsDidChange, object: nil)
    }

    /// Snaps a window programmatically (for example via CLI or `rapto://move/slot/<n>`)
    /// into a relative zone frame on `targetScreen`, recording it so gap updates, rescaling,
    /// and Drag to Snap grouping treat it identically to a dragged snap.
    func snapWindow(_ window: WindowInfo, toRelativeFrame relativeFrame: CGRect, on targetScreen: NSScreen) -> Bool {
        let screenID = screenManager.identifier(for: targetScreen)
        let screenFrame = screenManager.visibleFrame(for: targetScreen)
        let absoluteFrame = screenManager.calculateAbsoluteFrame(relativeFrame: relativeFrame, in: screenFrame)
        let cgFrame = screenManager.convertToCGCoordinates(frame: absoluteFrame, for: targetScreen)

        guard let axWindow = accessibilityService.getAXWindow(for: window) else {
            logger.warning("Failed to snap window programmatically: no AX element")
            return false
        }

        guard accessibilityService.setWindowFrame(axWindow: axWindow, frame: cgFrame, windowID: window.windowID) else {
            logger.warning("Failed to snap window programmatically: AX frame update failed")
            return false
        }
        let beforeFocus = onDidSnapWindow?(window.windowID)
        let sizeBefore = snappedWindows[window.windowID]?.sizeBefore ?? beforeFocus ?? window.frame.size

        let actualFrame = frame(of: axWindow) ?? cgFrame
        let snapped = SnappedWindow(
            snappedFrame: actualFrame,
            sizeBefore: sizeBefore,
            axWindow: axWindow,
            pid: window.ownerPID,
            zoneFrame: cgFrame,
            relativeFrame: relativeFrame,
            screenID: screenID
        )
        snappedWindows[window.windowID] = snapped
        pendingRescaleWindowIDs.remove(window.windowID)
        if snappedWindows.count > 200 {
            snappedWindows = snappedWindows.filter { windowManager.frame(of: $0.key) != nil }
            pendingRescaleWindowIDs.formIntersection(snappedWindows.keys)
        }
        persistSnappedWindows()
        NotificationCenter.default.post(name: .dragSnapDidSnap, object: nil, userInfo: ["fromPicker": false])
        NotificationCenter.default.post(name: .dragSnapGroupsDidChange, object: nil)
        return true
    }
    
    /// Right after a frame change the window list still reports the old frame; the window itself answers at once
    private func frame(of axWindow: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionRef, let sizeRef else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionRef as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
    
    // MARK: - State Reset
    
    private func resetDragState() {
        isDragging = false
        isNotWindowDrag = false
        isResizingWindow = false
        pressedWindow = nil
        sizeBeforeSnap = nil
        dragStartPosition = nil
        currentSnapZone = nil
        currentDragScreenID = nil
    }
}
