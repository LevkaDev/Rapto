//
//  AutoTilingService.swift
//  Rapto
//
//  Handles automatic window tiling functionality (Yabai/Aerospace-style).
//  Automatically arranges all windows according to the selected grid template.
//  
//  Slot assignments are read from WindowLayoutManager, the single source of truth.
//
//  KNOWN ISSUE: Space Switch Race Condition
//  When switching between Spaces with different modes (e.g., Auto-tiling on Space 1,
//  Drag-to-Snap on Space 2), there's a brief moment where CGWindowListCopyWindowInfo()
//  returns windows from BOTH Spaces. This happens because:
//  1. CGWindowList is a low-level API that shows real-time WindowServer state
//  2. NSWorkspace.activeSpaceDidChangeNotification arrives AFTER the switch completes
//  3. Even with animations disabled, the notification is async
//  
//  Mitigation: redistribution pauses for 0.8 sec after a Space change, windows that
//  Accessibility cannot reach are filtered out, and a window change must still be there
//  after a short verify delay (see checkForWindowChanges). The verify delay adds about
//  0.2 sec latency to the timer-driven auto-tiling response.
//  

import Foundation
import AppKit
import Combine
import os.log

private let logger = Logger(subsystem: "app.rapto.mac", category: "AutoTilingService")

@MainActor
class AutoTilingService: ObservableObject {
    
    // MARK: - Properties
    
    /// Whether the service is active on any screen
    @Published private(set) var isActive: Bool = false
    
    private var activeScreens: Set<String> = []
    
    /// Template of the screen that was laid out most recently
    @Published private(set) var activeTemplate: GridTemplate?
    
    private var screenTemplates: [String: GridTemplate] = [:]
    
    @Published private(set) var managedWindowCount: Int = 0
    
    /// Dynamic auto-tiling preferences (template per window count)
    var preferences: AutoTilingPreferences = .default
    
    var allTemplates: [GridTemplate] = []
    
    /// Callback to get per-screen max windows (returns nil to use global preferences.maxWindows)
    var getMaxWindowsForScreen: ((String) -> Int?)? = nil
    
    // MARK: - Dependencies
    
    private let accessibilityService: AccessibilityService
    private let screenManager: ScreenManager
    private let windowManager: WindowManager
    
    /// Reference to unified layout manager (single source of truth)
    private weak var layoutManager: WindowLayoutManager?
    
    private var workspaceObservers: [NSObjectProtocol] = []
    private var windowCheckTimer: Timer?
    
    // MARK: - Window Cache
    
    /// Per-screen cache of known eligible window IDs for change detection
    /// Always use filterEligibleWindows() before updating this cache
    /// Using per-screen cache prevents cross-monitor redistribution when windows change on one screen
    private var knownWindowIDsPerScreen: [String: Set<CGWindowID>] = [:]

    /// Windows that already stood on a display at an earlier check and have been on screen since.
    /// Follow App to Monitor is for windows that just opened: one of these was moved, so it stays.
    private var seenWindowIDs: Set<CGWindowID> = []

    /// Windows that have been in the Dock. They aren't new when they come back either.
    private var minimizedWindowIDs: Set<CGWindowID> = []

    /// One request per screen while a desktop change or a display transfer settles.
    /// A nil value requests a live refresh without a saved layout.
    private var pendingRedistributions: [String: String?] = [:]

    // MARK: - Workaround: Full-screen entry before the desktop changes
    // Cause: A player can leave the tiling list before macOS announces its full-screen Space.
    // Context: Keep both slots intact for the outgoing desktop's save. The regular window
    // check retries after syncing Spaces. Bound the wait in case the transition is cancelled.
    private var fullScreenEntries: [String: (window: WindowInfo, deadline: ContinuousClock.Instant)] = [:]

    private func deferForFullScreenEntry(on screenID: String, visibleIDs: Set<CGWindowID>) -> Bool {
        guard fullScreenReturns[screenID] == nil, let layoutManager else { return false }
        let state = layoutManager.state(forScreenID: screenID)
        let missing = state.slots.flatMap(\.windows).filter { !visibleIDs.contains($0.windowID) }
        guard !missing.isEmpty else { return false }
        let previous = fullScreenEntries[screenID]
        let now = ContinuousClock.now
        // Allow one Space animation and a half-second window check, without extending on retries.
        let deadline = previous?.deadline ?? now + .seconds(1.2)
        guard now < deadline, let screen = screenManager.screen(for: screenID) else { return false }

        // During the animation AX and a single-window lookup can both miss the player.
        // The full window list already has the display bounds while the slot still has the old frame.
        let display = screenManager.convertToCGCoordinates(frame: screen.frame, for: screen).integral
        let candidates = Dictionary(missing.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        let priorPlayer = previous.map { Member($0.window) }
        for row in fullScreenWindowList() {
            guard let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let window = candidates[id],
                  row[kCGWindowOwnerPID as String] as? pid_t == window.ownerPID else { continue }
            let bounds = (row[kCGWindowBounds as String] as? NSDictionary).flatMap {
                CGRect(dictionaryRepresentation: $0)
            }
            guard priorPlayer == Member(window) || bounds?.integral == display
                || accessibilityService.isWindowFullScreen(window) else { continue }
            fullScreenEntries[screenID] = (window, deadline)
            queueRedistribution(forScreenID: screenID)
            return true
        }
        return false
    }

    // MARK: - Workaround: Incomplete window lists after full-screen video
    // Cause: A player can still be classified as full screen after its desktop reappears.
    // Context: Keep the saved slots until the player returns or the window check times out.

    private struct FullScreenReturn {
        let spaceID: String
        let deadline: ContinuousClock.Instant
        var confirmExtraWindowsAfter: ContinuousClock.Instant?
    }
    private var fullScreenReturns: [String: FullScreenReturn] = [:]
    var windowsOnOtherDesktops: ((Set<CGWindowID>, String) -> Set<CGWindowID>)?

    func beginFullScreenReturn(forScreenID screenID: String, spaceID: String, now: ContinuousClock.Instant = .now) {
        guard activeScreens.contains(screenID) else { return }
        // Allow for the desktop animation and a stale two-second classification.
        // The regular window check retries every half second without extending this deadline.
        fullScreenReturns[screenID] = FullScreenReturn(spaceID: spaceID, deadline: now + .seconds(3.5))
    }

    private func shouldWaitForFullScreenReturn(
        _ restore: FullScreenReturn, screenID: String, saved: SavedLayoutInfo,
        eligibleIDs: Set<CGWindowID>, layoutManager: WindowLayoutManager
    ) -> Bool {
        let now = ContinuousClock.now
        guard now < restore.deadline, WindowInfo.currentBootTime > 0,
              saved.bootTime == WindowInfo.currentBootTime else { return false }
        let expected = Set(saved.slots.flatMap { $0.groupWindowIDs ?? [] })
        guard !expected.isEmpty else { return false }
        let missing = expected.subtracting(eligibleIDs)
        if !missing.isEmpty {
            // Closing the player or switching away while it stays on its own
            // full-screen desktop should let the remaining windows tile immediately.
            let live = missing.intersection(layoutManager.existingWindowIDs())
            guard !live.isEmpty else { return false }
            let elsewhere = windowsOnOtherDesktops?(live, screenID) ?? []
            return !live.isSubset(of: elsewhere)
        }
        // An extra video surface can briefly coexist with the original player.
        guard eligibleIDs != expected else { return false }
        if let confirmAfter = restore.confirmExtraWindowsAfter { return now < confirmAfter }
        fullScreenReturns[screenID]?.confirmExtraWindowsAfter = now + .milliseconds(350)
        return true
    }

    /// Two visits to the same desktop can have different layouts. Only invalidate the
    /// screen that switched, even though the animation timer is shared by all screens.
    private var desktopGenerations: [String: UInt64] = [:]
    var currentSpaceIDForScreen: ((String) -> String?)?
    var syncSpacesBeforeRedistribution: (() -> Bool)?

    func desktopGeneration(forScreenID screenID: String) -> UInt64 {
        desktopGenerations[screenID, default: 0]
    }

    func invalidateDesktopWork(forScreenID screenID: String) {
        desktopGenerations[screenID, default: 0] &+= 1
        fullScreenEntries.removeValue(forKey: screenID)
        fullScreenReturns.removeValue(forKey: screenID)
        dockGroups.removeValue(forKey: screenID)
        frameChecks.removeValue(forKey: screenID)
        pendingRedistributions.removeValue(forKey: screenID)
        redistributeWorkItems.removeValue(forKey: screenID)?.cancel()
    }

    /// Visible area (CG coordinates) each screen's slots were laid out for
    private var slotsVisibleFrame: [String: CGRect] = [:]
    /// Gap settings each screen's slots were laid out with
    private var slotsGaps: [String: ScreenManager.GapSettings] = [:]
    /// Pre-pause gap settings for saved layout frames that still need rescaling on the next saved-layout restore,
    /// keyed by `"\(spaceID)|\(screenID)"` so switching desktops before the 600 ms restore never loses them.
    private var pendingSavedGapsByDesktop: [String: ScreenManager.GapSettings] = [:]
    /// Monotonic token bumped on `stop()` so delayed tasks from before a pause cannot fire after a fast resume.
    private var lifecycleGeneration: UInt64 = 0
    private let observeSystemEvents: Bool

    /// Optional test/dependency seams (default to live system services when nil).
    var enumerateWindowsProvider: (() -> [WindowInfo])?
    var fullScreenWindowList: () -> [[String: Any]] = WindowLayoutManager.allWindowRows
    var frontmostAppPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    var keyboardFocusID: ((pid_t) -> CGWindowID?)?
    var isWindowEligibleOverride: ((WindowInfo) -> Bool)?
    var batchSetFramesHandler: (([AccessibilityService.BatchFrameTarget]) -> [CGWindowID: Bool])?
    /// Window positions are temporary: during a drag, a desktop move or while macOS shows the desktop.
    var windowMoveInProgress: () -> Bool
    
    private let redistributeDebounceDelay: TimeInterval = 0.15
    
    /// Per-screen debounce work items to allow independent redistribution
    private var redistributeWorkItems: [String: DispatchWorkItem] = [:]
    
    // MARK: - Snap-back on drag
    
    private var mouseUpMonitor: Any?
    
    /// Disables snap-back while true. Nothing sets it at present
    private var snapBackDisabled: Bool = false

    /// When the last drag ended in a swap. Only that mouse up skips the snap-back
    private var lastSwapDropAt: Date?
    
    /// Flag to pause redistribution during Space changes (prevents race conditions)
    private var spaceChangeInProgress: Bool = false
    
    // MARK: - Callbacks
    
    var onWindowsRedistributed: ((_ windows: [WindowInfo]) -> Void)?

    /// Called after one or more windows snapped back to their Auto-tiling slot (CG slot frame, screenID).
    var onWindowSnappedBack: ((CGRect, String) -> Void)?

    /// Called with `true` right before a batch window move starts and `false` once it completes.
    var onLayoutTransition: ((Bool) -> Void)? = nil
    /// Called when a layout assignment finishes without physically moving any windows,
    /// so an active-window border hidden while waiting for a slot appears right away.
    var onLayoutSettled: (() -> Void)? = nil
    
    var isFollowAppToMonitorEnabled: (() -> Bool)? = nil

    /// Floating windows stay out of the layout
    var isWindowFloating: ((CGWindowID) -> Bool)?

    /// A window in focus mode keeps its slot but is shown at the focus frame, so snap-back leaves it to focus mode
    var isWindowFocused: ((CGWindowID) -> Bool)?
    var onFocusedWindowReleased: ((WindowInfo) -> Void)?
    /// Called when redistribution updates the slot frame behind a focused window (e.g. deferred gap change).
    var onFocusedWindowSlotFrameUpdated: ((CGWindowID, CGRect) -> Void)?
    /// Any layout change ends focus mode on that desktop; a desktop switch does not
    var onFocusEnded: ((CGWindowID) -> Void)?

    /// The layout a window floated out of, by slot index
    private struct FloatedLayout {
        let templateID: UUID
        let visibleFrame: CGRect
        let gaps: ScreenManager.GapSettings
        let slots: [(frame: CGRect, windowIDs: [CGWindowID])]
    }
    private var floatedLayouts: [CGWindowID: FloatedLayout] = [:]
    /// Read by redistributeWindows while a floating window comes back
    private var returningFloatedLayout: FloatedLayout?

    // A minimized window takes no space in the live layout. Keep only its place in
    // the cycle, scoped to this visit to the desktop and this layout zone.
    private struct Member: Hashable {
        let id: CGWindowID
        let pid: pid_t

        init(_ window: WindowInfo) {
            id = window.windowID
            pid = window.ownerPID
        }
    }

    private enum FrameCheck {
        case departed
        case aligned(slot: CGRect)
        case displaced(slot: CGRect, frame: CGRect)
    }

    private var frameChecks: [String: [Member: FrameCheck]] = [:]

    private func forgetFrameCheck(_ windowID: CGWindowID) {
        for screen in frameChecks.keys {
            frameChecks[screen] = frameChecks[screen]?.filter { $0.key.id != windowID }
        }
    }

    private struct DockGroup {
        var order: [Member] = []
        var minimized: Set<Member> = []

        /// Reinsert each returning member after the previous surviving neighbor.
        /// Start from a live member so that cycling while others are away still wins.
        func inserting(_ returning: Set<Member>, into live: [Member]) -> [Member] {
            guard !returning.isEmpty, let pivot = order.firstIndex(where: live.contains) else { return live }
            var result = live
            var insertion = 0
            for member in order[pivot...] + order[..<pivot] {
                if let index = result.firstIndex(of: member) {
                    insertion = index + 1
                } else if returning.contains(member) {
                    result.insert(member, at: insertion)
                    insertion += 1
                }
            }
            return result
        }
    }

    private var dockGroups: [String: [UUID: DockGroup]] = [:]
    
    // MARK: - Initialization
    
    init(
        accessibilityService: AccessibilityService,
        screenManager: ScreenManager,
        windowManager: WindowManager,
        layoutManager: WindowLayoutManager? = nil,
        observeSystemEvents: Bool = true
    ) {
        self.accessibilityService = accessibilityService
        self.screenManager = screenManager
        self.windowManager = windowManager
        self.layoutManager = layoutManager
        self.observeSystemEvents = observeSystemEvents
        windowMoveInProgress = {
            observeSystemEvents && (SpaceBarController.isDrivingMouse || NSEvent.pressedMouseButtons & 1 != 0
                || MissionControlWatcher.shared.isDesktopShown)
        }
    }
    
    func setLayoutManager(_ manager: WindowLayoutManager) {
        self.layoutManager = manager
    }
    
    deinit {
        // Cleanup handled in stop()
    }
    
    // MARK: - Public Methods
    
    func start(with template: GridTemplate, forScreenID screenID: String) {
        guard !activeScreens.contains(screenID) else {
            redistributeWindows(forScreenID: screenID)
            return
        }
        
        logger.info("Starting AutoTilingService for screen \(screenID)")
        
        screenTemplates[screenID] = template
        activeScreens.insert(screenID)
        
        if !isActive {
            if observeSystemEvents {
                setupWorkspaceObservers()
                setupMouseMonitor()
            }
            isActive = true
        }
        
        activeTemplate = template
        redistributeWindows(forScreenID: screenID)
    }
    
    /// Start auto-tiling with dynamic template selection for a specific screen
    /// - Parameters:
    ///   - skipInitialRedistribute: If true, skips the initial redistribute (used when restoring saved layout)
    ///   - savedSpaceID: Optional space ID whose saved layout windows should be preserved while waking from App Nap
    func startDynamic(forScreenID screenID: String, skipInitialRedistribute: Bool = false, savedSpaceID: String? = nil) {
        guard !activeScreens.contains(screenID) else {
            if !skipInitialRedistribute {
                redistributeWindows(forScreenID: screenID, savedSpaceID: savedSpaceID)
            }
            return
        }
        
        logger.info("Starting AutoTilingService with dynamic selection for screen \(screenID)")
        
        activeScreens.insert(screenID)
        
        if !isActive {
            if observeSystemEvents {
                setupWorkspaceObservers()
                setupMouseMonitor()
            }
            isActive = true
        }
        
        if !skipInitialRedistribute {
            redistributeWindows(forScreenID: screenID, savedSpaceID: savedSpaceID)
        } else {
            // Update known windows cache ONLY for this screen (not all screens)
            // This prevents overwriting other screens' caches and breaking their removal detection
            updateKnownWindowsForScreen(screenID, savedSpaceID: savedSpaceID)
            if let screen = screenManager.screen(for: screenID) {
                slotsVisibleFrame[screenID] = screenManager.visibleCGFrame(for: screen)
                slotsGaps[screenID] = screenManager.currentGaps
            }
        }
    }
    
    private func updateKnownWindowsForScreen(_ screenID: String, savedSpaceID: String? = nil) {
        guard let screen = screenManager.screen(for: screenID) else { return }
        
        let savedLayout = savedSpaceID.flatMap { layoutManager?.loadSavedLayoutInfo(forSpaceID: $0, screenID: screenID) }
        let preservedIDs = preservedWindowIDs(forScreenID: screenID)
        let currentWindows = enumerateWindowsProvider?() ?? windowManager.enumerateWindows()
        let eligibleWindows: [WindowInfo]
        if let isWindowEligibleOverride {
            eligibleWindows = filterWindowsOnScreen(currentWindows, screen: screen).filter(isWindowEligibleOverride)
        } else {
            let filteredWindows = filterEligibleWindows(currentWindows, savedLayout: savedLayout)
            let windowsOnScreen = filterWindowsOnScreen(filteredWindows, screen: screen)
            eligibleWindows = windowsOnScreen.filter {
                isAccessibleOrPreserved($0, knownIDs: preservedIDs, savedLayout: savedLayout)
            }
        }
        
        knownWindowIDsPerScreen[screenID] = Set(eligibleWindows.map { $0.windowID })
        logger.debug("Updated known windows cache for screen \(screenID): \(eligibleWindows.count) windows")
    }
    
    func stop() {
        guard isActive else { return }
        
        logger.info("Stopping AutoTilingService for all screens")
        lifecycleGeneration &+= 1
        
        removeWorkspaceObservers()
        removeMouseMonitor()
        
        for (_, workItem) in redistributeWorkItems {
            workItem.cancel()
        }
        redistributeWorkItems.removeAll()
        
        for screenID in activeScreens {
            invalidateDesktopWork(forScreenID: screenID)
            layoutManager?.clearLayout(forScreenID: screenID)
        }
        if layoutManager?.operationMode == .redistributing {
            layoutManager?.setMode(.idle)
        }
        
        activeTemplate = nil
        screenTemplates.removeAll()
        knownWindowIDsPerScreen.removeAll()
        seenWindowIDs.removeAll()
        minimizedWindowIDs.removeAll()
        pendingRedistributions.removeAll()
        spaceChangeInProgress = false
        _ = nextSpaceChangeGeneration()
        slotsVisibleFrame.removeAll()
        slotsGaps.removeAll()
        pendingSavedGapsByDesktop.removeAll()
        activeScreens.removeAll()
        managedWindowCount = 0
        isActive = false
    }
    
    func stop(forScreenID screenID: String) {
        guard activeScreens.contains(screenID) else { return }
        
        logger.info("Stopping AutoTilingService for screen \(screenID)")
        
        activeScreens.remove(screenID)
        screenTemplates.removeValue(forKey: screenID)
        knownWindowIDsPerScreen.removeValue(forKey: screenID)
        invalidateDesktopWork(forScreenID: screenID)
        slotsVisibleFrame.removeValue(forKey: screenID)
        slotsGaps.removeValue(forKey: screenID)
        // Intentionally preserve pendingSavedGapsByDesktop across desktop mode switches (e.g. Auto A -> None B -> Auto A).
        layoutManager?.clearLayout(forScreenID: screenID)
        
        if activeScreens.isEmpty {
            let preservedGaps = pendingSavedGapsByDesktop
            stop()
            pendingSavedGapsByDesktop = preservedGaps
        }
    }
    
    func isActive(forScreenID screenID: String) -> Bool {
        return activeScreens.contains(screenID)
    }
    
    func redistributeNow() {
        for screenID in activeScreens {
            redistributeWindows(forScreenID: screenID)
        }
    }
    
    func redistributeNow(forScreenID screenID: String) {
        redistributeWindows(forScreenID: screenID)
    }

    /// Reapplies updated gap settings on an Auto-tiling screen while preserving custom slot proportions.
    func reapplyGaps(forScreenID screenID: String, from previousGaps: ScreenManager.GapSettings) {
        if slotsGaps[screenID] == nil {
            slotsGaps[screenID] = previousGaps
        }
        redistributeWindows(forScreenID: screenID)
    }

    static func desktopGapKey(screenID: String, spaceID: String) -> String {
        "\(spaceID)|\(screenID)"
    }

    /// Records the pre-pause gap settings for `(screenID, spaceID)` so delayed or later saved-layout
    /// restores rescale saved frames cleanly to `screenManager.currentGaps`.
    func setPendingSavedGaps(_ gaps: ScreenManager.GapSettings, forScreenID screenID: String, spaceID: String) {
        let key = Self.desktopGapKey(screenID: screenID, spaceID: spaceID)
        if pendingSavedGapsByDesktop[key] == nil {
            pendingSavedGapsByDesktop[key] = gaps
        }
    }

    func pendingSavedGaps(forScreenID screenID: String, spaceID: String) -> ScreenManager.GapSettings? {
        pendingSavedGapsByDesktop[Self.desktopGapKey(screenID: screenID, spaceID: spaceID)]
    }

    func consumePendingSavedGaps(forScreenID screenID: String, spaceID: String) -> ScreenManager.GapSettings? {
        pendingSavedGapsByDesktop.removeValue(forKey: Self.desktopGapKey(screenID: screenID, spaceID: spaceID))
    }

    func allPendingSavedGaps() -> [String: ScreenManager.GapSettings] {
        pendingSavedGapsByDesktop
    }

    func restorePendingSavedGaps(_ entries: [String: ScreenManager.GapSettings]) {
        for (key, gaps) in entries where pendingSavedGapsByDesktop[key] == nil {
            pendingSavedGapsByDesktop[key] = gaps
        }
    }

    /// Clears cached references to a deleted custom template. Returns active screen IDs
    /// that were using that template so callers can retile them immediately.
    @discardableResult
    func handleDeletedTemplate(id deletedID: UUID) -> [String] {
        let canonical = PredefinedTemplates.canonicalID(for: deletedID)
        if let activeTemplate, PredefinedTemplates.canonicalID(for: activeTemplate.id) == canonical {
            self.activeTemplate = nil
        }
        var affectedScreens: [String] = []
        for (screenID, template) in screenTemplates where PredefinedTemplates.canonicalID(for: template.id) == canonical {
            affectedScreens.append(screenID)
        }
        for screenID in affectedScreens {
            screenTemplates.removeValue(forKey: screenID)
        }
        floatedLayouts = floatedLayouts.filter { PredefinedTemplates.canonicalID(for: $0.value.templateID) != canonical }
        return affectedScreens.filter { activeScreens.contains($0) }
    }
    
    /// Forget a window that left the layout (floated), so its slot stays empty instead of
    /// being read as a closed window and collapsed
    func forgetWindow(_ windowID: CGWindowID) {
        discardDockPositions([windowID])
        forgetFrameCheck(windowID)
        for screenID in knownWindowIDsPerScreen.keys {
            knownWindowIDsPerScreen[screenID]?.remove(windowID)
        }
    }

    /// Drops any remembered pre-float Auto Tiling snapshot for `windowID` (used when the window
    /// is explicitly moved into another layout or unfloated on a different desktop).
    func forgetFloatedLayout(for windowID: CGWindowID) {
        floatedLayouts.removeValue(forKey: windowID)
    }

    /// Pure state transition updating per-screen known window sets after an explicit placement
    /// such as `rapto move slot`: removes `windowID` from all other screens and inserts it on
    /// `screenID` when `screenID` is active in Auto Tiling.
    nonisolated static func syncKnownWindow(
        _ knownByScreen: inout [String: Set<CGWindowID>],
        windowID: CGWindowID,
        onScreenID screenID: String,
        activeScreens: Set<String>
    ) {
        for otherScreenID in knownByScreen.keys where otherScreenID != screenID {
            knownByScreen[otherScreenID]?.remove(windowID)
        }
        if activeScreens.contains(screenID) {
            knownByScreen[screenID, default: []].insert(windowID)
        }
    }

    /// Marks `windowID` as already tracked on `screenID` (and drops it from other screens' known sets)
    /// after an explicit placement such as `rapto move slot`, so periodic Auto Tiling checks do not
    /// misclassify it as a newly opened window and redirect it to another display.
    func markWindowKnown(_ windowID: CGWindowID, onScreenID screenID: String) {
        discardDockPositions([windowID])
        forgetFrameCheck(windowID)
        Self.syncKnownWindow(
            &knownWindowIDsPerScreen,
            windowID: windowID,
            onScreenID: screenID,
            activeScreens: activeScreens
        )
    }

    /// Call before the window leaves its slot, so unfloating can bring this layout back
    func rememberLayout(beforeFloating windowID: CGWindowID, forScreenID screenID: String) {
        guard activeScreens.contains(screenID),
              let state = layoutManager?.state(forScreenID: screenID),
              let template = state.template,
              let screen = screenManager.screen(for: screenID) else { return }
        let visible = slotsVisibleFrame[screenID] ?? screenManager.visibleCGFrame(for: screen)
        let gaps = slotsGaps[screenID] ?? screenManager.currentGaps
        let slots = state.slots.sorted { $0.index < $1.index }.map { (frame: $0.frame, windowIDs: $0.windows.map(\.windowID)) }
        floatedLayouts[windowID] = FloatedLayout(templateID: template.id, visibleFrame: visible, gaps: gaps, slots: slots)
    }

    /// The remaining windows take the floating window's place right away
    func retileAfterFloating(_ windowID: CGWindowID, forScreenID screenID: String) {
        forgetWindow(windowID)
        leaveFocusMode(onScreenID: screenID)
        redistributeWindows(forScreenID: screenID)
    }

    /// With the same windows tiled as when it floated, the old layout comes back as it was;
    /// otherwise the window joins as a new one
    func retileAfterUnfloating(_ windowID: CGWindowID, forScreenID screenID: String) {
        leaveFocusMode(onScreenID: screenID)
        returningFloatedLayout = floatedLayouts.removeValue(forKey: windowID)
        redistributeWindows(forScreenID: screenID)
        returningFloatedLayout = nil
    }

    @discardableResult
    private func placeOnCurrentDisplay(_ window: WindowInfo, frame: CGRect, screenID: String) -> Bool {
        guard let screen = screenManager.screen(for: screenID) else { return false }
        let bounds = screenManager.convertToCGCoordinates(frame: screen.frame, for: screen)
        let target = AccessibilityService.BatchFrameTarget(
            window: window, axWindow: nil, frame: frame, displayBounds: bounds, stayOnDisplay: true
        )
        let results = batchSetFramesHandler?([target]) ?? accessibilityService.batchSetWindowFrames([target])
        guard results[window.windowID] == true else { return false }
        let placed = accessibilityService.expectedFrame(frame, windowID: window.windowID)
        layoutManager?.updateWindowFrame(window.windowID, newFrame: placed, forScreenID: screenID)
        return true
    }

    /// The focused window goes back to its slot, so a layout that changes under it doesn't leave it covering the others
    private func leaveFocusMode(onScreenID screenID: String) {
        guard let layoutManager, isWindowFocused != nil else { return }
        let slots = layoutManager.state(forScreenID: screenID).slots
        guard slots.contains(where: { $0.windows.contains { isWindowFocused?($0.windowID) == true } }) else { return }
        let currentWindows = windowManager.enumerateWindows()
        for slot in slots {
            for slotWindow in slot.windows where isWindowFocused?(slotWindow.windowID) == true {
                debugLog("AutoTiling", " Layout changes on \(screenID): window \(slotWindow.windowID) leaves focus mode")
                onFocusEnded?(slotWindow.windowID)
                if let window = currentWindows.first(where: { $0.windowID == slotWindow.windowID }) {
                    placeOnCurrentDisplay(window, frame: slot.frame, screenID: screenID)
                }
            }
        }
    }

    /// Update known window IDs without triggering redistribution
    /// Call this when switching Spaces to prevent false "window changed" detections
    /// - Parameter onlyLaidOut: Leave out windows that a screen's layout doesn't hold, so the window
    ///   check tiles them. A window dragged onto a screen while a Space change settled is one of them
    func updateKnownWindowsWithoutRedistribute(onlyLaidOut: Bool = false) {
        let currentWindows = windowManager.enumerateWindows()
        let eligibleWindows = filterEligibleWindows(currentWindows)
        
        for screenID in activeScreens {
            guard let screen = screenManager.screen(for: screenID) else { continue }
            let preservedIDs = preservedWindowIDs(forScreenID: screenID)
            let windowsOnScreen = filterWindowsOnScreen(eligibleWindows, screen: screen)
            let accessibleWindows = windowsOnScreen.filter {
                isAccessibleOrPreserved($0, knownIDs: preservedIDs)
            }
            var laidOut: Set<CGWindowID>?
            if onlyLaidOut, let state = layoutManager?.state(forScreenID: screenID), state.isActive {
                laidOut = Set(state.slots.flatMap(\.windows).map(\.windowID))
            }
            let known = Self.knownWindowIDs(onScreen: Set(accessibleWindows.map { $0.windowID }), laidOut: laidOut)
            if known.count < accessibleWindows.count {
                debugLog("AutoTiling", " \(accessibleWindows.count - known.count) window(s) on screen \(screenID) are outside its layout, the window check will tile them")
            }
            knownWindowIDsPerScreen[screenID] = known
        }
        
        let totalCount = knownWindowIDsPerScreen.values.reduce(0) { $0 + $1.count }
        logger.debug("Updated known windows cache without redistribute: \(totalCount) windows across \(self.activeScreens.count) screens")
    }
    
    /// Windows the change check takes as already handled: all on the screen, or only those its layout holds
    nonisolated static func knownWindowIDs(onScreen: Set<CGWindowID>, laidOut: Set<CGWindowID>?) -> Set<CGWindowID> {
        guard let laidOut else { return onScreen }
        return onScreen.intersection(laidOut)
    }
    
    /// Layouts of other screens that lost a window to this one: saved and their indicators updated
    var onWindowsLeftScreens: ((Set<String>) -> Void)?

    /// The destination can finish tiling before the source verifies its window list.
    /// Forget a transferred ID so a quick return is detected, but keep the source's
    /// refresh pending until its next check. A saved desktop restore takes priority.
    private func recordDepartures(of windowIDs: Set<CGWindowID>, arrivingOn destination: String) {
        discardDockPositions(windowIDs, except: destination)
        for source in activeScreens where source != destination {
            guard let known = knownWindowIDsPerScreen[source], !known.isDisjoint(with: windowIDs) else { continue }
            knownWindowIDsPerScreen[source]?.subtract(windowIDs)
            queueRedistribution(forScreenID: source)
        }
    }

    /// A window that arrived on this screen leaves the layout of the screen it came from,
    /// or it would stay in two layouts and that screen would keep its slot
    func takeFromOtherScreens(_ windowIDs: Set<CGWindowID>, into screenID: String) {
        discardDockPositions(windowIDs, except: screenID)
        guard let layoutManager else { return }
        var left: Set<String> = []
        for windowID in windowIDs {
            for otherScreenID in layoutManager.screensWithActiveLayouts where otherScreenID != screenID {
                if layoutManager.removeWindow(windowID, forScreenID: otherScreenID) != nil {
                    debugLog("AutoTiling", " Window \(windowID) arrived on screen \(screenID), removed from the layout of \(otherScreenID)")
                    left.insert(otherScreenID)
                }
            }
        }
        if !left.isEmpty {
            recordDepartures(of: windowIDs, arrivingOn: screenID)
            onWindowsLeftScreens?(left)
        }
    }

    /// Runs work that met another layout operation once that one is done. Gives up after 3 seconds
    private func retryWhenLayoutIsFree(forScreenID screenID: String, _ work: @escaping @MainActor () -> Void) {
        let capturedGen = lifecycleGeneration
        let desktop = desktopGeneration(forScreenID: screenID)
        Task { @MainActor [weak self] in
            for _ in 0..<15 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self, self.lifecycleGeneration == capturedGen, self.activeScreens.contains(screenID),
                      self.desktopGeneration(forScreenID: screenID) == desktop else { return }
                if self.layoutManager?.canPerform(operation: .redistributing) == true {
                    work()
                    return
                }
            }
        }
    }
    
    /// End of a Space change pause: refresh the known windows and run what was asked for meanwhile
    private func finishSpaceChangePause() {
        spaceChangeInProgress = false
        guard isActive else { return }
        updateKnownWindowsWithoutRedistribute(onlyLaidOut: true)
        runPendingRedistributions()
    }

    private func queueRedistribution(forScreenID screenID: String, savedSpaceID: String? = nil) {
        // A live refresh must not replace a saved layout requested for this same visit.
        if savedSpaceID != nil || pendingRedistributions[screenID] == nil {
            pendingRedistributions.updateValue(savedSpaceID, forKey: screenID)
        }
    }

    func runPendingRedistributions() {
        // Keep the request queued while a drag can still change its destination.
        guard !spaceChangeInProgress, !pendingRedistributions.isEmpty, !windowMoveInProgress() else { return }
        // A sync can deliver another switch synchronously and invalidate pending work.
        guard syncSpacesBeforeRedistribution?() != false, isActive, !spaceChangeInProgress else { return }
        let pending = pendingRedistributions
        pendingRedistributions.removeAll()
        for (screenID, savedSpaceID) in pending {
            redistributeWindows(forScreenID: screenID, savedSpaceID: savedSpaceID)
        }
    }
    
    /// Each Space change gets a number: only the latest one ends the pause, so the timer of
    /// the first of two quick switches doesn't resume tiling in the middle of the second one.
    private var spaceChangeGeneration = 0
    
    private func nextSpaceChangeGeneration() -> Int {
        spaceChangeGeneration += 1
        return spaceChangeGeneration
    }
    
    var isPausedForSpaceChange: Bool { spaceChangeInProgress }
    
    /// Pause redistribution until the Space switch animation is over, then refresh the known windows
    func pauseUntilSpaceSettles(nanoseconds: UInt64) {
        spaceChangeInProgress = true
        let generation = nextSpaceChangeGeneration()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard let self, generation == self.spaceChangeGeneration else { return }
            self.finishSpaceChangePause()
            logger.debug("Space change complete - resumed auto-tiling")
        }
    }
    
    /// The drag that is ending swaps windows, so its mouse up must not snap them back.
    /// The next drag snaps back as usual, however soon it comes.
    func skipSnapBackForCurrentDrop() {
        lastSwapDropAt = Date()
    }

    // MARK: - Workspace Observers
    
    private func setupWorkspaceObservers() {
        let workspace = NSWorkspace.shared
        let notificationCenter = workspace.notificationCenter
        
        let launchObserver = notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if let app {
                logger.debug("App launched: \(app.localizedName ?? "unknown")")
            }
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                let capturedGen = self.lifecycleGeneration
                self.scheduleRedistribution()
                guard let app, app.activationPolicy == .regular else { return }
                // A launched app answers Accessibility only after a moment
                for delay in [0.3, 1.5, 3.0] {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard self.isActive, self.lifecycleGeneration == capturedGen, !app.isTerminated else { return }
                    self.observeWindows(of: app.processIdentifier)
                }
            }
        }
        workspaceObservers.append(launchObserver)
        
        let terminateObserver = notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if let app {
                logger.debug("App terminated: \(app.localizedName ?? "unknown")")
            }
            guard let self else { return }
            Task { @MainActor [weak self] in
                if let app { self?.stopObservingWindows(of: app.processIdentifier) }
                self?.scheduleRedistribution()
            }
        }
        workspaceObservers.append(terminateObserver)
        
        let activateObserver = notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                
                // A drag can activate the window before it reaches its destination.
                guard !self.spaceChangeInProgress, !self.windowMoveInProgress(), UserSession.isActive else {
                    logger.debug("Skipping activation check - Space change in progress or session in background")
                    return
                }
                
                let currentWindows = self.windowManager.enumerateWindows()
                let filteredWindows = self.filterEligibleWindows(currentWindows)
                
                for screenID in self.activeScreens {
                    guard let screen = self.screenManager.screen(for: screenID) else { continue }
                    let windowsOnScreen = self.filterWindowsOnScreen(filteredWindows, screen: screen)
                    let currentIDs = Set(windowsOnScreen.map { $0.windowID })
                    let knownIDs = self.knownWindowIDsPerScreen[screenID] ?? []
                    
                    if currentIDs != knownIDs {
                        logger.debug("Activate observer: window count changed on screen \(screenID) (\(knownIDs.count) -> \(currentIDs.count))")
                        self.scheduleRedistribution(forScreenID: screenID)
                    }
                }
                // Don't update knownWindowIDsPerScreen here - let redistributeWindows do it
                // This prevents false updates when redistribute is skipped
            }
        }
        workspaceObservers.append(activateObserver)
        
        let screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            logger.info("Screen parameters changed, redistributing")
            guard let self else { return }
            Task { @MainActor [weak self] in
                self?.scheduleRedistribution()
            }
        }
        workspaceObservers.append(screenObserver)
        
        let unhideObserver = notificationCenter.addObserver(
            forName: NSWorkspace.didUnhideApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            logger.debug("App unhidden, redistributing")
            guard let self else { return }
            Task { @MainActor [weak self] in
                self?.scheduleRedistribution()
            }
        }
        workspaceObservers.append(unhideObserver)
        
        // Observe Space changes - pause redistribution to avoid race conditions
        // When Space changes, windows from other Spaces may briefly appear in the window list
        let spaceChangeObserver = notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Set flag SYNCHRONOUSLY before any async work
            // This prevents the timer (0.5 sec interval) from triggering redistribute during Space animation
            // Using MainActor.assumeIsolated because we're on .main queue (MainActor context)
            MainActor.assumeIsolated {
                guard let self else { return }
                self.spaceChangeInProgress = true
                logger.debug("Space change detected - pausing auto-tiling SYNCHRONOUSLY")
                
                for (_, workItem) in self.redistributeWorkItems {
                    workItem.cancel()
                }
                self.redistributeWorkItems.removeAll()
                
                // Pause for Space animation to complete
                // macOS Space switch animation is typically 0.5-0.7 sec
                self.pauseUntilSpaceSettles(nanoseconds: 800_000_000) // 0.8 sec
            }
        }
        workspaceObservers.append(spaceChangeObserver)
        
        // Timer to detect new windows or minimized/unminimized windows
        // This catches cases that notifications miss (new windows within existing apps, minimize/unminimize)
        // Check per-screen to avoid cross-monitor redistribution
        // 0.5s interval balances responsiveness vs CPU usage (isWindowAccessible uses heavy AX calls)
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.checkForWindowChanges(verifyDelay: 0.2)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        windowCheckTimer = timer

        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            observeWindows(of: app.processIdentifier)
        }
        
        logger.debug("Workspace observers set up")
    }

    /// Set while a check runs, so the timer and a window notification don't check at the same time
    private var isCheckingWindows = false
    /// A window notification came during a check that may have looked before the change
    private var recheckRequested = false

    /// Compares each screen's windows with the known ones and lays the screen out again when they changed.
    /// The change has to still be there after `verifyDelay`: windows of other desktops flash by during a switch
    private func checkForWindowChanges(verifyDelay: TimeInterval) async {
        guard isActive, UserSession.isActive else { return }
        guard !isCheckingWindows else {
            recheckRequested = true
            return
        }
        guard !spaceChangeInProgress else {
            logger.debug("Skipping window check - Space change in progress")
            return
        }
        isCheckingWindows = true
        runPendingRedistributions()
        if isActive && !spaceChangeInProgress {
            await compareWindowsWithKnown(verifyDelay: verifyDelay)
        }
        isCheckingWindows = false
        if recheckRequested {
            recheckRequested = false
            await checkForWindowChanges(verifyDelay: 0.05)
        }
    }

    func observeDisplayMove(windowID: CGWindowID, pid: pid_t, frame: CGRect) {
        guard isActive, !spaceChangeInProgress, !windowMoveInProgress(), let layoutManager else { return }
        for screenID in activeScreens where knownWindowIDsPerScreen[screenID]?.contains(windowID) == true {
            guard let screen = screenManager.screen(for: screenID) else { continue }
            let bounds = screenManager.convertToCGCoordinates(frame: screen.frame, for: screen)
            guard !bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) else { continue }
            let slots = layoutManager.state(forScreenID: screenID).slots
            if let window = slots.lazy.flatMap(\.windows).first(where: {
                $0.windowID == windowID && $0.ownerPID == pid
            }) {
                frameChecks[screenID, default: [:]][Member(window)] = .departed
            }
        }
    }

    private func restoreReturnedWindows(on screenID: String, windows: [WindowInfo]) {
        guard screenManager.screenCount > 1, !spaceChangeInProgress,
              !windowMoveInProgress(), !ResizeEchoGate.shared.isClosed,
              pendingRedistributions[screenID] == nil,
              let layoutManager, layoutManager.canPerform(operation: .snappingBack) else { return }
        let state = layoutManager.state(forScreenID: screenID)
        let previous = frameChecks[screenID] ?? [:]
        var next: [Member: FrameCheck] = [:]
        var returns: [(WindowInfo, CGRect)] = []
        for window in windows {
            let member = Member(window)
            guard isWindowFocused?(member.id) != true, isWindowFloating?(member.id) != true,
                  let slot = state.slots.first(where: { $0.windows.contains { Member($0) == member } })
            else { continue }
            let expected = accessibilityService.expectedFrame(slot.frame, windowID: member.id)
            if AccessibilityService.framesMatch(window.frame, expected) {
                next[member] = .aligned(slot: slot.frame)
                continue
            }
            switch previous[member] {
            case .departed:
                break
            case .aligned(let target), .displaced(let target, _):
                // Some apps move and resize twice between polls without an AX move.
                // Require a previously confirmed slot, a shift beyond the same 4 pt
                // tolerance as snap-back, and two matching samples of a smaller window.
                guard target == slot.frame,
                      hypot(window.frame.minX - expected.minX, window.frame.minY - expected.minY) > 4,
                      window.frame.width < slot.frame.width - 4 || window.frame.height < slot.frame.height - 4
                else { continue }
                guard case .displaced(_, let last) = previous[member], last == window.frame else {
                    next[member] = .displaced(slot: slot.frame, frame: window.frame)
                    continue
                }
            case nil:
                continue
            }
            returns.append((window, slot.frame))
        }

        // Re-arm only on a confirmed placement or a new departure. Never keep
        // asking an app that refused a size to accept it on every timer tick.
        if !returns.isEmpty {
            let desktop = desktopGeneration(forScreenID: screenID)
            guard syncSpacesBeforeRedistribution?() != false, activeScreens.contains(screenID),
                  !spaceChangeInProgress, desktopGeneration(forScreenID: screenID) == desktop,
                  pendingRedistributions[screenID] == nil, layoutManager.canPerform(operation: .snappingBack)
            else { return }
            if let currentSpaceIDForScreen {
                guard let space = currentSpaceIDForScreen(screenID), state.belongsTo(spaceID: space) else { return }
            }
        }
        frameChecks[screenID] = next
        for (window, frame) in returns {
            debugLog("AutoTiling", "Restoring returned window \(window.windowID) to its slot")
            placeOnCurrentDisplay(window, frame: frame, screenID: screenID)
        }
    }

    /// Call before a check handles new windows. On a display with Auto Tiling they are not known yet.
    /// A window that was sent to its app's display but is not there yet still counts as new.
    private func updateSeenWindows(_ windows: [WindowInfo]) {
        for screen in screenManager.allScreens() {
            let screenID = screenManager.identifier(for: screen)
            var onScreen = Set(filterWindowsOnScreen(windows, screen: screen).map(\.windowID))
            if activeScreens.contains(screenID) {
                onScreen.formIntersection(knownWindowIDsPerScreen[screenID] ?? [])
            }
            seenWindowIDs.formUnion(onScreen)
        }
        seenWindowIDs.formIntersection(windows.map(\.windowID))
    }

    func compareWindowsWithKnown(verifyDelay: TimeInterval) async {
        // A window being dragged is between screens; it is handled after the drop
        guard !windowMoveInProgress() else { return }
        func snapshot() -> [WindowInfo] {
            let windows = enumerateWindowsProvider?() ?? windowManager.enumerateWindows()
            return isWindowEligibleOverride.map { windows.filter($0) } ?? filterEligibleWindows(windows)
        }
        var filteredWindows = snapshot()
        // macOS can start showing the desktop while the windows are being read
        guard !windowMoveInProgress() else { return }
        updateSeenWindows(filteredWindows)
        
        for screenID in self.activeScreens {
            guard pendingRedistributions[screenID] == nil,
                  let screen = self.screenManager.screen(for: screenID) else { continue }
            
            let preservedIDs = self.preservedWindowIDs(forScreenID: screenID)
            let windowsOnScreen = self.filterWindowsOnScreen(filteredWindows, screen: screen)
            // Filter by accessibility to exclude windows on other Spaces, while keeping
            // already-tiled windows whose app is temporarily waking from App Nap
            let eligibleWindows = windowsOnScreen.filter {
                isWindowEligibleOverride != nil || self.isAccessibleOrPreserved($0, knownIDs: preservedIDs)
            }
            let currentIDs = Set(eligibleWindows.map { $0.windowID })
            let knownIDs = self.knownWindowIDsPerScreen[screenID] ?? []
            
            if currentIDs != knownIDs {
                let changed = knownIDs.symmetricDifference(currentIDs)
                for window in filteredWindows where changed.contains(window.windowID) {
                    observeDisplayMove(windowID: window.windowID, pid: window.ownerPID, frame: window.frame)
                }
                logger.debug("Window count changed on screen \(screenID) (\(knownIDs.count) -> \(currentIDs.count)), verifying...")
                let capturedGen = self.lifecycleGeneration
                let desktop = desktopGeneration(forScreenID: screenID)
                
                try? await Task.sleep(nanoseconds: UInt64(verifyDelay * 1_000_000_000))
                
                guard self.isActive, self.lifecycleGeneration == capturedGen, !self.spaceChangeInProgress, !self.windowMoveInProgress() else { return }
                // The next display must not consume a departure observed during
                // this wait using a frame captured before the wait.
                filteredWindows = snapshot()
                guard !self.windowMoveInProgress() else { return }
                guard self.activeScreens.contains(screenID),
                      self.desktopGeneration(forScreenID: screenID) == desktop,
                      self.pendingRedistributions[screenID] == nil,
                      let verifyScreen = self.screenManager.screen(for: screenID) else { continue }
                
                let verifyPreservedIDs = self.preservedWindowIDs(forScreenID: screenID)
                let verifyOnScreen = self.filterWindowsOnScreen(filteredWindows, screen: verifyScreen)
                let verifyEligible = verifyOnScreen.filter {
                    isWindowEligibleOverride != nil || self.isAccessibleOrPreserved($0, knownIDs: verifyPreservedIDs)
                }
                let verifyIDs = Set(verifyEligible.map { $0.windowID })
                // Re-read known IDs after the verify sleep so explicit placements (e.g. `rapto move slot`)
                // recorded during the delay are not misclassified as newly opened windows.
                let latestKnownIDs = self.knownWindowIDsPerScreen[screenID] ?? []

                if verifyIDs != latestKnownIDs {
                    if deferForFullScreenEntry(on: screenID, visibleIDs: verifyIDs) { continue }
                    frameChecks.removeValue(forKey: screenID)
                    self.knownWindowIDsPerScreen[screenID] = verifyIDs

                    let addedWindows = verifyIDs.subtracting(latestKnownIDs)
                    let removedWindows = latestKnownIDs.subtracting(verifyIDs)
                    debugLog("AutoTiling", " Windows changed on screen \(screenID): +\(addedWindows.count) -\(removedWindows.count) (\(verifyDelay < 0.1 ? "window notification" : "timer"))")
                    self.leaveFocusMode(onScreenID: screenID)
                    
                    if !addedWindows.isEmpty {
                        logger.debug("Windows added on screen \(screenID) (\(addedWindows.count))")
                        self.takeFromOtherScreens(addedWindows, into: screenID)
                        
                        if self.isFollowAppToMonitorEnabled?() == true {
                            for addedWindowID in addedWindows.subtracting(seenWindowIDs).subtracting(minimizedWindowIDs) {
                                guard let addedWindow = verifyEligible.first(where: { $0.windowID == addedWindowID }) else { continue }
                                if dockGroups[screenID]?.values.contains(where: {
                                    $0.minimized.contains(Member(addedWindow))
                                }) == true { continue }
                                
                                if let targetScreenID = self.findScreenWithSameApp(addedWindow, excludingScreen: screenID) {
                                    logger.info("Redirecting '\(addedWindow.ownerName)' from \(screenID) to \(targetScreenID) (Follow App to Monitor)")
                                    
                                    if let targetScreen = self.screenManager.screen(for: targetScreenID) {
                                        let targetFrame = targetScreen.visibleFrame
                                        let appKitOrigin = CGPoint(
                                            x: targetFrame.origin.x + (targetFrame.width - addedWindow.frame.width) / 2,
                                            y: targetFrame.origin.y + (targetFrame.height - addedWindow.frame.height) / 2
                                        )
                                        // Convert to CG coordinates (AppKit has bottom-left origin, CG has top-left)
                                        let appKitFrame = CGRect(origin: appKitOrigin, size: addedWindow.frame.size)
                                        let cgFrame = self.screenManager.convertToCGCoordinates(frame: appKitFrame, for: targetScreen)
                                        _ = self.accessibilityService.setWindowPosition(addedWindow, position: cgFrame.origin)
                                        
                                        self.knownWindowIDsPerScreen[screenID]?.remove(addedWindowID)
                                        self.knownWindowIDsPerScreen[targetScreenID]?.insert(addedWindowID)
                                        
                                        self.scheduleRedistribution(forScreenID: targetScreenID)
                                        continue
                                    }
                                }
                            }
                        }
                        
                        self.scheduleRedistribution(forScreenID: screenID)
                    } else if !removedWindows.isEmpty {
                        logger.debug("Windows removed from screen \(screenID) (\(removedWindows.count)), syncing layout")
                        self.syncLayoutAfterWindowRemovalForScreen(screenID: screenID, visibleWindowIDs: verifyIDs)
                    }
                } else {
                    restoreReturnedWindows(on: screenID, windows: verifyEligible)
                }
            } else {
                restoreReturnedWindows(on: screenID, windows: eligibleWindows)
            }
        }
    }

    // MARK: - Window Notifications

    /// Per app: macOS tells about windows opened, closed, minimized and brought back, so a change is
    /// handled at once instead of at the next timer check. The timer stays for apps that don't tell
    private var windowObservers: [pid_t: AXObserver] = [:]
    private var windowNotificationWorkItem: DispatchWorkItem?

    func windowAccessChanged(lost: Set<pid_t>, restored: Set<pid_t>) {
        guard isActive else { return }
        for pid in lost { stopObservingWindows(of: pid) }
        for pid in restored { observeWindows(of: pid) }
    }

    private func observeWindows(of pid: pid_t) {
        guard windowObservers[pid] == nil, pid != ProcessInfo.processInfo.processIdentifier else { return }
        guard WindowAccess.canControl(pid: pid), AppResponsiveness.isResponding(pid) else { return }
        var observer: AXObserver?
        let result = AXObserverCreate(pid, { _, element, notification, refcon in
            guard let refcon else { return }
            let service = Unmanaged<AutoTilingService>.fromOpaque(refcon).takeUnretainedValue()
            // This observer runs on the main run loop. Capture a brief departure
            // before debouncing can hide it. Leave all writes to the window check.
            if notification as String == kAXWindowMovedNotification as String ||
                notification as String == kAXWindowResizedNotification as String {
                MainActor.assumeIsolated {
                    guard !ResizeEchoGate.shared.isClosed, !service.windowMoveInProgress(),
                          NSScreen.screens.count > 1, let id = service.accessibilityService.axWindowID(of: element),
                          let frame = service.windowManager.frame(of: id) else { return }
                    var pid: pid_t = 0
                    guard AXUIElementGetPid(element, &pid) == .success else { return }
                    service.observeDisplayMove(windowID: id, pid: pid, frame: frame)
                }
                return
            }
            if notification as String == kAXWindowMiniaturizedNotification as String {
                MainActor.assumeIsolated {
                    if let id = service.accessibilityService.axWindowID(of: element) { service.windowMinimized(id) }
                }
            }
            Task { @MainActor in
                service.windowNotificationArrived()
            }
        }, &observer)
        guard result == .success, let observer else { return }

        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let notifications = [
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification,
            kAXWindowMovedNotification,
            kAXWindowResizedNotification
        ]
        // An app that isn't ready for Accessibility yet takes none; it is tried again after launch
        // Each request waits for the app, so stop at the first one a hung app never answers
        let added = notifications.filter { notification in
            guard AppResponsiveness.isResponding(pid) else { return false }
            return AppResponsiveness.shared.ask(pid) {
                AXObserverAddNotification(observer, appElement, notification as CFString, refcon)
            } == .success
        }
        guard !added.isEmpty else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        windowObservers[pid] = observer
    }

    func windowMinimized(_ windowID: CGWindowID) {
        minimizedWindowIDs.insert(windowID)
    }

    private func stopObservingWindows(of pid: pid_t) {
        guard let observer = windowObservers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    private func stopObservingAllWindows() {
        for pid in Array(windowObservers.keys) {
            stopObservingWindows(of: pid)
        }
    }

    /// Menus and tooltips send these too, and one window change sends several: one check after they stop
    private func windowNotificationArrived() {
        windowNotificationWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                await self?.checkForWindowChanges(verifyDelay: 0.05)
            }
        }
        windowNotificationWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: workItem)
    }
    
    private func removeWorkspaceObservers() {
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        
        windowCheckTimer?.invalidate()
        windowCheckTimer = nil
        stopObservingAllWindows()
        windowNotificationWorkItem?.cancel()
        
        logger.debug("Workspace observers removed")
    }
    
    // MARK: - Follow App to Monitor
    
    private func findScreenWithSameApp(_ window: WindowInfo, excludingScreen: String) -> String? {
        guard let layoutManager = layoutManager else { return nil }
        
        func hasSameApp(_ screenID: String) -> Bool {
            layoutManager.state(forScreenID: screenID).slots.contains { slot in
                slot.windows.contains { existingWindow in
                    // The window itself: it was just moved away from there
                    guard existingWindow.windowID != window.windowID else { return false }
                    return existingWindow.ownerPID == window.ownerPID ||
                    // Only compare bundleIdentifiers if both are non-nil to avoid nil == nil matching
                    (existingWindow.bundleIdentifier != nil && window.bundleIdentifier != nil && 
                     existingWindow.bundleIdentifier == window.bundleIdentifier) ||
                    existingWindow.ownerName == window.ownerName
                }
            }
        }
        
        // The window opened next to its app, or is another tab of a window there. Manual does the same.
        guard !hasSameApp(excludingScreen),
              let targetScreenID = activeScreens.first(where: { $0 != excludingScreen && hasSameApp($0) }) else { return nil }
        logger.debug("Found same app '\(window.ownerName)' on screen \(targetScreenID)")
        return targetScreenID
    }
    
    // MARK: - Mouse Monitor for Snap-back
    
    private func setupMouseMonitor() {
        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            guard let self, !SpaceBarController.isDrivingMouse else { return }
            let releasedAt = Date()
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                let capturedGen = self.lifecycleGeneration
                // Delay to let resize service process first (it runs on mouse up too)
                try? await Task.sleep(nanoseconds: 300_000_000) // 300ms
                guard self.isActive, self.lifecycleGeneration == capturedGen else { return }
                self.snapBackWindows(releasedAt: releasedAt)
            }
        }
        logger.debug("Mouse monitor set up for snap-back")
    }
    
    private func removeMouseMonitor() {
        if let monitor = mouseUpMonitor {
            NSEvent.removeMonitor(monitor)
            mouseUpMonitor = nil
        }
        logger.debug("Mouse monitor removed")
    }
    
    /// Snap windows back to their assigned slots if they've been moved.
    /// Reads slot assignments from layoutManager and handles cross-screen moves
    private func snapBackWindows(releasedAt: Date) {
        // The next mouse-up will check the final drop if a new drag has started.
        guard isActive, !windowMoveInProgress() else { return }
        guard !snapBackDisabled else {
            debugLog("AutoTiling", "Snap-back skipped (disabled for resize)")
            return
        }
        // The swap service handles the same mouse up a moment later than this monitor
        if let swapDrop = lastSwapDropAt, abs(swapDrop.timeIntervalSince(releasedAt)) < 0.25 {
            debugLog("AutoTiling", "Snap-back skipped (this drop swapped windows)")
            return
        }
        
        guard let layoutManager = layoutManager,
              layoutManager.canPerform(operation: .snappingBack) else {
            logger.debug("Snap-back blocked by operation mode")
            return
        }
        
        let windows = windowManager.enumerateWindows()
        guard !windowMoveInProgress() else { return }
        let eligibleWindows = filterEligibleWindows(windows)
        
        var crossScreenMoves: [(window: WindowInfo, fromScreenID: String, toScreenID: String)] = []
        var firstSnappedSlot: (frame: CGRect, screenID: String)?
        
        for screenID in activeScreens {
            let screenState = layoutManager.state(forScreenID: screenID)
            guard screenState.isActive else { continue }
            
            for slot in screenState.slots {
                guard let primaryWindow = slot.primaryWindow,
                      let window = eligibleWindows.first(where: { $0.windowID == primaryWindow.windowID }) else {
                    continue
                }

                if isWindowFocused?(window.windowID) == true {
                    onFocusedWindowReleased?(window)
                    continue
                }
                
                let targetFrame = slot.frame
                
                // Check if window POSITION has changed significantly from its slot
                // We only check position, NOT size. This prevents race condition when
                // a window has minimum size constraints and can't shrink to slot size.
                // If we checked size, we'd infinitely try to resize a window that can't resize.
                let positionDelta = hypot(
                    window.frame.origin.x - targetFrame.origin.x,
                    window.frame.origin.y - targetFrame.origin.y
                )
                
                // A small leftover offset still breaks the gaps, so only rounding is ignored
                if positionDelta > 4 {
                    let currentScreen = screenManager.screen(for: window)
                    let currentScreenID = screenManager.identifier(for: currentScreen)
                    
                    if currentScreenID != screenID {
                        logger.debug("Window \(window.windowID) moved to different screen (\(screenID) -> \(currentScreenID))")
                        crossScreenMoves.append((window, screenID, currentScreenID))
                        continue
                    }
                    
                    // Window stayed on same screen - snap it back
                    debugLog("AutoTiling", "Snapping back '\(window.ownerName)' to slot \(slot.index + 1)")
                    if placeOnCurrentDisplay(window, frame: targetFrame, screenID: screenID), firstSnappedSlot == nil {
                        firstSnappedSlot = (targetFrame, screenID)
                    }
                }
            }
        }

        if let snapped = firstSnappedSlot {
            onWindowSnappedBack?(snapped.frame, snapped.screenID)
        }
        
        for (window, fromScreenID, toScreenID) in crossScreenMoves {
            logger.info("Transferring window \(window.windowID) from \(fromScreenID) to \(toScreenID) in Auto-tiling")
            
            if activeScreens.contains(toScreenID) {
                // Both screens are laid out again for their new window counts: putting the window into
                // a slot of the target would group it with a window there when no slot is empty
                layoutManager.removeWindowFromAnyScreen(window.windowID)
                knownWindowIDsPerScreen[fromScreenID]?.remove(window.windowID)
                knownWindowIDsPerScreen[toScreenID]?.insert(window.windowID)
                debugLog("AutoTiling", " '\(window.ownerName)' moved to screen \(toScreenID), laying out both screens again")
                scheduleRedistribution(forScreenID: toScreenID)
                if activeScreens.contains(fromScreenID) {
                    scheduleRedistribution(forScreenID: fromScreenID)
                }
            } else {
                layoutManager.removeWindowFromAnyScreen(window.windowID)
            }
        }
    }
    
    private func discardDockPositions(_ ids: Set<CGWindowID>, except destination: String? = nil) {
        for screenID in dockGroups.keys where screenID != destination {
            discardDockPositions(ids, on: screenID)
        }
    }

    private func discardDockPositions(_ ids: Set<CGWindowID>, on screenID: String) {
        guard let groups = dockGroups[screenID] else { return }
        let remaining = groups.compactMapValues { group -> DockGroup? in
            var group = group
            group.minimized = group.minimized.filter { !ids.contains($0.id) }
            return group.minimized.isEmpty ? nil : group
        }
        dockGroups[screenID] = remaining.isEmpty ? nil : remaining
    }

    private func rememberMinimizedMembers(in slots: [Slot], visibleIDs: Set<CGWindowID>, screenID: String) {
        let pending = dockGroups[screenID]?.values.flatMap { $0.minimized.map(\.id) } ?? []
        guard !pending.isEmpty || slots.contains(where: { slot in
            slot.hasGroup && slot.windows.contains { !visibleIDs.contains($0.windowID) }
        }) else { return }

        // A single-window CG lookup can return nothing while the window is in the Dock.
        // Check the full list once, then use AX to distinguish minimized from off-desktop.
        guard let existing = layoutManager?.existingWindowIDs(), !existing.isEmpty else { return }
        let closed = Set(pending).subtracting(existing)
        if !closed.isEmpty { discardDockPositions(closed, on: screenID) }
        for slot in slots where slot.hasGroup {
            let leaving = slot.windows.filter {
                !visibleIDs.contains($0.windowID) && existing.contains($0.windowID) &&
                    accessibilityService.isWindowMinimized($0)
            }
            guard !leaving.isEmpty else { continue }
            var group = dockGroups[screenID]?[slot.id] ?? DockGroup()
            group.order = group.inserting(group.minimized, into: slot.windows.map(Member.init))
            group.minimized.formUnion(leaving.map(Member.init))
            dockGroups[screenID, default: [:]][slot.id] = group
        }
    }

    /// Sync layout after windows are removed from a SPECIFIC screen only
    /// This is the per-screen version to avoid cross-monitor redistribution
    func syncLayoutAfterWindowRemovalForScreen(screenID: String, visibleWindowIDs: Set<CGWindowID>) {
        if fullScreenReturns[screenID] != nil {
            queueRedistribution(forScreenID: screenID, savedSpaceID: fullScreenReturns[screenID]?.spaceID)
            return
        }
        guard !spaceChangeInProgress, UserSession.isActive else {
            logger.debug("Skipping syncLayoutAfterWindowRemovalForScreen - Space change in progress or session in background")
            return
        }
        
        // A retry can outlive the window list that triggered the removal.
        if windowMoveInProgress() {
            queueRedistribution(forScreenID: screenID)
            return
        }
        guard let layoutManager = layoutManager else { return }
        
        guard layoutManager.canPerform(operation: .redistributing) else {
            debugLog("AutoTiling", " Screen \(screenID) waits for \(layoutManager.operationMode.description) to finish before updating after a removed window")
            retryWhenLayoutIsFree(forScreenID: screenID) { [weak self] in
                guard let self else { return }
                self.syncLayoutAfterWindowRemovalForScreen(screenID: screenID, visibleWindowIDs: self.knownWindowIDsPerScreen[screenID] ?? visibleWindowIDs)
            }
            return
        }
        
        guard let screen = screenManager.screen(for: screenID) else {
            logger.warning("Screen not found for ID: \(screenID) during sync")
            return
        }
        
        let allWindows = enumerateWindowsProvider?() ?? windowManager.enumerateWindows()
        let windowsOnScreen = filterWindowsOnScreen(allWindows, screen: screen)
        // The verified IDs are already in the cache. Dropping another window
        // now would leave a known ID with no slot if it immediately came back.
        guard visibleWindowIDs.isSubset(of: windowsOnScreen.map(\.windowID)) else {
            queueRedistribution(forScreenID: screenID)
            return
        }
        let screenWindowCount = visibleWindowIDs.count
        
        let currentState = layoutManager.state(forScreenID: screenID)
        let currentSlotCount = currentState.slots.count
        rememberMinimizedMembers(in: currentState.slots, visibleIDs: visibleWindowIDs, screenID: screenID)
        
        logger.debug("Screen \(screenID): \(screenWindowCount) visible windows, current template has \(currentSlotCount) slots")
        
        if let newTemplate = selectTemplate(for: screenWindowCount, forScreenID: screenID),
           newTemplate.id != currentState.template?.id || newTemplate.zones.count != currentSlotCount {
            logger.debug("Template change needed (\(currentSlotCount) -> \(newTemplate.zones.count) slots), preserving positions")
            redistributeWindowsPreservingPositions(
                forScreenID: screenID,
                newTemplate: newTemplate,
                visibleWindowIDs: visibleWindowIDs
            )
        } else {
            // Template stays the same - check if we need to redistribute
            // Sync first to remove closed windows
            layoutManager.syncWithVisibleWindows(visibleWindowIDs, forScreenID: screenID)
            
            let updatedState = layoutManager.state(forScreenID: screenID)
            let emptySlotCount = updatedState.slots.filter { $0.isEmpty }.count
            let groupCount = updatedState.slots.filter { $0.hasGroup }.count
            
            // If there are empty slots AND no groups to fill them, trigger full redistribution
            // This ensures windows spread evenly when closing windows
            if emptySlotCount > 0 && groupCount == 0 && screenWindowCount > 0 {
                logger.debug("Empty slots (\(emptySlotCount)) with no groups - triggering full redistribution")
                if let template = selectTemplate(for: screenWindowCount, forScreenID: screenID) {
                    redistributeWindowsPreservingPositions(
                        forScreenID: screenID,
                        newTemplate: template,
                        visibleWindowIDs: visibleWindowIDs
                    )
                } else {
                    if let currentTemplate = currentState.template {
                        redistributeWindowsPreservingPositions(
                            forScreenID: screenID,
                            newTemplate: currentTemplate,
                            visibleWindowIDs: visibleWindowIDs
                        )
                    }
                }
            } else {
                for (slotIndex, window) in layoutManager.windowsNeedingRepositioning(forScreenID: screenID) {
                    let slot = layoutManager.state(forScreenID: screenID).slots[slotIndex]
                    placeOnCurrentDisplay(window, frame: slot.frame, screenID: screenID)
                    logger.debug("Repositioned window \(window.windowID) to slot \(slotIndex + 1)")
                }
            }
        }
        
        let freshWindows = windowManager.enumerateWindows()
        let state = layoutManager.state(forScreenID: screenID)
        let managedIDs = state.managedWindowIDs
        let managedWindows = freshWindows.filter { managedIDs.contains($0.windowID) }
        onWindowsRedistributed?(managedWindows)
    }
    
    /// Redistribute windows to a new template while preserving existing positions
    /// Windows stay in their current slot indices if possible; excess windows are grouped
    private func redistributeWindowsPreservingPositions(
        forScreenID screenID: String,
        newTemplate: GridTemplate,
        visibleWindowIDs: Set<CGWindowID>
    ) {
        guard !spaceChangeInProgress else {
            logger.debug("Skipping redistributeWindowsPreservingPositions - Space change in progress")
            return
        }
        
        guard let layoutManager = layoutManager else { return }
        
        guard layoutManager.canPerform(operation: .redistributing) else {
            logger.debug("Skipping redistributeWindowsPreservingPositions - conflicting operation: \(layoutManager.operationMode.description)")
            return
        }
        
        let currentState = layoutManager.state(forScreenID: screenID)
        let newSlotCount = newTemplate.zones.count
        
        logger.debug("redistributeWindowsPreservingPositions: current slots = \(currentState.slots.count), new template slots = \(newSlotCount)")
        logger.debug("visibleWindowIDs count = \(visibleWindowIDs.count)")
        
        // SPECIAL CASE: When only 1 window remains, don't preserve positions - 
        // just redistribute to put the single window in slot 0 (primary slot by fillOrder).
        // This ensures the window goes to the CENTER in Center Focus template,
        // not a side panel.
        if visibleWindowIDs.count == 1 {
            logger.debug("Single window remaining - using full redistribute for proper slot 0 placement")
            redistributeWindows(forScreenID: screenID)
            return
        }
        
        var windowsBySlotIndex: [Int: [WindowInfo]] = [:]
        
        for slot in currentState.slots {
            logger.debug("Slot \(slot.index): count=\(slot.windows.count), window IDs=\(slot.windows.map(\.windowID), privacy: .public)")
            let visibleWindows = slot.windows.filter { visibleWindowIDs.contains($0.windowID) }
            logger.debug("  -> \(visibleWindows.count) visible after filter")
            if !visibleWindows.isEmpty {
                windowsBySlotIndex[slot.index] = visibleWindows
            }
        }
        
        guard let screen = screenManager.screen(for: screenID) else { return }
        let screenFrame = screenManager.visibleFrame(for: screen)
        let sortedZones = newTemplate.zones.sorted { $0.fillOrder < $1.fillOrder }

        let placed = windowsBySlotIndex.sorted { $0.key < $1.key }.map { entry in
            (frame: currentState.slots.first { $0.index == entry.key }?.frame ?? .zero, windows: entry.value)
        }
        let newSlotAssignments = assignSlotsByPosition(
            placed: placed,
            newWindows: [],
            previousSlotCount: currentState.slots.count,
            slotFrames: defaultSlotFrames(for: sortedZones, on: screen)
        )
        
        logger.debug("Final slot assignments: \(newSlotAssignments.enumerated().map { "slot \($0.offset): \($0.element.count) windows" })")
        
        // Refresh window info with current positions before building slots
        // The WindowInfo objects in newSlotAssignments may have stale positions from when they were
        // added to their slots. Windows may have moved due to snap-back or other operations.
        // If we don't refresh, AccessibilityService won't find them by position matching.
        let freshWindows = enumerateWindowsProvider?() ?? windowManager.enumerateWindows()
        let freshWindowsByID: [CGWindowID: WindowInfo] = Dictionary(
            uniqueKeysWithValues: filterWindowsOnScreen(freshWindows, screen: screen).map { ($0.windowID, $0) }
        )
        guard visibleWindowIDs.isSubset(of: freshWindowsByID.keys) else {
            queueRedistribution(forScreenID: screenID)
            return
        }
        
        var newSlots: [Slot] = []
        for (index, zone) in sortedZones.enumerated() {
            let absoluteFrame = screenManager.calculateAbsoluteFrame(
                relativeFrame: zone.relativeFrame,
                in: screenFrame
            )
            let cgFrame = screenManager.convertToCGCoordinates(frame: absoluteFrame, for: screen)
            
            let refreshedWindows = newSlotAssignments[index].compactMap { staleWindow -> WindowInfo? in
                if let fresh = freshWindowsByID[staleWindow.windowID] {
                    return fresh
                } else {
                    logger.debug("Window \(staleWindow.windowID) no longer exists, removing from slot")
                    return nil
                }
            }
            
            let slot = Slot(
                id: zone.id,
                index: index,
                frame: cgFrame,
                windows: refreshedWindows
            )
            newSlots.append(slot)
        }
        
        layoutManager.setLayoutWithSlots(
            template: newTemplate, slots: newSlots, forScreenID: screenID,
            observedSpaceID: currentState.spaceID ?? currentState.observedSpaceID
        )
        slotsVisibleFrame[screenID] = screenManager.visibleCGFrame(for: screen)
        slotsGaps[screenID] = screenManager.currentGaps
        screenTemplates[screenID] = newTemplate
        activeTemplate = newTemplate
        
        let batch = prepareWindowBatch(for: newSlots, on: screen, frontToBack: freshWindows, afterRemoval: true)
        var startedTransition = false
        _ = accessibilityService.batchSetWindowFrames(batch.targets) { [weak self] in
            startedTransition = true
            self?.onLayoutTransition?(true)
        }

        restoreWindowOrder(batch)
        if startedTransition {
            onLayoutTransition?(false)
        } else {
            onLayoutSettled?()
        }
    }
    
    // MARK: - Window Redistribution
    
    /// Schedule a debounced window redistribution for a specific screen only
    /// This prevents cross-monitor redistribution when windows change on one screen
    func scheduleRedistribution(forScreenID screenID: String) {
        guard !spaceChangeInProgress else {
            logger.debug("Skipping scheduleRedistribution for screen \(screenID) - Space change in progress")
            return
        }
        
        redistributeWorkItems[screenID]?.cancel()
        
        let desktop = desktopGeneration(forScreenID: screenID)
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self, self.desktopGeneration(forScreenID: screenID) == desktop else { return }
                guard !self.spaceChangeInProgress, UserSession.isActive else {
                    logger.debug("Skipping redistribution for screen \(screenID) after debounce - Space change in progress")
                    return
                }
                self.redistributeWindows(forScreenID: screenID)
            }
        }
        
        redistributeWorkItems[screenID] = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + redistributeDebounceDelay, execute: workItem)
    }
    
    /// Schedule a debounced window redistribution for all active screens
    /// Use this sparingly - prefer scheduleRedistribution(forScreenID:) for targeted updates
    private func scheduleRedistribution() {
        guard !spaceChangeInProgress else {
            logger.debug("Skipping scheduleRedistribution - Space change in progress")
            return
        }
        
        for screenID in activeScreens {
            scheduleRedistribution(forScreenID: screenID)
        }
    }
    
    /// Redistribute windows on a specific screen
    /// Selects template based on window count and uses smart grouping
    /// If savedSpaceID is provided, tries to restore saved layout first (preserves window order on Space return)
    func redistributeWindows(forScreenID screenID: String, savedSpaceID requestedSpaceID: String? = nil) {
        let fullScreenReturn = fullScreenReturns[screenID]
        let savedSpaceID = requestedSpaceID ?? fullScreenReturn?.spaceID
        logger.info("redistributeWindows called for screen \(screenID), savedSpaceID: \(savedSpaceID ?? "nil")")

        guard activeScreens.contains(screenID) else { return }
        let currentSpaceID = currentSpaceIDForScreen?(screenID)
        if let savedSpaceID, let currentSpaceID, currentSpaceID != savedSpaceID { return }

        // A second drag can start during the debounce or while the layout is busy.
        // Re-read both displays after the drop. An explicit unfloat uses a one-shot
        // layout snapshot that is only available during the synchronous call.
        if spaceChangeInProgress || (currentSpaceIDForScreen != nil && currentSpaceID == nil)
            || pendingRedistributions[screenID] != nil || (returningFloatedLayout == nil && windowMoveInProgress()) {
            queueRedistribution(forScreenID: screenID, savedSpaceID: savedSpaceID)
            return
        }

        guard let layoutManager = layoutManager else {
            logger.warning("No layoutManager set")
            return
        }
        
        guard layoutManager.canPerform(operation: .redistributing) else {
            debugLog("AutoTiling", " Screen \(screenID) waits for \(layoutManager.operationMode.description) to finish before redistributing")
            retryWhenLayoutIsFree(forScreenID: screenID) { [weak self] in
                self?.redistributeWindows(forScreenID: screenID, savedSpaceID: savedSpaceID)
            }
            return
        }
        
        guard let screen = screenManager.screen(for: screenID) else {
            logger.warning("Screen not found for ID: \(screenID)")
            return
        }
        
        let savedLayout = savedSpaceID.flatMap { layoutManager.loadSavedLayoutInfo(forSpaceID: $0, screenID: screenID) }
        let preservedIDs = preservedWindowIDs(forScreenID: screenID)
        
        let allWindows = enumerateWindowsProvider?() ?? windowManager.enumerateWindows()
        logger.info("Found \(allWindows.count) total windows")
        
        let windowsOnScreen = filterWindowsOnScreen(allWindows, screen: screen)
        
        // A cancelled transition has no Space change to clear the player's stale classification.
        if let entry = fullScreenEntries[screenID] {
            WindowClassifier.shared.invalidateFullScreen(for: entry.window)
        }
        if fullScreenReturn != nil, let savedLayout {
            for window in savedLayout.orderedMembers(in: windowsOnScreen).values.joined() {
                WindowClassifier.shared.invalidateFullScreen(for: window)
            }
        }
        let eligibleWindows: [WindowInfo]
        if let isWindowEligibleOverride {
            eligibleWindows = windowsOnScreen.filter(isWindowEligibleOverride)
        } else {
            let filteredWindows = filterEligibleWindows(windowsOnScreen, savedLayout: savedLayout)
            // Filter by accessibility - windows on other Spaces are not accessible via AX API.
            // Preserve already-tiled or saved-layout windows whose app is temporarily waking from App Nap
            // so returning to a desktop never collapses 3 -> 2 -> 3 slots and swaps windows.
            eligibleWindows = filteredWindows.filter { window in
                isAccessibleOrPreserved(window, knownIDs: preservedIDs, savedLayout: savedLayout)
            }
        }
        
        logger.info("Screen \(screenID): \(eligibleWindows.count) eligible windows")

        let eligibleIDs = Set(eligibleWindows.map(\.windowID))
        // An activation can also trigger a live redistribution without a removal notification.
        if savedSpaceID == nil, returningFloatedLayout == nil,
           deferForFullScreenEntry(on: screenID, visibleIDs: eligibleIDs) {
            return
        }
        fullScreenEntries.removeValue(forKey: screenID)
        if let fullScreenReturn, fullScreenReturn.spaceID == savedSpaceID, let savedLayout,
           shouldWaitForFullScreenReturn(fullScreenReturn, screenID: screenID, saved: savedLayout,
                                         eligibleIDs: eligibleIDs, layoutManager: layoutManager) {
            debugLog("AutoTiling", " Waiting for saved windows after full screen on screen \(screenID)")
            queueRedistribution(forScreenID: screenID, savedSpaceID: savedSpaceID)
            return
        }
        fullScreenReturns.removeValue(forKey: screenID)
        layoutManager.setMode(.redistributing)
        layoutManager.clearManualModifications(forScreenID: screenID)

        // Activation or a simultaneous addition/removal can bypass the removal-only sync.
        let liveSlots = layoutManager.state(forScreenID: screenID).slots
        rememberMinimizedMembers(in: liveSlots, visibleIDs: eligibleIDs, screenID: screenID)
        defer { discardDockPositions(eligibleIDs, on: screenID) }
        
        if eligibleWindows.isEmpty {
            dockGroups.removeValue(forKey: screenID)
            logger.debug("No eligible windows to redistribute on screen \(screenID)")
            layoutManager.clearLayout(forScreenID: screenID)
            screenTemplates.removeValue(forKey: screenID)
            layoutManager.setMode(.idle)
            return
        }

        // Only consume pending saved gaps when restoring a specific saved desktop space; an
        // intermediate live redistribute with `savedSpaceID == nil` must not discard them.
        let pendingSavedGaps: ScreenManager.GapSettings? = savedSpaceID.flatMap {
            consumePendingSavedGaps(forScreenID: screenID, spaceID: $0)
        }
        
        var totalManaged = 0
        for activeScreenID in activeScreens {
            if let state = layoutManager.screenStates[activeScreenID] {
                totalManaged += state.managedWindowIDs.count
            }
        }
        managedWindowCount = totalManaged + eligibleWindows.count
        
        let maxWindows = getMaxWindowsForScreen?(screenID) ?? preferences.maxWindows
        let effectiveWindowCount = preferences.effectiveWindowCount(for: eligibleWindows.count, maxWindows: maxWindows)
        
        debugLog("AutoTiling", " maxWindows=\(maxWindows), eligibleCount=\(eligibleWindows.count), effectiveCount=\(effectiveWindowCount)")
        
        guard let template = selectTemplate(for: eligibleWindows.count, forScreenID: screenID) else {
            logger.warning("No template found for \(effectiveWindowCount) windows")
            layoutManager.setMode(.idle)
            return
        }
        
        let previousTemplate = screenTemplates[screenID]
        if previousTemplate?.id != template.id {
            logger.info("Template changed for screen \(screenID): \(template.name)")
            screenTemplates[screenID] = template
            // Clear the AXUIElement cache when the template changes.
            // This forces re-matching of windows to prevent position-based confusion
            accessibilityService.clearAllAXCache()
        }
        
        activeTemplate = template
        
        logger.info("Using template: \(template.name) with \(template.zones.count) slots for \(eligibleWindows.count) windows on screen \(screenID)")
        
        let screenFrame = screenManager.visibleFrame(for: screen)
        
        let sortedZones = template.zones.sorted { $0.fillOrder < $1.fillOrder }
        
        // Try to restore saved layout first (preserves window order on Space return),
        // so windows do not swap positions on the first Space return
        var slotWindowAssignments: [[WindowInfo]]
        var savedLayoutInfo: SavedLayoutInfo? = nil
        var layoutFrames = defaultSlotFrames(for: sortedZones, on: screen)
        
        if let floated = returningFloatedLayout,
           floated.templateID == template.id,
           floated.slots.count == sortedZones.count,
           Set(floated.slots.flatMap(\.windowIDs)) == Set(eligibleWindows.map(\.windowID)) {
            let eligibleByID = Dictionary(eligibleWindows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
            let currentVisible = screenManager.visibleCGFrame(for: screen)
            slotWindowAssignments = floated.slots.map { $0.windowIDs.compactMap { eligibleByID[$0] } }
            layoutFrames = floated.slots.map {
                screenManager.rescale(
                    $0.frame,
                    from: floated.visibleFrame,
                    to: currentVisible,
                    fromGaps: floated.gaps,
                    toGaps: screenManager.currentGaps
                )
            }
            debugLog("AutoTiling", " Floating window is back to the same windows: restoring the layout it left")
        } else if let spaceID = savedSpaceID,
           let savedInfo = layoutManager.loadSavedLayoutInfo(forSpaceID: spaceID, screenID: screenID, fromGaps: pendingSavedGaps),
           savedInfo.templateID == template.id {
            slotWindowAssignments = restoreWindowAssignmentsFromSaved(
                savedInfo: savedInfo,
                eligibleWindows: eligibleWindows,
                slotCount: sortedZones.count
            )
            savedLayoutInfo = savedInfo
            logger.info("Restored window assignments from saved layout for space '\(spaceID)'")
        } else {
            let sortedWindows = sortWindowsByPriority(eligibleWindows, forScreenID: screenID)
            let eligibleByID = Dictionary(eligibleWindows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
            // Groups only hold what doesn't fit; with a slot for every window, the others of a group are new
            let oneWindowPerSlot = eligibleWindows.count <= sortedZones.count
            var newIDs = Set<CGWindowID>()
            var groupCapacity = 0
            if !oneWindowPerSlot, dockGroups[screenID] != nil {
                newIDs = eligibleIDs.subtracting(liveSlots.flatMap { $0.windows.map(\.windowID) })
                // Fill empty slots before growing groups, even if a member is returning.
                let occupied = liveSlots.filter { slot in slot.windows.contains { eligibleIDs.contains($0.windowID) } }.count
                groupCapacity = max(0, newIDs.count - max(0, sortedZones.count - occupied))
            }
            let placed: [(frame: CGRect, windows: [WindowInfo])] = liveSlots
                .sorted { $0.index < $1.index }
                .compactMap { slot in
                    var windows = slot.windows.compactMap { eligibleByID[$0.windowID] }
                    if oneWindowPerSlot { windows = Array(windows.prefix(1)) }
                    if groupCapacity > 0, !windows.isEmpty, let group = dockGroups[screenID]?[slot.id] {
                        let returning = group.order.filter { member in
                            group.minimized.contains(member) && newIDs.contains(member.id) &&
                                eligibleByID[member.id]?.ownerPID == member.pid
                        }
                        let restored = group.inserting(Set(returning.prefix(groupCapacity)), into: windows.map(Member.init))
                        groupCapacity -= restored.count - windows.count
                        newIDs.subtract(restored.map(\.id))
                        windows = restored.compactMap { eligibleByID[$0.id] }
                    }
                    return windows.isEmpty ? nil : (slot.frame, windows)
                }

            if placed.isEmpty {
                let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                debugLog("AutoTiling", " Assigning \(sortedWindows.count) windows to \(sortedZones.count) slots")
                slotWindowAssignments = layoutManager.assignWindowsToSlots(
                    windows: sortedWindows,
                    slotCount: sortedZones.count,
                    frontmostPID: frontmostPID
                )
            } else {
                if savedSpaceID == nil {
                    layoutFrames = slotFrames(
                        for: template,
                        sortedZones: sortedZones,
                        windowCount: eligibleWindows.count,
                        on: screen,
                        screenID: screenID
                    )
                }
                let placedIDs = Set(placed.flatMap { $0.windows.map(\.windowID) })
                let newWindows = sortedWindows.filter { !placedIDs.contains($0.windowID) }
                debugLog("AutoTiling", " Assigning by position: \(placed.count) placed slot(s), \(newWindows.count) new window(s), \(sortedZones.count) slots")
                slotWindowAssignments = assignSlotsByPosition(
                    placed: placed,
                    newWindows: newWindows,
                    previousSlotCount: liveSlots.count,
                    slotFrames: layoutFrames,
                    newestTakesLargest: previousTemplate?.id != template.id
                )
            }
        }
        
        // Build slots from assignments
        // Use saved frames if available (preserves manual resize), otherwise calculate from template
        var newSlots: [Slot] = []
        debugLog("AutoTiling", " Building slots for screen \(screenID), visibleFrame=\(screenFrame), backingScale=\(screen.backingScaleFactor)")
        for (index, zone) in sortedZones.enumerated() {
            let absoluteFrame = screenManager.calculateAbsoluteFrame(
                relativeFrame: zone.relativeFrame,
                in: screenFrame
            )
            let defaultFrame = screenManager.convertToCGCoordinates(frame: absoluteFrame, for: screen)
            
            var finalFrame = layoutFrames[index]
            if let savedInfo = savedLayoutInfo,
               let savedSlot = savedInfo.slots.first(where: { $0.index == index }),
               let savedFrame = savedSlot.frame {
                // Validate saved frame - ensure it's reasonable (not corrupted)
                let screenArea = screenFrame.width * screenFrame.height
                let savedArea = savedFrame.width * savedFrame.height
                let screenCoverage = savedArea / screenArea
                let templateArea = defaultFrame.width * defaultFrame.height
                let sizeRatio = templateArea > 0 ? savedArea / templateArea : 1.0
                
                if screenCoverage > 0.85 {
                    logger.warning("Ignoring corrupted saved frame for slot \(index) - covers \(Int(screenCoverage * 100))% of screen")
                } else if sizeRatio > 1.5 {
                    logger.warning("Ignoring corrupted saved frame for slot \(index) - \(Int(sizeRatio * 100))% of template size")
                } else {
                    finalFrame = savedFrame
                    debugLog("AutoTiling", "   Slot \(index): using SAVED frame \(savedFrame)")
                }
            }

            let slot = Slot(
                id: zone.id,
                index: index,
                frame: finalFrame,
                windows: slotWindowAssignments[index]
            )
            newSlots.append(slot)
        }

        layoutManager.setLayoutWithSlots(
            template: template, slots: newSlots, forScreenID: screenID,
            spaceID: savedSpaceID, observedSpaceID: currentSpaceID
        )
        slotsVisibleFrame[screenID] = screenManager.visibleCGFrame(for: screen)
        slotsGaps[screenID] = screenManager.currentGaps
        if let spaceID = savedSpaceID, pendingSavedGaps != nil {
            layoutManager.saveLayoutInfo(forSpaceID: spaceID, screenID: screenID)
        }
        
        var batch = prepareWindowBatch(for: newSlots, on: screen, frontToBack: allWindows)
        if fullScreenReturn != nil, savedLayoutInfo != nil {
            // macOS may already have put the original pair back in its saved frames.
            batch.targets.removeAll { AccessibilityService.framesMatch($0.window.frame, $0.frame) }
        }

        var startedTransition = false
        let moveResults: [CGWindowID: Bool]
        if let batchSetFramesHandler {
            moveResults = batchSetFramesHandler(batch.targets)
        } else {
            moveResults = accessibilityService.batchSetWindowFrames(batch.targets) { [weak self] in
                startedTransition = true
                self?.onLayoutTransition?(true)
            }
        }

        for target in batch.targets where moveResults[target.window.windowID] == true {
            let newFrame = batchSetFramesHandler != nil
                ? target.frame
                : accessibilityService.expectedFrame(target.frame, windowID: target.window.windowID)
            layoutManager.updateWindowFrame(
                target.window.windowID,
                newFrame: newFrame,
                forScreenID: screenID
            )
        }

        if batchSetFramesHandler == nil {
            restoreWindowOrder(batch)
        }

        if startedTransition {
            onLayoutTransition?(false)
        } else {
            onLayoutSettled?()
        }
        
        let currentWindowIDs = Set(eligibleWindows.map { $0.windowID })
        knownWindowIDsPerScreen[screenID] = currentWindowIDs
        
        // An activation can also trigger a redistribution before the window check.
        recordDepartures(of: currentWindowIDs, arrivingOn: screenID)
        
        // Return to idle mode after positioning completes.
        // setLayoutWithSlots switches to .applyingLayout and back to .idle after 100 ms;
        // this clears .redistributing in case it is still set
        let capturedGen = lifecycleGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard let self, let layoutManager = self.layoutManager else { return }
            
            if layoutManager.operationMode == .redistributing {
                layoutManager.setMode(.idle)
            }
            guard self.isActive, self.lifecycleGeneration == capturedGen else { return }
            
            let freshWindows = self.enumerateWindowsProvider?() ?? self.windowManager.enumerateWindows()
            let state = layoutManager.state(forScreenID: screenID)
            let managedIDs = state.managedWindowIDs
            let managedWindows = freshWindows.filter { managedIDs.contains($0.windowID) }
            self.onWindowsRedistributed?(managedWindows)
        }
    }
    
    // MARK: - Window order during redistribution

    private struct WindowBatch {
        let frontmostPID: pid_t?
        let keyboardWindow: WindowInfo?
        let axWindows: [CGWindowID: AXUIElement]
        var focusModeWindow: WindowInfo?
        var groupPrimaries: [WindowInfo] = []
        var targets: [AccessibilityService.BatchFrameTarget] = []
    }

    private func prepareWindowBatch(
        for slots: [Slot], on screen: NSScreen, frontToBack: [WindowInfo], afterRemoval: Bool = false
    ) -> WindowBatch {
        let windows = slots.flatMap(\.windows)
        // Resolve elements before any frames change. A moved window can otherwise match a sibling's old frame.
        let axWindows = afterRemoval || batchSetFramesHandler == nil
            ? accessibilityService.batchGetAXWindows(for: windows)
            : [:]
        let pid = frontmostAppPID()
        // The removal path only needs to restore stacking when a group remains.
        let needsStacking = !afterRemoval || slots.contains(where: \.hasGroup)
        let keyboardWindow = needsStacking ? windowToRestore(pid: pid, frontToBack: frontToBack, tiled: windows) : nil
        var batch = WindowBatch(frontmostPID: pid, keyboardWindow: keyboardWindow, axWindows: axWindows)
        batch.targets.reserveCapacity(windows.count)
        let displayBounds = screenManager.convertToCGCoordinates(frame: screen.frame, for: screen)

        for slot in slots where !slot.isEmpty {
            // A desktop return can leave a Focus Mode window covering its original slot.
            if !afterRemoval, let focused = slot.windows.first(where: { isWindowFocused?($0.windowID) == true }) {
                onFocusedWindowSlotFrameUpdated?(focused.windowID, slot.frame)
                batch.focusModeWindow = focused
                continue
            }

            // Place the top member last without changing the order used to cycle through the group.
            var order = Array(slot.windows.reversed())
            if slot.hasGroup {
                if let index = order.firstIndex(where: { $0.windowID == keyboardWindow?.windowID }) {
                    let active = order.remove(at: index)
                    order.append(active)
                } else if let primary = slot.primaryWindow {
                    batch.groupPrimaries.append(primary)
                }
            }
            for window in order {
                batch.targets.append(AccessibilityService.BatchFrameTarget(
                    window: window, axWindow: axWindows[window.windowID], frame: slot.frame,
                    displayBounds: displayBounds, stayOnDisplay: true
                ))
            }
        }
        return batch
    }

    private func windowToRestore(pid: pid_t?, frontToBack: [WindowInfo], tiled: [WindowInfo]) -> WindowInfo? {
        guard let pid, tiled.contains(where: { $0.ownerPID == pid }) else { return nil }
        // Even a single listed document can have a dialog in front of it. If AX is unavailable,
        // check the full window order so a floating window or one on another display keeps focus.
        let id = keyboardFocusID?(pid) ?? frontToBack.first { $0.ownerPID == pid }?.windowID
        return tiled.first { $0.ownerPID == pid && $0.windowID == id }
    }

    private func restoreWindowOrder(_ batch: WindowBatch) {
        let currentPID = frontmostAppPID()
        let keyboardElement = batch.keyboardWindow.flatMap { batch.axWindows[$0.windowID] }
        for primary in batch.groupPrimaries {
            // Raising a sibling can take the keyboard from an untiled window or the app just selected.
            if primary.ownerPID == currentPID && (currentPID != batch.frontmostPID || keyboardElement == nil) { continue }
            if let element = batch.axWindows[primary.windowID] {
                accessibilityService.raiseWindow(axWindow: element)
            }
        }

        guard currentPID == batch.frontmostPID else { return }
        if let focused = batch.focusModeWindow {
            if focused.ownerPID == currentPID, let element = batch.axWindows[focused.windowID] {
                accessibilityService.raiseWindow(axWindow: element)
            } else {
                accessibilityService.raiseWindow(focused)
            }
        } else if let keyboardElement {
            accessibilityService.raiseWindow(axWindow: keyboardElement)
        } else if let window = batch.keyboardWindow {
            accessibilityService.raiseWindowSilently(window)
        }
    }

    // MARK: - Slot Assignment by Position

    /// Template frames for the zones, in CG coordinates
    private func defaultSlotFrames(for sortedZones: [Zone], on screen: NSScreen) -> [CGRect] {
        let screenFrame = screenManager.visibleFrame(for: screen)
        return sortedZones.map { zone in
            let absoluteFrame = screenManager.calculateAbsoluteFrame(relativeFrame: zone.relativeFrame, in: screenFrame)
            return screenManager.convertToCGCoordinates(frame: absoluteFrame, for: screen)
        }
    }

    /// Frames to lay out with. While the layout and the number of windows stay the same, the slots keep
    /// the proportions the user gave them while updating for any visible-area or gap changes; any change
    /// of the window count brings back the template's sizes.
    func slotFrames(
        for template: GridTemplate,
        sortedZones: [Zone],
        windowCount: Int,
        on screen: NSScreen,
        screenID: String
    ) -> [CGRect] {
        let defaults = defaultSlotFrames(for: sortedZones, on: screen)
        guard let layoutManager else { return defaults }
        let state = layoutManager.state(forScreenID: screenID)
        guard state.template?.id == template.id,
              state.slots.count == defaults.count,
              state.managedWindowIDs.count == windowCount else { return defaults }
        let visible = screenManager.visibleCGFrame(for: screen)
        let laidOutFor = slotsVisibleFrame[screenID] ?? visible
        let laidOutGaps = slotsGaps[screenID] ?? screenManager.currentGaps
        let currentGaps = screenManager.currentGaps
        debugLog("AutoTiling", " Same layout and \(windowCount) window(s): keeping the current slot proportions (gaps \(laidOutGaps.windowGap)/\(laidOutGaps.screenEdgeGap) -> \(currentGaps.windowGap)/\(currentGaps.screenEdgeGap))")
        return state.slots.sorted { $0.index < $1.index }.map {
            screenManager.rescale(
                $0.frame,
                from: laidOutFor,
                to: visible,
                fromGaps: laidOutGaps,
                toGaps: currentGaps
            )
        }
    }

    /// Each slot's windows go to the nearest slot of the new layout, so a layout change only resizes them.
    /// New windows take the slots left over, in fill order; with none left they join their app's slot or the last one.
    /// With `newestTakesLargest`, a layout with one clearly larger slot gives it to the newest window
    private func assignSlotsByPosition(
        placed: [(frame: CGRect, windows: [WindowInfo])],
        newWindows: [WindowInfo],
        previousSlotCount: Int,
        slotFrames: [CGRect],
        newestTakesLargest: Bool = false
    ) -> [[WindowInfo]] {
        var assignments: [[WindowInfo]] = Array(repeating: [], count: slotFrames.count)
        guard !slotFrames.isEmpty else { return assignments }

        // Only a growing layout can draw from groups. An empty slot in the same layout may be intentional.
        let expanding = slotFrames.count > previousSlotCount
        let available = expanding ? placed.reduce(0) { $0 + $1.windows.count } : placed.count
        // With fewer windows than slots, fill in layout order (Center Focus puts one window in the center).
        let usableSlots = max(1, min(slotFrames.count, available + newWindows.count))
        let usableFrames = Array(slotFrames.prefix(usableSlots))

        var used = Array(repeating: false, count: usableFrames.count)
        var remainingNewWindows = newWindows
        // Only while the new window gets a slot of its own, so no placed window is pushed into a group
        if newestTakesLargest, let newest = newWindows.first, placed.count < usableFrames.count,
           let largest = Self.clearlyLargestSlot(in: usableFrames) {
            assignments[largest] = [newest]
            used[largest] = true
            remainingNewWindows.removeFirst()
            debugLog("AutoTiling", "   Newest window '\(newest.ownerName)' takes the large slot \(largest + 1)")
        }

        let costs = placed.map { group in
            usableFrames.map { hypot(group.frame.midX - $0.midX, group.frame.midY - $0.midY) }
        }

        // At most 8 slots, so an exhaustive search for the least total movement is cheap
        let mustPlace = min(placed.count, used.filter { !$0 }.count)
        var best: [Int?] = []
        var bestCost = CGFloat.infinity
        var current: [Int?] = []

        func search(_ group: Int, _ cost: CGFloat, _ placedCount: Int) {
            guard cost < bestCost else { return }
            if group == placed.count {
                if placedCount == mustPlace {
                    bestCost = cost
                    best = current
                }
                return
            }
            for slot in usableFrames.indices where !used[slot] {
                used[slot] = true
                current.append(slot)
                search(group + 1, cost + costs[group][slot], placedCount + 1)
                current.removeLast()
                used[slot] = false
            }
            if placed.count - group > mustPlace - placedCount {
                current.append(nil)
                search(group + 1, cost, placedCount)
                current.removeLast()
            }
        }
        search(0, 0, 0)

        var leftover: [WindowInfo] = []
        for (group, slot) in best.enumerated() {
            if let slot {
                assignments[slot] = placed[group].windows
            } else {
                leftover.append(contentsOf: placed[group].windows)
            }
        }

        for window in remainingNewWindows + leftover {
            if let free = assignments.prefix(usableSlots).firstIndex(where: { $0.isEmpty }) {
                assignments[free] = [window]
                continue
            }
            let sameApp = assignments.prefix(usableSlots).firstIndex { slotWindows in
                slotWindows.contains {
                    if let bundleID = window.bundleIdentifier, let other = $0.bundleIdentifier { return bundleID == other }
                    return $0.ownerName == window.ownerName
                }
            }
            assignments[sameApp ?? usableSlots - 1].append(window)
        }

        // New and returning windows get first choice. Moving the last member keeps each group's primary and order.
        if expanding {
            for slot in 0..<usableSlots where assignments[slot].isEmpty {
                guard let group = assignments.firstIndex(where: { $0.count > 1 }) else { break }
                let window = assignments[group].removeLast()
                assignments[slot] = [window]
            }
        }

        return assignments
    }

    /// The slot at least 1.5 times the area of every other one (the big slot of 1 + 2, the center of 2 + 1 + 2)
    private static func clearlyLargestSlot(in frames: [CGRect]) -> Int? {
        let areas = frames.map { $0.width * $0.height }
        guard areas.count >= 2, let largest = areas.indices.max(by: { areas[$0] < areas[$1] }) else { return nil }
        let runnerUp = areas.indices.filter { $0 != largest }.map { areas[$0] }.max() ?? 0
        return areas[largest] >= runnerUp * 1.5 ? largest : nil
    }

    // MARK: - Dynamic Template Selection
    
    /// Clamps `windowCount` to the active `maxWindows` limit (global or per-screen) and resolves
    /// the template for that effective count. If the stored preference points to a deleted custom
    /// template (or is missing), falls back to the built-in default for that exact window count
    /// instead of returning `nil` or reusing an unrelated `activeTemplate`.
    func selectTemplate(for windowCount: Int, forScreenID screenID: String? = nil) -> GridTemplate? {
        let maxWindows = screenID.flatMap { getMaxWindowsForScreen?($0) } ?? preferences.maxWindows
        let effectiveCount = preferences.effectiveWindowCount(for: windowCount, maxWindows: maxWindows)
        guard effectiveCount > 0 else { return nil }

        let pool = allTemplates.isEmpty ? PredefinedTemplates.all : allTemplates
        if let templateID = preferences.templateID(for: effectiveCount) {
            let canonical = PredefinedTemplates.canonicalID(for: templateID)
            if let found = pool.first(where: { $0.id == canonical }) {
                return found
            }
        }

        if let defaultID = AutoTilingPreferences.default.templateID(for: effectiveCount) {
            let canonicalDefault = PredefinedTemplates.canonicalID(for: defaultID)
            if let builtIn = pool.first(where: { $0.id == canonicalDefault })
                ?? PredefinedTemplates.all.first(where: { $0.id == canonicalDefault }) {
                return builtIn
            }
        }

        return pool.first
    }
    
    // MARK: - Smart Window Assignment
    // Window-to-slot assignment itself lives in WindowLayoutManager.assignWindowsToSlots()

    /// Whether `window` matches any slot in `savedLayout` (by saved PID, bundle ID, or owner name).
    nonisolated static func windowMatchesSavedLayout(_ window: WindowInfo, in savedLayout: SavedLayoutInfo) -> Bool {
        savedLayout.slots.contains { slot in
            if slot.groupPIDs?.contains(window.ownerPID) == true {
                return true
            }
            if let windowBundle = window.bundleIdentifier {
                if slot.bundleIdentifier == windowBundle || slot.groupBundleIDs?.contains(windowBundle) == true {
                    return true
                }
            }
            if let savedOwner = slot.ownerName, !savedOwner.isEmpty, savedOwner == window.ownerName {
                return true
            }
            return false
        }
    }

    /// Whether a visible on-screen window whose app is temporarily not answering Accessibility
    /// (such as a Mac Catalyst app waking from App Nap on Space return) should stay in the
    /// Auto-tiling window set instead of being dropped and collapsing the layout.
    nonisolated static func shouldPreserveUnresponsiveWindow(
        _ window: WindowInfo,
        isResponding: Bool,
        knownWindowIDs: Set<CGWindowID>,
        savedLayout: SavedLayoutInfo?,
        minimumSize: CGFloat = WindowManager.minimumTilableSize
    ) -> Bool {
        guard !isResponding else { return false }
        guard window.frame.width >= minimumSize && window.frame.height >= minimumSize else { return false }
        if knownWindowIDs.contains(window.windowID) {
            return true
        }
        guard let savedLayout else { return false }
        return windowMatchesSavedLayout(window, in: savedLayout)
    }

    private func preservedWindowIDs(forScreenID screenID: String) -> Set<CGWindowID> {
        var ids = knownWindowIDsPerScreen[screenID] ?? []
        if let managed = layoutManager?.state(forScreenID: screenID).managedWindowIDs {
            ids.formUnion(managed)
        }
        return ids
    }

    private func isAccessibleOrPreserved(
        _ window: WindowInfo,
        knownIDs: Set<CGWindowID>,
        savedLayout: SavedLayoutInfo? = nil
    ) -> Bool {
        if accessibilityService.isWindowAccessible(window) {
            return true
        }
        // Losing permission does not mean a window closed. Keep its slot on
        // this display but never admit an inaccessible window as a new arrival.
        if !WindowAccess.canControl(pid: window.ownerPID) {
            return knownIDs.contains(window.windowID)
        }
        if Self.shouldPreserveUnresponsiveWindow(
            window,
            isResponding: AppResponsiveness.isResponding(window.ownerPID),
            knownWindowIDs: knownIDs,
            savedLayout: savedLayout
        ) {
            debugLog("AutoTiling", " Preserving unresponsive window '\(window.ownerName)' (windowID=\(window.windowID)) while app wakes")
            return true
        }
        return false
    }
    
    private func filterEligibleWindows(_ windows: [WindowInfo], savedLayout: SavedLayoutInfo? = nil) -> [WindowInfo] {
        var tiledIDs = knownWindowIDsPerScreen.values.reduce(into: Set<CGWindowID>()) { $0.formUnion($1) }
        if let layoutManager {
            for screenID in activeScreens {
                tiledIDs.formUnion(layoutManager.state(forScreenID: screenID).managedWindowIDs)
            }
        }
        return windows.filter { window in
            // Exclude small windows (likely dialogs, color pickers, popovers)
            let minSize = WindowManager.minimumTilableSize
            guard window.frame.width >= minSize && window.frame.height >= minSize else {
                logger.debug("Excluding small window \(window.windowID) (\(Int(window.frame.width))x\(Int(window.frame.height)))")
                return false
            }

            if isWindowFloating?(window.windowID) == true {
                return false
            }
            
            // Exclude dialogs, sheets, and floating windows using WindowClassifier.
            // A tiled or saved-layout window stays while it can't be told apart for a moment
            // (during a resize, or while a Mac Catalyst app is waking from App Nap), because
            // dropping it collapses the layout and swaps windows when the app finishes waking.
            let classification = WindowClassifier.shared.classify(window)
            if classification.reasons.contains(.accessRestricted) {
                return tiledIDs.contains(window.windowID)
            }
            switch classification.decision {
            case .tilable:
                break
            case .unknown where tiledIDs.contains(window.windowID):
                break
            case .unknown where Self.shouldPreserveUnresponsiveWindow(
                window,
                isResponding: AppResponsiveness.isResponding(window.ownerPID),
                knownWindowIDs: tiledIDs,
                savedLayout: savedLayout
            ):
                debugLog("AutoTiling", " Keeping unresponsive saved-layout window '\(window.ownerName)' (windowID=\(window.windowID))")
                break
            default:
                logger.debug("Excluding non-tilable window \(window.windowID)")
                return false
            }
            
            return true
        }
    }
    
    private func filterWindowsOnScreen(_ windows: [WindowInfo], screen: NSScreen) -> [WindowInfo] {
        let screenFrame = screen.frame
        
        return windows.filter { window in
            let windowCenter = CGPoint(
                x: window.frame.midX,
                y: window.frame.midY
            )
            
            // Convert window center from CG coordinates to AppKit coordinates
            let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
            let appKitY = primaryScreenHeight - windowCenter.y
            let appKitCenter = CGPoint(x: windowCenter.x, y: appKitY)
            
            return screenFrame.contains(appKitCenter)
        }
    }
    
    /// Sort windows by priority for zone assignment
    /// Newest/most recently activated window gets the first (largest) zone
    /// - Parameters:
    ///   - screenID: Screen ID for per-screen cache lookup (optional, uses all caches if nil)
    private func sortWindowsByPriority(_ windows: [WindowInfo], forScreenID screenID: String? = nil) -> [WindowInfo] {
        let frontApp = NSWorkspace.shared.frontmostApplication
        
        let knownIDs: Set<CGWindowID>
        if let screenID = screenID {
            knownIDs = knownWindowIDsPerScreen[screenID] ?? []
        } else {
            knownIDs = knownWindowIDsPerScreen.values.reduce(into: Set<CGWindowID>()) { $0.formUnion($1) }
        }
        let newWindowIDs = Set(windows.map { $0.windowID }).subtracting(knownIDs)

        // Windows already in slots keep their order, including the user's swaps
        var currentSlotIndex: [CGWindowID: Int] = [:]
        if let screenID, let layoutManager {
            for slot in layoutManager.state(forScreenID: screenID).slots {
                for slotWindow in slot.windows where currentSlotIndex[slotWindow.windowID] == nil {
                    currentSlotIndex[slotWindow.windowID] = slot.index
                }
            }
        }

        return windows.sorted { w1, w2 in
            let w1IsNew = newWindowIDs.contains(w1.windowID)
            let w2IsNew = newWindowIDs.contains(w2.windowID)

            if w1IsNew != w2IsNew {
                return w1IsNew
            }

            if let i1 = currentSlotIndex[w1.windowID], let i2 = currentSlotIndex[w2.windowID], i1 != i2 {
                return i1 < i2
            }

            let w1IsFront = w1.ownerPID == frontApp?.processIdentifier
            let w2IsFront = w2.ownerPID == frontApp?.processIdentifier
            
            if w1IsFront != w2IsFront {
                return w1IsFront
            }
            
            // Then sort by window ID (HIGHER IDs = newer windows = first in list)
            return w1.windowID > w2.windowID
        }
    }
    
    /// Restore window-to-slot assignments from saved layout info
    /// Keep surviving groups together while leaving enough windows to fill vacant slots.
    private func restoreWindowAssignmentsFromSaved(
        savedInfo: SavedLayoutInfo,
        eligibleWindows: [WindowInfo],
        slotCount: Int
    ) -> [[WindowInfo]] {
        guard slotCount > 0 else { return [] }
        guard !eligibleWindows.isEmpty else { return Array(repeating: [], count: slotCount) }
        
        var slotAssignments: [[WindowInfo]] = Array(repeating: [], count: slotCount)
        var matchedWindowIDs = Set<CGWindowID>()
        
        debugLog("AutoTiling", " Restoring window assignments from saved layout (\(savedInfo.slots.count) slots)")
        
        let members = savedInfo.orderedMembers(in: eligibleWindows)
        var extraWindows = max(0, eligibleWindows.count - slotCount)
        for index in slotAssignments.indices {
            guard let group = members[index] else { continue }
            for window in group {
                let isExtra = !slotAssignments[index].isEmpty
                if isExtra && extraWindows == 0 { break }
                guard matchedWindowIDs.insert(window.windowID).inserted else { continue }
                slotAssignments[index].append(window)
                if isExtra { extraWindows -= 1 }
            }
        }

        for savedSlot in savedInfo.slots {
            guard slotAssignments.indices.contains(savedSlot.index), slotAssignments[savedSlot.index].isEmpty else { continue }
            
            let matchingWindow = eligibleWindows.first { window in
                guard !matchedWindowIDs.contains(window.windowID) else { return false }
                
                if let savedBundle = savedSlot.bundleIdentifier,
                   let windowBundle = window.bundleIdentifier,
                   savedBundle == windowBundle {
                    return true
                }
                
                if let savedOwner = savedSlot.ownerName,
                   window.ownerName == savedOwner {
                    return true
                }
                
                return false
            }
            
            if let window = matchingWindow {
                slotAssignments[savedSlot.index].append(window)
                matchedWindowIDs.insert(window.windowID)
                debugLog("AutoTiling", "   Slot \(savedSlot.index + 1): restored '\(window.ownerName)' (expected '\(savedSlot.ownerName ?? "?")')")
            }
        }
        
        let unmatchedWindows = eligibleWindows.filter { !matchedWindowIDs.contains($0.windowID) }
        if !unmatchedWindows.isEmpty {
            debugLog("AutoTiling", "   \(unmatchedWindows.count) unmatched windows to distribute:")
            for w in unmatchedWindows {
                debugLog("AutoTiling", "     - '\(w.ownerName)' (\(w.bundleIdentifier ?? "no bundle"))")
            }
            
            var emptySlotIndices: [Int] = []
            for i in 0..<slotCount {
                if slotAssignments[i].isEmpty {
                    emptySlotIndices.append(i)
                }
            }
            debugLog("AutoTiling", "   Empty slot indices: \(emptySlotIndices)")
            
            for window in unmatchedWindows {
                if let emptySlotIndex = emptySlotIndices.first {
                    slotAssignments[emptySlotIndex].append(window)
                    emptySlotIndices.removeFirst()
                    debugLog("AutoTiling", "   Slot \(emptySlotIndex + 1): new window '\(window.ownerName)'")
                } else {
                    var targetSlot: Int? = nil
                    
                    for (index, windowsInSlot) in slotAssignments.enumerated() {
                        if let existingWindow = windowsInSlot.first {
                            if let windowBundle = window.bundleIdentifier,
                               let existingBundle = existingWindow.bundleIdentifier,
                               windowBundle == existingBundle {
                                targetSlot = index
                                break
                            }
                            if window.ownerName == existingWindow.ownerName {
                                targetSlot = index
                                break
                            }
                        }
                    }
                    
                    let finalSlot = targetSlot ?? (slotCount - 1)
                    slotAssignments[finalSlot].append(window)
                    debugLog("AutoTiling", "   Slot \(finalSlot + 1): grouped new window '\(window.ownerName)'")
                }
            }
        }
        
        let totalAssigned = slotAssignments.reduce(0) { $0 + $1.count }
        debugLog("AutoTiling", " Restored \(totalAssigned)/\(eligibleWindows.count) windows")
        
        return slotAssignments
    }
}
