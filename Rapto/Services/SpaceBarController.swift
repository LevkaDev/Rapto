//
//  SpaceBarController.swift
//  Rapto
//
//  Menu-bar pill that lists real macOS desktops and the apps
//  with windows on each one.
//

import AppKit
import ApplicationServices
import Combine
import Darwin
import os
import QuartzCore
import SwiftUI

extension Notification.Name {
    static let spaceBarMoveDidEnd = Notification.Name("SpaceBarMoveDidEnd")
}

/// Identifies a single Desktops Bar desktop-creation or desktop-switch operation so callers
/// (such as Workspace open) can cancel only their own navigation without disrupting unrelated work.
nonisolated struct SpaceBarNavigationHandle: Equatable, Hashable, Sendable {
    let id: UInt64
}

nonisolated enum SpaceBarNavigationOutcome: Equatable, Sendable {
    case completed(spaceKey: String?)
    case failed(reason: String)
    case cancelled
}

nonisolated struct SpaceBarAddedDesktop: Equatable, Sendable {
    let id: UInt64
    let key: String?
}

nonisolated enum SpaceBarAddDesktopOutcome: Equatable, Sendable {
    case added(SpaceBarAddedDesktop)
    case failed(reason: String)
    case cancelled
}

@MainActor
struct SpaceBarNavigationTracker {
    typealias AddDesktopCompletion = (SpaceBarAddDesktopOutcome) -> Void

    private var nextHandleID: UInt64 = 0
    private(set) var switchGeneration: Int = 0
    private(set) var activeSwitchHandle: SpaceBarNavigationHandle?
    private(set) var activeAddDesktopHandle: SpaceBarNavigationHandle?
    private var pendingAddDesktopCompletions: [SpaceBarNavigationHandle: AddDesktopCompletion] = [:]

    var isAddingDesktop: Bool {
        activeAddDesktopHandle != nil
    }

    mutating func allocateHandle() -> SpaceBarNavigationHandle {
        nextHandleID &+= 1
        return SpaceBarNavigationHandle(id: nextHandleID)
    }

    @discardableResult
    mutating func beginSwitch(handle: SpaceBarNavigationHandle?) -> Int {
        switchGeneration += 1
        activeSwitchHandle = handle
        return switchGeneration
    }

    mutating func invalidateSwitch() {
        switchGeneration += 1
        activeSwitchHandle = nil
    }

    /// Disarms the retry loop for a switch that has already settled, without touching any newer switch.
    mutating func disarmSwitch(generation: Int, handle: SpaceBarNavigationHandle?) {
        if switchGeneration == generation {
            switchGeneration += 1
            if handle == nil || activeSwitchHandle == handle {
                activeSwitchHandle = nil
            }
        } else if let handle, activeSwitchHandle == handle {
            activeSwitchHandle = nil
            switchGeneration += 1
        }
    }

    mutating func beginAddDesktop(
        handle: SpaceBarNavigationHandle,
        completion: @escaping AddDesktopCompletion
    ) -> Bool {
        guard activeAddDesktopHandle == nil else {
            return false
        }
        activeAddDesktopHandle = handle
        pendingAddDesktopCompletions[handle] = completion
        return true
    }

    func isOwningMissionControl(_ handle: SpaceBarNavigationHandle) -> Bool {
        activeAddDesktopHandle == handle && pendingAddDesktopCompletions[handle] != nil
    }

    /// Releases the Mission Control busy lock once the new desktop exists while keeping `handle`'s
    /// completion registered through the post-close settle delay, so a second `addDesktop` starting
    /// within 0.15s cannot cancel the first caller's callback.
    mutating func releaseMissionControl(for handle: SpaceBarNavigationHandle) {
        if activeAddDesktopHandle == handle {
            activeAddDesktopHandle = nil
        }
    }

    mutating func takeAddDesktopCompletion(
        for handle: SpaceBarNavigationHandle
    ) -> (ownsMissionControl: Bool, completion: AddDesktopCompletion)? {
        guard let completion = pendingAddDesktopCompletions.removeValue(forKey: handle) else {
            return nil
        }
        let ownsMissionControl = activeAddDesktopHandle == handle
        if ownsMissionControl {
            activeAddDesktopHandle = nil
        }
        return (ownsMissionControl, completion)
    }

    /// Cancels only the navigation owned by `handle`, leaving unrelated switches or add-desktop flows intact.
    mutating func cancel(handle: SpaceBarNavigationHandle) -> (
        cancelledSwitch: Bool,
        shouldCloseMissionControl: Bool,
        addDesktopCompletion: AddDesktopCompletion?
    ) {
        var cancelledSwitch = false
        if activeSwitchHandle == handle {
            activeSwitchHandle = nil
            switchGeneration += 1
            cancelledSwitch = true
        }
        if let taken = takeAddDesktopCompletion(for: handle) {
            return (cancelledSwitch, taken.ownsMissionControl, taken.completion)
        }
        return (cancelledSwitch, false, nil)
    }

    /// Cancels every active switch and pending desktop creation (used when Rapto pauses).
    mutating func cancelAll() -> (
        shouldCloseMissionControl: Bool,
        addDesktopCompletions: [AddDesktopCompletion]
    ) {
        switchGeneration += 1
        activeSwitchHandle = nil
        let shouldCloseMissionControl = activeAddDesktopHandle != nil
        activeAddDesktopHandle = nil
        let completions = Array(pendingAddDesktopCompletions.values)
        pendingAddDesktopCompletions.removeAll()
        return (shouldCloseMissionControl, completions)
    }
}

/// Tracks an in-flight Desktops Bar window move across its async wake, probe, carry, and post-release
/// callbacks so Pause can abort safely at any phase while restoring synthetic mouse, cursor, and hotkey state,
/// without a quick follow-up move cancelling the prior move's post-release finalization.
@MainActor
struct SpaceBarMoveLifecycle {
    nonisolated struct MoveToken: Equatable, Sendable {
        let moveID: UInt64
        let pauseEpoch: UInt64
    }

    struct AbortCleanup {
        /// Point where the synthetic mouse button was held down (used when the drag was already confirmed).
        let releaseMousePoint: CGPoint?
        /// Safe outside-window point to drag to before releasing when aborting an unconfirmed probe grab,
        /// avoiding accidental button clicks inside the window.
        let safeDragBeforeReleasePoint: CGPoint?
        /// Original cursor location to warp back to (kept independently of mouse button up/down until restored).
        let cursorRestorePoint: CGPoint?
        let shouldReassociateMouse: Bool
        let mouseSource: CGEventSource?
        let restoreHotKey: (() -> Void)?
    }

    private(set) var currentMoveID: UInt64 = 0
    /// Incremented ONLY on Pause (`abortActiveMoveForPause()`), keeping post-release finalization of an
    /// earlier move intact when a second quick move starts without any Pause.
    private(set) var pauseEpoch: UInt64 = 0
    private(set) var activeMoveID: UInt64?
    private(set) var heldMousePoint: CGPoint?
    private(set) var safeReleasePoint: CGPoint?
    private(set) var cursorRestorePoint: CGPoint?
    private(set) var shouldReassociateMouse: Bool = false
    private var mouseSource: CGEventSource?
    private var restoreHotKey: (() -> Void)?

    var hasActiveMove: Bool { activeMoveID != nil }

    mutating func beginMove() -> MoveToken {
        currentMoveID &+= 1
        activeMoveID = currentMoveID
        heldMousePoint = nil
        safeReleasePoint = nil
        cursorRestorePoint = nil
        shouldReassociateMouse = false
        mouseSource = nil
        restoreHotKey = nil
        return MoveToken(moveID: currentMoveID, pauseEpoch: pauseEpoch)
    }

    /// True while `token` is the currently active pre-release move and no Pause has occurred since it started.
    func isActiveMove(_ token: MoveToken) -> Bool {
        activeMoveID == token.moveID && pauseEpoch == token.pauseEpoch
    }

    /// True while no Pause has occurred since `token` started (used for post-release finalization so a
    /// quick second move does not cancel the first move's `undoProbeShift` / `onDidMoveWindow`).
    func isPauseEpochCurrent(_ token: MoveToken) -> Bool {
        pauseEpoch == token.pauseEpoch
    }

    /// True while `token` is still the newest move started and no Pause has occurred since (used for
    /// `returnHome` and `performFocus` so an earlier move's callback never hijacks a newer move).
    func isLatestMove(_ token: MoveToken) -> Bool {
        currentMoveID == token.moveID && pauseEpoch == token.pauseEpoch
    }

    mutating func noteCursorCaptured(_ cursor: CGPoint, for token: MoveToken) {
        guard isActiveMove(token) else { return }
        cursorRestorePoint = cursor
        shouldReassociateMouse = true
    }

    mutating func noteMouseDown(
        at point: CGPoint,
        safeReleasePoint: CGPoint?,
        cursor: CGPoint,
        source: CGEventSource?,
        for token: MoveToken
    ) {
        guard isActiveMove(token) else { return }
        heldMousePoint = point
        self.safeReleasePoint = safeReleasePoint
        cursorRestorePoint = cursor
        shouldReassociateMouse = true
        mouseSource = source
    }

    mutating func noteGrabConfirmed(for token: MoveToken) {
        guard isActiveMove(token) else { return }
        safeReleasePoint = nil
    }

    /// Clears only the held mouse button state; keeps `cursorRestorePoint` and `shouldReassociateMouse`
    /// intact until the cursor is explicitly restored or the active move finishes.
    mutating func noteMouseUp(for token: MoveToken) {
        guard isActiveMove(token) else { return }
        heldMousePoint = nil
        safeReleasePoint = nil
        mouseSource = nil
    }

    mutating func noteCursorRestored(for token: MoveToken) {
        guard isActiveMove(token) else { return }
        cursorRestorePoint = nil
        shouldReassociateMouse = false
    }

    mutating func noteHotKeyRestore(_ restore: (() -> Void)?, for token: MoveToken) {
        guard isActiveMove(token) else { return }
        restoreHotKey = restore
    }

    mutating func noteHotKeyRestored(for token: MoveToken) {
        guard isActiveMove(token) else { return }
        restoreHotKey = nil
    }

    /// Marks the active physical drag finished (e.g. after `release()` restores mouse/cursor/hotkey)
    /// without bumping `pauseEpoch`, so post-release finalization callbacks remain valid.
    mutating func finishActiveMove(_ token: MoveToken) {
        guard activeMoveID == token.moveID else { return }
        activeMoveID = nil
        heldMousePoint = nil
        safeReleasePoint = nil
        cursorRestorePoint = nil
        shouldReassociateMouse = false
        mouseSource = nil
        restoreHotKey = nil
    }

    /// Aborts any active move AND invalidates every pending post-release callback by incrementing `pauseEpoch`.
    /// Returns cleanup instructions whenever mouse/cursor/hotkey or an active move needs teardown.
    mutating func abortAllForPause() -> AbortCleanup? {
        pauseEpoch &+= 1
        let hadActive = activeMoveID != nil
            || heldMousePoint != nil
            || safeReleasePoint != nil
            || cursorRestorePoint != nil
            || shouldReassociateMouse
            || restoreHotKey != nil
        guard hadActive else { return nil }
        let cleanup = AbortCleanup(
            releaseMousePoint: heldMousePoint,
            safeDragBeforeReleasePoint: safeReleasePoint,
            cursorRestorePoint: cursorRestorePoint,
            shouldReassociateMouse: shouldReassociateMouse,
            mouseSource: mouseSource,
            restoreHotKey: restoreHotKey
        )
        currentMoveID &+= 1
        activeMoveID = nil
        heldMousePoint = nil
        safeReleasePoint = nil
        cursorRestorePoint = nil
        shouldReassociateMouse = false
        mouseSource = nil
        restoreHotKey = nil
        return cleanup
    }
}

private let logger = Logger(subsystem: "app.rapto.mac", category: "SpaceBar")

/// Electron apps such as HEY do not answer `_AXWindowID`, but this works for them.
@_silgen_name("_AXUIElementGetWindow")
private nonisolated func SpaceBarAXGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("GetProcessForPID")
private func SpaceBarGetProcessForPID(_ pid: pid_t, _ psn: UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

/// Bring this window forward without moving it onto another desktop.
private let spaceBarFocusWindowOnly: UInt32 = 0x200

private let spaceBarSkyLight: UnsafeMutableRawPointer = {
    dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) ?? UnsafeMutableRawPointer(bitPattern: 1)!
}()

private typealias SpaceBarConnectionFn = @convention(c) () -> Int32
private typealias SpaceBarOrderedInFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<UInt8>) -> Void
private typealias SpaceBarCopySpaceWindowsFn = @convention(c) (
    Int32, Int32, CFArray, UInt32, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<UInt64>
) -> CFArray?
private typealias SpaceBarFrontProcess = @convention(c) (
    UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32
) -> OSStatus
private typealias SpaceBarSetConnectionPropertyFn = @convention(c) (
    SpaceBarConnectionID, SpaceBarConnectionID, CFString, CFTypeRef
) -> Int32
private typealias SpaceBarCursorIsVisibleFn = @convention(c) () -> UInt32

// MARK: - Private CGS

// MARK: - Workaround:
// Cause: The public CGWindowList doesn't say which desktop a window is on,
//        and there is no public way to switch desktops.
// Context: Desktops Bar. Same class of private calls that already reads the list of desktops.
private typealias SpaceBarConnectionID = UInt32

@_silgen_name("CGSMainConnectionID")
private func SpaceBarMainConnectionID() -> SpaceBarConnectionID

@_silgen_name("CGSCopySpacesForWindows")
private func SpaceBarCopySpacesForWindows(_ connection: SpaceBarConnectionID, _ selector: Int32, _ windows: CFArray) -> CFArray?

private let spaceBarWindowSelector: Int32 = 7

@_silgen_name("CGSGetSymbolicHotKeyValue")
private func SpaceBarGetSymbolicHotKeyValue(
    _ hotKey: Int32,
    _ keyEquivalent: UnsafeMutablePointer<UInt16>,
    _ virtualKeyCode: UnsafeMutablePointer<UInt16>,
    _ modifiers: UnsafeMutablePointer<UInt32>
) -> Int32

@_silgen_name("CGSIsSymbolicHotKeyEnabled")
private func SpaceBarIsSymbolicHotKeyEnabled(_ hotKey: Int32) -> Bool

@_silgen_name("CGSSetSymbolicHotKeyEnabled")
private func SpaceBarSetSymbolicHotKeyEnabled(_ hotKey: Int32, _ enabled: Bool) -> Int32

/// "Switch to Desktop 1" in Keyboard Shortcuts → Mission Control. Desktop N is this plus N − 1.
private let spaceBarSwitchToDesktopOneHotKey: Int32 = 118

// MARK: - Model

struct SpaceBarWindowRef {
    let windowID: CGWindowID
    let pid: pid_t
    let title: String
    let ownerName: String
}

nonisolated struct SpaceBarGlyphKey: Hashable, Sendable {
    let spaceID: UInt64
    let pid: pid_t
}

struct SpaceBarGlyph: Identifiable {
    let pid: pid_t
    let bundleIdentifier: String?
    let appName: String
    let icon: NSImage
    let windows: [SpaceBarWindowRef]

    init(
        pid: pid_t,
        bundleIdentifier: String? = nil,
        appName: String,
        icon: NSImage,
        windows: [SpaceBarWindowRef]
    ) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.icon = icon
        self.windows = windows
    }

    var id: String { "\(pid)" }
    var count: Int { windows.count }
}

struct SpaceBarSpace: Identifiable {
    let id: UInt64
    /// The key Rapto stores this desktop's mode and layout under.
    let key: String
    let number: Int
    let isCurrent: Bool
    /// The space macOS makes for an app in full screen. It has no number, mode or layout.
    let isFullScreen: Bool
    let glyphs: [SpaceBarGlyph]
}

struct SpaceBarDisplay: Identifiable {
    let id: String
    let spaces: [SpaceBarSpace]
}

/// Where a shortcut sends the front window.
enum SpaceBarMoveTarget: Equatable {
    /// The desktop with this number on the window's display
    case number(Int)
    case next
    case previous
}

/// When the pill is on screen.
enum SpaceBarPresentation: String, CaseIterable, Identifiable {
    case always
    case onHover
    /// In the menu bar when there is room; auto-hides below it on notched screens or when crowded.
    case automatic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .always: return "Always On"
        case .onHover: return "Auto-Hide"
        case .automatic: return "Automatic"
        }
    }
}

enum SpaceBarStyle: String, CaseIterable, Identifiable {
    /// A dark pill whatever is behind the menu bar
    case dark
    /// A translucent pill that goes light or dark with the menu bar
    case glass
    /// No pill: the desktops sit in the menu bar like its own items
    case plain

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dark: return "Dark"
        case .glass: return "Glass"
        case .plain: return "Plain"
        }
    }
}

// MARK: - Controller

/// Builds the desktop snapshot and keeps one pill on each screen's menu bar.
@MainActor
final class SpaceBarController: ObservableObject {

    @Published private(set) var displays: [SpaceBarDisplay] = []
    /// Whether macOS Accessibility permission is currently granted; when false, the bar shows a warning icon.
    @Published var hasAccessibilityPermission = true
    var onAccessibilityWarningClicked: (() -> Void)?
    /// Whether Window Flow is currently open (highlights the Flow button on the bar).
    @Published var isWindowFlowOpen = false
    /// Whether Rapto is currently paused; blocks desktop switching, focusing, moving, and desktop creation.
    @Published private(set) var isPaused = false
    /// Live shortcut string for Window Flow shown in the bar button tooltip, or nil when unbound.
    @Published var windowFlowShortcut: String?
    /// Fired when the user clicks the Window Flow button on a display's bar.
    var onWindowFlowClicked: ((String) -> Void)?
    /// Fired when the bar sees regular desktops on a display change order without adding or removing any.
    var onDesktopOrderChanged: ((String) -> Void)?
    private var lastRegularSpaceOrderByDisplay: [String: [UInt64]] = [:]
    /// Outline of the current desktop, the same color as the active window border
    @Published var currentDesktopColor: NSColor = .systemBlue
    @Published var style: SpaceBarStyle = .dark {
        didSet {
            guard style != oldValue else { return }
            applyStyle()
        }
    }
    /// Whether the menu bar draws light text. macOS picks that from the wallpaper behind the bar
    @Published private(set) var menuBarIsDark = true
    /// A zero-width status item: its button carries the menu bar's own appearance
    private var appearanceProbe: NSStatusItem?

    private var isEnabled = true
    private var started = false
    /// `start` was called and the first layout waits for the next turn of the main loop.
    private var startScheduled = false
    private var fingerprint = ""
    private struct CachedIcon {
        let image: NSImage
        let pixels: Data?
        let fetchedAt: Date
        let settled: Bool
    }
    private var icons: [pid_t: CachedIcon] = [:]
    private var iconRevision = 0
    /// Asking an app whether it is hidden is a round trip to LaunchServices, so answers are kept between refreshes.
    /// Cleared on every app launch/quit/activate/hide/unhide notification, and periodically as a safety net.
    private var hiddenByPID: [pid_t: Bool] = [:]
    private var hiddenByPIDResetDate = Date()
    private let hiddenByPIDLifetime: TimeInterval = 10
    private var cycleIndex: [String: Int] = [:]
    /// Remembers each desktop's app icon order across refreshes so focus changes do not shuffle icons.
    private var glyphOrderBySpace: [UInt64: [pid_t]] = [:]
    private var navigationTracker = SpaceBarNavigationTracker()
    private var moveLifecycle = SpaceBarMoveLifecycle()
    private var activeDragFocus: DragFocus?
    private var didAskForSwitchPermission = false
    /// Work to do once a desktop is on screen. Returns false to try again later.
    private var pendingAction: (
        spaceID: UInt64,
        displayID: String,
        token: Int,
        handle: SpaceBarNavigationHandle?,
        switchGeneration: Int?,
        sawTargetSpace: Bool,
        settleDelay: TimeInterval,
        run: () -> Bool,
        onAbort: ((SpaceBarNavigationOutcome) -> Void)?
    )?
    private var actionToken = 0
    /// Frames of each desktop segment in its pill, for finding the right-clicked desktop.
    private var segmentFrames: [String: [UInt64: CGRect]] = [:]
    /// Frames of each app icon in its pill, for finding a right-clicked app glyph.
    private var glyphFrames: [String: [SpaceBarGlyphKey: CGRect]] = [:]
    /// Proven title-bar grab anchors remembered per app across restarts.
    private var grabMemory = DesktopMoveGrabMemory()
    /// Lightweight global mouse-down monitor that passively learns title-bar grab spots when
    /// the user moves a window of an app not yet stored in `grabMemory`.
    private var userDragDownMonitor: Any?
    /// Temporary drag/mouse-up monitor installed only while tracking a candidate title-bar press
    /// on an uncached app; removed as soon as the press ends or cancels.
    private var userDragActiveMonitor: Any?
    private var userDragCandidate: UserDragCandidate?
    /// Apps we recently asked the user to drag once after a failed desktop move.
    private var pendingTeachRequests: [String: PendingTeachRequest] = [:]

    /// Builds the right-click menu for a desktop (and optional clicked app glyph) on a display.
    var menuBuilder: ((SpaceBarSpace, SpaceBarGlyph?, String) -> NSMenu?)?
    /// Fired when the user hovers the notch / top hover zone and reveals a hidden Desktops Bar.
    var onUserRevealedHoverBar: (() -> Void)?
    /// Fired when the user interacts with the Desktops Bar (switches desktops, focuses an app, or moves a window).
    var onUserUsedDesktopsBar: (() -> Void)?
    /// Whether a window moved from the pill takes the user along. Option on drop flips it.
    var movesFollowWindow = false
    /// Whether in-action hints (such as the live bar drag label) are shown.
    var showsHints = true {
        didSet {
            guard showsHints != oldValue else { return }
            if !showsHints {
                lastRenderedDragHintContent = nil
                dragHint.hide()
            } else if activeGlyphDrag != nil {
                refreshDragHint()
            }
        }
    }
    @Published var presentation: SpaceBarPresentation = .automatic {
        didSet {
            guard presentation != oldValue else { return }
            cancelHoverAnimations()
            revealed.removeAll()
            if started {
                applyStyle()
                layoutPanels()
                if presentation != .always {
                    scheduleMenuBarScan(fullDiscovery: knownMenuBarExtraPIDs.isEmpty, delay: 0.05)
                }
            }
        }
    }
    /// Displays whose pill grew too wide for the center of the menu bar and stepped below it on hover.
    @Published private(set) var crowdedDisplays = Set<String>()
    /// Displays whose compact Auto-Hide indicator had to fall back below the menu bar (menu bar packed edge-to-edge).
    @Published private(set) var indicatorBelowMenuBar = Set<String>()
    /// Last measured width occupied by left app menus and right status icons in the menu bar.
    private var measuredMenuBarOccupancy: MenuBarOccupancy?
    /// PIDs observed to own right-side menu bar status items (`AXExtrasMenuBar`), for fast (~5 ms) refreshes.
    private var knownMenuBarExtraPIDs = Set<pid_t>()
    private var lastFullMenuBarDiscovery: Date = .distantPast
    private var menuBarScanWork: DispatchWorkItem?
    private var isScanningMenuBar = false
    private var pendingMenuBarScan: Bool? // nil = none, false = fast refresh, true = full discovery
    private let menuBarProbeQueue = DispatchQueue(label: "app.rapto.menubar-probe", qos: .utility)
    /// Displays whose hover-only pill is showing right now.
    @Published private(set) var revealed = Set<String>()
    /// Displays currently running a hover fade-out animation so refresh ticks do not cut it short.
    private var hidingDisplays = Set<String>()
    private var hideAnimationTokens: [String: Int] = [:]
    private var hideWork: [String: DispatchWorkItem] = [:]
    /// Shown after a desktop switch until this time, even without the pointer.
    private var flashUntil: [String: Date] = [:]
    private var isShowingMenu = false
    /// A window is about to leave this desktop (its key) on a display. The desktop is on screen.
    var onWillMoveWindow: ((CGWindowID, String, String) -> Void)?
    /// Mode of the destination desktop on the physical display, even after returning home.
    var moveDestinationMode: ((_ spaceKey: String, _ displayID: String) -> TilingMode?)?
    /// A window has landed on this desktop (its key) on a display.
    var onDidMoveWindow: ((CGWindowID, String, String) -> Void)?
    /// Direct moves can leave a visible layout without generating a desktop change.
    var onDirectTransfer: ((WindowInfo, String, String, String) -> Void)?
    /// When the desktop id last changed. Focusing during the switch animation does nothing.
    private var spaceBecameCurrent: [String: (id: UInt64, at: Date)] = [:]
    private var isMovingWindow = false
    // Keep this separate from the drag flag: an earlier mouse-up still has to release its watchers.
    private var directMoveTask: Task<Void, Never>?
    private var moveBusy: Bool { isMovingWindow || directMoveTask != nil || pendingCommandMove != nil }
    private var pendingCommandMove: DesktopMoveConfirmation?

    /// Optional test seams for deterministic CLI / URL desktop action testing without live CG/AX calls.
    var managedDisplaysOverride: (mapping: SpaceDisplayMapping, displays: [[String: Any]])?
    var snapshotProvider: (() -> [SpaceBarDisplay])?
    var accessibilityTrustedProvider: (() -> Bool)?
    var windowAccessErrorProvider: (pid_t) -> String? = { WindowAccess.explicitActionError(pid: $0) }
    var isOnAllDesktopsProvider: ((CGWindowID) -> Bool)?
    var frontmostPIDProvider: (() -> pid_t?)?
    var focusedWindowIDProvider: ((pid_t) -> CGWindowID?)?
    var liveWindowResolver: ((SpaceBarWindowRef?, pid_t, UInt64, String) -> SpaceBarWindowRef?)?
    var directMoveInitiator: ((CGWindowID, UInt64) -> Bool)?
    var singleWindowMoveInitiator: ((SpaceBarWindowRef, UInt64) -> SingleWindowDesktopMove.Assignment?)?
    var desktopMoveEnvironmentOverride: DesktopMoveEnvironment?
    var desktopMoveFramesOverride: [(String, CGRect)]?
    private var desktopMoveEnvironment: DesktopMoveEnvironment { desktopMoveEnvironmentOverride ?? .current }
    var moveInitiator: ((SpaceBarWindowRef, UInt64, String, UInt64?, @escaping (Bool) -> Void) -> Void)?
    var windowSpaceIDsProvider: ((CGWindowID) -> [UInt64])?
    var switchInitiator: ((UInt64, String) -> Void)?
    var focusInitiator: ((SpaceBarWindowRef, UInt64, String) -> Void)?

    private static var isRunningUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private func beepIfInteractive() {
        guard !Self.isRunningUnderXCTest else { return }
        NSSound.beep()
    }

    private func isAccessibilityTrusted() -> Bool {
        accessibilityTrustedProvider?() ?? AXIsProcessTrusted()
    }

    /// Only a user action can ask for access. Resolve its target first and never
    /// resume the command against whichever window is in front after the prompt.
    private func windowAccessError(pid: pid_t, displayID: String, notify: Bool = true) -> RaptoCommandError? {
        guard let error = windowAccessErrorProvider(pid) else { return nil }
        if notify, !Self.isRunningUnderXCTest, let screen = screen(forDisplayID: displayID) {
            showNotice(error, on: screen)
        }
        return RaptoCommandError(error, exitCode: 1)
    }

    private func readSnapshot(rememberOrder: Bool) -> [SpaceBarDisplay] {
        if let snapshotProvider {
            return snapshotProvider()
        }
        return makeSnapshot(rememberOrder: rememberOrder)
    }

    private func managedDisplays(connection: SpaceBarConnectionID) -> [[String: Any]]? {
        if let fixture = managedDisplaysOverride {
            return fixture.mapping.normalized(fixture.displays)
        }
        guard let raw = SpaceManager.managedDisplays(connection: connection) else { return nil }
        return SpaceDisplayMapping.forSnapshot(raw).normalized(raw)
    }

    private func desktopOwner(for displayID: String) -> String {
        if let fixture = managedDisplaysOverride { return fixture.mapping.desktopOwner(for: displayID) }
        if NSScreen.screensHaveSeparateSpaces && displayID != "Main" { return displayID }
        return SpaceDisplayMapping.current.desktopOwner(for: displayID)
    }

    func barDisplay(for displayID: String, in snapshot: [SpaceBarDisplay]) -> SpaceBarDisplay? {
        if let match = snapshot.first(where: { $0.id == displayID }) { return match }
        let owner = desktopOwner(for: displayID)
        return snapshot.first { $0.id == owner }
    }

    // MARK: - Workaround: Rapto's own drag watchers react to the mouse events of a move
    // Cause: A move presses, drags and releases the mouse by itself, sometimes several times.
    //        To the services that watch the user's drags these look like the user's own: a
    //        release scheduled a check for new windows that ran while the desktop was still
    //        switching, took the windows of the incoming desktop for new ones and put them
    //        into the layout of the desktop being left.
    // Context: While this is set, and for a moment after the last release, the drag watchers
    //          and the check for new windows stand down.
    private(set) static var isDrivingMouse = false
    /// The window being moved, while `isDrivingMouse` is set. Until it is let go it also goes
    /// where the user's hand moves the mouse, so its frame says nothing about its slot.
    private(set) static var movingWindowID: CGWindowID?

    private lazy var frontProcess: SpaceBarFrontProcess? = {
        guard let symbol = dlsym(spaceBarSkyLight, "_SLPSSetFrontProcessWithOptions") else { return nil }
        return unsafeBitCast(symbol, to: SpaceBarFrontProcess.self)
    }()

    private lazy var orderedIn: (connection: Int32, function: SpaceBarOrderedInFn)? = {
        guard let connectionSymbol = dlsym(spaceBarSkyLight, "SLSMainConnectionID"),
              let orderedSymbol = dlsym(spaceBarSkyLight, "SLSWindowIsOrderedIn") else { return nil }
        let connection = unsafeBitCast(connectionSymbol, to: SpaceBarConnectionFn.self)()
        let function = unsafeBitCast(orderedSymbol, to: SpaceBarOrderedInFn.self)
        return (connection, function)
    }()

    private lazy var copySpaceWindows: (connection: Int32, function: SpaceBarCopySpaceWindowsFn)? = {
        guard let connectionSymbol = dlsym(spaceBarSkyLight, "SLSMainConnectionID"),
              let copySymbol = dlsym(spaceBarSkyLight, "SLSCopyWindowsWithOptionsAndTags") else { return nil }
        let connection = unsafeBitCast(connectionSymbol, to: SpaceBarConnectionFn.self)()
        let function = unsafeBitCast(copySymbol, to: SpaceBarCopySpaceWindowsFn.self)
        return (connection, function)
    }()

    private var panels: [String: NSPanel] = [:]
    /// Compact menu-bar hover badge shown on non-notched displays while the full bar is auto-hidden.
    private var indicatorPanels: [String: NSPanel] = [:]
    private var indicatorSizes: [String: CGSize] = [:]
    /// Screen of each display with a pill, kept from the last layout for the pointer handler
    private var screensByDisplay: [String: NSScreen] = [:]
    private var observers: [NSObjectProtocol] = []
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var timer: Timer?
    /// Displays whose current space is a full-screen app.
    private var fullscreenDisplays = Set<String>()
    private var lastPointerCheck = Date.distantPast

    private let ignoredOwners: Set<String> = [
        "Window Server", "Dock", "SystemUIServer", "Control Center",
        "Notification Center", "Spotlight", "TextInputMenuAgent",
        "universalaccessd", "loginwindow", "WindowManager",
        "CursorUIViewService", "AirBuddyHelper"
    ]

    init() {}

    func start(enabled: Bool) {
        isEnabled = enabled
        guard !started else {
            applyVisibility()
            return
        }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }
        guard !startScheduled else { return }
        startScheduled = true
        // AppState calls this from its initializer, which SwiftUI runs while it resolves the
        // app's scenes. Sizing a panel there lays out its NSHostingView in the middle of that
        // graph update, and AttributeGraph aborts the app on some display setups. The panels
        // are built on the next turn of the main loop, after the update has finished; until
        // then `started` is false, so setters called from the initializer lay out nothing.
        DispatchQueue.main.async { [weak self] in
            self?.finishStart()
        }
    }

    private func finishStart() {
        started = true
        #if DEBUG
        let environment = desktopMoveEnvironment
        logger.notice("Desktop move method at startup: \(environment.method.rawValue, privacy: .public), displays: \(environment.displayCount)")
        #endif
        grabMemory = DesktopMoveGrabMemory.load()
        applyStyle()
        observe()
        refresh()
        scheduleMenuBarScan(fullDiscovery: true, delay: 0.2)
        askForSwitchPermissionIfNeeded()
    }

    private func persistGrabMemory() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        grabMemory.save()
    }

    /// The style drawn on this display. Whenever the pill hangs below the menu bar (notched screens,
    /// Auto-Hide, or crowded Automatic), it sits over windows where only the dark pill stays readable.
    func look(displayID: String) -> SpaceBarStyle {
        guard style != .dark, let screen = screensByDisplay[displayID] ?? screen(forDisplayID: displayID) else { return style }
        return placesBelowMenuBar(screen, displayID: displayID) ? .dark : style
    }

    /// App icon size in the pill, in step with the menu bar's own icons: 16 pt in a
    /// 24 pt bar, larger in the taller bars of bigger menu bar sizes and notched screens.
    func iconSize(displayID: String) -> CGFloat {
        guard let screen = screensByDisplay[displayID] ?? screen(forDisplayID: displayID) else { return 16 }
        // A hidden menu bar reports no height, so the status bar thickness stands in
        let height = max(menuBarHeight(of: screen), NSStatusBar.system.thickness)
        return min(max((height * 0.6).rounded(), 16), 20)
    }

    private func applyStyle() {
        guard started else { return }
        if style != .dark { watchMenuBarAppearance() }
        readMenuBarAppearance()
        for (displayID, panel) in panels {
            // A window shadow traces whatever is drawn, so only the opaque pill may have one
            panel.hasShadow = look(displayID: displayID) == .dark
            panel.invalidateShadow()
        }
    }

    private func watchMenuBarAppearance() {
        guard appearanceProbe == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: 0)
        // Its own name: under a default one it inherits the saved "hidden" state of the
        // menu bar icon, and a hidden item never gets the bar's appearance
        item.autosaveName = "RaptoMenuBarAppearanceProbe"
        item.isVisible = true
        appearanceProbe = item
    }

    /// Read on every refresh: the status item reports no change when macOS repaints the bar,
    /// and until its window is placed in the bar it only has a default appearance.
    private func readMenuBarAppearance() {
        guard style != .dark else { return }
        let isDark: Bool
        if NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            // In Dark mode the menu bar text is always light
            isDark = true
        } else if let window = appearanceProbe?.button?.window, window.frame.height > 0 {
            // In Light mode macOS picks the text colour from the wallpaper behind the bar
            isDark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        } else {
            return
        }
        guard isDark != menuBarIsDark else { return }
        menuBarIsDark = isDark
        debugLog("[SpaceBar] menu bar is \(isDark ? "dark" : "light")")
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if started {
            applyVisibility()
        }
    }

    /// Suspends or resumes Desktops Bar window/desktop actions without hiding the bar itself,
    /// so the user can always right-click to resume Rapto even when the menu bar icon is hidden.
    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        if paused {
            endGlyphDrag()
            cancelDirectMove()
            abortActiveMove()
            if let move = pendingCommandMove {
                finishCommandMove(move, .failure("Desktop move cancelled because Rapto was paused."))
            }
            clearPendingAction(notify: .cancelled)
            let cancelled = navigationTracker.cancelAll()
            if cancelled.shouldCloseMissionControl {
                closeMissionControl()
            }
            for completion in cancelled.addDesktopCompletions {
                completion(.cancelled)
            }
            updateUserDragLearning(needed: false)
        } else if started {
            updateUserDragLearning(needed: isEnabled || !pendingTeachRequests.isEmpty)
        }
    }

    /// Switch to a desktop. A click on the number does not activate an app.
    func switchTo(spaceID: UInt64, displayID: String) {
        guard !isPaused else { return }
        onUserUsedDesktopsBar?()
        clearPendingAction(notify: .cancelled)
        askForSwitchPermissionIfNeeded()
        _ = startSwitch(spaceID: spaceID, displayID: displayID, handle: nil)
    }

    /// Current desktop number (1-based) and regular desktop count for a display,
    /// reading live Spaces state even when the Desktops Bar is turned off.
    func desktopSummary(forDisplayID displayID: String) -> (currentNumber: Int, totalCount: Int)? {
        guard let display = barDisplay(for: displayID, in: readSnapshot(rememberOrder: false)) else {
            return nil
        }
        let desktops = display.spaces.filter { !$0.isFullScreen }
        guard let current = desktops.first(where: \.isCurrent) else {
            return nil
        }
        return (currentNumber: current.number, totalCount: desktops.count)
    }

    /// Switch to a numbered, next, or previous regular desktop on `displayID`.
    /// Works even when the Desktops Bar is hidden.
    @discardableResult
    func switchDesktop(to target: SpaceBarMoveTarget, onDisplayID displayID: String) -> Bool {
        if case .success = switchDesktopResult(to: target, onDisplayID: displayID) {
            return true
        }
        return false
    }

    /// Switch to a numbered, next, or previous regular desktop on `displayID`, returning an explicit
    /// error when paused, missing Accessibility permission, or targeting a nonexistent desktop.
    func switchDesktopResult(
        to target: SpaceBarMoveTarget,
        onDisplayID displayID: String,
        reply: DesktopCommandReply? = nil
    ) -> Result<String, RaptoCommandError> {
        guard !isPaused else {
            return .failure(RaptoCommandError(RaptoCommandExecutor.pausedErrorMessage, exitCode: 1))
        }
        guard let display = barDisplay(for: displayID, in: readSnapshot(rememberOrder: false)) else {
            return .failure(RaptoCommandError("No matching desktop on the active display.", exitCode: 1))
        }
        let desktops = display.spaces.filter { !$0.isFullScreen }
        let destination: SpaceBarSpace?
        switch target {
        case .number(let number):
            destination = desktops.first { $0.number == number }
        case .next, .previous:
            let step = target == .next ? 1 : -1
            let currentIndex = desktops.firstIndex(where: \.isCurrent)
            destination = currentIndex
                .map { $0 + step }
                .flatMap { desktops.indices.contains($0) ? desktops[$0] : nil }
        }
        guard let destination else {
            return .failure(RaptoCommandError("No matching desktop on the active display.", exitCode: 1))
        }
        if destination.isCurrent {
            return .success("Already on Desktop \(destination.number)")
        }
        guard isAccessibilityTrusted() else {
            askForSwitchPermissionIfNeeded()
            return .failure(RaptoCommandError(WindowAccess.usesScopedPermissions
                ? WindowAccessScope.denied.explanation
                : "Cannot switch desktops: Accessibility permission is turned off.", exitCode: 1))
        }
        if let reply {
            guard !moveBusy else {
                return .failure(RaptoCommandError("Another desktop move is already in progress.", exitCode: 1))
            }
            onUserUsedDesktopsBar?()
            let handle = allocateNavigationHandle()
            reply.waitForResult { [weak self] in self?.cancelDesktopNavigation(handle) }
            perform(on: destination.id, displayID: display.id, handle: handle) { outcome in
                switch outcome {
                case .completed:
                    reply.finish(.success("Switched to Desktop \(destination.number)\n"))
                case .failed(let reason):
                    reply.finish(.failure("Could not switch to Desktop \(destination.number): \(reason)."))
                case .cancelled:
                    reply.finish(.failure("Switch to Desktop \(destination.number) cancelled."))
                }
            }
        } else if let switchInitiator {
            switchInitiator(destination.id, display.id)
        } else {
            switchTo(spaceID: destination.id, displayID: display.id)
        }
        return .success("Switching to Desktop \(destination.number)")
    }

    /// Toggles Window Flow for the display owning this bar.
    func openWindowFlow(displayID: String) {
        guard !isPaused else { return }
        onWindowFlowClicked?(displayID)
    }

    /// Open the app shown by this icon. If its desktop is hidden, switch there
    /// first and activate the window only after that desktop is on screen.
    func focus(_ glyph: SpaceBarGlyph, on spaceID: UInt64, displayID: String) {
        guard !isPaused, !glyph.windows.isEmpty else { return }
        onUserUsedDesktopsBar?()
        let key = "\(spaceID)-\(glyph.pid)"
        let index = cycleIndex[key] ?? 0
        let candidate = glyph.windows[index % glyph.windows.count]
        guard let window = resolveLiveWindow(candidate, pid: glyph.pid, on: spaceID, displayID: displayID),
              windowAccessError(pid: window.pid, displayID: displayID) == nil else { return }
        cycleIndex[key] = (index + 1) % glyph.windows.count
        if !AppResponsiveness.isResponding(glyph.pid), let screen = screen(forDisplayID: displayID) {
            showNotice(AppResponsiveness.notRespondingMessage(appName: glyph.appName), on: screen)
        }
        whenOnScreen(spaceID, displayID: displayID) { [weak self] in
            guard let self,
                  let live = self.resolveLiveWindow(window, pid: glyph.pid, on: spaceID, displayID: displayID) else { return false }
            self.performFocus(pid: live.pid, windowID: live.windowID)
            return true
        }
    }

    /// Run a menu action for a desktop. Switches to it first, so the result is on screen.
    func perform(on spaceID: UInt64, displayID: String, _ action: @escaping () -> Void) {
        perform(on: spaceID, displayID: displayID, handle: nil) { outcome in
            if case .completed = outcome {
                action()
            }
        }
    }

    /// Switches to `spaceID` on `displayID` (if not already current) under an optional caller-owned
    /// navigation handle, always invoking `completion` once with `.completed`, `.failed`, or `.cancelled`.
    func perform(
        on spaceID: UInt64,
        displayID: String,
        handle: SpaceBarNavigationHandle?,
        completion: @escaping (SpaceBarNavigationOutcome) -> Void
    ) {
        guard !isPaused else {
            completion(.cancelled)
            return
        }
        var finished = false
        let finish: (SpaceBarNavigationOutcome) -> Void = { outcome in
            guard !finished else { return }
            finished = true
            completion(outcome)
        }

        if spaceIsCurrent(spaceID, on: displayID) {
            clearPendingAction(notify: .cancelled)
            finish(.completed(spaceKey: spaceKey(forDesktopID: spaceID, on: displayID)))
            return
        }
        guard isAccessibilityTrusted() else {
            askForSwitchPermissionIfNeeded()
            finish(.failed(reason: "accessibility permission required"))
            return
        }
        whenOnScreen(spaceID, displayID: displayID, handle: handle, onAbort: finish) { [weak self] in
            guard let self else { return true }
            if let current = self.pendingAction, current.handle == handle {
                if let startedGen = current.switchGeneration {
                    self.navigationTracker.disarmSwitch(generation: startedGen, handle: handle)
                }
                self.pendingAction = nil
                self.actionToken += 1
            } else if let handle {
                _ = self.navigationTracker.cancel(handle: handle)
            }
            finish(.completed(spaceKey: self.spaceKey(forDesktopID: spaceID, on: displayID)))
            return true
        }
    }

    // MARK: - Moving windows

    /// Picks the window to move when dragging an app's icon in the Desktops Bar.
    /// Prefers the app's currently focused window on that space (when on the current desktop),
    /// else its live frontmost window in CG z-order, falling back to the cached glyph window.
    nonisolated static func preferredGlyphDragWindow(
        liveWindowsOnSpace: [SpaceBarWindowRef],
        focusedWindowID: CGWindowID?,
        fallback: SpaceBarWindowRef?
    ) -> SpaceBarWindowRef? {
        if let focusedWindowID,
           let focused = liveWindowsOnSpace.first(where: { $0.windowID == focusedWindowID }) {
            return focused
        }
        return liveWindowsOnSpace.first ?? fallback
    }

    private func resolveFrontmostGlyphWindow(
        for glyph: SpaceBarGlyph,
        on sourceID: UInt64,
        displayID: String,
        snapshot: [SpaceBarDisplay]
    ) -> SpaceBarWindowRef? {
        let space = snapshot.first { $0.id == displayID }?.spaces.first { $0.id == sourceID }
        let liveWindows = space?.glyphs.first { $0.pid == glyph.pid }?.windows ?? []
        let focusedID = (space?.isCurrent == true) ? focusedWindowID(pid: glyph.pid) : nil
        let preferred = Self.preferredGlyphDragWindow(
            liveWindowsOnSpace: liveWindows,
            focusedWindowID: focusedID,
            fallback: glyph.windows.first
        )
        return resolveLiveWindow(preferred, pid: glyph.pid, on: sourceID, displayID: displayID)
    }

    /// Move the app's front window on one desktop to another desktop. With `follow`,
    /// the user ends up on the target desktop. Otherwise they stay where they were.
    func move(_ glyph: SpaceBarGlyph, from sourceID: UInt64, to targetID: UInt64, displayID: String, follow: Bool) {
        guard !isPaused, sourceID != targetID else { return }
        onUserUsedDesktopsBar?()
        let snapshot = readSnapshot(rememberOrder: false)
        let spaces = snapshot.first { $0.id == displayID }?.spaces
            ?? displays.first { $0.id == displayID }?.spaces
            ?? []
        guard let window = resolveFrontmostGlyphWindow(for: glyph, on: sourceID, displayID: displayID, snapshot: snapshot) else {
            return
        }
        let freshGlyph = SpaceBarGlyph(
            pid: glyph.pid,
            bundleIdentifier: glyph.bundleIdentifier,
            appName: glyph.appName,
            icon: glyph.icon,
            windows: [window]
        )
        _ = move(freshGlyph, from: sourceID, to: targetID, displayID: displayID, follow: follow, spaces: spaces)
    }

    /// Move the front window to another desktop of its display, the way a drag on the pill does.
    /// Works with the pill turned off too, so it reads the desktops itself.
    func moveFrontWindow(to target: SpaceBarMoveTarget) {
        _ = moveFrontWindowResult(to: target, followOverride: nil)
    }

    @discardableResult
    func moveFrontWindow(to target: SpaceBarMoveTarget, followOverride: Bool?) -> Bool {
        if case .success = moveFrontWindowResult(to: target, followOverride: followOverride) {
            return true
        }
        return false
    }

    func moveFrontWindowResult(
        to target: SpaceBarMoveTarget,
        followOverride: Bool?,
        reply: DesktopCommandReply? = nil
    ) -> Result<String, RaptoCommandError> {
        guard !isPaused else {
            return .failure(RaptoCommandError(RaptoCommandExecutor.pausedErrorMessage, exitCode: 1))
        }
        guard !moveBusy else {
            return .failure(RaptoCommandError("Another desktop move is already in progress.", exitCode: 1))
        }
        guard let pid = frontmostPIDProvider?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            return .failure(RaptoCommandError("No frontmost window found to move.", exitCode: 1))
        }
        let focusedID = focusedWindowID(pid: pid)
        // Windows come front to back, so without a focused window the app's first one is the front one
        var found: (display: SpaceBarDisplay, source: SpaceBarSpace, glyph: SpaceBarGlyph, window: SpaceBarWindowRef)?
        for display in readSnapshot(rememberOrder: false) {
            for space in display.spaces where space.isCurrent {
                guard let glyph = space.glyphs.first(where: { $0.pid == pid }),
                      let window = glyph.windows.first(where: { focusedID == nil || $0.windowID == focusedID }) else { continue }
                found = (display, space, glyph, window)
                break
            }
            if found != nil { break }
        }
        guard let found else {
            logger.notice("Move by shortcut: no front window on a desktop")
            beepIfInteractive()
            return .failure(RaptoCommandError("No frontmost window found on a desktop to move.", exitCode: 1))
        }
        guard !found.source.isFullScreen else {
            logger.notice("Move by shortcut: front window is in full screen")
            beepIfInteractive()
            return .failure(RaptoCommandError("\(found.glyph.appName) is in full screen and cannot be moved to a desktop.", exitCode: 1))
        }
        let desktops = found.display.spaces.filter { !$0.isFullScreen }
        let destination: SpaceBarSpace?
        switch target {
        case .number(let number):
            destination = desktops.first { $0.number == number }
        case .next, .previous:
            let step = target == .next ? 1 : -1
            let index = desktops.firstIndex { $0.id == found.source.id }.map { $0 + step }
            destination = index.flatMap { desktops.indices.contains($0) ? desktops[$0] : nil }
        }
        guard let destination else {
            logger.notice("Move by shortcut: no such desktop on this display")
            beepIfInteractive()
            return .failure(RaptoCommandError("No matching desktop on \(found.glyph.appName)'s display.", exitCode: 1))
        }
        let glyph = SpaceBarGlyph(pid: pid, appName: found.glyph.appName, icon: found.glyph.icon, windows: [found.window])
        return move(
            glyph,
            from: found.source.id,
            to: destination.id,
            displayID: found.display.id,
            follow: followOverride ?? movesFollowWindow,
            spaces: found.display.spaces, reply: reply
        )
    }

    /// Move a specific app (by name or bundle identifier) or window ID to another desktop on its display,
    /// even if that app is currently on a different desktop or not frontmost.
    func moveWindow(
        matchingApp appQuery: String?,
        windowID: CGWindowID?,
        to target: SpaceBarMoveTarget,
        followOverride: Bool?,
        reply: DesktopCommandReply? = nil
    ) -> Result<String, RaptoCommandError> {
        guard !isPaused else {
            return .failure(RaptoCommandError(RaptoCommandExecutor.pausedErrorMessage, exitCode: 1))
        }
        guard !moveBusy else {
            return .failure(RaptoCommandError("Another desktop move is already in progress.", exitCode: 1))
        }

        let snapshot = readSnapshot(rememberOrder: false)
        typealias Match = (display: SpaceBarDisplay, source: SpaceBarSpace, glyph: SpaceBarGlyph, window: SpaceBarWindowRef)

        var match: Match?
        var fullScreenAppName: String?

        if let windowID {
            outer: for display in snapshot {
                for space in display.spaces {
                    for glyph in space.glyphs {
                        if let window = glyph.windows.first(where: { $0.windowID == windowID }) {
                            if space.isFullScreen {
                                fullScreenAppName = glyph.appName
                            } else {
                                match = (display, space, glyph, window)
                            }
                            break outer
                        }
                    }
                }
            }
        } else if let appQuery {
            let needle = appQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            // Prefer exact match on current desktop -> exact on any desktop -> substring on current -> substring on any.
            let passes: [(exact: Bool, currentOnly: Bool)] = [
                (true, true),
                (true, false),
                (false, true),
                (false, false)
            ]
            for pass in passes where match == nil {
                outer: for display in snapshot {
                    for space in display.spaces {
                        if pass.currentOnly && !space.isCurrent { continue }
                        for glyph in space.glyphs {
                            let nameLower = glyph.appName.lowercased()
                            let bundleLower = glyph.bundleIdentifier?.lowercased() ?? ""
                            let matchesName = pass.exact
                                ? (nameLower == needle || bundleLower == needle)
                                : (nameLower.contains(needle) || bundleLower.contains(needle))
                            guard matchesName, let window = glyph.windows.first else { continue }
                            if space.isFullScreen {
                                if fullScreenAppName == nil { fullScreenAppName = glyph.appName }
                                continue
                            }
                            match = (display, space, glyph, window)
                            break outer
                        }
                    }
                }
            }
        }

        guard let found = match else {
            if let fullScreenAppName {
                return .failure(RaptoCommandError("\(fullScreenAppName) is in full screen and cannot be moved to a desktop.", exitCode: 1))
            }
            if let windowID {
                return .failure(RaptoCommandError("Window \(windowID) was not found on any desktop.", exitCode: 1))
            }
            return .failure(RaptoCommandError("No open window found for app '\(appQuery ?? "")'.", exitCode: 1))
        }

        let desktops = found.display.spaces.filter { !$0.isFullScreen }
        let destination: SpaceBarSpace?
        switch target {
        case .number(let number):
            destination = desktops.first { $0.number == number }
        case .next, .previous:
            let step = target == .next ? 1 : -1
            let index = desktops.firstIndex { $0.id == found.source.id }.map { $0 + step }
            destination = index.flatMap { desktops.indices.contains($0) ? desktops[$0] : nil }
        }

        guard let destination else {
            return .failure(RaptoCommandError("No matching desktop on \(found.glyph.appName)'s display.", exitCode: 1))
        }

        let singleGlyph = SpaceBarGlyph(
            pid: found.glyph.pid,
            bundleIdentifier: found.glyph.bundleIdentifier,
            appName: found.glyph.appName,
            icon: found.glyph.icon,
            windows: [found.window]
        )
        return move(
            singleGlyph,
            from: found.source.id,
            to: destination.id,
            displayID: found.display.id,
            follow: followOverride ?? movesFollowWindow,
            spaces: found.display.spaces, reply: reply
        )
    }

    /// Whether that desktop is the one shown on its display right now.
    func isCurrentSpace(_ spaceID: UInt64, on displayID: String) -> Bool {
        spaceIsCurrent(spaceID, on: displayID)
    }

    /// The window that has the keyboard, read from the app in front.
    func frontmostWindowID() -> CGWindowID? {
        guard let pid = frontmostPIDProvider?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return focusedWindowID(pid: pid)
    }

    /// A layout change can fall back to window order if the app is busy.
    func keyboardFocusID(for pid: pid_t) -> CGWindowID? {
        guard pid != getpid(), let id = focusedWindowID(pid: pid, timeout: Self.quickAXTimeout), id != 0 else { return nil }
        return id
    }

    private func focusedWindowID(pid: pid_t, timeout: Float? = nil) -> CGWindowID? {
        if let focusedWindowIDProvider {
            return focusedWindowIDProvider(pid)
        }
        guard WindowAccess.canControl(pid: pid), AppResponsiveness.isResponding(pid) else { return nil }
        let application = AXUIElementCreateApplication(pid)
        if let timeout { AXUIElementSetMessagingTimeout(application, timeout) }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        var id: CGWindowID = 0
        return SpaceBarAXGetWindow(value as! AXUIElement, &id) == .success ? id : nil
    }

    /// Keeps `preferred` while it is still open on the desktop, and falls back to the app's
    /// current frontmost window on that desktop when a cached splash/closed window ID was replaced.
    nonisolated static func resolvedLiveWindow(
        preferred: SpaceBarWindowRef?,
        isPreferredLive: Bool,
        liveWindows: [SpaceBarWindowRef]
    ) -> SpaceBarWindowRef? {
        if let preferred, isPreferredLive {
            return preferred
        }
        return liveWindows.first
    }

    private func resolveLiveWindow(
        _ preferred: SpaceBarWindowRef?, pid: pid_t, on spaceID: UInt64, displayID: String
    ) -> SpaceBarWindowRef? {
        if let liveWindowResolver {
            return liveWindowResolver(preferred, pid, spaceID, displayID)
        }
        if let preferred, isOrderedIn(preferred.windowID), self.window(preferred.windowID, isOn: spaceID) {
            return preferred
        }
        let liveWindows = readSnapshot(rememberOrder: false)
            .first { $0.id == displayID }?
            .spaces.first { $0.id == spaceID }?
            .glyphs.first { $0.pid == pid }?
            .windows ?? []
        let resolved = Self.resolvedLiveWindow(
            preferred: preferred, isPreferredLive: false, liveWindows: liveWindows
        )
        if let preferred, let resolved, resolved.windowID != preferred.windowID {
            logger.notice("SpaceBar: refreshed stale window \(preferred.windowID) to live window \(resolved.windowID) for \(resolved.ownerName, privacy: .public)")
        }
        return resolved
    }

    @discardableResult
    private func move(
        _ glyph: SpaceBarGlyph, from sourceID: UInt64, to targetID: UInt64, displayID: String, follow: Bool,
        spaces: [SpaceBarSpace], reply: DesktopCommandReply? = nil
    ) -> Result<String, RaptoCommandError> {
        guard !isPaused else {
            return .failure(RaptoCommandError(RaptoCommandExecutor.pausedErrorMessage, exitCode: 1))
        }
        guard !moveBusy else {
            return .failure(RaptoCommandError("Another desktop move is already in progress.", exitCode: 1))
        }
        guard let window = resolveLiveWindow(glyph.windows.first, pid: glyph.pid, on: sourceID, displayID: displayID),
              window.windowID == glyph.windows.first?.windowID, window.pid == glyph.pid else {
            return .failure(RaptoCommandError("\(glyph.appName) is no longer open on that desktop.", exitCode: 1))
        }
        // A window assigned to All Desktops in the Dock is on every desktop already and cannot be moved to one
        if refuseIfOnAllDesktops(window: window, appName: glyph.appName, displayID: displayID) {
            return .failure(RaptoCommandError("\(glyph.appName) is assigned to All Desktops and cannot be moved to a single desktop.", exitCode: 1))
        }
        guard let source = spaces.first(where: { $0.id == sourceID && !$0.isFullScreen }),
              let target = spaces.first(where: { $0.id == targetID && !$0.isFullScreen }),
              let current = spaces.first(where: \.isCurrent)?.id ?? currentDesktopID(on: displayID) else {
            return .failure(RaptoCommandError("Cannot determine the desktops for this move.", exitCode: 1))
        }
        let destinationLabel = "Desktop \(target.number)"
        // --follow still has work to do if the window is already on a hidden destination.
        if sourceID == targetID, reply == nil || !follow || current == targetID {
            return .success("\(glyph.appName) is already on \(destinationLabel)")
        }
        guard isAccessibilityTrusted() else {
            logger.notice("Move: not trusted for accessibility")
            askForSwitchPermissionIfNeeded()
            return .failure(RaptoCommandError(WindowAccess.usesScopedPermissions
                ? WindowAccessScope.denied.explanation
                : "Cannot move windows between desktops: Accessibility permission is turned off.", exitCode: 1))
        }
        // A direct move can reach WindowServer without making an Accessibility request.
        if let error = windowAccessError(pid: window.pid, displayID: displayID, notify: reply == nil) {
            return .failure(error)
        }
        logger.notice("Move: \(window.ownerName, privacy: .public) window \(window.windowID) from \(sourceID) to \(targetID), follow \(follow)")
        let home = follow ? targetID : current
        if let reply {
            let command = DesktopMoveConfirmation(
                reply: reply, handle: allocateNavigationHandle(), window: window, displayID: displayID,
                target: targetID, home: home, destination: destinationLabel
            )
            if !follow, current != sourceID { command.remoteSource = sourceID }
            pendingCommandMove = command
            reply.waitForResult { [weak self, weak command] in
                guard let self, let command, self.pendingCommandMove === command else { return }
                self.pendingCommandMove = nil
                self.cancelDirectMove()
                self.cancelDesktopNavigation(command.handle)
                if let token = command.token, self.moveLifecycle.isActiveMove(token) {
                    self.abortActiveMove()
                }
            }
        }
        let command = pendingCommandMove
        let drag: () -> Void = { [weak self] in
            self?.moveByDragging(window, from: sourceID, to: targetID, displayID: displayID,
                                 current: current, home: home, follow: follow, keys: (source.key, target.key), command: command)
        }
        if sourceID != targetID,
           directMoveInitiator != nil || (moveInitiator == nil && snapshotProvider == nil && !Self.isRunningUnderXCTest) {
            let request = DirectRequest(window: window, source: sourceID, target: targetID, displayID: displayID,
                                        current: current, follow: follow, sourceKey: source.key, targetKey: target.key)
            startDirectMove(request, bundleID: glyph.bundleIdentifier, command: command, drag: drag)
        } else {
            drag()
        }
        return .success("Moving \(glyph.appName) to \(destinationLabel)")
    }

    private struct DirectRequest {
        let window: SpaceBarWindowRef
        let source, target: UInt64
        let displayID: String
        let current: UInt64
        let follow: Bool
        let sourceKey, targetKey: String
    }

    private func cancelDirectMove() {
        directMoveTask?.cancel()
        directMoveTask = nil
    }

    private func moveMemberships(_ id: CGWindowID) -> [UInt64] {
        windowSpaceIDsProvider?(id) ?? windowSpaceIDs(id)
    }

    private var canStartDesktopDrag: Bool {
        activeGlyphDrag == nil && (Self.isRunningUnderXCTest || NSEvent.pressedMouseButtons == 0)
    }

    /// A CG window number alone is not enough if an app quits during the wait.
    private func directFrame(_ window: SpaceBarWindowRef, on space: UInt64, displayID: String) -> CGRect? {
        guard WindowAccess.canControl(pid: window.pid) else { return nil }
        if let liveWindowResolver {
            guard let live = liveWindowResolver(window, window.pid, space, displayID),
                  live.windowID == window.windowID, live.pid == window.pid else { return nil }
            return .zero
        }
        guard isOrderedIn(window.windowID) else { return nil }
        return Self.cgWindowFrameStatic(windowID: window.windowID, owner: window.pid)
    }

    private func startDirectMove(
        _ move: DirectRequest, bundleID: String?, command: DesktopMoveConfirmation?, drag: @escaping () -> Void
    ) {
        let id = move.window.windowID
        guard let layout = desktopLayout(on: move.displayID),
              layout.ids[layout.currentIndex] == move.current,
              layout.ids.contains(move.source), layout.ids.contains(move.target),
              moveMemberships(id) == [move.source],
              let frame = directFrame(move.window, on: move.source, displayID: move.displayID) else {
            failDirectMove(command)
            return
        }
        let mapping = managedDisplaysOverride?.mapping ?? SpaceDisplayMapping.current
        let physical = mapping.windowDisplayID(desktopOwner: move.displayID, containingWindow: displayUUID(containing: frame))
        let info = WindowInfo(windowID: id, ownerPID: move.window.pid, title: move.window.title,
                              ownerName: move.window.ownerName, bundleIdentifier: bundleID, frame: frame)
        clearPendingAction(notify: .cancelled)
        navigationTracker.invalidateSwitch()
        let generation = navigationTracker.switchGeneration
        let foreground = frontmostPIDProvider?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
        let submit = directMoveInitiator ?? DirectDesktopMove.submit
        // Choose before submitting. A display change during verification must never
        // turn a rejected window request into an assignment for the whole process.
        let environment = desktopMoveEnvironment
        let needsBothDisplays = environment.method == .process && environment.displayCount == 2
        let dual = needsBothDisplays ? dualDesktopLayout(for: move) : nil
        logger.notice("Desktop move method for window \(id): \(environment.method.rawValue, privacy: .public), displays: \(environment.displayCount)")
        if needsBothDisplays, dual == nil {
            logger.notice("Single-window move skipped for \(id): could not confirm both displays and their desktops")
        }
        let submitted = environment.method == .window && submit(id, move.target)
        // Supersede delayed focus and return-home callbacks from an earlier mouse drag.
        let token = moveLifecycle.beginMove()
        moveLifecycle.finishActiveMove(token)
        directMoveTask = Task { @MainActor [weak self] in
            var result = DirectDesktopMove.Outcome.unchanged
            if submitted {
                result = await DirectDesktopMove.verify(source: move.source, target: move.target) {
                    self?.moveMemberships(id) ?? []
                }
            }
            guard let self, !Task.isCancelled, !self.isPaused else { return }
            let sameDisplays = {
                let live = self.desktopMoveEnvironment
                return live.displayCount == environment.displayCount && live.separateSpaces == environment.separateSpaces
                    && live.method == environment.method
                    && (dual == nil || self.dualDesktopLayout(for: move) == dual)
            }
            if environment.method == .process {
                // The first task after a bar drop may run before AppKit publishes mouse-up.
                // Never wait on an unrelated drag or proceed while a button is still down.
                if !Self.isRunningUnderXCTest, self.activeGlyphDrag == nil,
                   NSEvent.pressedMouseButtons == 1 {
                    try? await Task.sleep(for: .milliseconds(16))
                    guard !Task.isCancelled, !self.isPaused else { return }
                }
                let canAssign = {
                    let currentPID = self.frontmostPIDProvider?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
                    return !self.isPaused && !Task.isCancelled && self.canStartDesktopDrag && currentPID == foreground
                        && (!needsBothDisplays || dual != nil) && sameDisplays()
                        && self.navigationTracker.switchGeneration == generation
                        && self.desktopLayout(on: move.displayID) == layout && self.isAccessibilityTrusted()
                        && self.moveMemberships(id) == [move.source]
                        && self.directFrame(move.window, on: move.source, displayID: move.displayID) == frame
                }
                if canAssign(), let assignment = self.trySingleWindowMove(
                    move, bundleID: bundleID, dual: dual, stillCurrent: canAssign
                ) {
                    result = await DirectDesktopMove.verify(source: move.source, target: move.target) {
                        self.moveMemberships(id)
                    }
                    guard !Task.isCancelled, !self.isPaused else { return }
                    if !assignment.confirm(result) || !sameDisplays() { result = .unconfirmed }
                    logger.notice("Single-window assignment for window \(id): \(String(describing: result), privacy: .public), siblings on target: \(assignment.siblings.count)")
                }
            }
            guard !Task.isCancelled, !self.isPaused else { return }
            self.directMoveTask = nil
            let unchanged = self.navigationTracker.switchGeneration == generation
                && self.desktopLayout(on: move.displayID) == layout
            switch result {
            case .landed:
                guard self.directFrame(move.window, on: move.target, displayID: move.displayID) != nil else {
                    self.failDirectMove(command)
                    return
                }
                debugLog("SpaceBar", "Direct move confirmed for window \(id) from \(move.source) to \(move.target)")
                self.onDirectTransfer?(info, move.sourceKey, move.targetKey, physical)
                self.onDidMoveWindow?(id, move.targetKey, physical)
                if self.started { self.refresh() }
                self.finishDirectMove(move, command: command, mayFollow: unchanged)
            case .unchanged:
                // Some OS versions silently reject the request. Only retry with the exact same
                // window if neither the user nor WindowServer has moved on in the meantime.
                guard sameDisplays() else {
                    self.failDirectMove(command)
                    return
                }
                let currentPID = self.frontmostPIDProvider?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
                guard unchanged, self.canStartDesktopDrag, currentPID == foreground,
                      self.moveMemberships(id) == [move.source],
                      self.directFrame(move.window, on: move.source, displayID: move.displayID) == frame,
                      self.isAccessibilityTrusted() else {
                    self.failDirectMove(command)
                    return
                }
                debugLog("SpaceBar", "Direct move declined for window \(id), retrying by drag")
                drag()
            case .unconfirmed:
                self.failDirectMove(command)
            }
        }
    }

    private func dualDesktopLayout(for move: DirectRequest) -> DualDesktopLayout? {
        let frames = desktopMoveFramesOverride ?? NSScreen.screens.compactMap { screen -> (String, CGRect)? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            else { return nil }
            return (ScreenManager.displayUUID(for: screen), CGDisplayBounds(id))
        }
        // A shared "Main" row must never stand in for either physical display here.
        let raw = managedDisplaysOverride?.displays ?? SpaceManager.managedDisplays(connection: SpaceBarMainConnectionID())
        return DualDesktopLayout(frames: frames, raw: raw, displayID: move.displayID,
                                 source: move.source, target: move.target, current: move.current)
    }

    private func trySingleWindowMove(
        _ move: DirectRequest, bundleID: String?, dual: DualDesktopLayout?, stillCurrent: () -> Bool
    ) -> SingleWindowDesktopMove.Assignment? {
        if let singleWindowMoveInitiator { return singleWindowMoveInitiator(move.window, move.target) }
        guard !Self.isRunningUnderXCTest, snapshotProvider == nil, moveInitiator == nil,
              directMoveInitiator == nil, orderedIn != nil, let primary = NSScreen.screens.first else { return nil }
        let connection = SpaceBarMainConnectionID()
        return SingleWindowDesktopMove.submit(
            window: move.window, source: move.source, target: move.target, current: move.current, bundleID: bundleID,
            displays: dual?.bounds ?? [CGRect(origin: .zero, size: primary.frame.size)],
            connection: connection, library: spaceBarSkyLight,
            readAX: { self.eligibleAXWindowIDs(pid: move.window.pid) }, ordered: isOrderedIn,
            spaces: { id in
                let ids = [NSNumber(value: id)] as CFArray
                let values = SpaceBarCopySpacesForWindows(connection, spaceBarWindowSelector, ids)
                return (values as? [NSNumber])?.map(\.uint64Value)
            }, stillCurrent: stillCurrent
        )
    }

    private func eligibleAXWindowIDs(pid: pid_t) -> Set<CGWindowID>? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        var ids = Set<CGWindowID>()
        for element in windows {
            AXUIElementSetMessagingTimeout(element, 0.15)
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
                  let id = Self.axWindowNumber(element), id != 0, ids.insert(id).inserted else { return nil }
            for attribute in [kAXMinimizedAttribute, "AXFullScreen"] {
                guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
                      let flag = value as? Bool, !flag else { return nil }
            }
        }
        return ids
    }

    private func failDirectMove(_ command: DesktopMoveConfirmation?) {
        if let command {
            finishCommandMove(command, .failure("Could not confirm the window move to \(command.destination)."))
        } else {
            beepIfInteractive()
        }
    }

    private func finishDirectMove(_ move: DirectRequest, command: DesktopMoveConfirmation?, mayFollow: Bool) {
        guard move.follow, mayFollow else {
            if let command {
                command.returnedHome = currentDesktopID(on: move.displayID) == command.home
                recordCommandLanding(command, moved: true)
            }
            return
        }
        perform(on: move.target, displayID: move.displayID, handle: command?.handle) { [weak self] outcome in
            guard let self, !self.isPaused else { return }
            if let command, self.pendingCommandMove !== command { return }
            var arrived = false
            if case .completed = outcome,
               self.moveMemberships(move.window.windowID) == [move.target],
               self.directFrame(move.window, on: move.target, displayID: move.displayID) != nil {
                arrived = true
                if let focus = self.focusInitiator {
                    focus(move.window, move.target, move.displayID)
                } else if !Self.isRunningUnderXCTest {
                    self.performFocus(pid: move.window.pid, windowID: move.window.windowID)
                }
            }
            if let command {
                command.returnedHome = arrived
                self.recordCommandLanding(command, moved: true)
            }
        }
    }

    // A drag activates the carried window even when the keyboard belongs to another display.
    // Watch only for intervening input during this move. Never replay a click or a keystroke.
    @MainActor private final class DragFocus {
        let window: SpaceBarWindowRef
        let space: UInt64
        let display: String
        private(set) var interrupted = false
        private var local: Any?
        private var global: Any?
        static let syntheticInput: Int64 = 0x5250544F

        init(_ window: SpaceBarWindowRef, space: UInt64, display: String) {
            self.window = window
            self.space = space
            self.display = display
            guard !SpaceBarController.isRunningUnderXCTest else { return }
            let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            let observe: (NSEvent) -> Void = { [weak self] event in
                if event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Self.syntheticInput {
                    self?.interrupted = true
                }
            }
            global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: observe)
            local = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
                observe(event)
                return event
            }
        }

        isolated deinit {
            if let local { NSEvent.removeMonitor(local) }
            if let global { NSEvent.removeMonitor(global) }
        }
    }

    private func focusOnOtherDisplay(than displayID: String, moving windowID: CGWindowID) -> DragFocus? {
        guard let layout = desktopLayout(on: displayID), !layout.otherSpaces.isEmpty,
              let pid = frontmostPIDProvider?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != getpid(), let id = focusedWindowID(pid: pid, timeout: Self.quickAXTimeout), id != windowID else { return nil }
        let spaces = moveMemberships(id)
        guard spaces.count == 1, let space = spaces.first,
              let display = layout.otherSpaces.first(where: { $0.value == space })?.key else { return nil }
        let window = SpaceBarWindowRef(windowID: id, pid: pid, title: "", ownerName: "")
        guard let frame = directFrame(window, on: space, displayID: display),
              liveWindowResolver != nil || displayUUID(containing: frame) == display else { return nil }
        return DragFocus(window, space: space, display: display)
    }

    private func restoreDragFocus(_ focus: DragFocus, afterReturningTo home: UInt64, on displayID: String) {
        let window = focus.window
        guard !isPaused, !isMovingWindow, !focus.interrupted, canStartDesktopDrag, isAccessibilityTrusted(),
              let layout = desktopLayout(on: displayID), layout.ids[layout.currentIndex] == home,
              layout.otherSpaces[focus.display] == focus.space, moveMemberships(window.windowID) == [focus.space],
              let frame = directFrame(window, on: focus.space, displayID: focus.display),
              liveWindowResolver != nil || displayUUID(containing: frame) == focus.display else { return }
        // Leave an already focused window or a new selection on the other display alone.
        if let pid = frontmostPIDProvider?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let current = focusedWindowID(pid: pid, timeout: Self.quickAXTimeout),
           moveMemberships(current).contains(where: layout.otherSpaces.values.contains) { return }
        if let focusInitiator {
            focusInitiator(window, focus.space, focus.display)
        } else if !Self.isRunningUnderXCTest {
            performFocus(pid: window.pid, windowID: window.windowID)
        }
    }

    private func moveByDragging(
        _ window: SpaceBarWindowRef, from sourceID: UInt64, to targetID: UInt64, displayID: String,
        current: UInt64?, home: UInt64?, follow: Bool, keys: (source: String?, target: String?),
        command: DesktopMoveConfirmation?
    ) {
        // Direct moves do not synthesize input. Check this only for the drag fallback,
        // before switching away from the user's desktop or waking a background app.
        if let access = WindowAccess.desktopDragAccess(pid: window.pid) {
            let preflight = CGPreflightPostEventAccess()
            logger.notice("Drag fallback for window \(window.windowID): full access \(access.scope == .full), target \(access.targetAllowed), event preflight \(preflight)")
            if let reason = access.denialReason {
                if let command {
                    finishCommandMove(command, .failure(reason))
                } else if let screen = screen(forDisplayID: displayID) {
                    showNotice(reason, on: screen)
                }
                return
            }
        }
        // Capture before the first swipe, including when the source desktop is hidden.
        let focus = follow ? nil : focusOnOtherDisplay(than: displayID, moving: window.windowID)
        if (moveInitiator != nil && command == nil) ||
            (current == sourceID && (moveInitiator != nil || self.window(window.windowID, isOn: sourceID))) {
            clearPendingAction(notify: .cancelled)
            beginMove(window, to: targetID, displayID: displayID, home: home, keys: keys, focus: focus)
            return
        }
        // Pull an App-Napped app on the background desktop awake while macOS runs the desktop switch
        if moveInitiator == nil, sourceID != targetID { preWakeApp(pid: window.pid) }
        whenOnScreen(sourceID, displayID: displayID, handle: command?.handle, onAbort: { [weak self] outcome in
            guard let command else { return }
            if outcome == .cancelled {
                self?.finishCommandMove(command, .failure("Desktop move cancelled."))
            } else {
                self?.failBeforeCarry(command, "Could not reach the window on its desktop.")
            }
        }) { [weak self] in
            guard let self else { return false }
            command?.sourceGeneration = self.navigationTracker.switchGeneration
            guard let live = self.resolveLiveWindow(window, pid: window.pid, on: sourceID, displayID: displayID) else {
                logger.notice("Move: window \(window.windowID) is not on desktop \(sourceID) yet")
                return false
            }
            // A delayed direct request may land while the drag fallback is visiting the source.
            // Never substitute another window of that app or press on top of a new user drag.
            if command != nil { self.clearPendingAction(notify: nil) }
            guard live.windowID == window.windowID, live.pid == window.pid,
                  self.canStartDesktopDrag, self.moveMemberships(live.windowID) == [sourceID] else {
                if let command { self.failBeforeCarry(command, "Could not safely move the requested window.") }
                return true
            }
            if let command {
                if sourceID == targetID {
                    let ids = self.windowSpaceIDsProvider?(live.windowID) ?? self.windowSpaceIDs(live.windowID)
                    self.finishCommandMove(command, Set(ids) == [targetID]
                        ? .success("\(window.ownerName) is already on \(command.destination)\n")
                        : .failure("Could not confirm the window on \(command.destination)."))
                    return true
                }
            }
            self.beginMove(live, to: targetID, displayID: displayID, home: home, keys: keys, focus: focus)
            return true
        }
    }

    private func finishCommandMove(_ command: DesktopMoveConfirmation, _ response: RaptoControlResponse) {
        guard pendingCommandMove === command else { return }
        pendingCommandMove = nil
        command.reply.finish(response)
    }

    // Raising the window can steal focus even if Rapto never finds a usable drag point.
    private func failGrab(
        _ token: SpaceBarMoveLifecycle.MoveToken, home: UInt64?, displayID: String, reason: String
    ) {
        let focus = activeDragFocus
        moveLifecycle.finishActiveMove(token)
        endDrivingMouse()
        if pendingCommandMove != nil {
            failCommandMove(token, reason, focus: focus)
        } else if let focus, let home, moveLifecycle.isLatestMove(token) {
            restoreDragFocus(focus, afterReturningTo: home, on: displayID)
        }
    }

    private func failCommandMove(_ token: SpaceBarMoveLifecycle.MoveToken, _ reason: String, focus: DragFocus? = nil) {
        guard let command = pendingCommandMove, command.token == token else { return }
        failBeforeCarry(command, reason, focus: focus)
    }

    private func failBeforeCarry(_ command: DesktopMoveConfirmation, _ reason: String, focus: DragFocus? = nil) {
        guard pendingCommandMove === command else { return }
        // A remote --stay can fail before mouse-down, without ever reaching release().
        // Leave any newer user navigation alone.
        guard let source = command.remoteSource, !isPaused, pendingAction == nil,
              command.sourceGeneration == navigationTracker.switchGeneration,
              spaceIsCurrent(source, on: command.displayID) else {
            if let focus, pendingAction == nil {
                restoreDragFocus(focus, afterReturningTo: command.home, on: command.displayID)
            }
            finishCommandMove(command, .failure(reason))
            return
        }
        perform(on: command.home, displayID: command.displayID, handle: command.handle) { [weak self] outcome in
            guard let self, self.pendingCommandMove === command else { return }
            if case .completed = outcome, let focus {
                self.restoreDragFocus(focus, afterReturningTo: command.home, on: command.displayID)
            }
            var error = reason
            if case .failed = outcome { error += " Could not return to the original desktop." }
            self.finishCommandMove(command, .failure(error))
        }
    }

    private func confirmCommandMove(_ command: DesktopMoveConfirmation) {
        guard pendingCommandMove === command, let landed = command.landed, let returned = command.returnedHome else { return }
        guard landed else {
            finishCommandMove(command, .failure("Could not confirm the window move to \(command.destination)."))
            return
        }
        // A window can disappear, become sticky or go back to its source during --stay.
        let id = command.window.windowID
        let spaces = windowSpaceIDsProvider?(id) ?? windowSpaceIDs(id)
        guard Set(spaces) == [command.target] else {
            finishCommandMove(command, .failure("Could not confirm window \(id) on \(command.destination)."))
            return
        }
        guard returned, currentDesktopID(on: command.displayID) == command.home else {
            let action = command.home == command.target ? "follow it" : "return to the original desktop"
            finishCommandMove(command, .failure("Moved the window to \(command.destination), but could not \(action)."))
            return
        }
        finishCommandMove(command, .success("Moved \(command.window.ownerName) to \(command.destination)\n"))
    }

    private func recordCommandLanding(_ command: DesktopMoveConfirmation, moved: Bool) {
        guard pendingCommandMove === command else { return }
        command.landed = moved
        confirmCommandMove(command)
    }

    private func returnAfterDrag(
        to home: UInt64, on displayID: String, command: DesktopMoveConfirmation?, focus: DragFocus?
    ) {
        if let command, pendingCommandMove !== command { return }
        guard command != nil || focus != nil else {
            startSwitch(spaceID: home, displayID: displayID)
            return
        }
        perform(on: home, displayID: displayID, handle: command?.handle) { [weak self] outcome in
            guard let self else { return }
            if let command, self.pendingCommandMove !== command { return }
            if case .completed = outcome {
                if let focus { self.restoreDragFocus(focus, afterReturningTo: home, on: displayID) }
                command?.returnedHome = true
            } else {
                command?.returnedHome = false
            }
            if let command { self.confirmCommandMove(command) }
        }
    }

    private let hint = SpaceBarHint()
    private let dragHint = SpaceBarHint()

    private struct ActiveGlyphDrag: Equatable {
        let pid: pid_t
        let sourceSpaceID: UInt64
        var targetSpaceID: UInt64?
        let displayID: String
    }

    private var activeGlyphDrag: ActiveGlyphDrag?
    private var lastRenderedDragHintContent: HintCardContent?
    private var dragHintLocalMonitor: Any?
    private var dragHintGlobalMonitor: Any?

    /// Assigned to All Desktops in the Dock: one window with one frame on every desktop.
    func isOnAllDesktops(_ windowID: CGWindowID) -> Bool {
        if let isOnAllDesktopsProvider {
            return isOnAllDesktopsProvider(windowID)
        }
        return spaceIDs(for: windowID, connection: SpaceBarMainConnectionID()).count > 1
    }

    /// A window assigned to All Desktops in the Dock is on every desktop and cannot be moved to one.
    /// Says so instead of acting out a move that changes nothing.
    private func refuseIfOnAllDesktops(window: SpaceBarWindowRef, appName: String, displayID: String) -> Bool {
        guard isOnAllDesktops(window.windowID) else { return false }
        logger.notice("Move: \(window.ownerName, privacy: .public) window \(window.windowID) is on all desktops")
        showOnAllDesktopsHint(appName: appName, displayID: displayID)
        return true
    }

    /// Frame of the visible Desktops Bar on `screen`, or top-center of `screen` when hidden.
    func barAnchor(on screen: NSScreen) -> NSRect {
        let bar = panels.first { $0.value.isVisible && $0.value.screen == screen }
        return bar?.value.frame ?? NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY, width: 0, height: 0)
    }

    /// Visual style for hints shown on `screen`, matching its Desktops Bar.
    func lookForHint(on screen: NSScreen) -> SpaceBarHintLook {
        let bar = panels.first { $0.value.isVisible && $0.value.screen == screen }
        let displayID = bar?.key ?? displayUUID(for: screen)
        return hintLook(displayID: displayID.isEmpty ? nil : displayID)
    }

    /// A message from Rapto that belongs to no single control: under the bar when this display
    /// shows one, else at the top of the screen.
    func showNotice(_ text: String, on screen: NSScreen) {
        guard !Self.isRunningUnderXCTest else { return }
        hint.show(text, below: barAnchor(on: screen), on: screen, look: lookForHint(on: screen))
    }

    // MARK: - Live Glyph Drag Hint

    func updateGlyphDrag(
        pid: pid_t = 0,
        sourceSpaceID: UInt64,
        targetSpaceID: UInt64?,
        displayID: String
    ) {
        guard !isPaused else { return }
        let shouldPreWake = DesktopMoveGrabPlanner.shouldPreWakeDraggedApp(
            previousDraggedPID: activeGlyphDrag?.pid,
            draggedPID: pid,
            ownPID: ProcessInfo.processInfo.processIdentifier,
            isNotResponding: AppResponsiveness.shared.notRespondingPIDs.contains(pid)
        )
        activeGlyphDrag = ActiveGlyphDrag(
            pid: pid,
            sourceSpaceID: sourceSpaceID,
            targetSpaceID: targetSpaceID,
            displayID: displayID
        )
        if shouldPreWake {
            // Wake an App-Napped app once at drag start (while the hand travels across the bar),
            // including windows buried in a group on the current desktop where no Space switch runs.
            preWakeApp(pid: pid)
        }
        installDragHintMonitorsIfNeeded()
        refreshDragHint()
    }

    func endGlyphDrag() {
        activeGlyphDrag = nil
        lastRenderedDragHintContent = nil
        removeDragHintMonitors()
        dragHint.hide()
    }

    private func refreshDragHint() {
        guard showsHints,
              let active = activeGlyphDrag,
              let targetID = active.targetSpaceID,
              targetID != active.sourceSpaceID else {
            lastRenderedDragHintContent = nil
            dragHint.hide()
            return
        }

        let targetDesktopNumber: Int?
        if targetID == Self.addDesktopSegmentID {
            targetDesktopNumber = nil
        } else {
            guard let targetSpace = displays
                .first(where: { $0.id == active.displayID })?
                .spaces
                .first(where: { $0.id == targetID }),
                !targetSpace.isFullScreen else {
                lastRenderedDragHintContent = nil
                dragHint.hide()
                return
            }
            targetDesktopNumber = targetSpace.number
        }

        let content = OneTimeHintCopy.spaceBarDrag(
            targetDesktopNumber: targetDesktopNumber,
            movesFollowWindow: movesFollowWindow,
            optionPressed: NSEvent.modifierFlags.contains(.option),
            learnedKeys: HintKeyStore.learnedKeys()
        )
        guard content != lastRenderedDragHintContent else { return }
        guard let screen = screensByDisplay[active.displayID] ?? screen(forDisplayID: active.displayID) else { return }
        let anchor = panels[active.displayID]?.frame ?? barAnchor(on: screen)
        lastRenderedDragHintContent = content
        dragHint.show(
            content,
            placement: .below(anchor),
            on: screen,
            look: hintLook(displayID: active.displayID),
            autoHideAfter: nil
        )
    }

    private func installDragHintMonitorsIfNeeded() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              dragHintGlobalMonitor == nil else { return }
        let events: NSEvent.EventTypeMask = [.flagsChanged, .leftMouseUp]
        let handleEvent: (NSEvent) -> Void = { [weak self] event in
            let eventType = event.type
            Task { @MainActor [weak self] in
                guard let self, self.activeGlyphDrag != nil else { return }
                if eventType == .flagsChanged {
                    self.refreshDragHint()
                } else if eventType == .leftMouseUp {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.activeGlyphDrag != nil,
                              (NSEvent.pressedMouseButtons & 1) == 0 else { return }
                        self.endGlyphDrag()
                    }
                }
            }
        }
        dragHintGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: events, handler: handleEvent)
        dragHintLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { event in
            handleEvent(event)
            return event
        }
    }

    private func removeDragHintMonitors() {
        if let dragHintGlobalMonitor {
            NSEvent.removeMonitor(dragHintGlobalMonitor)
            self.dragHintGlobalMonitor = nil
        }
        if let dragHintLocalMonitor {
            NSEvent.removeMonitor(dragHintLocalMonitor)
            self.dragHintLocalMonitor = nil
        }
    }

    func handleAccessibilityWarningTap(displayID: String) {
        if let screen = screen(forDisplayID: displayID) ?? NSScreen.main {
            showNotice(AppState.accessibilityOffMessage, on: screen)
        }
        onAccessibilityWarningClicked?()
    }

    /// A hint is drawn like the bar of its display; without a bar there, like the chosen style.
    private func hintLook(displayID: String?) -> SpaceBarHintLook {
        SpaceBarHintLook(style: displayID.map { look(displayID: $0) } ?? style, isDark: menuBarIsDark)
    }

    private func showOnAllDesktopsHint(appName: String, displayID: String) {
        beepIfInteractive()
        guard let panel = panels[displayID], let screen = screen(forDisplayID: displayID) else { return }
        hint.show(
            "\(appName) is shown on all desktops, so it cannot be moved to one. "
                + "If it's assigned to All Desktops in the Dock, right-click \(appName) there and choose Options → Assign To → None.",
            below: panel.frame, on: screen, look: hintLook(displayID: displayID)
        )
    }

    func moveToNewDesktop(_ glyph: SpaceBarGlyph, from sourceID: UInt64, displayID: String, follow: Bool) {
        guard !isPaused, !moveBusy else { return }
        let snapshot = readSnapshot(rememberOrder: false)
        guard let window = resolveFrontmostGlyphWindow(for: glyph, on: sourceID, displayID: displayID, snapshot: snapshot),
              !refuseIfOnAllDesktops(window: window, appName: glyph.appName, displayID: displayID),
              windowAccessError(pid: window.pid, displayID: displayID) == nil else { return }
        let pinnedGlyph = SpaceBarGlyph(
            pid: glyph.pid,
            bundleIdentifier: glyph.bundleIdentifier,
            appName: glyph.appName,
            icon: glyph.icon,
            windows: [window]
        )
        addDesktop(displayID: displayID) { [weak self] newID in
            guard let self, WindowAccess.canControl(pid: window.pid) else { return }
            let latestSpaces = self.readSnapshot(rememberOrder: false).first { $0.id == displayID }?.spaces
                ?? self.displays.first { $0.id == displayID }?.spaces
                ?? []
            _ = self.move(pinnedGlyph, from: sourceID, to: newID, displayID: displayID, follow: follow, spaces: latestSpaces)
        }
    }

    // MARK: - Adding desktops

    nonisolated static let addDesktopSegmentID = UInt64.max
    private var isAddingDesktop: Bool { navigationTracker.isAddingDesktop }

    /// Allocates a unique handle that scopes a caller's desktop creation or switch so cancellation
    /// affects only that operation and never interrupts unrelated Desktops Bar work.
    func allocateNavigationHandle() -> SpaceBarNavigationHandle {
        navigationTracker.allocateHandle()
    }

    /// Cancels only the desktop-creation or desktop-switch operation identified by `handle`.
    func cancelDesktopNavigation(_ handle: SpaceBarNavigationHandle) {
        if pendingAction?.handle == handle {
            clearPendingAction(notify: .cancelled)
        }
        let cancelled = navigationTracker.cancel(handle: handle)
        if cancelled.shouldCloseMissionControl {
            closeMissionControl()
        }
        cancelled.addDesktopCompletion?(.cancelled)
    }

    // MARK: - Workaround:
    // Cause: With SIP enabled, a new desktop that the Dock knows about can only be
    //        created with the "+" button in Mission Control.
    // Context: The bar opens Mission Control for a moment, presses that button through
    //          Accessibility and closes it. Hammerspoon does the same.
    /// Adds a desktop at the end on this display. Calls `then` with its id once it exists.
    func addDesktop(displayID: String, then: ((UInt64) -> Void)? = nil) {
        addDesktop(displayID: displayID, handle: nil) { outcome in
            if case .added(let desktop) = outcome {
                then?(desktop.id)
            }
        }
    }

    /// Adds a desktop at the end on `displayID` under an optional caller-owned navigation handle,
    /// always reporting `.added`, `.failed`, or `.cancelled` once.
    func addDesktop(
        displayID: String,
        handle: SpaceBarNavigationHandle?,
        completion: @escaping (SpaceBarAddDesktopOutcome) -> Void
    ) {
        guard !isPaused else {
            completion(.cancelled)
            return
        }
        let displayID = desktopOwner(for: displayID)
        let opHandle = handle ?? allocateNavigationHandle()
        guard !navigationTracker.isAddingDesktop else {
            completion(.failed(reason: "already adding desktop"))
            return
        }
        guard AXIsProcessTrusted() else {
            askForSwitchPermissionIfNeeded()
            completion(.failed(reason: "accessibility permission required"))
            return
        }
        // Mission Control needs access to system UI and an Escape event to close.
        if WindowAccess.usesScopedPermissions, !Self.isRunningUnderXCTest,
           !CGPreflightPostEventAccess() || WindowAccess.currentScope != .full {
            completion(.failed(reason: "Rapto can’t control Mission Control. Check System & App Protection Override."))
            return
        }
        guard let before = desktopLayout(on: displayID)?.ids else {
            completion(.failed(reason: "desktop layout unavailable"))
            return
        }
        guard navigationTracker.beginAddDesktop(handle: opHandle, completion: completion) else {
            completion(.failed(reason: "already adding desktop"))
            return
        }
        logger.notice("Add desktop: opening Mission Control, \(before.count) desktops")
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Mission Control.app"))
        pressAddDesktop(displayID: displayID, before: before,
                        deadline: Date().addingTimeInterval(2.0), handle: opHandle)
    }

    private func pressAddDesktop(
        displayID: String, before: [UInt64],
        deadline: Date, handle: SpaceBarNavigationHandle
    ) {
        guard navigationTracker.isOwningMissionControl(handle) else { return }
        guard let button = addDesktopButton(displayID: displayID) else {
            if Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.pressAddDesktop(displayID: displayID, before: before, deadline: deadline, handle: handle)
                }
                return
            }
            logger.notice("Add desktop: no add button in Mission Control")
            let taken = navigationTracker.takeAddDesktopCompletion(for: handle)
            closeMissionControl()
            NSSound.beep()
            taken?.completion(.failed(reason: "no add button in Mission Control"))
            return
        }
        let status = AXUIElementPerformAction(button, kAXPressAction as CFString)
        logger.notice("Add desktop: pressed (\(status.rawValue))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.navigationTracker.isOwningMissionControl(handle) else { return }
            self.closeMissionControl()
            self.waitForNewDesktop(displayID: displayID, before: before,
                                   deadline: Date().addingTimeInterval(2.0), handle: handle)
        }
    }

    private func waitForNewDesktop(
        displayID: String, before: [UInt64], deadline: Date, handle: SpaceBarNavigationHandle
    ) {
        guard navigationTracker.isOwningMissionControl(handle) else { return }
        let ids = desktopLayout(on: displayID)?.ids ?? []
        let newID = ids.last(where: { !before.contains($0) })
        let open = isMissionControlOpen
        // Mission Control has to be gone before a window can be grabbed.
        if let newID, !open {
            logger.notice("Add desktop: desktop \(newID) added")
            navigationTracker.releaseMissionControl(for: handle)
            refresh()
            NotificationCenter.default.post(name: .raptoTourDidAddDesktop, object: nil)
            let createdKey = spaceKey(forDesktopID: newID, on: displayID)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self,
                      let taken = self.navigationTracker.takeAddDesktopCompletion(for: handle) else { return }
                let resolvedKey = self.spaceKey(forDesktopID: newID, on: displayID) ?? createdKey
                taken.completion(.added(SpaceBarAddedDesktop(id: newID, key: resolvedKey)))
            }
            return
        }
        guard Date() < deadline else {
            logger.notice("Add desktop: timed out, new desktop \(newID ?? 0), \(ids.count) desktops, Mission Control open \(open)")
            let taken = navigationTracker.takeAddDesktopCompletion(for: handle)
            closeMissionControl()
            NSSound.beep()
            taken?.completion(.failed(reason: "timed out waiting for new desktop"))
            return
        }
        // Escape is ignored while the new desktop slides in, so keep asking.
        if open, Date().timeIntervalSince(lastMissionControlClose) > 0.25 {
            closeMissionControl()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.waitForNewDesktop(displayID: displayID, before: before, deadline: deadline, handle: handle)
        }
    }

    private var lastMissionControlClose = Date.distantPast

    private var isMissionControlOpen: Bool {
        !missionControlDisplays().isEmpty
    }

    private func closeMissionControl() {
        guard isMissionControlOpen else { return }
        lastMissionControlClose = Date()
        let source = CGEventSource(stateID: .hidSystemState)
        for isDown in [true, false] {
            let escape = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: isDown)
            escape?.flags = []
            escape?.post(tap: .cghidEventTap)
        }
    }

    private func missionControlDisplays() -> [AXUIElement] {
        MissionControl.displays()
    }

    /// The "add desktop" button in the Spaces Bar of this display's Mission Control.
    private func addDesktopButton(displayID: String) -> AXUIElement? {
        let displays = missionControlDisplays()
        let screen = screen(forDisplayID: displayID)
        let screenNumber = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let display = displays.first { element in
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, "AXDisplayID" as CFString, &value) == .success,
                  let number = value as? NSNumber else { return false }
            return number.uint32Value == screenNumber
        } ?? displays.first { element in
            guard let screen, let frame = axFrame(of: element) else { return false }
            return frame == axRect(of: screen.frame)
        } ?? displays.first
        guard let display else { return nil }
        return descendant(of: display, identifier: "mc.spaces.add", depth: 3)
    }

    private func descendant(of element: AXUIElement, identifier: String, depth: Int) -> AXUIElement? {
        guard depth > 0 else { return nil }
        let kids = children(of: element)
        if let match = kids.first(where: { stringAttribute("AXIdentifier", of: $0) == identifier }) {
            return match
        }
        for kid in kids {
            if let match = descendant(of: kid, identifier: identifier, depth: depth - 1) { return match }
        }
        return nil
    }

    private func axFrame(of element: AXUIElement) -> CGRect? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXFrame" as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        return AXValueGetValue(value as! AXValue, .cgRect, &rect) ? rect : nil
    }

    /// Converts an AppKit screen rect to Accessibility coordinates, which start at the top left.
    private func axRect(of rect: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? rect.maxY
        return CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    private func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    /// Short per-element AX timeout used while starting a desktop move so an App-Napped app never
    /// blocks the move for a full second or falsely trips `AppResponsiveness`.
    private nonisolated static let quickAXTimeout: Float = 0.15
    private nonisolated static let wakeAXTimeout: Float = 0.35

    private nonisolated final class WakeProbeCancelToken: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private nonisolated struct SendableAXElement: @unchecked Sendable {
        let value: AXUIElement
    }

    private var moveWakeGeneration = 0
    private var wakeProbeCancel: WakeProbeCancelToken?
    private var wakingAXWindow: AXUIElement?
    private var isWaitingForAXWake = false
    private let cursorMask = DesktopMoveCursorMask()

    private func cancelBackgroundAXWakeProbe() {
        moveWakeGeneration += 1
        wakeProbeCancel?.cancel()
        wakeProbeCancel = nil
        wakingAXWindow = nil
        isWaitingForAXWake = false
    }

    /// Polls Accessibility off the main thread for an app whose initial AX lookup timed out
    /// (such as a Mac Catalyst app finishing its background-to-foreground scene wake), raising
    /// the exact window as soon as the app answers without ever stalling Rapto's main thread.
    private func startBackgroundAXWakeProbe(
        window: SpaceBarWindowRef,
        started: Date,
        deadline: Date
    ) {
        let generation = moveWakeGeneration
        let cancelToken = WakeProbeCancelToken()
        wakeProbeCancel = cancelToken
        let pid = window.pid
        let windowID = window.windowID
        let ownerName = window.ownerName
        let probeTimeout = Self.wakeAXTimeout

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, probeTimeout)

            while !cancelToken.isCancelled && Date() < deadline && WindowAccess.canControl(pid: pid) {
                var windowsRef: CFTypeRef?
                let attemptStarted = CFAbsoluteTimeGetCurrent()
                let result = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windowsRef)
                let waited = CFAbsoluteTimeGetCurrent() - attemptStarted
                let matched = (result == .success)
                    ? (windowsRef as? [AXUIElement]).flatMap { Self.matchingAXWindow(windowID: windowID, in: $0) }
                    : nil
                let outcome = DesktopMoveGrabPlanner.classifyQuickAXProbe(
                    error: result,
                    waited: waited,
                    timeout: TimeInterval(probeTimeout),
                    foundWindow: matched != nil
                )
                if outcome != .waking {
                    let wrapped = matched.map(SendableAXElement.init)
                    let succeeded = (result == .success)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !self.isPaused, self.moveWakeGeneration == generation else { return }
                        if succeeded {
                            AppResponsiveness.shared.noteResponded(pid)
                        }
                        self.isWaitingForAXWake = false
                        self.wakeProbeCancel = nil
                        if let axWin = wrapped?.value, WindowAccess.canControl(pid: pid) {
                            self.wakingAXWindow = axWin
                            let elapsed = Date().timeIntervalSince(started)
                            logger.notice("Move: \(ownerName, privacy: .public) window \(windowID) woke after \(String(format: "%.2f", elapsed), privacy: .public)s")
                            AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
                            let appElement = AXUIElementCreateApplication(pid)
                            AXUIElementSetMessagingTimeout(appElement, Self.quickAXTimeout)
                            AXUIElementSetAttributeValue(appElement, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                        }
                    }
                    return
                }
                Thread.sleep(forTimeInterval: 0.05)
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, self.moveWakeGeneration == generation else { return }
                self.isWaitingForAXWake = false
                self.wakeProbeCancel = nil
            }
        }
    }

    /// Sends a lightweight off-main-thread Accessibility ping to wake an App-Napped process while
    /// the user drags its glyph in the Desktops Bar or macOS switches to its desktop, adding zero
    /// latency to already-awake apps.
    private func preWakeApp(pid: pid_t) {
        guard pid > 0,
              pid != ProcessInfo.processInfo.processIdentifier,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              !AppResponsiveness.shared.notRespondingPIDs.contains(pid) else { return }
        let timeout = Self.wakeAXTimeout
        DispatchQueue.global(qos: .userInitiated).async {
            guard WindowAccess.canControl(pid: pid) else { return }
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, timeout)
            var role: CFTypeRef?
            if AXUIElementCopyAttributeValue(application, kAXRoleAttribute as CFString, &role) == .success {
                AppResponsiveness.shared.noteResponded(pid)
            }
        }
    }

    // MARK: - Workaround:
    // Cause: WindowManager can reject direct moves and older systems lack the operation.
    // Context: macOS carries a window held by its title bar along when the desktop
    //          switches. Press the mouse button on the title bar, switch the desktop
    //          and release. Amethyst and Raycast do the same.
    /// `home` is the desktop the user was on when the drag started. The move ends there.
    private func beginMove(
        _ window: SpaceBarWindowRef, to targetID: UInt64, displayID: String, home: UInt64?,
        keys: (source: String?, target: String?), focus: DragFocus?
    ) {
        guard !isPaused else { return }
        let command = pendingCommandMove
        if let moveInitiator {
            moveInitiator(window, targetID, displayID, home) { [weak self] moved in
                guard let self, !self.isPaused, self.pendingCommandMove === command else { return }
                if let home, home != targetID {
                    self.returnAfterDrag(to: home, on: displayID, command: command, focus: focus)
                } else if moved, let focus {
                    self.restoreDragFocus(focus, afterReturningTo: targetID, on: displayID)
                }
                if let command { self.recordCommandLanding(command, moved: moved) }
            }
            return
        }
        if let reason = WindowAccess.desktopDragAccess(pid: window.pid)?.denialReason {
            if let command { failBeforeCarry(command, reason) }
            else if let screen = screen(forDisplayID: displayID) { showNotice(reason, on: screen) }
            return
        }
        guard !AppResponsiveness.shared.notRespondingPIDs.contains(window.pid) else {
            if let command { failBeforeCarry(command, "The application is not responding.") }
            logger.notice("Move: skipping \(window.ownerName, privacy: .public) window \(window.windowID) (app confirmed not responding)")
            NSSound.beep()
            return
        }
        cancelBackgroundAXWakeProbe()
        let token = moveLifecycle.beginMove()
        command?.token = token
        activeDragFocus = focus
        let cgFrame = cgWindowFrame(windowID: window.windowID)
        // Mark the move active BEFORE waking/focusing the target window so WindowHighlightService,
        // SettingsWindowDetector, WindowUsageTracker and drag watchers stand down and never block
        // the main thread querying an App-Napped app mid-move.
        isMovingWindow = true
        Self.isDrivingMouse = true
        Self.movingWindowID = window.windowID

        // Wake and bring the target window forward via LaunchServices + WindowServer BEFORE asking
        // Accessibility, so an App-Napped window (even buried behind a slot group) starts waking at once.
        focusViaWindowServer(pid: window.pid, windowID: window.windowID)

        let started = Date()
        let axProbe = quickAXWindowProbe(pid: window.pid, windowID: window.windowID, timeout: Self.quickAXTimeout)
        let axWin = axProbe.element
        let initialFrame = axWin.flatMap { frame(of: $0) } ?? cgFrame
        guard let initialFrame else {
            logger.notice("Move: no accessibility or Core Graphics window for \(window.windowID)")
            failGrab(token, home: home, displayID: displayID,
                     reason: "Could not read the window frame.")
            NSSound.beep()
            return
        }
        // A shared bar can move a window on another screen. Keep the grab bounds
        // and Manual slots on that window's physical display.
        let displayID = SpaceDisplayMapping.current.windowDisplayID(
            desktopOwner: displayID, containingWindow: displayUUID(containing: initialFrame)
        )
        if let source = keys.source {
            onWillMoveWindow?(window.windowID, source, displayID)
        }
        let raiseDuration = DesktopMoveGrabPlanner.raiseDeadlineDuration(axOutcome: axProbe.outcome)
        let raiseDeadline = Date().addingTimeInterval(raiseDuration)
        if let axWin {
            AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
            let appElement = AXUIElementCreateApplication(window.pid)
            AXUIElementSetMessagingTimeout(appElement, Self.quickAXTimeout)
            AXUIElementSetAttributeValue(appElement, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        } else if axProbe.outcome == .waking {
            isWaitingForAXWake = true
            logger.notice("Move: \(window.ownerName, privacy: .public) window \(window.windowID) AX not ready within \(Self.quickAXTimeout, privacy: .public)s, waiting up to \(raiseDuration, privacy: .public)s for app wake")
            startBackgroundAXWakeProbe(window: window, started: started, deadline: raiseDeadline)
        } else {
            logger.notice("Move: \(window.ownerName, privacy: .public) window \(window.windowID) has no AX window, using Core Graphics fallback")
        }
        grabWhenRaised(window, axWindow: axWin, frame: initialFrame, to: targetID, displayID: displayID, home: home,
                       targetKey: keys.target, deadline: raiseDeadline, started: started, token: token)
    }

    private func abortActiveMove() {
        guard let cleanup = moveLifecycle.abortAllForPause() else { return }
        logger.notice("Move: aborting in-flight desktop move")
        if let safePoint = cleanup.safeDragBeforeReleasePoint {
            postMouse(.leftMouseDragged, at: safePoint, source: cleanup.mouseSource)
            postMouse(.leftMouseUp, at: safePoint, source: cleanup.mouseSource)
        } else if let releasePoint = cleanup.releaseMousePoint {
            postMouse(.leftMouseUp, at: releasePoint, source: cleanup.mouseSource)
        }
        if let cursor = cleanup.cursorRestorePoint {
            CGWarpMouseCursorPosition(cursor)
        }
        if cleanup.shouldReassociateMouse {
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        cleanup.restoreHotKey?()
        endDrivingMouse()
    }

    private func endDrivingMouse() {
        activeDragFocus = nil
        cancelBackgroundAXWakeProbe()
        cursorMask.unfreeze()
        isMovingWindow = false
        Self.isDrivingMouse = false
        Self.movingWindowID = nil
        NotificationCenter.default.post(name: .spaceBarMoveDidEnd, object: nil)
    }

    /// Access can expire between drag steps. Always release any held mouse button
    /// and restore the cursor before stopping the move.
    private func canContinueDrag(_ token: SpaceBarMoveLifecycle.MoveToken, pid: pid_t) -> Bool {
        guard !isPaused, moveLifecycle.isActiveMove(token) else { return false }
        if let reason = WindowAccess.desktopDragAccess(pid: pid)?.denialReason {
            abortActiveMove()
            failCommandMove(token, reason)
            return false
        }
        return true
    }

    /// The title bar spot belongs to the window only once it is in front, so retry briefly.
    private func grabWhenRaised(
        _ window: SpaceBarWindowRef, axWindow: AXUIElement?, frame: CGRect,
        to targetID: UInt64, displayID: String, home: UInt64?, targetKey: String?,
        deadline: Date, started: Date = Date(), completedNudges: Int = 0, didRetrySlowAX: Bool = false,
        token: SpaceBarMoveLifecycle.MoveToken
    ) {
        guard canContinueDrag(token, pid: window.pid) else { return }
        let effectiveAX = axWindow ?? wakingAXWindow
        let liveFrame = effectiveAX.flatMap { self.frame(of: $0) } ?? cgWindowFrame(windowID: window.windowID) ?? frame
        let windows = SpaceBarController.windowsFrontToBack()
        // Until the window is in front, spots are answered by whatever covers it. Checking three
        // points along the top strip avoids stalling when a small floating window sits over midX.
        let raisePoints = DesktopMoveGrabPlanner.raiseCheckPoints(for: liveFrame)
        let isOnTop = !raisePoints.isEmpty && raisePoints.contains {
            SpaceBarController.windowIsOnTop(pid: window.pid, at: $0, among: windows)
        }
        if DesktopMoveGrabPlanner.shouldWaitBeforeGrab(
            isOnTop: isOnTop,
            waitingForWake: isWaitingForAXWake,
            beforeDeadline: Date() < deadline
        ) {
            var nudges = completedNudges
            if !isOnTop,
               DesktopMoveGrabPlanner.nextRaiseNudgeIndex(
                   elapsed: Date().timeIntervalSince(started),
                   completedNudges: nudges
               ) != nil {
                nudges += 1
                focusViaWindowServer(pid: window.pid, windowID: window.windowID)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                self?.grabWhenRaised(window, axWindow: effectiveAX, frame: liveFrame, to: targetID,
                                     displayID: displayID, home: home, targetKey: targetKey,
                                     deadline: deadline, started: started, completedNudges: nudges,
                                     didRetrySlowAX: didRetrySlowAX, token: token)
            }
            return
        }
        cancelBackgroundAXWakeProbe()
        // If AX wasn't ready at beginMove and the window is now on top, check once quickly.
        let resolvedAX = effectiveAX ?? (isOnTop ? quickAXWindow(pid: window.pid, windowID: window.windowID, timeout: Self.quickAXTimeout) : nil)
        let appKey = appIdentityKey(for: window)
        let button = resolvedAX.flatMap { titleBarButtonFrame(of: $0) }
        let outcome: GrabPlanOutcome
        if let resolvedAX {
            outcome = primaryGrabPlan(
                in: resolvedAX, frame: liveFrame, button: button, pid: window.pid,
                appKey: appKey, windows: windows, didRetrySlowAX: didRetrySlowAX
            )
        } else {
            outcome = cgFallbackGrabPlan(
                frame: liveFrame, pid: window.pid, appKey: appKey, windows: windows
            )
        }
        switch outcome {
        case .retrySlowAX:
            // MARK: - Workaround: Zen describes its page only a while after it is first asked
            // Retry once asynchronously so we never block the main thread with Thread.sleep.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.grabWhenRaised(window, axWindow: resolvedAX, frame: liveFrame, to: targetID,
                                     displayID: displayID, home: home, targetKey: targetKey,
                                     deadline: max(deadline, Date().addingTimeInterval(0.2)),
                                     started: started, completedNudges: completedNudges,
                                     didRetrySlowAX: true, token: token)
            }
            return
        case .none:
            if Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                    self?.grabWhenRaised(window, axWindow: resolvedAX, frame: liveFrame, to: targetID,
                                         displayID: displayID, home: home, targetKey: targetKey,
                                         deadline: deadline, started: started, completedNudges: completedNudges,
                                         didRetrySlowAX: didRetrySlowAX, token: token)
                }
                return
            }
            logger.notice("Move: no free title bar spot in \(window.ownerName, privacy: .public), frame \(String(describing: liveFrame), privacy: .public)")
            failGrab(token, home: home, displayID: displayID,
                     reason: "Could not find a safe place to drag the window. Try dragging it manually first.")
            NSSound.beep()
            showTeachGrabPromptIfNeeded(
                appKey: appKey,
                appName: window.ownerName,
                pid: window.pid,
                displayID: displayID
            )
            return
        case .ready(let plan):
            let source = CGEventSource(stateID: .hidSystemState)
            let screenBounds = screen(forDisplayID: displayID).map { axRect(of: $0.frame) }
            let cursor = CGEvent(source: nil)?.location ?? plan.points[0]
            let appKitCursor = NSEvent.mouseLocation
            moveLifecycle.noteCursorCaptured(cursor, for: token)
            cursorMask.freeze(atAppKitLocation: appKitCursor)
            let grab = Grab(
                token: token,
                window: window, appKey: appKey, axWindow: resolvedAX, frame: liveFrame,
                buttonFrame: button, screenBounds: screenBounds, targetID: targetID,
                targetKey: targetKey, displayID: displayID, home: home,
                cursor: cursor, source: source,
                usedCache: plan.usedCache, canDiscoverFallbacks: !plan.isGuess
            )
            if plan.isGuess {
                probe(plan.points, at: 0, grab: grab)
            } else {
                pressAndCarry(from: plan.points[0], grab: grab)
            }
        }
    }

    /// Pure Core Graphics fallback grab plan when an app waking from App Nap hasn't answered AX yet.
    private func cgFallbackGrabPlan(
        frame: CGRect, pid: pid_t, appKey: String, windows: [(pid: pid_t, frame: CGRect)]
    ) -> GrabPlanOutcome {
        if let cached = grabMemory.resolve(for: appKey, in: frame, buttonFrame: nil),
           SpaceBarController.windowIsOnTop(pid: pid, at: cached, among: windows) {
            return .ready(GrabPlan(points: [cached], isGuess: false, usedCache: true))
        }
        let rejected = grabMemory.rejectedPoints(for: appKey, in: frame, buttonFrame: nil)
        var spots = DesktopMoveGrabPlanner.cgFallbackSpots(in: frame, excluding: rejected, limit: Self.probeLimit)
            .filter { SpaceBarController.windowIsOnTop(pid: pid, at: $0, among: windows) }
        if spots.isEmpty && !rejected.isEmpty {
            spots = DesktopMoveGrabPlanner.cgFallbackSpots(in: frame, limit: Self.probeLimit)
                .filter { SpaceBarController.windowIsOnTop(pid: pid, at: $0, among: windows) }
        }
        return spots.isEmpty ? .none : .ready(GrabPlan(points: spots, isGuess: true))
    }

    private func appIdentityKey(for window: SpaceBarWindowRef) -> String {
        appIdentityKey(pid: window.pid, ownerName: window.ownerName)
    }

    private func appIdentityKey(pid: pid_t, ownerName: String) -> String {
        AppBundleLookup.bundleIdentifier(for: NSRunningApplication(processIdentifier: pid)) ?? ownerName
    }

    /// What a move needs from the moment the mouse goes down until the desktop switches.
    private struct Grab {
        let token: SpaceBarMoveLifecycle.MoveToken
        let window: SpaceBarWindowRef
        let appKey: String
        var axWindow: AXUIElement?
        let frame: CGRect
        let buttonFrame: CGRect?
        let screenBounds: CGRect?
        let targetID: UInt64
        let targetKey: String?
        let displayID: String
        let home: UInt64?
        /// Where the pointer was before the move, to put it back
        let cursor: CGPoint
        let source: CGEventSource?
        /// Whether the initial spot came from per-app anchor memory
        var usedCache: Bool = false
        /// Whether a cached spot has already been retried once after a post-sleep wake miss
        var retriedCachedSpot: Bool = false
        /// Whether a non-moving primary/cached spot may lazily discover and probe fallback spots
        var canDiscoverFallbacks: Bool = false
        /// The confirmed spot the fallbacks stand in for; used when none of them drags either
        var lastResort: CGPoint?
        /// Whether the window visibly followed the synthetic drag before switching desktops
        var confirmedDrag: Bool = false
    }

    private struct OriginSnapshot {
        let ax: CGPoint?
        let cg: CGPoint?
    }

    private func originSnapshot(for grab: Grab) -> OriginSnapshot {
        OriginSnapshot(
            ax: grab.axWindow.flatMap { frame(of: $0)?.origin },
            cg: cgWindowOrigin(windowID: grab.window.windowID)
        )
    }

    /// Direct WindowServer bounds lookup works immediately even when an app is waking from App Nap.
    private func cgWindowFrame(windowID: CGWindowID) -> CGRect? {
        Self.cgWindowFrameStatic(windowID: windowID)
    }

    private nonisolated static func cgWindowFrameStatic(windowID: CGWindowID, owner: pid_t? = nil) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let info = list.first,
              owner == nil || (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == owner,
              let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
              let x = bounds["X"], let y = bounds["Y"],
              let width = bounds["Width"], let height = bounds["Height"],
              width > 0, height > 0 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Direct WindowServer bounds lookup catches apps whose AX position lags or stays stale mid-drag.
    private func cgWindowOrigin(windowID: CGWindowID) -> CGPoint? {
        cgWindowFrame(windowID: windowID)?.origin
    }

    /// How far a spot is dragged to verify the window follows: first a small nudge for native
    /// windows, then a wider drag for Catalyst/Electron/Qt windows with an 8–12 pt drag threshold.
    private static let probeOffsets: [CGFloat] = [5, 14]

    private func press(at point: CGPoint, grab: Grab) -> Bool {
        guard DesktopMoveGrabPlanner.canPressGrab(
            at: point, windowFrame: grab.frame, screenBounds: grab.screenBounds, confirmedDrag: grab.confirmedDrag
        ) else {
            logger.notice("Move: skipping unconfirmed grab at \(String(describing: point), privacy: .public) (no safe outside release point)")
            abortUnstartedGrab(grab)
            return false
        }
        let safeRelease: CGPoint? = grab.confirmedDrag
            ? nil
            : DesktopMoveGrabPlanner.safeOutsideReleasePoint(for: point, windowFrame: grab.frame, screenBounds: grab.screenBounds)
        logger.notice("Move: grabbing at \(String(describing: point), privacy: .public)\(grab.usedCache ? " (cached)" : "", privacy: .public)")
        moveLifecycle.noteMouseDown(at: point, safeReleasePoint: safeRelease, cursor: grab.cursor, source: grab.source, for: grab.token)
        postMouse(.mouseMoved, at: point, source: grab.source)
        postMouse(.leftMouseDown, at: point, source: grab.source)
        return true
    }

    private func abortUnstartedGrab(_ grab: Grab) {
        CGWarpMouseCursorPosition(grab.cursor)
        CGAssociateMouseAndMouseCursorPosition(1)
        moveLifecycle.noteCursorRestored(for: grab.token)
        failGrab(grab.token, home: grab.home, displayID: grab.displayID,
                 reason: "Could not safely drag the window. Try dragging it manually first.")
        NSSound.beep()
    }

    // MARK: - Workaround: A window that starts following the mouse late or needs a longer drag
    // Cause: macOS carries a window to the next desktop only once its drag has begun. Some
    //        apps wake from App Nap and register their drag ~200–250 ms after the press, while
    //        Catalyst and Electron apps (WhatsApp) ignore a 5 pt drag until the pointer moves ~10–14 pt.
    // Context: After the press we follow `DesktopMoveGrabPlanner.followStageOffsets` (`5 pt` at 0 s,
    //          `14 pt` at 0.12 s, then a `6 pt` return nudge to `8 pt` at 0.24 s so late-waking apps
    //          still see drag motion after registering with WindowServer) and wait up to
    //          `followWaitWithFallbacks` (or `followWait` on last resort) checking both Core Graphics
    //          and Accessibility positions.
    private static let followWaitWithFallbacks: TimeInterval = 0.36
    private static let followWait: TimeInterval = 0.45
    private static let followPoll: TimeInterval = 0.03
    /// Brief pause before retrying a proven cached spot once when an app is still waking from sleep/App Nap.
    private static let cachedWakeRetryDelay: TimeInterval = 0.15

    private func pressAndCarry(from point: CGPoint, grab: Grab) {
        guard canContinueDrag(grab.token, pid: grab.window.pid) else { return }
        let before = originSnapshot(for: grab)
        guard press(at: point, grab: grab) else { return }
        let target = DesktopMoveGrabPlanner.probeDragTarget(
            from: point, windowFrame: grab.frame, offset: DesktopMoveGrabPlanner.followStageOffsets[0]
        )
        postMouse(.leftMouseDragged, at: target, source: grab.source)
        waitForFollow(from: point, grab: grab, before: before, started: Date(), stage: 0)
    }

    private func waitForFollow(from point: CGPoint, grab: Grab, before: OriginSnapshot, started: Date, stage: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.followPoll) { [weak self] in
            guard let self, self.canContinueDrag(grab.token, pid: grab.window.pid) else { return }
            let waited = Date().timeIntervalSince(started)
            let now = self.originSnapshot(for: grab)
            let stageOffset = DesktopMoveGrabPlanner.followStageOffsets[stage]
            let followed = DesktopMoveGrabPlanner.didWindowFollow(
                beforeAX: before.ax, nowAX: now.ax,
                beforeCG: before.cg, nowCG: now.cg,
                dragOffset: stageOffset
            )
            if followed {
                logger.notice("Move: window follows after \(String(format: "%.2f", waited), privacy: .public)s (stage \(stage))")
                self.grabMemory.remember(point: point, in: grab.frame, buttonFrame: grab.buttonFrame, for: grab.appKey)
                self.moveLifecycle.noteGrabConfirmed(for: grab.token)
                var confirmed = grab
                confirmed.confirmedDrag = true
                self.carry(from: point, grab: confirmed, observedMovement: true)
                return
            }
            if let nextStage = DesktopMoveGrabPlanner.nextFollowStage(elapsed: waited, currentStage: stage) {
                let target = DesktopMoveGrabPlanner.probeDragTarget(
                    from: point, windowFrame: grab.frame, offset: DesktopMoveGrabPlanner.followStageOffsets[nextStage]
                )
                self.postMouse(.leftMouseDragged, at: target, source: grab.source)
                self.waitForFollow(from: point, grab: grab, before: before, started: started, stage: nextStage)
                return
            }
            let maxWait = grab.canDiscoverFallbacks ? Self.followWaitWithFallbacks : Self.followWait
            if waited >= maxWait {
                logger.notice("Move: no move seen after \(String(format: "%.2f", waited), privacy: .public)s")
                if grab.canDiscoverFallbacks {
                    let action = DesktopMoveGrabPlanner.actionAfterGrabMiss(
                        usedCache: grab.usedCache,
                        alreadyRetriedCache: grab.retriedCachedSpot
                    )
                    if action == .carryCachedSpot {
                        logger.notice("Move: trusting cached grab spot for \(grab.appKey, privacy: .public), carrying directly")
                        self.carry(from: point, grab: grab, observedMovement: false)
                        return
                    }
                    self.tryFallbacks(after: point, before: before, grab: grab)
                    return
                }
                self.carry(from: point, grab: grab, observedMovement: false)
                return
            }
            self.waitForFollow(from: point, grab: grab, before: before, started: started, stage: stage)
        }
    }

    // MARK: - Workaround: A spot Accessibility calls title bar (or a cached spot) may stop dragging
    // Cause: In Yab the middle of the top strip answers as a plain group of the window, or newly
    //        opened tabs can cover a previously learned spot.
    // Context: Release safely outside the window. If releasing itself moved the window (late
    //          follower like Hark), re-grab that same winning spot. Otherwise invalidate any stale
    //          cache entry and lazily probe structural empty gaps and multi-row candidates.
    private func tryFallbacks(after point: CGPoint, before: OriginSnapshot, grab: Grab) {
        guard canContinueDrag(grab.token, pid: grab.window.pid) else { return }
        let outside = DesktopMoveGrabPlanner.releasePoint(for: point, windowFrame: grab.frame, screenBounds: grab.screenBounds)
        postMouse(.leftMouseDragged, at: outside, source: grab.source)
        postMouse(.leftMouseUp, at: outside, source: grab.source)
        moveLifecycle.noteMouseUp(for: grab.token)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.canContinueDrag(grab.token, pid: grab.window.pid) else { return }
            let after = self.originSnapshot(for: grab)
            let followedLate = DesktopMoveGrabPlanner.didWindowFollow(
                beforeAX: before.ax, nowAX: after.ax,
                beforeCG: before.cg, nowCG: after.cg,
                dragOffset: Self.probeOffsets[0]
            )
            self.putBack(grab)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                guard let self, self.canContinueDrag(grab.token, pid: grab.window.pid) else { return }
                if followedLate {
                    logger.notice("Move: window followed late at \(String(describing: point), privacy: .public)")
                    self.grabMemory.remember(point: point, in: grab.frame, buttonFrame: grab.buttonFrame, for: grab.appKey)
                    var next = grab
                    next.canDiscoverFallbacks = false
                    next.confirmedDrag = true
                    self.pressAndCarry(from: point, grab: next)
                    return
                }
                switch DesktopMoveGrabPlanner.actionAfterGrabMiss(
                    usedCache: grab.usedCache,
                    alreadyRetriedCache: grab.retriedCachedSpot
                ) {
                case .retryCachedSpot:
                    logger.notice("Move: cached grab spot missed for \(grab.appKey, privacy: .public), retrying once after wake pause")
                    var retry = grab
                    retry.retriedCachedSpot = true
                    if retry.axWindow == nil {
                        retry.axWindow = self.quickAXWindow(pid: grab.window.pid, windowID: grab.window.windowID, timeout: 0.05)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.cachedWakeRetryDelay) { [weak self] in
                        self?.pressAndCarry(from: point, grab: retry)
                    }
                    return
                case .carryCachedSpot:
                    logger.notice("Move: trusting cached grab spot for \(grab.appKey, privacy: .public), carrying directly")
                    var next = grab
                    next.canDiscoverFallbacks = false
                    self.pressAndCarry(from: point, grab: next)
                    return
                case .probeFallbacks:
                    break
                }
                let resolvedAX = grab.axWindow
                    ?? self.quickAXWindow(pid: grab.window.pid, windowID: grab.window.windowID, timeout: 0.05)
                let candidates: [CGPoint]
                if let resolvedAX {
                    candidates = self.fallbackSpots(
                        after: point, in: resolvedAX, frame: grab.frame,
                        button: grab.buttonFrame ?? self.titleBarButtonFrame(of: resolvedAX),
                        pid: grab.window.pid, appKey: grab.appKey
                    )
                } else {
                    let windows = SpaceBarController.windowsFrontToBack()
                    let rejected = self.grabMemory.rejectedPoints(for: grab.appKey, in: grab.frame, buttonFrame: nil)
                    candidates = DesktopMoveGrabPlanner.cgFallbackSpots(
                        in: grab.frame, excluding: [point] + rejected, limit: Self.fallbackLimit
                    ).filter { SpaceBarController.windowIsOnTop(pid: grab.window.pid, at: $0, among: windows) }
                }
                let next = Grab(
                    token: grab.token,
                    window: grab.window, appKey: grab.appKey, axWindow: resolvedAX, frame: grab.frame,
                    buttonFrame: grab.buttonFrame, screenBounds: grab.screenBounds, targetID: grab.targetID,
                    targetKey: grab.targetKey, displayID: grab.displayID, home: grab.home,
                    cursor: grab.cursor, source: grab.source, usedCache: false,
                    canDiscoverFallbacks: false, lastResort: point, confirmedDrag: grab.confirmedDrag
                )
                if candidates.isEmpty {
                    logger.notice("Move: no fallback spots available, carrying from \(String(describing: point), privacy: .public)")
                    self.pressAndCarry(from: point, grab: next)
                } else {
                    logger.notice("Move: letting go of \(String(describing: point), privacy: .public), probing \(candidates.count) other spots")
                    self.probe(candidates, at: 0, grab: next)
                }
            }
        }
    }

    // MARK: - Workaround: Some title bars drawn as a web page say nothing about where they drag
    // Cause: Antigravity, Orca and Electron apps answer "web page" or "group" across the title
    //        bar, and only parts of it drag the window. The rest holds controls.
    // Context: Guessed spots are tried one by one: press, drag inward, and see whether the
    //          window moved according to Core Graphics or Accessibility. One that did not is let
    //          go outside the window, so nothing under it is clicked. A window that moved only on
    //          that way out follows late (Hark): the spot does drag it, so we re-grab it.
    private func probe(_ points: [CGPoint], at index: Int, grab: Grab) {
        guard canContinueDrag(grab.token, pid: grab.window.pid) else { return }
        guard index < points.count else {
            // None followed within the wait. Moving from the first spot is what worked before
            // spots were probed, for windows that are only slow to follow.
            logger.notice("Move: no guessed spot dragged the window, using the first")
            var last = grab
            last.canDiscoverFallbacks = false
            pressAndCarry(from: grab.lastResort ?? points[0], grab: last)
            return
        }
        let point = points[index]
        let before = originSnapshot(for: grab)
        guard press(at: point, grab: grab) else { return }
        dragProbe(points, at: index, grab: grab, before: before, stage: 0)
    }

    private func dragProbe(_ points: [CGPoint], at index: Int, grab: Grab, before: OriginSnapshot, stage: Int) {
        let point = points[index]
        let target = DesktopMoveGrabPlanner.probeDragTarget(from: point, windowFrame: grab.frame, offset: Self.probeOffsets[stage])
        postMouse(.leftMouseDragged, at: target, source: grab.source)
        checkProbe(points, at: index, grab: grab, before: before, stage: stage, attempt: 0)
    }

    private func checkProbe(_ points: [CGPoint], at index: Int, grab: Grab, before: OriginSnapshot, stage: Int, attempt: Int) {
        // The app needs a moment to move its window after the drag event
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            guard let self, self.canContinueDrag(grab.token, pid: grab.window.pid) else { return }
            let point = points[index]
            let now = self.originSnapshot(for: grab)
            if DesktopMoveGrabPlanner.didWindowFollow(
                beforeAX: before.ax, nowAX: now.ax,
                beforeCG: before.cg, nowCG: now.cg,
                dragOffset: Self.probeOffsets[stage]
            ) {
                logger.notice("Move: window followed at \(String(describing: point), privacy: .public), stage \(stage)")
                self.grabMemory.remember(point: point, in: grab.frame, buttonFrame: grab.buttonFrame, for: grab.appKey)
                self.moveLifecycle.noteGrabConfirmed(for: grab.token)
                var confirmed = grab
                confirmed.confirmedDrag = true
                self.carry(from: point, grab: confirmed, observedMovement: true)
                return
            }
            if attempt < 1 {
                self.checkProbe(points, at: index, grab: grab, before: before, stage: stage, attempt: attempt + 1)
                return
            }
            if stage + 1 < Self.probeOffsets.count {
                self.dragProbe(points, at: index, grab: grab, before: before, stage: stage + 1)
                return
            }
            logger.notice("Move: window did not follow at \(String(describing: point), privacy: .public)")
            // A button is pressed only when the mouse goes up over it
            let outside = DesktopMoveGrabPlanner.releasePoint(for: point, windowFrame: grab.frame, screenBounds: grab.screenBounds)
            self.postMouse(.leftMouseDragged, at: outside, source: grab.source)
            self.postMouse(.leftMouseUp, at: outside, source: grab.source)
            self.moveLifecycle.noteMouseUp(for: grab.token)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.canContinueDrag(grab.token, pid: grab.window.pid) else { return }
                let after = self.originSnapshot(for: grab)
                let followedLate = DesktopMoveGrabPlanner.didWindowFollow(
                    beforeAX: before.ax, nowAX: after.ax,
                    beforeCG: before.cg, nowCG: after.cg,
                    dragOffset: Self.probeOffsets[0]
                )
                self.putBack(grab)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                    guard let self, self.canContinueDrag(grab.token, pid: grab.window.pid) else { return }
                    if followedLate {
                        logger.notice("Move: window followed late at \(String(describing: point), privacy: .public)")
                        self.grabMemory.remember(point: point, in: grab.frame, buttonFrame: grab.buttonFrame, for: grab.appKey)
                        var confirmed = grab
                        confirmed.canDiscoverFallbacks = false
                        confirmed.confirmedDrag = true
                        self.pressAndCarry(from: point, grab: confirmed)
                    } else {
                        self.probe(points, at: index + 1, grab: grab)
                    }
                }
            }
        }
    }

    /// Where to let go of a spot that did not drag the window: just outside the window, so no
    /// control is pressed, but not at a screen edge, where macOS would tile a window that did follow.
    nonisolated static func releasePoint(for point: CGPoint, windowFrame: CGRect) -> CGPoint {
        DesktopMoveGrabPlanner.releasePoint(for: point, windowFrame: windowFrame, screenBounds: nil)
    }

    /// Returns the window to where it was when the move began, if a probe shifted it.
    private func putBack(_ grab: Grab) {
        let axWin = grab.axWindow ?? quickAXWindow(pid: grab.window.pid, windowID: grab.window.windowID, timeout: 0.08)
        let now = cgWindowOrigin(windowID: grab.window.windowID) ?? axWin.flatMap { frame(of: $0)?.origin }
        guard let now, now != grab.frame.origin, let axWin else { return }
        logger.notice("Move: putting the window back from \(String(describing: now), privacy: .public) to \(String(describing: grab.frame.origin), privacy: .public)")
        _ = WindowFrameWriter.withoutAnimations(pid: grab.window.pid, timeout: 0.08) {
            WindowFrameWriter.setPosition(grab.frame.origin, of: axWin)
        }
    }

    /// Whether a window dragged by `dragOffset` points came along. `start` is where it was just
    /// before the press, not when the move began: an earlier spot may have shifted it.
    nonisolated static func windowFollowed(from start: CGPoint, to now: CGPoint, dragOffset: CGFloat) -> Bool {
        DesktopMoveGrabPlanner.didWindowFollow(
            beforeAX: start, nowAX: now, beforeCG: nil, nowCG: nil, dragOffset: dragOffset
        )
    }

    /// The mouse is down on `point` and the window follows it: switch the desktop under it.
    private func carry(from point: CGPoint, grab: Grab, observedMovement: Bool) {
        guard !isPaused, moveLifecycle.isActiveMove(grab.token) else { return }
        if let access = WindowAccess.desktopDragAccess(pid: grab.window.pid),
           !access.canCarry(observedMovement: observedMovement, eventPreflight: CGPreflightPostEventAccess()) {
            let reason = access.denialReason ?? "Rapto couldn’t confirm the window was dragging. Try dragging it manually first."
            logger.notice("Drag fallback stopped before desktop switch for window \(grab.window.windowID), movement \(observedMovement)")
            // Aborting releases the mouse and clears activeDragFocus. Keep it only
            // when the press failed and permission is still in effect.
            let focus = access.denialReason == nil ? activeDragFocus : nil
            abortActiveMove()
            if pendingCommandMove != nil {
                failCommandMove(grab.token, reason, focus: focus)
            } else {
                if let focus, let home = grab.home {
                    restoreDragFocus(focus, afterReturningTo: home, on: grab.displayID)
                }
                if let screen = screen(forDisplayID: grab.displayID) {
                    showNotice(reason, on: screen)
                }
            }
            return
        }
        if grab.confirmedDrag {
            moveLifecycle.noteGrabConfirmed(for: grab.token)
        }
        var move = WindowMove(
            token: grab.token,
            window: grab.window, appKey: grab.appKey, axWindow: grab.axWindow,
            frame: grab.frame, screenBounds: grab.screenBounds, buttonFrame: grab.buttonFrame,
            targetID: grab.targetID, targetKey: grab.targetKey, displayID: grab.displayID,
            home: grab.home, grab: point, cursor: grab.cursor, source: grab.source,
            phaseStarted: Date(), confirmedDrag: grab.confirmedDrag
        )
        postMouse(.leftMouseDragged, at: CGPoint(x: point.x + 1, y: point.y), source: grab.source)
        postMouse(.leftMouseDragged, at: point, source: grab.source)

        // The Dock ignores the instant swipe while a mouse button is held, so this
        // uses the system shortcut, which macOS animates.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self, self.canContinueDrag(move.token, pid: move.window.pid) else { return }
            self.switchByHotKey(&move)
            move.phaseStarted = Date()
            self.waitForCarry(move)
        }
    }

    private struct WindowMove {
        let token: SpaceBarMoveLifecycle.MoveToken
        let window: SpaceBarWindowRef
        let appKey: String
        let axWindow: AXUIElement?
        /// Where the window was before it was grabbed
        let frame: CGRect
        let screenBounds: CGRect?
        let buttonFrame: CGRect?
        let targetID: UInt64
        let targetKey: String?
        let displayID: String
        let home: UInt64?
        let grab: CGPoint
        let cursor: CGPoint
        let source: CGEventSource?
        var phaseStarted: Date
        var restoreHotKey: (() -> Void)?
        var arrivedAt: Date?
        var confirmedDrag: Bool = false
    }

    private func switchByHotKey(_ move: inout WindowMove) {
        navigationTracker.invalidateSwitch()
        move.restoreHotKey = pressSwitchHotKey(toward: move.targetID, displayID: move.displayID)
        moveLifecycle.noteHotKeyRestore(move.restoreHotKey, for: move.token)
        if move.restoreHotKey == nil {
            logger.notice("Move: no desktop shortcut, falling back to the swipe")
            _ = startSwitch(spaceID: move.targetID, displayID: move.displayID, handle: pendingCommandMove?.handle)
        }
    }

    /// Releases the window as soon as it is on the target desktop.
    private func waitForCarry(_ move: WindowMove) {
        guard !isPaused, moveLifecycle.isActiveMove(move.token) else { return }
        var move = move
        let now = Date()
        let arrived = spaceIsCurrent(move.targetID, on: move.displayID)
        let carried = arrived && window(move.window.windowID, isOn: move.targetID)
        if arrived, move.arrivedAt == nil {
            move.arrivedAt = now
        }
        let elapsed = now.timeIntervalSince(move.phaseStarted)

        // Letting go while the desktop is still coming in can leave the window behind.
        if carried, now.timeIntervalSince(move.arrivedAt ?? now) >= 0.1 {
            logger.notice("Move: carried in \(String(format: "%.2f", elapsed), privacy: .public)s")
            release(move, moved: true)
            return
        }
        if elapsed > 2.5 {
            let spaces = spaceIDs(for: move.window.windowID, connection: SpaceBarMainConnectionID())
            logger.notice("Move: timed out, desktop switched \(arrived), window carried \(carried), window is on desktops \(spaces, privacy: .public), buttons down \(NSEvent.pressedMouseButtons)")
            release(move, moved: false)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.waitForCarry(move)
        }
    }

    /// Presses the system "Switch to Desktop N" shortcut, turning it on for the moment
    /// if the user has it off. Returns how to put the setting back, or nil if there is
    /// no such shortcut.
    private func pressSwitchHotKey(toward spaceID: UInt64, displayID: String) -> (() -> Void)? {
        guard let number = globalDesktopNumber(of: spaceID, displayID: displayID), number <= 16 else { return nil }
        let hotKey = spaceBarSwitchToDesktopOneHotKey + Int32(number - 1)
        var character: UInt16 = 0
        var keyCode: UInt16 = 0
        var modifiers: UInt32 = 0
        let status = SpaceBarGetSymbolicHotKeyValue(hotKey, &character, &keyCode, &modifiers)
        guard status == 0, keyCode != 0xFFFF else {
            logger.notice("Move: shortcut for desktop \(number) unavailable (\(status))")
            return nil
        }
        let wasEnabled = SpaceBarIsSymbolicHotKeyEnabled(hotKey)
        if !wasEnabled {
            _ = SpaceBarSetSymbolicHotKeyEnabled(hotKey, true)
        }
        logger.notice("Move: pressing desktop \(number) shortcut key \(keyCode) modifiers \(modifiers), enabled \(wasEnabled)")
        let source = CGEventSource(stateID: .hidSystemState)
        let flags = CGEventFlags(rawValue: UInt64(modifiers))
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: isDown) else { continue }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: DragFocus.syntheticInput)
            event.post(tap: .cghidEventTap)
        }
        return {
            if !wasEnabled {
                _ = SpaceBarSetSymbolicHotKeyEnabled(hotKey, false)
            }
        }
    }

    /// Mission Control numbers desktops across all displays.
    private func globalDesktopNumber(of spaceID: UInt64, displayID: String) -> Int? {
        let connection = SpaceBarMainConnectionID()
        guard let rawDisplays = managedDisplays(connection: connection) else { return nil }
        var number = 0
        for display in rawDisplays {
            for space in display["Spaces"] as? [[String: Any]] ?? [] {
                let type = (space["type"] as? NSNumber)?.intValue ?? 0
                guard type == 0, let sid = self.spaceID(from: space) else { continue }
                number += 1
                if sid == spaceID { return number }
            }
        }
        return nil
    }

    private func release(_ move: WindowMove, moved: Bool) {
        guard !isPaused, moveLifecycle.isActiveMove(move.token) else { return }
        let window = move.window
        postMouse(.leftMouseUp, at: move.grab, source: move.source)
        moveLifecycle.noteMouseUp(for: move.token)
        CGWarpMouseCursorPosition(move.cursor)
        CGAssociateMouseAndMouseCursorPosition(1)
        moveLifecycle.noteCursorRestored(for: move.token)
        cursorMask.unfreeze()
        move.restoreHotKey?()
        moveLifecycle.noteHotKeyRestored(for: move.token)
        moveLifecycle.finishActiveMove(move.token)
        isMovingWindow = false
        // Sample after mouse-up but before the 40 ms return swipe. A window that
        // changes position again before the final check may have been placed deliberately.
        var dropFrame: CGRect?
        if moved {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                guard let self, self.canCheckDrop(move) else { return }
                dropFrame = self.cgWindowFrame(windowID: window.windowID)
            }
        }
        // The release above reaches the watchers a moment later
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, !self.isMovingWindow else { return }
            Self.isDrivingMouse = false
            Self.movingWindowID = nil
            NotificationCenter.default.post(name: .spaceBarMoveDidEnd, object: nil)
        }

        // The user moved the window out of the way, so stay where they were.
        // The swipe must come after the mouse-up, or the window rides back.
        let command = pendingCommandMove.flatMap { $0.token == move.token ? $0 : nil }
        if let command { cancelDesktopNavigation(command.handle) }
        let focus = activeDragFocus
        activeDragFocus = nil
        let releaseNavGen = navigationTracker.switchGeneration
        let returnHome = move.home.flatMap { $0 == move.targetID ? nil : $0 }
        if let returnHome {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                guard let self else { return }
                guard !self.isPaused, !self.isMovingWindow,
                      self.moveLifecycle.isLatestMove(move.token),
                      self.navigationTracker.switchGeneration == releaseNavGen else {
                    if let command {
                        command.returnedHome = false
                        self.confirmCommandMove(command)
                    }
                    return
                }
                self.returnAfterDrag(to: returnHome, on: move.displayID, command: command, focus: focus)
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, !self.isPaused, self.moveLifecycle.isPauseEpochCurrent(move.token) else { return }
            let done = moved && self.window(window.windowID, isOn: move.targetID)
            logger.notice("Move \(window.ownerName, privacy: .public) window \(window.windowID) to desktop \(move.targetID): \(done ? "done" : "failed", privacy: .public)")
            if done {
                self.grabMemory.remember(point: move.grab, in: move.frame, buttonFrame: move.buttonFrame, for: move.appKey)
                self.grabMemory.clearRejections(for: move.appKey)
                self.pendingTeachRequests.removeValue(forKey: move.appKey)
                self.persistGrabMemory()
                self.undoProbeShift(move, dropFrame: dropFrame)
                if let targetKey = move.targetKey {
                    self.onDidMoveWindow?(window.windowID, targetKey, move.displayID)
                }
                if returnHome == nil,
                   !self.isMovingWindow,
                   self.moveLifecycle.isLatestMove(move.token),
                   self.navigationTracker.switchGeneration == releaseNavGen {
                    if let focus {
                        self.restoreDragFocus(focus, afterReturningTo: move.targetID, on: move.displayID)
                    } else {
                        self.performFocus(pid: window.pid, windowID: window.windowID)
                    }
                }
            } else {
                self.grabMemory.rememberFailedCarry(
                    point: move.grab, in: move.frame, buttonFrame: move.buttonFrame, for: move.appKey
                )
                self.persistGrabMemory()
                NSSound.beep()
                self.showTeachGrabPromptIfNeeded(
                    appKey: move.appKey,
                    appName: window.ownerName,
                    pid: window.pid,
                    displayID: move.displayID
                )
            }
            if let command { self.recordCommandLanding(command, moved: done) }
            self.refresh()
        }
    }

    private func canCheckDrop(_ move: WindowMove) -> Bool {
        guard !isPaused, moveLifecycle.isPauseEpochCurrent(move.token) else { return false }
        // A second synthetic drag of a different window can overlap the first drop.
        if isMovingWindow { return Self.movingWindowID != move.window.windowID }
        return NSEvent.pressedMouseButtons & 1 == 0
    }

    private func undoProbeShift(_ move: WindowMove, dropFrame: CGRect?) {
        guard canCheckDrop(move), WindowAccess.canControl(pid: move.window.pid),
              let axWin = move.axWindow ?? quickAXWindow(pid: move.window.pid, windowID: move.window.windowID, timeout: 0.1),
              let now = cgWindowFrame(windowID: move.window.windowID) ?? frame(of: axWin) else { return }
        let bounds = screen(forDisplayID: move.displayID).map { axRect(of: $0.frame) }
        guard let bounds, bounds == move.screenBounds else { return }
        let mode = move.targetKey.flatMap { moveDestinationMode?($0, move.displayID) }
        let otherScreens = NSScreen.screens.map { axRect(of: $0.frame) }.filter { $0 != bounds }
        guard Self.shouldRestoreMovePosition(
            original: move.frame, dropped: dropFrame, current: now, screen: bounds, mode: mode,
            otherScreens: otherScreens
        ) else { return }
        let origin = move.frame.origin
        logger.notice("Move: putting the window back from \(String(describing: now.origin), privacy: .public) to \(String(describing: origin), privacy: .public)")
        _ = WindowFrameWriter.withoutAnimations(pid: move.window.pid, timeout: 0.1) {
            WindowFrameWriter.setPosition(origin, of: axWin)
        }
    }

    nonisolated static func shouldRestoreMovePosition(
        original: CGRect, dropped: CGRect?, current: CGRect, screen: CGRect, mode: TilingMode?,
        otherScreens: [CGRect] = []
    ) -> Bool {
        // Manual and Auto Tiling own the position on the destination desktop.
        guard let mode, mode == .dragSnap || mode == .none,
              current.origin != original.origin, current.size == original.size,
              screen.contains(original) else { return false }
        if let dropped, dropped != current { return false }
        let smallShift = isProbeShift(from: original.origin, to: current.origin)
        if !screen.contains(current) {
            // A probe can leave a sliver past an outside edge. Require both samples
            // to agree and never pull a window back from a neighboring display.
            return smallShift && dropped != nil
                && screen.contains(CGPoint(x: current.midX, y: current.midY))
                && !otherScreens.contains { !$0.intersection(current).isEmpty }
        }
        if smallShift { return true }

        // Near an edge, dragging out and back can leave up to two probe lengths
        // of drift. Require a matching early sample for this wider correction.
        guard dropped != nil else { return false }
        let dx = abs(current.minX - original.minX)
        let dy = abs(current.minY - original.minY)
        let limit = 2 * probeTolerance
        guard dx <= limit, dy <= limit else { return false }

        // Both frames must hug the same edge. Compare display-relative coordinates
        // so the rule works on displays above or to the left of the primary one too.
        return (max(original.minX, current.minX) - screen.minX <= probeTolerance)
            || (screen.maxX - min(original.maxX, current.maxX) <= probeTolerance)
            || (max(original.minY, current.minY) - screen.minY <= probeTolerance)
            || (screen.maxY - min(original.maxY, current.maxY) <= probeTolerance)
    }

    private nonisolated static let probeTolerance: CGFloat = 18

    /// Whether a window ended up off its place by no more than a probe drag and a little.
    nonisolated static func isProbeShift(from origin: CGPoint, to now: CGPoint) -> Bool {
        let dx = abs(now.x - origin.x)
        let dy = abs(now.y - origin.y)
        return (dx > 0 || dy > 0) && dx <= probeTolerance && dy <= probeTolerance
    }

    private func postMouse(_ type: CGEventType, at point: CGPoint, source: CGEventSource?) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { return }
        event.flags = []
        event.setIntegerValueField(.eventSourceUserData, value: DragFocus.syntheticInput)
        if type != .mouseMoved {
            event.setIntegerValueField(.mouseEventClickState, value: 1)
        }
        event.post(tap: .cghidEventTap)
    }

    /// Where to press to drag the window. A spot Accessibility confirms (or a cached anchor) is
    /// tried immediately; guessed spots are probed one by one.
    private struct GrabPlan {
        let points: [CGPoint]
        let isGuess: Bool
        var usedCache: Bool = false
    }

    private enum GrabPlanOutcome {
        case ready(GrabPlan)
        case retrySlowAX
        case none
    }

    /// Maximum fallback spots probed lazily when a confirmed or cached spot does not drag.
    private static let fallbackLimit = 8
    /// Maximum spots probed when the window has no confirmed native chrome spot.
    private static let probeLimit = 10

    private func titleBarButtonFrame(of window: AXUIElement) -> CGRect? {
        Self.staticTitleBarButtonFrame(of: window)
    }

    private nonisolated static func staticTitleBarButtonFrame(of window: AXUIElement) -> CGRect? {
        staticButtonFrame(kAXZoomButtonAttribute, of: window)
            ?? staticButtonFrame(kAXFullScreenButtonAttribute, of: window)
            ?? staticButtonFrame(kAXCloseButtonAttribute, of: window)
    }

    /// Center of the window's native AXTitleUIElement when it sits inside the top title-bar strip.
    private func titleElementCenter(in window: AXUIElement, frame: CGRect) -> CGPoint? {
        guard let titleEl = elementAttribute(kAXTitleUIElementAttribute, of: window),
              let titleFrame = self.frame(of: titleEl),
              titleFrame.width >= 8, titleFrame.height >= 6,
              titleFrame.minY >= frame.minY,
              titleFrame.maxY <= frame.minY + DesktopMoveGrabPlanner.maxTitleBarHeight else {
            return nil
        }
        return CGPoint(x: titleFrame.midX, y: titleFrame.midY)
    }

    /// Bounded Accessibility walk of the top strip (max depth 4, max 80 nodes, skips web/scroll
    /// subtrees) that collects frames of interactive controls so we can compute empty gaps between them.
    private func topStripObstacles(in window: AXUIElement, frame: CGRect) -> [CGRect] {
        var obstacles: [CGRect] = []
        for attr in [kAXCloseButtonAttribute, kAXMinimizeButtonAttribute, kAXZoomButtonAttribute, kAXFullScreenButtonAttribute] {
            if let rect = buttonFrame(attr, of: window) {
                obstacles.append(rect)
            }
        }
        let stripMaxY = frame.minY + DesktopMoveGrabPlanner.maxTitleBarHeight
        var visited = 0
        let maxVisited = 80

        func walk(_ element: AXUIElement, depth: Int) {
            guard depth <= 4, visited < maxVisited else { return }
            for child in children(of: element) {
                visited += 1
                guard visited <= maxVisited else { return }
                let role = stringAttribute(kAXRoleAttribute, of: child) ?? ""
                let subrole = stringAttribute(kAXSubroleAttribute, of: child)

                // Never walk into web page content or scroll views
                if role == "AXWebArea" || role == "AXScrollArea" { continue }

                let childFrame = self.frame(of: child)
                if let childFrame, childFrame.minY > stripMaxY { continue }

                // A tab group often spans the full bar width with empty draggable space after the
                // last tab; record individual tab children as obstacles instead of the whole group.
                if role == "AXTabGroup" {
                    let tabChildren = children(of: child)
                    if !tabChildren.isEmpty {
                        walk(child, depth: depth + 1)
                        continue
                    }
                }

                let isControl = DesktopMoveGrabPlanner.controlRoles.contains(role)
                    || (subrole.map { DesktopMoveGrabPlanner.controlSubroles.contains($0) } ?? false)
                if isControl {
                    // A full-window GPU canvas exposed as AXTextArea (e.g. Warp) spans the whole
                    // window rather than blocking a specific title-bar slot.
                    if DesktopMoveGrabPlanner.isFullWindowTextCanvas(
                        role: role, nodeFrame: childFrame, windowFrame: frame
                    ) {
                        continue
                    }
                    if let childFrame, childFrame.width > 0, childFrame.height > 0, childFrame.maxY >= frame.minY {
                        obstacles.append(childFrame)
                    }
                    continue
                }

                if depth < 4 {
                    walk(child, depth: depth + 1)
                }
            }
        }

        walk(window, depth: 1)
        return obstacles
    }

    /// A system-wide hit can reach a different app if another window covers
    /// the grab point after the window list was read.
    private func grabHitTestRoot(pid: pid_t) -> AXUIElement {
        if WindowAccess.usesScopedPermissions, WindowAccess.currentScope == .limited {
            return AXUIElementCreateApplication(pid)
        }
        return AXUIElementCreateSystemWide()
    }

    /// Fast, non-blocking primary grab plan. Computes fallback candidates lazily only if needed.
    private func primaryGrabPlan(
        in window: AXUIElement, frame: CGRect, button: CGRect?, pid: pid_t,
        appKey: String, windows: [(pid: pid_t, frame: CGRect)], didRetrySlowAX: Bool
    ) -> GrabPlanOutcome {
        let hitTestRoot = grabHitTestRoot(pid: pid)
        let rejected = grabMemory.rejectedPoints(for: appKey, in: frame, buttonFrame: button)
        let isRejected: (CGPoint) -> Bool = { point in
            rejected.contains { abs($0.x - point.x) < 24 && abs($0.y - point.y) < 24 }
        }

        // 0. Per-app session anchor memory: re-verify it is still on top and not over a control.
        if let cached = grabMemory.resolve(for: appKey, in: frame, buttonFrame: button),
           SpaceBarController.windowIsOnTop(pid: pid, at: cached, among: windows),
           let info = classifySpot(at: cached, frame: frame, buttonFrame: button, pid: pid, hitTestRoot: hitTestRoot),
           info.tier != .control {
            return .ready(GrabPlan(points: [cached], isGuess: false, usedCache: true))
        }

        // 1. Spots right next to the traffic lights (instant path for standard macOS apps).
        var firstContainer: CGPoint?
        var firstWebContent: CGPoint?
        if let button {
            let nextToButtons = [10.0, 28.0, 56.0].map { CGPoint(x: button.maxX + $0, y: button.midY) }
            for point in nextToButtons where frame.contains(point) && !isRejected(point) {
                guard SpaceBarController.windowIsOnTop(pid: pid, at: point, among: windows),
                      let info = classifySpot(at: point, frame: frame, buttonFrame: button, pid: pid, hitTestRoot: hitTestRoot) else { continue }
                if info.tier == .chrome {
                    return .ready(GrabPlan(points: [point], isGuess: false))
                }
                if info.tier == .container && firstContainer == nil {
                    firstContainer = point
                } else if info.tier == .webContent && firstWebContent == nil {
                    firstWebContent = point
                }
            }
        }

        // 2. Native window title element (`AXTitleUIElement`), if unobstructed and outside controls.
        if let titlePoint = titleElementCenter(in: window, frame: frame),
           !isRejected(titlePoint),
           SpaceBarController.windowIsOnTop(pid: pid, at: titlePoint, among: windows),
           let info = classifySpot(at: titlePoint, frame: frame, buttonFrame: button, pid: pid, hitTestRoot: hitTestRoot),
           info.tier == .chrome {
            return .ready(GrabPlan(points: [titlePoint], isGuess: false))
        }

        // 3. Structural empty gaps between top-strip controls (tabs, buttons, search fields).
        let obstacles = topStripObstacles(in: window, frame: frame)
        let rows = DesktopMoveGrabPlanner.titleBarRows(for: frame, buttonFrame: button)
        if let primaryRow = rows.first {
            let primaryGaps = DesktopMoveGrabPlanner.emptyGapMidpoints(in: frame, rowY: primaryRow, obstacles: obstacles)
            for point in primaryGaps.prefix(3) where frame.contains(point) && !isRejected(point) {
                guard SpaceBarController.windowIsOnTop(pid: pid, at: point, among: windows),
                      let info = classifySpot(at: point, frame: frame, buttonFrame: button, pid: pid, hitTestRoot: hitTestRoot) else { continue }
                if info.tier == .chrome {
                    return .ready(GrabPlan(points: [point], isGuess: false))
                }
            }
        }

        // 4. Sidebar-tab browsers (Zen, Arc) hide traffic lights and keep toolbar space along the top.
        let alongTop = [frame.midX, frame.minX + 90, frame.minX + 20, frame.minX + 50, frame.minX + 130, frame.maxX - 60, frame.maxX - 150]
            .map { CGPoint(x: $0, y: frame.minY + 10) }
        var firstChromeAlongTop: CGPoint?
        for point in alongTop where frame.contains(point) && !isRejected(point) {
            guard SpaceBarController.windowIsOnTop(pid: pid, at: point, among: windows),
                  let info = classifySpot(at: point, frame: frame, buttonFrame: button, pid: pid, hitTestRoot: hitTestRoot) else { continue }
            if info.tier == .chrome && info.inToolbar {
                return .ready(GrabPlan(points: [point], isGuess: false))
            }
            if info.tier == .chrome && firstChromeAlongTop == nil {
                firstChromeAlongTop = point
            }
        }
        if button == nil && !didRetrySlowAX && firstContainer == nil && firstWebContent == nil {
            return .retrySlowAX
        }
        if let point = firstChromeAlongTop {
            return .ready(GrabPlan(points: [point], isGuess: false))
        }

        // 5. Multi-row adaptive probe plan (Electron/web title bars, frameless and Wine windows).
        let leading = firstContainer ?? firstWebContent
        var probePoints = buildProbeCandidates(
            leading: leading,
            excluding: rejected,
            frame: frame,
            button: button,
            obstacles: obstacles,
            pid: pid,
            windows: windows,
            hitTestRoot: hitTestRoot,
            limit: Self.probeLimit
        )
        if probePoints.isEmpty && !rejected.isEmpty {
            probePoints = buildProbeCandidates(
                leading: leading,
                excluding: [],
                frame: frame,
                button: button,
                obstacles: obstacles,
                pid: pid,
                windows: windows,
                hitTestRoot: hitTestRoot,
                limit: Self.probeLimit
            )
        }
        return probePoints.isEmpty ? .none : .ready(GrabPlan(points: probePoints, isGuess: true))
    }

    /// Lazily built fallback candidates when a confirmed or cached spot did not drag the window.
    private func fallbackSpots(
        after failed: CGPoint, in window: AXUIElement, frame: CGRect, button: CGRect?, pid: pid_t, appKey: String
    ) -> [CGPoint] {
        let windows = SpaceBarController.windowsFrontToBack()
        let hitTestRoot = grabHitTestRoot(pid: pid)
        let obstacles = topStripObstacles(in: window, frame: frame)
        let rejected = grabMemory.rejectedPoints(for: appKey, in: frame, buttonFrame: button)
        var extraLeading: [CGPoint] = []
        if let titlePoint = titleElementCenter(in: window, frame: frame) {
            extraLeading.append(titlePoint)
        }
        if let button {
            extraLeading += [10.0, 28.0, 56.0].map { CGPoint(x: button.maxX + $0, y: button.midY) }
        }
        let candidates = buildProbeCandidates(
            leading: nil,
            extraLeading: extraLeading,
            excluding: [failed] + rejected,
            frame: frame,
            button: button,
            obstacles: obstacles,
            pid: pid,
            windows: windows,
            hitTestRoot: hitTestRoot,
            limit: Self.fallbackLimit
        )
        if !candidates.isEmpty || rejected.isEmpty {
            return candidates
        }
        return buildProbeCandidates(
            leading: nil,
            extraLeading: extraLeading,
            excluding: [failed],
            frame: frame,
            button: button,
            obstacles: obstacles,
            pid: pid,
            windows: windows,
            hitTestRoot: hitTestRoot,
            limit: Self.fallbackLimit
        )
    }

    /// Combines structural empty gaps and width-adaptive X sweeps across all title-bar rows,
    /// rejects any spot inside a control or covered by another window, and orders by hit tier.
    private func buildProbeCandidates(
        leading: CGPoint?,
        extraLeading: [CGPoint] = [],
        excluding: [CGPoint],
        frame: CGRect,
        button: CGRect?,
        obstacles: [CGRect],
        pid: pid_t,
        windows: [(pid: pid_t, frame: CGRect)],
        hitTestRoot: AXUIElement,
        limit: Int
    ) -> [CGPoint] {
        var raw: [CGPoint] = []
        if let leading { raw.append(leading) }
        raw.append(contentsOf: extraLeading)

        let rows = DesktopMoveGrabPlanner.titleBarRows(for: frame, buttonFrame: button)
        for (rowIndex, rowY) in rows.enumerated() {
            raw.append(contentsOf: DesktopMoveGrabPlanner.emptyGapMidpoints(in: frame, rowY: rowY, obstacles: obstacles))
            let rowButtonsMaxX: CGFloat? = (rowIndex == 0) ? button?.maxX : nil
            let xs = DesktopMoveGrabPlanner.adaptiveXs(in: frame, buttonsMaxX: rowButtonsMaxX)
            raw.append(contentsOf: xs.map { CGPoint(x: $0, y: rowY) })
        }

        // Pre-deduplicate raw points so we issue minimal AX IPCs while keeping every row covered.
        var dedupedRaw: [CGPoint] = []
        for point in raw where frame.contains(point) {
            if excluding.contains(where: { abs($0.x - point.x) < 20 && abs($0.y - point.y) < 20 }) {
                continue
            }
            if dedupedRaw.contains(where: { abs($0.x - point.x) < 18 && abs($0.y - point.y) < 18 }) {
                continue
            }
            dedupedRaw.append(point)
            if dedupedRaw.count >= 24 { break }
        }

        var classified: [(point: CGPoint, tier: GrabHitTier)] = []
        for point in dedupedRaw {
            guard SpaceBarController.windowIsOnTop(pid: pid, at: point, among: windows),
                  let info = classifySpot(at: point, frame: frame, buttonFrame: button, pid: pid, hitTestRoot: hitTestRoot),
                  info.tier != .control else { continue }
            classified.append((point, info.tier))
        }

        // Let tier ordering decide precedence (native non-web `.container` drag regions always beat
        // `.webContent` elements inside `AXWebArea`), while preserving `leading` first within its tier.
        return DesktopMoveGrabPlanner.prioritizeCandidates(classified, excluding: excluding, limit: limit)
    }

    /// The spots to probe after `failed`: none close to it or to one another, at most `limit`.
    nonisolated static func fallbackOrder(after failed: CGPoint, candidates: [CGPoint], limit: Int) -> [CGPoint] {
        Array(probeOrder(first: failed, then: candidates).dropFirst().prefix(limit))
    }

    /// The spots to probe when the first one is itself a guess: it stays first, and guessed
    /// spots too close to it or to each other are left out, as they are the same part of the bar.
    nonisolated static func probeOrder(first: CGPoint, then guesses: [CGPoint]) -> [CGPoint] {
        var result = [first]
        for point in guesses where !result.contains(where: { abs($0.x - point.x) < 24 && abs($0.y - point.y) < 24 }) {
            result.append(point)
        }
        return result
    }

    /// Real app windows on screen, front to back, with their owner and frame (top-left origin).
    /// Excludes system overlay layers (such as Dock's full-screen layer-20 window and Window Server)
    /// and Rapto's own windows (the active-window border is click-through, and clickable Rapto
    /// windows such as the group indicator are still caught by AX hit-testing `hitPID == pid`).
    private nonisolated static func windowsFrontToBack() -> [(pid: pid_t, frame: CGRect)] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return list.compactMap { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"], let width = bounds["Width"], let height = bounds["Height"] else { return nil }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            guard DesktopMoveGrabPlanner.isBlockingWindow(
                layer: layer, owner: owner, alpha: alpha, pid: pid, ownPID: ownPID
            ) else { return nil }
            return (pid, CGRect(x: x, y: y, width: width, height: height))
        }
    }

    /// Whether the frontmost window at `point` belongs to the app: a press on a spot covered
    /// by something else, such as Rapto's own group indicator, would land on that instead.
    nonisolated static func windowIsOnTop(pid: pid_t, at point: CGPoint, among windows: [(pid: pid_t, frame: CGRect)]) -> Bool {
        windows.first { $0.frame.contains(point) }?.pid == pid
    }

    /// Where along a title bar to look for a spot that drags the window, in the order to try.
    nonisolated static func guessedGrabXs(buttonsMaxX: CGFloat, frameMinX: CGFloat, frameMaxX: CGFloat) -> [CGFloat] {
        let midX = (frameMinX + frameMaxX) / 2
        let candidates = [
            midX, buttonsMaxX + 120, buttonsMaxX + 200, frameMaxX - 150, frameMaxX - 60,
            buttonsMaxX + 280, midX - 220, midX + 220, buttonsMaxX + 60, frameMaxX - 260
        ]
        var result: [CGFloat] = []
        for x in candidates where x > buttonsMaxX + 4 && x < frameMaxX - 4 {
            // Spots closer than this are most likely the same part of the title bar
            if !result.contains(where: { abs($0 - x) < 24 }) {
                result.append(x)
            }
        }
        return result
    }

    nonisolated enum GuessKind { case page, other, control }

    nonisolated static func guessKind(forRole role: String) -> GuessKind {
        if role == "AXWebArea" { return .page }
        return DesktopMoveGrabPlanner.controlRoles.contains(role) ? .control : .other
    }

    /// Performs one Accessibility hit test and classifies its full ancestor chain up to `AXWindow`.
    private func classifySpot(
        at point: CGPoint, frame: CGRect, buttonFrame: CGRect?, pid: pid_t, hitTestRoot: AXUIElement
    ) -> (tier: GrabHitTier, inToolbar: Bool)? {
        guard frame.contains(point) else { return nil }
        var hit: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(hitTestRoot, Float(point.x), Float(point.y), &hit)
        guard status == .success, let hit else {
            logger.notice("Move: nothing at \(String(describing: point), privacy: .public) (\(status.rawValue))")
            return nil
        }
        var hitPID: pid_t = 0
        AXUIElementGetPid(hit, &hitPID)
        guard hitPID == pid else { return nil }
        let chain = hitChain(of: hit)
        let tier = DesktopMoveGrabPlanner.classifyHitNodes(
            chain, windowFrame: frame, buttonFrame: buttonFrame, hitPoint: point
        )
        let summary = chain.prefix(5).map(\.role).joined(separator: " < ")
        logger.notice("Move: at \(String(describing: point), privacy: .public) pid \(hitPID) tier \(String(describing: tier), privacy: .public) roles \(summary, privacy: .public)")
        let inToolbar = chain.contains { $0.role == kAXToolbarRole }
        return (tier, inToolbar)
    }

    private func hitChain(of element: AXUIElement) -> [DesktopMoveAXNode] {
        Self.staticHitChain(of: element)
    }

    private nonisolated static func staticHitChain(of element: AXUIElement) -> [DesktopMoveAXNode] {
        var raw: [(element: AXUIElement, role: String, subrole: String?)] = []
        var webAreaIndex: Int?
        var current: AXUIElement? = element
        for idx in 0..<16 {
            guard let node = current else { break }
            let role = staticStringAttribute(kAXRoleAttribute, of: node) ?? "?"
            let subrole = staticStringAttribute(kAXSubroleAttribute, of: node)
            raw.append((node, role, subrole))
            if role == "AXWebArea" && webAreaIndex == nil {
                webAreaIndex = idx
            }
            if role == kAXWindowRole { break }
            current = staticElementAttribute(kAXParentAttribute, of: node)
        }
        // Only query `AXDOMClassList` on nodes inside `AXWebArea` and `frame` on `AXTextArea`
        // outside `AXWebArea`, so native AppKit and standard Electron hits pay zero extra IPC.
        return raw.enumerated().map { idx, entry in
            let domClasses: [String]
            if let webAreaIndex, idx < webAreaIndex {
                domClasses = staticStringArrayAttribute("AXDOMClassList", of: entry.element) ?? []
            } else {
                domClasses = []
            }
            let nodeFrame: CGRect? = (entry.role == "AXTextArea" && webAreaIndex == nil)
                ? axRect(of: entry.element)
                : nil
            return DesktopMoveAXNode(
                role: entry.role, subrole: entry.subrole, domClasses: domClasses, frame: nodeFrame
            )
        }
    }

    private func stringArrayAttribute(_ attribute: String, of element: AXUIElement) -> [String]? {
        Self.staticStringArrayAttribute(attribute, of: element)
    }

    private nonisolated static func staticStringArrayAttribute(_ attribute: String, of element: AXUIElement) -> [String]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? [String]
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        Self.axRect(of: element)
    }

    private func buttonFrame(_ attribute: String, of window: AXUIElement) -> CGRect? {
        Self.staticButtonFrame(attribute, of: window)
    }

    private nonisolated static func staticButtonFrame(_ attribute: String, of window: AXUIElement) -> CGRect? {
        guard let button = staticElementAttribute(attribute, of: window),
              let frame = axRect(of: button), frame.width > 0 else { return nil }
        return frame
    }

    private func elementAttribute(_ attribute: String, of element: AXUIElement) -> AXUIElement? {
        Self.staticElementAttribute(attribute, of: element)
    }

    private nonisolated static func staticElementAttribute(_ attribute: String, of element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func stringAttribute(_ attribute: String, of element: AXUIElement) -> String? {
        Self.staticStringAttribute(attribute, of: element)
    }

    private nonisolated static func staticStringAttribute(_ attribute: String, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private func clearPendingAction(notify outcome: SpaceBarNavigationOutcome?) {
        let previous = pendingAction
        pendingAction = nil
        actionToken += 1
        if let previous, let startedGen = previous.switchGeneration {
            navigationTracker.disarmSwitch(generation: startedGen, handle: previous.handle)
        }
        if let outcome {
            previous?.onAbort?(outcome)
        }
    }

    private func whenOnScreen(
        _ spaceID: UInt64,
        displayID: String,
        fastSettle: Bool = false,
        handle: SpaceBarNavigationHandle? = nil,
        onAbort: ((SpaceBarNavigationOutcome) -> Void)? = nil,
        run: @escaping () -> Bool
    ) {
        askForSwitchPermissionIfNeeded()
        clearPendingAction(notify: .cancelled)
        actionToken += 1
        let token = actionToken
        let settleDelay: TimeInterval = fastSettle ? 0.12 : 0.4
        let displayID = desktopOwner(for: displayID)
        let alreadyCurrent = spaceIsCurrent(spaceID, on: displayID)
        // The bar may have been hidden since the last visit to this desktop.
        // Settle against the current switch, not the timestamp of that earlier visit.
        if !alreadyCurrent { spaceBecameCurrent[displayID] = nil }
        let startedSwitchGeneration = alreadyCurrent
            ? nil
            : startSwitch(spaceID: spaceID, displayID: displayID, handle: handle)
        pendingAction = (spaceID, displayID, token, handle, startedSwitchGeneration, false, settleDelay, run, onAbort)
        // Under Window Flow's curtain, poll frequently so the instant DockSpaceSwipe raises the
        // target window behind the curtain instead of 600 ms later in plain view.
        if fastSettle {
            for delay in stride(from: 0.025, through: 0.9, by: 0.025) {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.tryPendingAction(token: token)
                }
            }
            for delay in stride(from: 1.2, through: 4.8, by: 0.4) {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.tryPendingAction(token: token)
                }
            }
        } else {
            // The desktop id changes before the animation finishes. Act only on a
            // later attempt, once that desktop has stayed current.
            // A dropped swipe is sent again after a second, so keep trying for a while.
            for delay in stride(from: 0.2, through: 4.8, by: 0.4) {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.tryPendingAction(token: token)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            if self?.pendingAction?.token == token {
                self?.clearPendingAction(notify: .failed(reason: "desktop switch timed out"))
            }
        }
    }

    // MARK: - Right-click menu

    func updateSegmentFrames(_ frames: [UInt64: CGRect], for displayID: String) {
        segmentFrames[displayID] = frames
    }

    func updateGlyphFrames(_ frames: [SpaceBarGlyphKey: CGRect], for displayID: String) {
        glyphFrames[displayID] = frames
    }

    nonisolated static func hitGlyphPID(
        at point: CGPoint,
        in spaceID: UInt64,
        glyphFrames: [SpaceBarGlyphKey: CGRect]
    ) -> pid_t? {
        glyphFrames.first { key, frame in
            key.spaceID == spaceID && frame.insetBy(dx: -1, dy: -2).contains(point)
        }?.key.pid
    }

    /// Margins outside the Desktops Bar segments that still accept a dragged app icon.
    /// Small overshoots past "+" or slightly below the menu bar still work, while dragging down
    /// into app windows or far to the side cancels the move instead of snapping to the nearest edge.
    nonisolated static let glyphDragHorizontalTolerance: CGFloat = 24
    nonisolated static let glyphDragVerticalTolerance: CGFloat = 44

    /// The desktop segment nearest to this x position in the pill (used for right-clicks inside the bar).
    func spaceID(atX x: CGFloat, displayID: String) -> UInt64? {
        segmentFrames[displayID]?.min { distance(x, to: $0.value) < distance(x, to: $1.value) }?.key
    }

    /// Resolves the drop target for an icon drag only while the pointer stays within the bar bounds
    /// (plus a small edge tolerance), so pulling away cancels instead of hitting an edge segment.
    nonisolated static func dropTargetSpaceID(
        at point: CGPoint,
        segmentFrames: [UInt64: CGRect]
    ) -> UInt64? {
        let validFrames = segmentFrames.filter { !$0.value.isNull && !$0.value.isEmpty }
        guard let firstFrame = validFrames.values.first else { return nil }
        let bounds = validFrames.values.dropFirst().reduce(firstFrame) { $0.union($1) }
        guard point.x >= bounds.minX - glyphDragHorizontalTolerance,
              point.x <= bounds.maxX + glyphDragHorizontalTolerance,
              point.y >= bounds.minY - glyphDragVerticalTolerance,
              point.y <= bounds.maxY + glyphDragVerticalTolerance else {
            return nil
        }
        return validFrames.min { lhs, rhs in
            let lhsDist = horizontalDistance(point.x, to: lhs.value)
            let rhsDist = horizontalDistance(point.x, to: rhs.value)
            if lhsDist != rhsDist { return lhsDist < rhsDist }
            if lhs.value.minX != rhs.value.minX { return lhs.value.minX < rhs.value.minX }
            return lhs.key < rhs.key
        }?.key
    }

    /// Requires a matching active drag (at least one `onChanged` update on the same icon and space)
    /// so a stuck or delayed gesture ending directly from `.Possible` never moves a window.
    nonisolated static func resolvedGlyphDropTarget(
        activeGlyphID: String?,
        activeSourceSpaceID: UInt64?,
        glyphID: String,
        sourceSpaceID: UInt64,
        location: CGPoint,
        segmentFrames: [UInt64: CGRect],
        fullScreenSpaceIDs: Set<UInt64>,
        isPaused: Bool
    ) -> UInt64? {
        guard !isPaused,
              activeGlyphID == glyphID,
              activeSourceSpaceID == sourceSpaceID else { return nil }
        guard let target = dropTargetSpaceID(at: location, segmentFrames: segmentFrames),
              target != sourceSpaceID, !fullScreenSpaceIDs.contains(target) else { return nil }
        return target
    }

    func dropTargetSpaceID(at point: CGPoint, displayID: String) -> UInt64? {
        Self.dropTargetSpaceID(at: point, segmentFrames: segmentFrames[displayID] ?? [:])
    }

    func resolvedGlyphDropTarget(
        activeGlyphID: String?,
        activeSourceSpaceID: UInt64?,
        glyphID: String,
        sourceSpaceID: UInt64,
        location: CGPoint,
        displayID: String,
        fullScreenSpaceIDs: Set<UInt64>
    ) -> UInt64? {
        Self.resolvedGlyphDropTarget(
            activeGlyphID: activeGlyphID,
            activeSourceSpaceID: activeSourceSpaceID,
            glyphID: glyphID,
            sourceSpaceID: sourceSpaceID,
            location: location,
            segmentFrames: segmentFrames[displayID] ?? [:],
            fullScreenSpaceIDs: fullScreenSpaceIDs,
            isPaused: isPaused
        )
    }

    nonisolated private static func horizontalDistance(_ x: CGFloat, to frame: CGRect) -> CGFloat {
        if x < frame.minX { return frame.minX - x }
        if x > frame.maxX { return x - frame.maxX }
        return 0
    }

    fileprivate func showMenu(for event: NSEvent, in view: NSView, displayID: String) {
        let point = view.convert(event.locationInWindow, from: nil)
        let swiftUIPoint = view.isFlipped ? point : CGPoint(x: point.x, y: view.bounds.height - point.y)
        guard let spaceID = spaceID(atX: point.x, displayID: displayID),
              let space = displays.first(where: { $0.id == displayID })?.spaces.first(where: { $0.id == spaceID }),
              !space.isFullScreen else { return }
        let hitGlyph = Self.hitGlyphPID(
            at: swiftUIPoint,
            in: spaceID,
            glyphFrames: glyphFrames[displayID] ?? [:]
        ).flatMap { pid in
            space.glyphs.first { $0.pid == pid }
        }
        guard let menu = menuBuilder?(space, hitGlyph, displayID) else { return }
        // A hover-only pill would hide while the pointer is over the menu.
        isShowingMenu = true
        NSMenu.popUpContextMenu(menu, with: event, for: view)
        isShowingMenu = false
        handlePointer(NSEvent.mouseLocation)
    }

    private func distance(_ x: CGFloat, to frame: CGRect) -> CGFloat {
        if x < frame.minX { return frame.minX - x }
        if x > frame.maxX { return x - frame.maxX }
        return 0
    }

    @discardableResult
    private func startSwitch(spaceID: UInt64, displayID: String, handle: SpaceBarNavigationHandle? = nil) -> Int {
        let generation = navigationTracker.beginSwitch(handle: handle)
        // The click is still the current mouse event. Posting the swipe on the
        // next turn lets that event finish first.
        DispatchQueue.main.async { [weak self] in
            self?.step(toward: spaceID, on: displayID, generation: generation, remaining: 8)
        }
        return generation
    }

    /// macOS drops the desktop swipe unless this app is allowed to control the computer.
    private func askForSwitchPermissionIfNeeded() {
        guard !WindowAccess.usesScopedPermissions, !Self.isRunningUnderXCTest,
              !AXIsProcessTrusted(), !didAskForSwitchPermission else { return }
        didAskForSwitchPermission = true
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    /// Sends every swipe to the target desktop at once. If some were dropped,
    /// sends the rest once the Dock has settled. Retrying sooner reads a
    /// half-finished switch and overshoots, which on macOS 27 freezes the Dock.
    private func step(
        toward spaceID: UInt64, on displayID: String, generation: Int, remaining: Int, resentDropped: Bool = false
    ) {
        guard !isPaused, generation == navigationTracker.switchGeneration, remaining > 0 else { return }
        guard let layout = desktopLayout(on: displayID),
              let target = layout.ids.firstIndex(of: spaceID) else { return }
        if layout.currentIndex == target {
            return
        }
        let before = layout.currentIndex
        if let switchInitiator {
            switchInitiator(spaceID, displayID)
        } else {
            var location: CGPoint?
            if NSScreen.screensHaveSeparateSpaces {
                guard let screen = screen(forDisplayID: displayID),
                      let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
                else { return }
                let bounds = CGDisplayBounds(number)
                guard !bounds.isEmpty else { return }
                location = CGPoint(x: bounds.midX, y: bounds.midY)
            }
            DockSpaceSwipe.post(towardHigherIndex: target > before, count: abs(target - before), at: location)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, generation == self.navigationTracker.switchGeneration,
                  let latest = self.desktopLayout(on: displayID), latest.ids[latest.currentIndex] != spaceID else { return }
            // If another display switched, repeating this gesture could move it a second time.
            // A reordered desktop list also invalidates the original direction and distance.
            guard latest.otherSpaces == layout.otherSpaces, latest.ids == layout.ids else {
                if self.pendingAction?.switchGeneration == generation {
                    self.clearPendingAction(notify: .failed(reason: "desktop state changed during switch"))
                }
                return
            }
            // Right after Mission Control closes the Dock can drop the whole swipe. Send it
            // once more, never in a loop: a Dock that keeps ignoring swipes must be left alone.
            var resent = resentDropped
            if latest.currentIndex == before {
                guard !resentDropped, self.switchInitiator != nil || !self.isMissionControlOpen else {
                    debugLog("SpaceBar", "Switch to desktop \(spaceID): swipe was dropped again, giving up")
                    return
                }
                debugLog("SpaceBar", "Switch to desktop \(spaceID): swipe was dropped, sending it again")
                resent = true
            }
            self.step(toward: spaceID, on: displayID, generation: generation, remaining: remaining - 1, resentDropped: resent)
        }
    }

    private func spaceIsCurrent(_ spaceID: UInt64, on displayID: String) -> Bool {
        guard let layout = desktopLayout(on: displayID),
              let index = layout.ids.firstIndex(of: spaceID) else { return false }
        return layout.currentIndex == index
    }

    // MARK: - Workaround:
    // Cause: Activating a window while its desktop is hidden or still animating either does
    //        nothing or moves the window to the visible desktop.
    // Context: The icon and the menu act only once the target desktop has settled on screen.
    private func tryPendingAction(token: Int) {
        guard !isPaused else { return }
        guard var pending = pendingAction, pending.token == token else { return }
        // Do not complete a switch from a stale entry after the primary display changes.
        guard let current = noteCurrentSpaces()[pending.displayID] else { return }
        let onTargetSpace = current == pending.spaceID
        if onTargetSpace {
            if !pending.sawTargetSpace {
                pending.sawTargetSpace = true
                if let startedGen = pending.switchGeneration {
                    // The swipe already reached the target desktop; disarm the 1.0s dropped-swipe retry
                    // so a manual return before settle completes is never yanked back.
                    navigationTracker.disarmSwitch(generation: startedGen, handle: pending.handle)
                    pending.switchGeneration = nil
                }
                pendingAction = pending
            }
        } else if pending.sawTargetSpace {
            clearPendingAction(notify: .cancelled)
            return
        }
        guard onTargetSpace, spaceHasSettled(pending.spaceID, on: pending.displayID, minAge: pending.settleDelay) else { return }
        guard pending.run() else { return }
        if pendingAction?.token == token {
            if let startedGen = pending.switchGeneration {
                navigationTracker.disarmSwitch(generation: startedGen, handle: pending.handle)
            }
            pendingAction = nil
        }
    }

    private func spaceHasSettled(_ spaceID: UInt64, on displayID: String, minAge: TimeInterval = 0.4) -> Bool {
        guard let known = spaceBecameCurrent[displayID], known.id == spaceID else { return false }
        return Date().timeIntervalSince(known.at) >= minAge
    }

    @discardableResult
    func noteCurrentSpaces() -> [String: UInt64] {
        let connection = SpaceBarMainConnectionID()
        guard let rawDisplays = managedDisplays(connection: connection) else { return [:] }
        let now = Date()
        var current: [String: UInt64] = [:]
        for display in rawDisplays {
            guard let displayID = display["Display Identifier"] as? String,
                  let currentID = (display["Current Space"] as? [String: Any]).flatMap({ spaceID(from: $0) }) else { continue }
            current[displayID] = currentID
            if spaceBecameCurrent[displayID]?.id != currentID {
                spaceBecameCurrent[displayID] = (currentID, now)
            }
        }
        return current
    }

    private func window(_ windowID: CGWindowID, isOn spaceID: UInt64) -> Bool {
        spaceIDs(for: windowID, connection: SpaceBarMainConnectionID()).contains(spaceID)
    }

    private func focusViaWindowServer(pid: pid_t, windowID: UInt32) {
        // LaunchServices activation pulls App-Napped Catalyst/background apps awake immediately,
        // then `_SLPSSetFrontProcessWithOptions` raises the specific window above slot neighbors.
        NSRunningApplication(processIdentifier: pid)?.activate()
        var psn = ProcessSerialNumber()
        if let frontProcess, SpaceBarGetProcessForPID(pid, &psn) == 0 {
            let status = frontProcess(&psn, windowID, spaceBarFocusWindowOnly)
            if status != 0 {
                debugLog("SpaceBar", "Focus window \(windowID) failed: \(status)")
            }
        }
    }

    private func performFocus(pid: pid_t, windowID: UInt32) {
        guard WindowAccess.canControl(pid: pid) else { return }
        focusViaWindowServer(pid: pid, windowID: windowID)
        // The window server call above still brings a hung app's window to the front
        guard AppResponsiveness.isResponding(pid) else { return }
        let application = AXUIElementCreateApplication(pid)
        if let axWindow = axWindow(pid: pid, windowID: windowID) {
            AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        }
        guard AppResponsiveness.isResponding(pid) else { return }
        AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    /// Non-banning AX window lookup with a short per-element timeout so an App-Napped app waking up
    /// on another desktop does not stall the move for 1 s or get flagged as hung.
    private func quickAXWindowProbe(
        pid: pid_t, windowID: UInt32, timeout: Float = quickAXTimeout
    ) -> (element: AXUIElement?, outcome: DesktopMoveAXProbeOutcome) {
        guard WindowAccess.canControl(pid: pid), !AppResponsiveness.shared.notRespondingPIDs.contains(pid) else {
            return (nil, .unavailable)
        }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, timeout)
        var windowsRef: CFTypeRef?
        let started = CFAbsoluteTimeGetCurrent()
        let result = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windowsRef)
        let waited = CFAbsoluteTimeGetCurrent() - started
        let matched = (result == .success)
            ? (windowsRef as? [AXUIElement]).flatMap { Self.matchingAXWindow(windowID: windowID, in: $0) }
            : nil
        if result == .success {
            AppResponsiveness.shared.noteResponded(pid)
        }
        let outcome = DesktopMoveGrabPlanner.classifyQuickAXProbe(
            error: result,
            waited: waited,
            timeout: TimeInterval(timeout),
            foundWindow: matched != nil
        )
        return (matched, outcome)
    }

    private func quickAXWindow(pid: pid_t, windowID: UInt32, timeout: Float = quickAXTimeout) -> AXUIElement? {
        quickAXWindowProbe(pid: pid, windowID: windowID, timeout: timeout).element
    }

    private func axWindow(pid: pid_t, windowID: UInt32) -> AXUIElement? {
        guard AppResponsiveness.isResponding(pid) else { return nil }
        let application = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        let result = AppResponsiveness.shared.ask(pid) {
            AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windowsRef)
        }
        guard result == .success, let windows = windowsRef as? [AXUIElement] else { return nil }
        return Self.matchingAXWindow(windowID: windowID, in: windows)
    }

    private nonisolated static func axWindowNumber(_ window: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        if SpaceBarAXGetWindow(window, &id) == .success { return id }
        var idRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, "_AXWindowID" as CFString, &idRef) == .success,
              let number = idRef as? NSNumber else { return nil }
        return number.uint32Value
    }

    private nonisolated static func matchingAXWindow(windowID: UInt32, in windows: [AXUIElement]) -> AXUIElement? {
        windows.first { axWindowNumber($0) == windowID }
    }

    /// Resolves the `SpaceManager` space key (UUID or `"space-<id>"`) for a CGS desktop ID on `displayID`.
    func spaceKey(forDesktopID desktopID: UInt64, on displayID: String) -> String? {
        let connection = SpaceBarMainConnectionID()
        guard let map = readDesktops(connection: connection) else { return nil }
        return map.desktopsByDisplay[desktopOwner(for: displayID)]?.first { $0.id == desktopID }?.key
    }

    func currentDesktopID(on displayID: String) -> UInt64? {
        desktopLayout(on: displayID).map { $0.ids[$0.currentIndex] }
    }

    private struct DesktopLayout: Equatable {
        let currentIndex: Int
        let ids: [UInt64]
        let otherSpaces: [String: UInt64]
    }

    private func desktopLayout(on displayID: String) -> DesktopLayout? {
        let connection = SpaceBarMainConnectionID()
        let displayID = desktopOwner(for: displayID)
        guard let rawDisplays = managedDisplays(connection: connection) else { return nil }
        for display in rawDisplays {
            guard let id = display["Display Identifier"] as? String, id == displayID,
                  let spaces = display["Spaces"] as? [[String: Any]] else { continue }
            let currentID = (display["Current Space"] as? [String: Any]).flatMap { spaceID(from: $0) }
            var ids: [UInt64] = []
            var currentIndex: Int?
            // Swipes go through full screen apps too, so they count here.
            for space in spaces {
                let type = (space["type"] as? NSNumber)?.intValue ?? 0
                guard type == 0 || type == fullScreenSpaceType, let sid = spaceID(from: space) else { continue }
                if sid == currentID { currentIndex = ids.count }
                ids.append(sid)
            }
            guard let currentIndex else { return nil }
            // Read the neighbors from the same snapshot as the target, before posting the swipe.
            var otherSpaces: [String: UInt64] = [:]
            for other in rawDisplays {
                guard let name = other["Display Identifier"] as? String, name != displayID,
                      let current = other["Current Space"] as? [String: Any] else { continue }
                otherSpaces[name] = spaceID(from: current)
            }
            return DesktopLayout(currentIndex: currentIndex, ids: ids, otherSpaces: otherSpaces)
        }
        return nil
    }

    func updateSize(_ size: CGSize, for displayID: String) {
        guard size.width > 1, size.height > 1, let panel = panels[displayID] else { return }
        guard let screen = screen(forDisplayID: displayID) else { return }
        let wasCrowded = crowdedDisplays.contains(displayID)
        let nowCrowded = Self.isCrowdedInMenuBar(
            panelWidth: size.width,
            screenWidth: screen.frame.width,
            wasCrowded: wasCrowded,
            occupancy: measuredMenuBarOccupancy
        )
        if nowCrowded != wasCrowded {
            if nowCrowded {
                crowdedDisplays.insert(displayID)
            } else {
                crowdedDisplays.remove(displayID)
            }
            panel.hasShadow = look(displayID: displayID) == .dark
            panel.invalidateShadow()
            layoutIndicator(for: displayID, on: screen)
            place(panel, on: screen, size: size, displayID: displayID)
            applyPresentation(to: panel, displayID: displayID, on: screen)
            updatePointerTracking(needed: needsPointerTracking())
            if nowCrowded, presentation == .automatic, !hasNotch(screen), !fullscreenDisplays.contains(displayID) {
                flash(displayID: displayID)
            }
        } else {
            place(panel, on: screen, size: size, displayID: displayID)
        }
    }

    func updateIndicatorSize(_ size: CGSize, for displayID: String) {
        guard size.width > 1, size.height > 1 else { return }
        indicatorSizes[displayID] = size
        guard let screen = screensByDisplay[displayID] ?? screen(forDisplayID: displayID) else { return }
        layoutIndicator(for: displayID, on: screen)
        if let panel = panels[displayID] {
            place(panel, on: screen, size: panel.frame.size, displayID: displayID)
        }
    }

    func revealFromIndicator(_ displayID: String) {
        guard let screen = screensByDisplay[displayID] ?? screen(forDisplayID: displayID),
              isHoverOnly(screen, displayID: displayID) else { return }
        reveal(displayID)
    }

    // MARK: - Refresh

    private func observe() {
        let workspace = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification
        ]
        for name in names {
            let observer = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let controller = self else { return }
                let terminatedPID: pid_t? = (name == NSWorkspace.didTerminateApplicationNotification)
                    ? (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                    : nil
                Task { @MainActor in
                    controller.hiddenByPID.removeAll()
                    controller.refresh()
                    switch name {
                    case NSWorkspace.didLaunchApplicationNotification:
                        controller.scheduleMenuBarScan(fullDiscovery: true, delay: 1.5)
                    case NSWorkspace.didTerminateApplicationNotification:
                        if let terminatedPID {
                            controller.knownMenuBarExtraPIDs.remove(terminatedPID)
                        }
                        controller.scheduleMenuBarScan(fullDiscovery: false, delay: 0.3)
                    case NSWorkspace.didActivateApplicationNotification:
                        controller.scheduleMenuBarScan(fullDiscovery: false, delay: 0.15)
                    default:
                        break
                    }
                }
            }
            observers.append(observer)
        }
        let flashObserver = workspace.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let controller = self else { return }
            Task { @MainActor in controller.flashHoverPanels() }
        }
        observers.append(flashObserver)
        let screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let controller = self else { return }
            Task { @MainActor in
                controller.refresh()
                controller.scheduleMenuBarScan(fullDiscovery: true, delay: 0.25)
            }
        }
        observers.append(screenObserver)

        updateTimer()
        updateUserDragLearning(needed: isEnabled)
    }

    // MARK: - Passive Grab-Spot Learning From User Drags

    private nonisolated struct UserDragCandidate: Sendable {
        let windowID: CGWindowID
        let pid: pid_t
        let appKey: String
        let clickPoint: CGPoint
        let initialFrame: CGRect
        var confirmedDrag: Bool = false
    }

    private nonisolated struct VerifiedUserDragSpot: Sendable {
        let point: CGPoint
        let frame: CGRect
        let buttonFrame: CGRect?
    }

    private struct PendingTeachRequest {
        let appName: String
        let expiresAt: Date
    }

    private static let userDragDisallowedModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]

    private func pruneExpiredTeachRequests(now: Date = Date()) {
        pendingTeachRequests = pendingTeachRequests.filter { $0.value.expiresAt > now }
    }

    private func showTeachGrabPromptIfNeeded(
        appKey: String,
        appName: String,
        pid: pid_t,
        displayID: String
    ) {
        guard !appKey.isEmpty else { return }
        let appIsResponding = !AppResponsiveness.shared.notRespondingPIDs.contains(pid)
        guard DesktopMoveGrabPlanner.shouldPromptUserToTeachGrabSpot(
            appIsResponding: appIsResponding,
            hasCachedAnchor: grabMemory.anchor(for: appKey) != nil
        ) else { return }

        let now = Date()
        pruneExpiredTeachRequests(now: now)
        pendingTeachRequests[appKey] = PendingTeachRequest(
            appName: appName,
            expiresAt: now.addingTimeInterval(DesktopMoveGrabPlanner.teachPromptWindow)
        )
        updateUserDragLearning(needed: isEnabled || !pendingTeachRequests.isEmpty)

        guard let targetScreen = screen(forDisplayID: displayID) ?? NSScreen.main else { return }
        let content = HintCardContent(
            icon: "hand.draw",
            title: DesktopMoveGrabPlanner.teachPromptTitle(appName: appName),
            detail: DesktopMoveGrabPlanner.teachPromptDetail
        )
        hint.show(
            content,
            placement: .below(barAnchor(on: targetScreen)),
            on: targetScreen,
            look: lookForHint(on: targetScreen),
            autoHideAfter: 7
        )
    }

    private func updateUserDragLearning(needed: Bool) {
        let active = !isPaused && needed
        if active, userDragDownMonitor == nil {
            userDragDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                let location = event.cgEvent?.location ?? CGEvent(source: nil)?.location
                let modifiers = event.modifierFlags
                MainActor.assumeIsolated {
                    self?.handleUserDragMouseDown(at: location, modifiers: modifiers)
                }
            }
        } else if !active {
            if let monitor = userDragDownMonitor {
                NSEvent.removeMonitor(monitor)
                userDragDownMonitor = nil
            }
            stopUserDragActiveTracking()
            pendingTeachRequests.removeAll()
        }
    }

    private func stopUserDragActiveTracking() {
        userDragCandidate = nil
        if let monitor = userDragActiveMonitor {
            NSEvent.removeMonitor(monitor)
            userDragActiveMonitor = nil
        }
    }

    private func handleUserDragMouseDown(at location: CGPoint?, modifiers: NSEvent.ModifierFlags) {
        stopUserDragActiveTracking()
        pruneExpiredTeachRequests()
        let activeMonitoring = isEnabled || !pendingTeachRequests.isEmpty
        guard activeMonitoring else {
            updateUserDragLearning(needed: false)
            return
        }
        guard !Self.isDrivingMouse, let point = location else { return }
        guard modifiers.intersection(Self.userDragDisallowedModifiers).isEmpty else { return }
        guard let window = topWindowForUserDrag(at: point) else { return }
        guard DesktopMoveGrabPlanner.isEligibleUserDragStart(point: point, windowFrame: window.frame) else { return }

        let appKey = appIdentityKey(pid: window.pid, ownerName: window.ownerName)
        guard !appKey.isEmpty, grabMemory.anchor(for: appKey) == nil else { return }
        guard !AppResponsiveness.shared.notRespondingPIDs.contains(window.pid) else { return }
        let answeringTeachPrompt = pendingTeachRequests[appKey] != nil
        if !answeringTeachPrompt,
           grabMemory.isRejected(point, for: appKey, in: window.frame, buttonFrame: nil) {
            return
        }

        userDragCandidate = UserDragCandidate(
            windowID: window.windowID,
            pid: window.pid,
            appKey: appKey,
            clickPoint: point,
            initialFrame: window.frame
        )
        userDragActiveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            let eventType = event.type
            let eventLocation = event.cgEvent?.location ?? CGEvent(source: nil)?.location
            let eventModifiers = event.modifierFlags
            MainActor.assumeIsolated {
                self?.handleUserDragActiveEvent(type: eventType, at: eventLocation, modifiers: eventModifiers)
            }
        }
    }

    private func handleUserDragActiveEvent(
        type: NSEvent.EventType,
        at location: CGPoint?,
        modifiers: NSEvent.ModifierFlags
    ) {
        guard var candidate = userDragCandidate else {
            stopUserDragActiveTracking()
            return
        }
        guard (isEnabled || pendingTeachRequests[candidate.appKey] != nil), !Self.isDrivingMouse,
              modifiers.intersection(Self.userDragDisallowedModifiers).isEmpty else {
            stopUserDragActiveTracking()
            return
        }

        switch type {
        case .leftMouseDragged:
            guard !candidate.confirmedDrag else { return }
            guard let currentPoint = location,
                  let currentFrame = cgWindowFrame(windowID: candidate.windowID) else {
                stopUserDragActiveTracking()
                return
            }
            switch DesktopMoveGrabPlanner.classifyUserDragProgress(
                clickPoint: candidate.clickPoint,
                currentPoint: currentPoint,
                initialFrame: candidate.initialFrame,
                currentFrame: currentFrame
            ) {
            case .pending:
                return
            case .confirmedWindowDrag:
                candidate.confirmedDrag = true
                userDragCandidate = candidate
            case .cancelled:
                stopUserDragActiveTracking()
            }

        case .leftMouseUp:
            stopUserDragActiveTracking()
            if !candidate.confirmedDrag,
               let currentPoint = location,
               let currentFrame = cgWindowFrame(windowID: candidate.windowID),
               DesktopMoveGrabPlanner.classifyUserDragProgress(
                   clickPoint: candidate.clickPoint,
                   currentPoint: currentPoint,
                   initialFrame: candidate.initialFrame,
                   currentFrame: currentFrame
               ) == .confirmedWindowDrag {
                candidate.confirmedDrag = true
            }
            guard candidate.confirmedDrag,
                  grabMemory.anchor(for: candidate.appKey) == nil,
                  !AppResponsiveness.shared.notRespondingPIDs.contains(candidate.pid) else { return }
            verifyAndLearnFromUserDrag(candidate)

        default:
            break
        }
    }

    private func topWindowForUserDrag(
        at point: CGPoint
    ) -> (windowID: CGWindowID, pid: pid_t, ownerName: String, frame: CGRect)? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"], let width = bounds["Width"], let height = bounds["Height"],
                  width > 0, height > 0 else { continue }
            let frame = CGRect(x: x, y: y, width: width, height: height)
            guard frame.contains(point) else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            guard DesktopMoveGrabPlanner.isBlockingWindow(
                layer: layer, owner: owner, alpha: alpha, pid: pid, ownPID: ownPID
            ) else { continue }
            // Stop at the topmost blocking window so we never inspect a window behind a floating panel.
            guard layer == 0 else { return nil }
            return (windowID, pid, owner, frame)
        }
        return nil
    }

    private func verifyAndLearnFromUserDrag(_ candidate: UserDragCandidate) {
        let timeout = Self.quickAXTimeout
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) { [weak self] in
            let verified = Self.verifyUserDragSpotOffMainThread(candidate: candidate, timeout: timeout)
            guard let verified else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pruneExpiredTeachRequests()
                let teachRequest = self.pendingTeachRequests[candidate.appKey]
                guard self.isEnabled || teachRequest != nil else { return }
                if self.grabMemory.rememberIfMissing(
                    point: verified.point,
                    in: verified.frame,
                    buttonFrame: verified.buttonFrame,
                    for: candidate.appKey,
                    allowOverridingRejections: teachRequest != nil
                ) {
                    self.persistGrabMemory()
                    logger.notice("Move: learned grab spot for \(candidate.appKey, privacy: .public) from user window drag")
                    if let teachRequest {
                        self.pendingTeachRequests.removeValue(forKey: candidate.appKey)
                        self.updateUserDragLearning(needed: self.isEnabled || !self.pendingTeachRequests.isEmpty)
                        let center = CGPoint(x: verified.frame.midX, y: verified.frame.midY)
                        let targetScreen = NSScreen.screens.first { self.axRect(of: $0.frame).contains(center) } ?? NSScreen.main
                        if let targetScreen {
                            let content = HintCardContent(
                                icon: "checkmark.circle.fill",
                                title: DesktopMoveGrabPlanner.learnedConfirmationTitle(appName: teachRequest.appName),
                                detail: DesktopMoveGrabPlanner.learnedConfirmationDetail
                            )
                            self.hint.show(
                                content,
                                placement: .below(self.barAnchor(on: targetScreen)),
                                on: targetScreen,
                                look: self.lookForHint(on: targetScreen),
                                autoHideAfter: 3.5
                            )
                        }
                    }
                }
            }
        }
    }

    private nonisolated static func verifyUserDragSpotOffMainThread(
        candidate: UserDragCandidate,
        timeout: Float
    ) -> VerifiedUserDragSpot? {
        guard let finalFrame = cgWindowFrameStatic(windowID: candidate.windowID),
              let verifyPoint = DesktopMoveGrabPlanner.projectGrabPoint(
                  candidate.clickPoint,
                  from: candidate.initialFrame,
                  to: finalFrame
              ) else { return nil }

        let windows = windowsFrontToBack()
        guard windowIsOnTop(pid: candidate.pid, at: verifyPoint, among: windows),
              WindowAccess.canControl(pid: candidate.pid) else { return nil }

        let application = AXUIElementCreateApplication(candidate.pid)
        AXUIElementSetMessagingTimeout(application, timeout)
        var windowsRef: CFTypeRef?
        let windowsStatus = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windowsRef)
        let axWin: AXUIElement? = (windowsStatus == .success)
            ? (windowsRef as? [AXUIElement]).flatMap { matchingAXWindow(windowID: candidate.windowID, in: $0) }
            : nil

        guard let axWin else {
            // Only accept a CG-only anchor when the app genuinely does not expose an AX window
            // (e.g. Wine/X11); if Accessibility merely timed out, skip learning this drag.
            guard windowsStatus != .cannotComplete else { return nil }
            return VerifiedUserDragSpot(point: verifyPoint, frame: finalFrame, buttonFrame: nil)
        }

        AXUIElementSetMessagingTimeout(axWin, timeout)
        let rawButton = staticTitleBarButtonFrame(of: axWin)
        let buttonFrame = rawButton.flatMap { finalFrame.intersects($0) ? $0 : nil }

        var hit: AXUIElement?
        let hitStatus = AXUIElementCopyElementAtPosition(application, Float(verifyPoint.x), Float(verifyPoint.y), &hit)
        if hitStatus == .success, let hit {
            let chain = staticHitChain(of: hit)
            let tier = DesktopMoveGrabPlanner.classifyHitNodes(
                chain, windowFrame: finalFrame, buttonFrame: buttonFrame, hitPoint: verifyPoint
            )
            // Reject interactive controls (e.g. dragging a browser window by its single tab).
            guard tier != .control else { return nil }
            return VerifiedUserDragSpot(point: verifyPoint, frame: finalFrame, buttonFrame: buttonFrame)
        }
        if hitStatus == .notImplemented || hitStatus == .attributeUnsupported {
            return VerifiedUserDragSpot(point: verifyPoint, frame: finalFrame, buttonFrame: buttonFrame)
        }
        return nil
    }

    // MARK: - Pointer Tracking

    // Every pointer move wakes the app while a monitor is installed, which costs CPU
    // all the time the mouse moves. Install it only while a pill has to react to
    // the pointer: hover-only pills, and pills hidden along with the menu bar.
    private func updatePointerTracking(needed: Bool) {
        if needed, globalMouseMonitor == nil {
            let handler: (NSEvent) -> Void = { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let controller = self else { return }
                    controller.revealIfPointerAtTop()
                    controller.handlePointer(NSEvent.mouseLocation)
                }
            }
            let pointerEvents: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: pointerEvents, handler: handler)
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: pointerEvents) { event in
                handler(event)
                return event
            }
        } else if !needed, let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
            if let local = localMouseMonitor {
                NSEvent.removeMonitor(local)
                localMouseMonitor = nil
            }
        }
    }

    // MARK: - Hover

    // MARK: - Workaround:
    // Cause: On a full-screen desktop macOS hides the menu bar, but the screen size
    //        (visibleFrame) doesn't show that, and the bar stayed on top of video.
    // Context: A display's current desktop is full screen if its type in the desktop list is not 0.
    //          The bar then behaves as in "on hover" mode and slides out together with
    //          the menu bar when the pointer is at the top edge.
    /// Measured width occupied by left app menus and right status bar icons in the menu bar.
    nonisolated struct MenuBarOccupancy: Equatable, Sendable {
        let leftWidth: CGFloat
        let rightWidth: CGFloat
    }

    /// Fallback horizontal menu-bar room on both sides combined (used only before the first
    /// Accessibility measurement completes or when Accessibility is unavailable).
    nonisolated static let reservedMenuBarSidesWidth: CGFloat = 880
    /// Minimum breathing room (pt) between the Desktops Bar pill and the nearest menu item or status icon.
    nonisolated static let menuBarEdgeMargin: CGFloat = 12
    /// Hysteresis margin (pt) so style or single-window width changes near the threshold never oscillate.
    nonisolated static let menuBarCrowdingHysteresis: CGFloat = 32

    /// Computes occupied menu-bar spans from raw Accessibility item frames (in top-left CG coordinates)
    /// relative to connected displays' CG frames, ignoring off-screen and spacer items (such as
    /// hidden-icon separators created by menu-bar managers).
    nonisolated static func menuBarOccupancy(
        leftMenuFrames: [CGRect],
        rightExtraFrames: [CGRect],
        screenCGFrames: [CGRect],
        ownRightWidth: CGFloat = 0
    ) -> MenuBarOccupancy? {
        guard !screenCGFrames.isEmpty else { return nil }
        var leftWidth: CGFloat = 0
        var rightWidth = max(0, ownRightWidth)
        var foundRight = ownRightWidth > 0

        for rect in leftMenuFrames {
            guard rect.width > 0, rect.height > 4, rect.height <= 60 else { continue }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            guard let screen = screenCGFrames.first(where: {
                $0.contains(center) && rect.minY >= $0.minY - 4 && rect.minY < $0.minY + 60
            }) else { continue }
            guard rect.width < screen.width * 0.9 else { continue }
            leftWidth = max(leftWidth, rect.maxX - screen.minX)
        }

        for rect in rightExtraFrames {
            guard rect.width > 1, rect.width < 400, rect.height > 4, rect.height <= 60 else { continue }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            guard let screen = screenCGFrames.first(where: {
                $0.contains(center) && rect.minY >= $0.minY - 4 && rect.minY < $0.minY + 60
            }) else { continue }
            // Ignore items pushed off-screen or into the Apple-menu region by menu-bar managers.
            guard rect.minX >= screen.minX + 40, rect.maxX <= screen.maxX + 4 else { continue }
            foundRight = true
            rightWidth = max(rightWidth, screen.maxX - rect.minX)
        }

        guard foundRight || leftWidth > 0 else { return nil }
        return MenuBarOccupancy(leftWidth: leftWidth, rightWidth: rightWidth)
    }

    /// Whether a Desktops Bar of `panelWidth` is too wide to sit comfortably in the center of a
    /// `screenWidth`-wide menu bar without overlapping app menus or status bar icons.
    nonisolated static func isCrowdedInMenuBar(
        panelWidth: CGFloat,
        screenWidth: CGFloat,
        wasCrowded: Bool,
        occupancy: MenuBarOccupancy? = nil
    ) -> Bool {
        guard panelWidth > 1, screenWidth > 0 else { return false }
        let maxInlineWidth: CGFloat
        if let occupancy {
            let leftSafeHalf = screenWidth / 2 - occupancy.leftWidth - menuBarEdgeMargin
            let rightSafeHalf = screenWidth / 2 - occupancy.rightWidth - menuBarEdgeMargin
            maxInlineWidth = max(0, min(leftSafeHalf, rightSafeHalf) * 2)
        } else {
            maxInlineWidth = max(0, min(screenWidth - reservedMenuBarSidesWidth, screenWidth * 0.5))
        }
        if wasCrowded {
            return panelWidth > max(0, maxInlineWidth - menuBarCrowdingHysteresis)
        }
        return panelWidth > maxInlineWidth
    }

    /// Whether the Desktops Bar should auto-hide until hovered on this display.
    nonisolated static func shouldHoverOnly(
        presentation: SpaceBarPresentation,
        hasNotch: Bool,
        isFullscreen: Bool,
        isCrowded: Bool
    ) -> Bool {
        if isFullscreen { return true }
        switch presentation {
        case .always: return false
        case .onHover: return true
        case .automatic: return hasNotch || isCrowded
        }
    }

    /// Whether the Desktops Bar should sit below the menu bar (instead of inside it) so it never
    /// covers app menus or right-side status icons.
    nonisolated static func shouldPlaceBelowMenuBar(
        presentation: SpaceBarPresentation,
        hasNotch: Bool,
        isFullscreen: Bool,
        isCrowded: Bool
    ) -> Bool {
        if hasNotch { return true }
        if isFullscreen { return false }
        switch presentation {
        case .always: return false
        case .onHover: return true
        case .automatic: return isCrowded
        }
    }

    /// Placement result for the compact Auto-Hide badge in (or, if packed edge-to-edge, below) the menu bar.
    nonisolated struct IndicatorPlacement: Equatable, Sendable {
        let frame: CGRect
        let belowMenuBar: Bool
    }

    /// Whether a display should show the compact menu-bar hover badge (non-notched, non-fullscreen,
    /// hover-only displays where there is no physical notch to point at).
    nonisolated static func shouldShowIndicator(
        isHoverOnly: Bool,
        hasNotch: Bool,
        isFullscreen: Bool
    ) -> Bool {
        isHoverOnly && !hasNotch && !isFullscreen
    }

    /// Computes the compact Auto-Hide badge frame inside the menu bar (centered when room exists,
    /// or shifted into the free gap between app menus and right-side status icons), falling back
    /// just below the menu bar only when the menu bar has no free horizontal gap wide enough.
    nonisolated static func indicatorPlacement(
        size: CGSize,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        occupancy: MenuBarOccupancy?
    ) -> IndicatorPlacement {
        let width = (max(size.width, 32) - 0.001).rounded(.up)
        let height = (max(size.height, 18) - 0.001).rounded(.up)
        let menuBar = screenFrame.maxY - visibleFrame.maxY
        let idealX = (screenFrame.midX - width / 2).rounded()

        var x = idealX
        var belowMenuBar = false
        if let occupancy {
            let freeMinX = screenFrame.minX + occupancy.leftWidth + menuBarEdgeMargin
            let freeMaxX = screenFrame.maxX - occupancy.rightWidth - menuBarEdgeMargin
            if freeMaxX - freeMinX >= width {
                x = min(max(idealX, freeMinX.rounded(.up)), (freeMaxX - width).rounded(.down))
            } else {
                belowMenuBar = true
            }
        }

        let y: CGFloat
        if belowMenuBar {
            y = (visibleFrame.maxY - height - 2).rounded()
        } else {
            y = (screenFrame.maxY - menuBar + (menuBar - height) / 2).rounded()
        }
        return IndicatorPlacement(
            frame: CGRect(x: x, y: y, width: width, height: height),
            belowMenuBar: belowMenuBar
        )
    }

    /// Hover trigger for a display with a compact badge: covers the entire measured free stretch
    /// of the menu bar between left app menus and right status icons (with `menuBarEdgeMargin`
    /// clearance on both sides so menus and icons never trigger it). Falls back to a tight band
    /// around the badge when the menu bar is packed edge-to-edge (`belowMenuBar == true`).
    nonisolated static func indicatorHoverZone(
        indicatorFrame: CGRect,
        screenFrame: CGRect,
        menuBarHeight: CGFloat,
        belowMenuBar: Bool,
        occupancy: MenuBarOccupancy? = nil
    ) -> CGRect {
        if belowMenuBar {
            let padX: CGFloat = 8
            let minX = max(screenFrame.minX, indicatorFrame.minX - padX)
            let maxX = min(screenFrame.maxX, indicatorFrame.maxX + padX)
            let minY = indicatorFrame.minY - 4
            return CGRect(x: minX, y: minY, width: maxX - minX, height: screenFrame.maxY + 1 - minY)
        }

        let minX: CGFloat
        let maxX: CGFloat
        if let occupancy {
            let freeMinX = screenFrame.minX + occupancy.leftWidth + menuBarEdgeMargin
            let freeMaxX = screenFrame.maxX - occupancy.rightWidth - menuBarEdgeMargin
            if freeMaxX > freeMinX {
                minX = min(freeMinX, indicatorFrame.minX)
                maxX = max(freeMaxX, indicatorFrame.maxX)
            } else {
                minX = max(screenFrame.minX, indicatorFrame.minX - 8)
                maxX = min(screenFrame.maxX, indicatorFrame.maxX + 8)
            }
        } else {
            let fallbackWidth = min(200, max(120, screenFrame.width * 0.25))
            minX = max(screenFrame.minX, min(indicatorFrame.minX - 8, indicatorFrame.midX - fallbackWidth / 2))
            maxX = min(screenFrame.maxX, max(indicatorFrame.maxX + 8, indicatorFrame.midX + fallbackWidth / 2))
        }
        return CGRect(
            x: minX,
            y: screenFrame.maxY - menuBarHeight,
            width: maxX - minX,
            height: menuBarHeight + 1
        )
    }

    /// Narrow center hover strip in the menu bar so moving the pointer over app menus (left) or
    /// status bar icons (right) never accidentally reveals a wide Desktops Bar.
    nonisolated static func hoverZoneRect(
        screenFrame: CGRect,
        menuBarHeight: CGFloat,
        notchWidth: CGFloat?
    ) -> CGRect {
        let width: CGFloat
        if let notchWidth, notchWidth > 0 {
            width = max(notchWidth, 120)
        } else {
            width = min(200, max(120, screenFrame.width * 0.25))
        }
        // One point taller: at the very top edge the pointer sits on maxY, which a rect does not contain.
        return CGRect(
            x: screenFrame.midX - width / 2,
            y: screenFrame.maxY - menuBarHeight,
            width: width,
            height: menuBarHeight + 1
        )
    }

    private func isHoverOnly(_ screen: NSScreen, displayID: String) -> Bool {
        Self.shouldHoverOnly(
            presentation: presentation,
            hasNotch: hasNotch(screen),
            isFullscreen: fullscreenDisplays.contains(displayID),
            isCrowded: crowdedDisplays.contains(displayID)
        )
    }

    private func placesBelowMenuBar(_ screen: NSScreen, displayID: String) -> Bool {
        Self.shouldPlaceBelowMenuBar(
            presentation: presentation,
            hasNotch: hasNotch(screen),
            isFullscreen: fullscreenDisplays.contains(displayID),
            isCrowded: crowdedDisplays.contains(displayID)
        )
    }

    private func needsPointerTracking() -> Bool {
        for (displayID, screen) in screensByDisplay {
            if menuBarHeight(of: screen) < 8 && !fullscreenDisplays.contains(displayID) {
                return true
            }
            if isHoverOnly(screen, displayID: displayID) {
                return true
            }
        }
        return false
    }

    private func hasNotch(_ screen: NSScreen) -> Bool {
        screen.safeAreaInsets.top > 0
    }

    /// The pointer opens the pill here: the notch, the visible menu-bar badge, or a narrow center strip.
    private func hoverZone(on screen: NSScreen, displayID: String) -> CGRect {
        let menuBar = max(menuBarHeight(of: screen), screen.safeAreaInsets.top, NSStatusBar.system.thickness)
        if !hasNotch(screen),
           let indicator = indicatorPanels[displayID],
           indicator.isVisible {
            return Self.indicatorHoverZone(
                indicatorFrame: indicator.frame,
                screenFrame: screen.frame,
                menuBarHeight: menuBar,
                belowMenuBar: indicatorBelowMenuBar.contains(displayID),
                occupancy: measuredMenuBarOccupancy
            )
        }
        let notchWidth: CGFloat?
        if hasNotch(screen), let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            notchWidth = screen.frame.width - left.width - right.width
        } else {
            notchWidth = nil
        }
        return Self.hoverZoneRect(screenFrame: screen.frame, menuBarHeight: menuBar, notchWidth: notchWidth)
    }

    /// The notch rectangle in AppKit coordinates when `screen` hides its Desktops Bar
    /// until the pointer hovers the notch; nil on non-notched screens or when always shown.
    func notchAnchor(on screen: NSScreen) -> NSRect? {
        guard isEnabled, hasNotch(screen) else { return nil }
        let displayID = displayUUID(for: screen)
        guard !displayID.isEmpty, desktopOwner(for: displayID) == displayID,
              isHoverOnly(screen, displayID: displayID) else { return nil }
        let menuBar = max(menuBarHeight(of: screen), screen.safeAreaInsets.top, NSStatusBar.system.thickness)
        var width: CGFloat = 200
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            width = max(120, screen.frame.width - left.width - right.width)
        }
        return NSRect(x: screen.frame.midX - width / 2, y: screen.frame.maxY - menuBar, width: width, height: menuBar)
    }

    private func handlePointer(_ mouse: NSPoint) {
        for (displayID, panel) in panels {
            guard let screen = screensByDisplay[displayID], isHoverOnly(screen, displayID: displayID) else { continue }
            if pointer(mouse, keeps: panel, on: screen, displayID: displayID) {
                let wasRevealed = revealed.contains(displayID)
                reveal(displayID)
                if !wasRevealed && revealed.contains(displayID) {
                    onUserRevealedHoverBar?()
                    NotificationCenter.default.post(name: .raptoTourDidRevealNotchBar, object: nil)
                }
            } else if revealed.contains(displayID) {
                scheduleHide(displayID)
            }
        }
    }

    private func pointer(_ mouse: NSPoint, keeps panel: NSPanel, on screen: NSScreen, displayID: String) -> Bool {
        if hoverZone(on: screen, displayID: displayID).contains(mouse) { return true }
        // The gap between the notch/menu bar and the pill must not close it.
        return revealed.contains(displayID) && panel.frame.insetBy(dx: -12, dy: -12).contains(mouse)
    }

    /// Presentation action for a Desktops Bar panel during periodic layout refreshes.
    nonisolated enum PanelAlphaAction: Equatable, Sendable {
        case hideImmediately
        case showImmediately
        case preserve
    }

    nonisolated static func panelAlphaAction(
        isHoverOnly: Bool,
        isRevealed: Bool,
        isHiding: Bool
    ) -> PanelAlphaAction {
        if !isHoverOnly { return .showImmediately }
        if isRevealed || isHiding { return .preserve }
        return .hideImmediately
    }

    private func cancelHoverAnimations(for displayID: String? = nil) {
        if let displayID {
            hideWork[displayID]?.cancel()
            hideWork[displayID] = nil
            hidingDisplays.remove(displayID)
            hideAnimationTokens[displayID, default: 0] &+= 1
        } else {
            for work in hideWork.values { work.cancel() }
            hideWork.removeAll()
            for id in hidingDisplays {
                hideAnimationTokens[id, default: 0] &+= 1
            }
            hidingDisplays.removeAll()
        }
    }

    private func reveal(_ displayID: String) {
        cancelHoverAnimations(for: displayID)
        guard !revealed.contains(displayID), let panel = panels[displayID] else { return }
        revealed.insert(displayID)
        updateIndicatorVisibility(for: displayID)
        refresh()
        panel.ignoresMouseEvents = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            panel.animator().alphaValue = 1
        }
    }

    private func scheduleHide(_ displayID: String) {
        guard hideWork[displayID] == nil else { return }
        let flashLeft = flashUntil[displayID].map { $0.timeIntervalSinceNow } ?? 0
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hideWork[displayID] = nil
            guard let panel = self.panels[displayID], let screen = self.screen(forDisplayID: displayID) else { return }
            guard self.isHoverOnly(screen, displayID: displayID) else {
                self.revealed.remove(displayID)
                self.updateIndicatorVisibility(for: displayID)
                return
            }
            let keep = self.isShowingMenu || self.isMovingWindow || self.isAddingDesktop || self.activeGlyphDrag != nil
                || self.pointer(NSEvent.mouseLocation, keeps: panel, on: screen, displayID: displayID)
            if keep {
                self.scheduleHide(displayID)
                return
            }
            self.revealed.remove(displayID)
            self.hidingDisplays.insert(displayID)
            let token = (self.hideAnimationTokens[displayID] ?? 0) &+ 1
            self.hideAnimationTokens[displayID] = token
            panel.ignoresMouseEvents = true
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.18
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.hideAnimationTokens[displayID] == token else { return }
                    self.hidingDisplays.remove(displayID)
                    self.updateIndicatorVisibility(for: displayID)
                }
            })
        }
        hideWork[displayID] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.35, flashLeft), execute: work)
    }

    private func flash(displayID: String) {
        flashUntil[displayID] = Date().addingTimeInterval(1.2)
        reveal(displayID)
        hideWork[displayID]?.cancel()
        hideWork[displayID] = nil
        scheduleHide(displayID)
    }

    /// Show a hover-only pill for a moment after a desktop switch, so the new desktop is visible.
    private func flashHoverPanels() {
        refresh()
        for (displayID, _) in panels {
            guard let screen = screen(forDisplayID: displayID), isHoverOnly(screen, displayID: displayID),
                  !fullscreenDisplays.contains(displayID) else { continue }
            flash(displayID: displayID)
        }
    }

    /// A hover-only pill stays ordered in, but is clear and lets clicks through until revealed.
    private func applyPresentation(to panel: NSPanel, displayID: String, on screen: NSScreen) {
        let hoverOnly = isHoverOnly(screen, displayID: displayID)
        if !hoverOnly {
            cancelHoverAnimations(for: displayID)
            revealed.remove(displayID)
        }
        let isRevealed = revealed.contains(displayID)
        let visible = !hoverOnly || isRevealed
        panel.ignoresMouseEvents = !visible
        switch Self.panelAlphaAction(
            isHoverOnly: hoverOnly,
            isRevealed: isRevealed,
            isHiding: hidingDisplays.contains(displayID)
        ) {
        case .hideImmediately:
            panel.alphaValue = 0
        case .showImmediately:
            panel.alphaValue = 1
        case .preserve:
            break
        }
    }

    private func refresh() {
        guard isEnabled else {
            for panel in panels.values { panel.orderOut(nil) }
            for indicator in indicatorPanels.values { indicator.orderOut(nil) }
            return
        }
        readMenuBarAppearance()
        let snapshot = makeSnapshot()
        detectDesktopOrderChanges(in: snapshot)
        let nextFingerprint = fingerprint(of: snapshot)
        if nextFingerprint != fingerprint {
            fingerprint = nextFingerprint
            displays = snapshot
        }
        noteCurrentSpaces()
        layoutPanels()
        if presentation != .always, Date().timeIntervalSince(lastFullMenuBarDiscovery) > 30 {
            scheduleMenuBarScan(fullDiscovery: true, delay: 0)
        }
    }

    private func detectDesktopOrderChanges(in snapshot: [SpaceBarDisplay]) {
        for display in snapshot {
            let regularIDs = display.spaces.filter { !$0.isFullScreen }.map(\.id)
            let previous = lastRegularSpaceOrderByDisplay[display.id]
            if !regularIDs.isEmpty {
                lastRegularSpaceOrderByDisplay[display.id] = regularIDs
            }
            guard let previous,
                  previous.count >= 2,
                  previous.count == regularIDs.count,
                  previous != regularIDs,
                  Set(previous) == Set(regularIDs) else {
                continue
            }
            onDesktopOrderChanged?(display.id)
        }
    }

    private func applyVisibility() {
        updateTimer()
        updateUserDragLearning(needed: isEnabled)
        if isEnabled {
            refresh()
            if presentation != .always {
                scheduleMenuBarScan(fullDiscovery: knownMenuBarExtraPIDs.isEmpty, delay: 0.1)
            }
        } else {
            endGlyphDrag()
            cancelHoverAnimations()
            menuBarScanWork?.cancel()
            menuBarScanWork = nil
            pendingMenuBarScan = nil
            revealed.removeAll()
            for panel in panels.values {
                panel.orderOut(nil)
            }
            for indicator in indicatorPanels.values {
                indicator.orderOut(nil)
            }
            updatePointerTracking(needed: false)
        }
    }

    // MARK: - Menu Bar Occupancy Probe

    private func scheduleMenuBarScan(fullDiscovery: Bool, delay: TimeInterval) {
        guard started, isEnabled, presentation != .always else { return }
        guard NSScreen.screens.contains(where: { !hasNotch($0) }) else { return }
        if isScanningMenuBar {
            pendingMenuBarScan = (pendingMenuBarScan ?? false) || fullDiscovery
            return
        }
        if delay <= 0 {
            menuBarScanWork?.cancel()
            menuBarScanWork = nil
            runMenuBarScan(fullDiscovery: fullDiscovery)
            return
        }
        let nextFull = fullDiscovery || (pendingMenuBarScan ?? false)
        pendingMenuBarScan = nextFull
        menuBarScanWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.menuBarScanWork = nil
            let full = self.pendingMenuBarScan ?? fullDiscovery
            self.pendingMenuBarScan = nil
            self.runMenuBarScan(fullDiscovery: full)
        }
        menuBarScanWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func runMenuBarScan(fullDiscovery: Bool) {
        guard started, isEnabled, presentation != .always, !isScanningMenuBar else { return }
        guard AXIsProcessTrusted() else { return }
        let screens = NSScreen.screens
        guard screens.contains(where: { !hasNotch($0) }) else { return }

        let screenCGFrames: [CGRect] = screens.compactMap { screen in
            guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
                return nil
            }
            return CGDisplayBounds(displayID)
        }
        guard !screenCGFrames.isEmpty else { return }

        let myPID = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let effectiveFull = fullDiscovery || knownMenuBarExtraPIDs.isEmpty
        let candidatePIDs: [pid_t]
        if effectiveFull {
            candidatePIDs = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy != .prohibited && $0.processIdentifier != myPID }
                .map(\.processIdentifier)
        } else {
            candidatePIDs = knownMenuBarExtraPIDs.filter { $0 != myPID }
        }
        let ownRightWidth = ownStatusItemRightWidth()
        let previousLeftWidth = measuredMenuBarOccupancy?.leftWidth ?? 0

        isScanningMenuBar = true
        menuBarProbeQueue.async { [weak self] in
            let probe = Self.probeMenuBarOccupancy(
                candidatePIDs: candidatePIDs,
                frontPID: frontPID == myPID ? nil : frontPID,
                screenCGFrames: screenCGFrames,
                ownRightWidth: ownRightWidth,
                previousLeftWidth: previousLeftWidth
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isScanningMenuBar = false
                if effectiveFull {
                    self.knownMenuBarExtraPIDs = probe.discoveredExtraPIDs
                    self.lastFullMenuBarDiscovery = Date()
                }
                if let occupancy = probe.occupancy, occupancy != self.measuredMenuBarOccupancy {
                    self.measuredMenuBarOccupancy = occupancy
                    self.reevaluateCrowding()
                    self.layoutIndicatorPanels()
                }
                if let pendingFull = self.pendingMenuBarScan {
                    self.pendingMenuBarScan = nil
                    self.runMenuBarScan(fullDiscovery: pendingFull)
                }
            }
        }
    }

    private func ownStatusItemRightWidth() -> CGFloat {
        var rightWidth: CGFloat = 0
        for window in NSApp.windows {
            guard window.isVisible,
                  window.level == .statusBar,
                  !panels.values.contains(where: { $0 === window }),
                  !indicatorPanels.values.contains(where: { $0 === window }),
                  window.frame.width > 1,
                  window.frame.width < 120,
                  window.frame.height > 4,
                  window.frame.height <= 60,
                  let screen = window.screen ?? NSScreen.screens.first(where: { $0.frame.intersects(window.frame) }) else {
                continue
            }
            guard window.frame.maxY >= screen.frame.maxY - 60,
                  window.frame.minX >= screen.frame.minX + 40 else { continue }
            rightWidth = max(rightWidth, screen.frame.maxX - window.frame.minX)
        }
        return rightWidth
    }

    private func reevaluateCrowding() {
        guard started, isEnabled else { return }
        var changed = false
        for (displayID, panel) in panels {
            guard let screen = screensByDisplay[displayID] ?? screen(forDisplayID: displayID) else { continue }
            let wasCrowded = crowdedDisplays.contains(displayID)
            let nowCrowded = Self.isCrowdedInMenuBar(
                panelWidth: panel.frame.width,
                screenWidth: screen.frame.width,
                wasCrowded: wasCrowded,
                occupancy: measuredMenuBarOccupancy
            )
            guard nowCrowded != wasCrowded else { continue }
            changed = true
            if nowCrowded {
                crowdedDisplays.insert(displayID)
            } else {
                crowdedDisplays.remove(displayID)
            }
            panel.hasShadow = look(displayID: displayID) == .dark
            panel.invalidateShadow()
            layoutIndicator(for: displayID, on: screen)
            place(panel, on: screen, size: panel.frame.size, displayID: displayID)
            applyPresentation(to: panel, displayID: displayID, on: screen)
            if nowCrowded, presentation == .automatic, !hasNotch(screen), !fullscreenDisplays.contains(displayID) {
                flash(displayID: displayID)
            }
        }
        if changed {
            updatePointerTracking(needed: needsPointerTracking())
        }
    }

    private func layoutIndicatorPanels() {
        guard started, isEnabled else { return }
        for (displayID, panel) in panels {
            guard let screen = screensByDisplay[displayID] ?? screen(forDisplayID: displayID) else { continue }
            layoutIndicator(for: displayID, on: screen)
            place(panel, on: screen, size: panel.frame.size, displayID: displayID)
        }
    }

    private nonisolated final class MenuBarProbeAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var rightExtraFrames: [CGRect] = []
        private var discoveredExtraPIDs = Set<pid_t>()

        nonisolated init() {}

        nonisolated func append(pid: pid_t, frames: [CGRect]) {
            lock.lock()
            discoveredExtraPIDs.insert(pid)
            rightExtraFrames.append(contentsOf: frames)
            lock.unlock()
        }

        nonisolated func snapshot() -> (frames: [CGRect], pids: Set<pid_t>) {
            lock.lock()
            let result = (rightExtraFrames, discoveredExtraPIDs)
            lock.unlock()
            return result
        }
    }

    private nonisolated static func axRect(of element: AXUIElement) -> CGRect? {
        var posVal: AnyObject?
        var sizeVal: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let posAX = posVal, let sizeAX = sizeVal,
              CFGetTypeID(posAX) == AXValueGetTypeID(),
              CFGetTypeID(sizeAX) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posAX as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeAX as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }

    private nonisolated static func probeMenuBarOccupancy(
        candidatePIDs: [pid_t],
        frontPID: pid_t?,
        screenCGFrames: [CGRect],
        ownRightWidth: CGFloat,
        previousLeftWidth: CGFloat
    ) -> (occupancy: MenuBarOccupancy?, discoveredExtraPIDs: Set<pid_t>) {
        let accumulator = MenuBarProbeAccumulator()
        if !candidatePIDs.isEmpty {
            DispatchQueue.concurrentPerform(iterations: candidatePIDs.count) { index in
                let pid = candidatePIDs[index]
                guard WindowAccess.canControl(pid: pid) else { return }
                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.05)
                var extrasVal: AnyObject?
                guard AXUIElementCopyAttributeValue(appEl, "AXExtrasMenuBar" as CFString, &extrasVal) == .success,
                      let extrasObj = extrasVal,
                      CFGetTypeID(extrasObj) == AXUIElementGetTypeID() else {
                    return
                }
                let extrasEl = extrasObj as! AXUIElement
                AXUIElementSetMessagingTimeout(extrasEl, 0.05)
                var childrenVal: AnyObject?
                guard AXUIElementCopyAttributeValue(extrasEl, kAXChildrenAttribute as CFString, &childrenVal) == .success,
                      let children = childrenVal as? [AXUIElement], !children.isEmpty else {
                    return
                }
                var frames: [CGRect] = []
                frames.reserveCapacity(children.count)
                for child in children {
                    if let rect = axRect(of: child) {
                        frames.append(rect)
                    }
                }
                if !frames.isEmpty {
                    accumulator.append(pid: pid, frames: frames)
                }
            }
        }

        var leftMenuFrames: [CGRect] = []
        if let frontPID, WindowAccess.canControl(pid: frontPID) {
            let appEl = AXUIElementCreateApplication(frontPID)
            AXUIElementSetMessagingTimeout(appEl, 0.05)
            var barVal: AnyObject?
            if AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &barVal) == .success,
               let barObj = barVal,
               CFGetTypeID(barObj) == AXUIElementGetTypeID() {
                let barEl = barObj as! AXUIElement
                AXUIElementSetMessagingTimeout(barEl, 0.05)
                var childrenVal: AnyObject?
                if AXUIElementCopyAttributeValue(barEl, kAXChildrenAttribute as CFString, &childrenVal) == .success,
                   let children = childrenVal as? [AXUIElement] {
                    leftMenuFrames.reserveCapacity(children.count)
                    for child in children {
                        if let rect = axRect(of: child) {
                            leftMenuFrames.append(rect)
                        }
                    }
                }
            }
        }

        let collected = accumulator.snapshot()
        var occupancy = menuBarOccupancy(
            leftMenuFrames: leftMenuFrames,
            rightExtraFrames: collected.frames,
            screenCGFrames: screenCGFrames,
            ownRightWidth: ownRightWidth
        )
        // If frontmost app is Rapto itself or briefly did not respond, preserve the previous left width.
        if leftMenuFrames.isEmpty, previousLeftWidth > 0, let measured = occupancy {
            occupancy = MenuBarOccupancy(leftWidth: previousLeftWidth, rightWidth: measured.rightWidth)
        }
        return (occupancy, collected.pids)
    }

    private func updateTimer() {
        if isEnabled, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                guard let controller = self else { return }
                Task { @MainActor in controller.refresh() }
            }
        } else if !isEnabled {
            timer?.invalidate()
            timer = nil
        }
    }

    private func revealIfPointerAtTop() {
        let now = Date()
        guard now.timeIntervalSince(lastPointerCheck) > 0.25 else { return }
        guard panels.values.contains(where: { !$0.isVisible }) else { return }
        let mouse = NSEvent.mouseLocation
        let nearTop = NSScreen.screens.contains { screen in
            mouse.x >= screen.frame.minX && mouse.x <= screen.frame.maxX && screen.frame.maxY - mouse.y < 8
        }
        guard nearTop else { return }
        lastPointerCheck = now
        refresh()
    }

    // MARK: - Snapshot

    private let fullScreenSpaceType = 4

    private struct Desktop {
        let id: UInt64
        let key: String
        let number: Int
        let isCurrent: Bool
        /// Set for a full screen app's space: the app it belongs to.
        let fullScreenPID: pid_t?

        var isFullScreen: Bool { fullScreenPID != nil }
    }

    private struct DesktopMap {
        var desktopsByDisplay: [String: [Desktop]] = [:]
        var knownIDs = Set<UInt64>()
        var currentIDs = Set<UInt64>()
        var displayBySpace: [UInt64: String] = [:]
    }

    /// Keeps each desktop's existing app icons in their slots and appends newly opened apps
    /// at the end, so focusing another window does not shuffle icons or redraw the bar.
    nonisolated static func stableAppOrder(previous: [pid_t], current: [pid_t]) -> [pid_t] {
        let active = Set(current)
        var result: [pid_t] = []
        result.reserveCapacity(current.count)
        var seen = Set<pid_t>()
        for pid in previous where active.contains(pid) && seen.insert(pid).inserted {
            result.append(pid)
        }
        for pid in current where seen.insert(pid).inserted {
            result.append(pid)
        }
        return result
    }

    private func makeSnapshot(rememberOrder: Bool = true) -> [SpaceBarDisplay] {
        let connection = SpaceBarMainConnectionID()
        guard let map = readDesktops(connection: connection) else { return [] }

        var windowsBySpace: [UInt64: [pid_t: [SpaceBarWindowRef]]] = [:]
        var appOrder: [UInt64: [pid_t]] = [:]

        for (window, ids) in placedWindows(in: map, connection: connection) {
            for spaceID in ids {
                var order = appOrder[spaceID] ?? []
                if !order.contains(window.pid) {
                    order.append(window.pid)
                }
                appOrder[spaceID] = order

                var grouped = windowsBySpace[spaceID] ?? [:]
                var windows = grouped[window.pid] ?? []
                windows.append(window.ref)
                grouped[window.pid] = windows
                windowsBySpace[spaceID] = grouped
            }
        }

        var nextGlyphOrder: [UInt64: [pid_t]] = [:]
        let result = map.desktopsByDisplay.map { displayID, desktops in
            let spaces = desktops.map { desktop -> SpaceBarSpace in
                var currentOrder = appOrder[desktop.id] ?? []
                let grouped = windowsBySpace[desktop.id] ?? [:]
                if let pid = desktop.fullScreenPID, currentOrder.isEmpty {
                    currentOrder = [pid]
                }
                let order = Self.stableAppOrder(
                    previous: glyphOrderBySpace[desktop.id] ?? [],
                    current: currentOrder
                )
                if rememberOrder {
                    nextGlyphOrder[desktop.id] = order
                }
                let glyphs = order.map { pid in
                    let windows = grouped[pid] ?? []
                    let runningApp = NSRunningApplication(processIdentifier: pid)
                    return SpaceBarGlyph(
                        pid: pid,
                        bundleIdentifier: AppBundleLookup.bundleIdentifier(for: runningApp),
                        appName: windows.first?.ownerName ?? runningApp?.localizedName ?? "App",
                        icon: icon(for: pid),
                        windows: windows
                    )
                }
                return SpaceBarSpace(
                    id: desktop.id,
                    key: desktop.key,
                    number: desktop.number,
                    isCurrent: desktop.isCurrent,
                    isFullScreen: desktop.isFullScreen,
                    glyphs: glyphs
                )
            }
            return SpaceBarDisplay(id: displayID, spaces: spaces)
        }
        .sorted { $0.id < $1.id }
        if rememberOrder {
            glyphOrderBySpace = nextGlyphOrder
        }
        return result
    }

    private func readDesktops(connection: SpaceBarConnectionID) -> DesktopMap? {
        guard let rawDisplays = managedDisplays(connection: connection) else {
            return nil
        }
        var map = DesktopMap()

        for display in rawDisplays {
            guard let displayID = display["Display Identifier"] as? String, !displayID.isEmpty,
                  let spaces = display["Spaces"] as? [[String: Any]] else { continue }
            let current = display["Current Space"] as? [String: Any]
            let currentID = current.flatMap { spaceID(from: $0) }
            if let currentID { map.currentIDs.insert(currentID) }
            if ((current?["type"] as? NSNumber)?.intValue ?? 0) != 0 {
                fullscreenDisplays.insert(displayID)
            } else {
                fullscreenDisplays.remove(displayID)
            }

            var desktops: [Desktop] = []
            var number = 0
            for space in spaces {
                let type = (space["type"] as? NSNumber)?.intValue ?? 0
                guard type == 0 || type == fullScreenSpaceType, let id = spaceID(from: space) else { continue }
                map.knownIDs.insert(id)
                map.displayBySpace[id] = displayID
                let fullScreenPID = type == fullScreenSpaceType ? (space["pid"] as? NSNumber)?.int32Value ?? 0 : nil
                if fullScreenPID == nil { number += 1 }
                desktops.append(Desktop(
                    id: id,
                    key: SpaceManager.spaceKey(from: space) ?? "space-\(id)",
                    number: fullScreenPID == nil ? number : 0,
                    isCurrent: id == currentID,
                    fullScreenPID: fullScreenPID
                ))
            }
            map.desktopsByDisplay[displayID] = desktops
        }
        return map
    }

    /// Open, visible windows front to back, each with the desktops it is shown on.
    private func placedWindows(in map: DesktopMap, connection: SpaceBarConnectionID) -> [(window: ParsedWindow, spaceIDs: [UInt64])] {
        guard managedDisplaysOverride == nil else { return [] }
        let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if Date().timeIntervalSince(hiddenByPIDResetDate) > hiddenByPIDLifetime {
            hiddenByPID.removeAll()
            hiddenByPIDResetDate = Date()
        }
        var placed: [(window: ParsedWindow, spaceIDs: [UInt64])] = []
        for info in list {
            guard let window = windowRef(from: info, ownPID: ownPID) else { continue }
            let isHidden: Bool
            if let known = hiddenByPID[window.pid] {
                isHidden = known
            } else {
                isHidden = NSRunningApplication(processIdentifier: window.pid)?.isHidden == true
                hiddenByPID[window.pid] = isHidden
            }
            if isHidden { continue }
            guard isOrderedIn(window.windowID) else { continue }
            var ids = spaceIDs(for: window.windowID, connection: connection).filter { map.knownIDs.contains($0) }
            if ids.count > 1 {
                // A window assigned to All Desktops is listed on every desktop but is only seen on the current one
                ids = ids.filter { map.currentIDs.contains($0) }
                if ids.count > 1, let windowDisplay = displayUUID(containing: window.cgFrame) {
                    ids = ids.filter { map.displayBySpace[$0] == windowDisplay }
                }
            }
            guard !ids.isEmpty else { continue }
            placed.append((window, ids))
        }
        return placed
    }

    /// A desktop on this display other than the current one with no open windows,
    /// the nearest one after the current desktop first. Minimized windows and those of
    /// hidden apps don't count: when they come back, Rapto fits them into the desktop's mode.
    func emptyDesktop(on displayID: String) -> (id: UInt64, number: Int)? {
        let connection = SpaceBarMainConnectionID()
        guard let map = readDesktops(connection: connection),
              let desktops = map.desktopsByDisplay[desktopOwner(for: displayID)],
              let current = desktops.firstIndex(where: \.isCurrent) else { return nil }
        let occupied = Set(placedWindows(in: map, connection: connection).flatMap(\.spaceIDs))
        let candidates = desktops[(current + 1)...] + desktops[..<current]
        return candidates.first { !$0.isFullScreen && !occupied.contains($0.id) }.map { ($0.id, $0.number) }
    }

    // MARK: - Window switcher

    /// Every open window on every desktop, most recently used first.
    /// Optional test seam overriding live CGS desktop/window enumeration in `switcherWindows()`.
    var switcherWindowsProvider: (() -> [WindowSwitcherEntry])?

    func switcherWindows() -> [WindowSwitcherEntry] {
        if let switcherWindowsProvider {
            return switcherWindowsProvider()
        }
        let connection = SpaceBarMainConnectionID()
        guard let map = readDesktops(connection: connection) else { return [] }
        let showsDisplay = map.desktopsByDisplay.count > 1
        let mapping = managedDisplaysOverride?.mapping ?? SpaceDisplayMapping.current
        var entries: [WindowSwitcherEntry] = []
        for (window, ids) in placedWindows(in: map, connection: connection) {
            guard let spaceID = ids.first,
                  let owner = map.displayBySpace[spaceID],
                  let desktop = map.desktopsByDisplay[owner]?.first(where: { $0.id == spaceID }) else { continue }
            let displayID = mapping.windowDisplayID(
                desktopOwner: owner, containingWindow: displayUUID(containing: window.cgFrame)
            )
            entries.append(WindowSwitcherEntry(
                window: window.ref,
                appName: NSRunningApplication(processIdentifier: window.pid)?.localizedName ?? window.ref.ownerName,
                spaceID: spaceID,
                displayID: displayID,
                desktopNumber: desktop.number,
                isFullScreen: desktop.isFullScreen,
                isOnCurrentDesktop: desktop.isCurrent,
                displayName: showsDisplay ? screen(forDisplayID: displayID)?.localizedName : nil
            ))
        }
        return entries
    }

    /// Bring one window to the front, switching to its desktop first if that desktop is hidden.
    /// Check the selected app before switching desktops or reporting success to a command.
    func focusWindowResult(
        _ window: SpaceBarWindowRef,
        on spaceID: UInt64,
        displayID: String,
        isOnCurrentDesktop: Bool? = nil,
        fastSettle: Bool = false,
        completion: (() -> Void)? = nil
    ) -> Result<Void, RaptoCommandError> {
        guard !isPaused else {
            return .failure(RaptoCommandError(RaptoCommandExecutor.pausedErrorMessage, exitCode: 1))
        }
        let onCurrent = isOnCurrentDesktop ?? spaceIsCurrent(spaceID, on: displayID)
        if !onCurrent && !isAccessibilityTrusted() {
            askForSwitchPermissionIfNeeded()
            return .failure(RaptoCommandError(WindowAccess.usesScopedPermissions
                ? WindowAccessScope.denied.explanation
                : "Cannot switch desktops to focus \(window.ownerName): Accessibility permission is turned off.", exitCode: 1))
        }
        if let error = windowAccessError(pid: window.pid, displayID: displayID, notify: false) {
            return .failure(error)
        }
        if let focusInitiator {
            focusInitiator(window, spaceID, displayID)
            completion?()
            return .success(())
        }
        focusAccessibleWindow(window, on: spaceID, displayID: displayID, fastSettle: fastSettle, completion: completion)
        return .success(())
    }

    /// Bring one window to the front, switching to its desktop first if that desktop is hidden.
    func focusWindow(
        _ window: SpaceBarWindowRef,
        on spaceID: UInt64,
        displayID: String,
        fastSettle: Bool = false,
        completion: (() -> Void)? = nil
    ) {
        guard !isPaused else { return }
        guard windowAccessError(pid: window.pid, displayID: displayID) == nil else {
            // Window Flow waits for this callback before removing its curtain.
            completion?()
            return
        }
        focusAccessibleWindow(window, on: spaceID, displayID: displayID, fastSettle: fastSettle, completion: completion)
    }

    private func focusAccessibleWindow(
        _ window: SpaceBarWindowRef, on spaceID: UInt64, displayID: String,
        fastSettle: Bool, completion: (() -> Void)?
    ) {
        if spaceIsCurrent(spaceID, on: displayID) {
            clearPendingAction(notify: .cancelled)
            performFocus(pid: window.pid, windowID: window.windowID)
            completion?()
            return
        }
        whenOnScreen(spaceID, displayID: displayID, fastSettle: fastSettle) { [weak self] in
            guard let self, self.window(window.windowID, isOn: spaceID) else { return false }
            self.performFocus(pid: window.pid, windowID: window.windowID)
            completion?()
            return true
        }
    }

    private struct ParsedWindow {
        let ref: SpaceBarWindowRef
        let pid: pid_t
        let windowID: CGWindowID
        let cgFrame: CGRect
    }

    private func windowRef(from info: [String: Any], ownPID: Int32) -> ParsedWindow? {
        let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
        guard layer == 0 else { return nil }
        let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
        guard pid != 0, pid != ownPID else { return nil }
        let owner = info[kCGWindowOwnerName as String] as? String ?? ""
        guard !owner.isEmpty, !ignoredOwners.contains(owner) else { return nil }
        let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
        guard alpha > 0 else { return nil }
        guard let bounds = info[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
        let width = bounds["Width"] ?? 0
        let height = bounds["Height"] ?? 0
        guard width >= 80, height >= 48 else { return nil }
        let windowID = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
        guard windowID != 0 else { return nil }
        let title = info[kCGWindowName as String] as? String ?? ""
        let cgFrame = CGRect(x: bounds["X"] ?? 0, y: bounds["Y"] ?? 0, width: width, height: height)
        let ref = SpaceBarWindowRef(
            windowID: windowID,
            pid: pid,
            title: title.isEmpty ? owner : title,
            ownerName: owner
        )
        return ParsedWindow(ref: ref, pid: pid, windowID: windowID, cgFrame: cgFrame)
    }

    /// Minimized windows are ordered out. Open windows stay ordered in even on another desktop.
    private func isOrderedIn(_ windowID: CGWindowID) -> Bool {
        guard let orderedIn else { return false }
        var ordered: UInt8 = 0
        orderedIn.function(orderedIn.connection, windowID, &ordered)
        return ordered != 0
    }

    private func spaceID(from info: [String: Any]) -> UInt64? {
        (info["id64"] as? NSNumber)?.uint64Value
    }

    func windowSpaceIDs(_ windowID: CGWindowID) -> [UInt64] {
        spaceIDs(for: windowID, connection: SpaceBarMainConnectionID())
    }

    // MARK: - Workaround: Per-space window stacking order
    // Cause: CGWindowListCopyWindowInfo sorts off-screen desktops by global background app activity
    //        rather than the desktop's actual front-to-back window stacking.
    // Context: Window Flow queries SLSCopyWindowsWithOptionsAndTags for the target space so its
    //          pre-composited desktop preview matches the exact top window in every slot.
    func orderedWindowIDs(on spaceID: UInt64) -> [CGWindowID] {
        guard let copySpaceWindows else { return [] }
        var setTags: UInt64 = 0
        var clearTags: UInt64 = 0
        let spaces = [NSNumber(value: spaceID)] as CFArray
        let raw = copySpaceWindows.function(copySpaceWindows.connection, 0, spaces, 0x2, &setTags, &clearTags) as? [NSNumber]
        return raw?.map(\.uint32Value) ?? []
    }

    private func spaceIDs(for windowID: CGWindowID, connection: SpaceBarConnectionID) -> [UInt64] {
        let windows = [NSNumber(value: windowID)] as CFArray
        let spaces = SpaceBarCopySpacesForWindows(connection, spaceBarWindowSelector, windows) as? [NSNumber]
        return spaces?.map(\.uint64Value) ?? []
    }

    // MARK: - Workaround: apps like Arc set their own icon a while after launching
    // Until then macOS hands out a placeholder, so icons of freshly launched apps are read again.
    private func icon(for pid: pid_t) -> NSImage {
        let now = Date()
        if let cached = icons[pid], cached.settled || now.timeIntervalSince(cached.fetchedAt) < 3 {
            return cached.image
        }
        let app = NSRunningApplication(processIdentifier: pid)
        let image = app?.icon
            ?? NSImage(named: NSImage.applicationIconName)
            ?? NSImage(size: NSSize(width: 16, height: 16))
        image.size = NSSize(width: 16, height: 16)
        let settled = app?.launchDate.map { now.timeIntervalSince($0) > 120 } ?? true
        let pixels = smallPixels(of: image)
        if let previous = icons[pid], previous.pixels != pixels {
            iconRevision += 1
        }
        icons[pid] = CachedIcon(image: image, pixels: pixels, fetchedAt: now, settled: settled)
        if icons.count > 300 { icons.removeAll() }
        return image
    }

    private func smallPixels(of image: NSImage) -> Data? {
        var rect = CGRect(x: 0, y: 0, width: 16, height: 16)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)?.dataProvider?.data as Data?
    }

    /// Stable snapshot fingerprint used to skip redundant Desktops Bar redraws.
    /// Includes sorted per-glyph window IDs so z-order focus changes across multiple windows of one
    /// app do not redraw the bar, while a replaced splash window (same PID and count, new window ID)
    /// updates immediately.
    static func snapshotFingerprint(of displays: [SpaceBarDisplay], iconRevision: Int) -> String {
        displays.map { display in
            let spaces = display.spaces.map { space in
                let glyphs = space.glyphs.map { glyph in
                    let windowIDs = glyph.windows.map { String($0.windowID) }.sorted().joined(separator: "+")
                    return "\(glyph.pid)x\(glyph.count):\(windowIDs)"
                }.joined(separator: ",")
                return "\(space.id):\(space.number):\(space.isCurrent ? 1 : 0):\(space.isFullScreen ? 1 : 0):\(glyphs)"
            }.joined(separator: "|")
            return "\(display.id)#\(spaces)"
        }.joined(separator: ";") + "@\(iconRevision)"
    }

    private func fingerprint(of displays: [SpaceBarDisplay]) -> String {
        Self.snapshotFingerprint(of: displays, iconRevision: iconRevision)
    }

    // MARK: - Panels

    private func layoutPanels() {
        guard isEnabled else {
            for panel in panels.values { panel.orderOut(nil) }
            screensByDisplay.removeAll()
            updatePointerTracking(needed: false)
            return
        }

        var seen = Set<String>()
        var needsPointer = false
        for screen in NSScreen.screens {
            let displayID = displayUUID(for: screen)
            guard !displayID.isEmpty, displays.contains(where: { $0.id == displayID }) else { continue }
            seen.insert(displayID)
            screensByDisplay[displayID] = screen
            let panel = panel(for: displayID)
            if menuBarHeight(of: screen) < 8, !fullscreenDisplays.contains(displayID) {
                panel.orderOut(nil)
                hideIndicator(for: displayID)
                needsPointer = true
                continue
            }
            let wasCrowded = crowdedDisplays.contains(displayID)
            let nowCrowded = Self.isCrowdedInMenuBar(
                panelWidth: panel.frame.width,
                screenWidth: screen.frame.width,
                wasCrowded: wasCrowded,
                occupancy: measuredMenuBarOccupancy
            )
            let becameCrowded = nowCrowded && !wasCrowded
            if nowCrowded != wasCrowded {
                if nowCrowded {
                    crowdedDisplays.insert(displayID)
                } else {
                    crowdedDisplays.remove(displayID)
                }
            }
            if isHoverOnly(screen, displayID: displayID) {
                needsPointer = true
            }
            let shouldHaveShadow = look(displayID: displayID) == .dark
            if panel.hasShadow != shouldHaveShadow {
                panel.hasShadow = shouldHaveShadow
                panel.invalidateShadow()
            }
            layoutIndicator(for: displayID, on: screen)
            let wasVisible = panel.isVisible
            place(panel, on: screen, size: panel.frame.size, displayID: displayID)
            applyPresentation(to: panel, displayID: displayID, on: screen)
            if !wasVisible {
                panel.orderFrontRegardless()
            }
            if becameCrowded, presentation == .automatic, !hasNotch(screen), !fullscreenDisplays.contains(displayID) {
                flash(displayID: displayID)
            }
        }

        for displayID in panels.keys where !seen.contains(displayID) {
            cancelHoverAnimations(for: displayID)
            revealed.remove(displayID)
            crowdedDisplays.remove(displayID)
            indicatorBelowMenuBar.remove(displayID)
            flashUntil[displayID] = nil
            hideAnimationTokens[displayID] = nil
            panels[displayID]?.orderOut(nil)
            panels[displayID] = nil
            indicatorPanels[displayID]?.orderOut(nil)
            indicatorPanels[displayID] = nil
            indicatorSizes[displayID] = nil
        }
        for displayID in screensByDisplay.keys where !seen.contains(displayID) {
            screensByDisplay[displayID] = nil
        }
        updatePointerTracking(needed: needsPointer)
    }

    private func indicatorPanel(for displayID: String) -> NSPanel {
        if let panel = indicatorPanels[displayID] { return panel }
        let panel = SpaceBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 38, height: 20),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.animationBehavior = .none
        panel.isMovable = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true

        let host = SpaceBarHostingView(rootView: SpaceBarIndicatorView(displayID: displayID, controller: self))
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        indicatorPanels[displayID] = panel
        return panel
    }

    private func hideIndicator(for displayID: String) {
        indicatorBelowMenuBar.remove(displayID)
        indicatorPanels[displayID]?.orderOut(nil)
    }

    private func updateIndicatorVisibility(for displayID: String) {
        guard let indicator = indicatorPanels[displayID], indicator.isVisible else { return }
        let hideForOverlap = indicatorBelowMenuBar.contains(displayID)
            && (revealed.contains(displayID) || hidingDisplays.contains(displayID))
        indicator.ignoresMouseEvents = hideForOverlap
        indicator.alphaValue = hideForOverlap ? 0 : 1
    }

    private func layoutIndicator(for displayID: String, on screen: NSScreen) {
        let shouldShow = isEnabled
            && menuBarHeight(of: screen) >= 8
            && Self.shouldShowIndicator(
                isHoverOnly: isHoverOnly(screen, displayID: displayID),
                hasNotch: hasNotch(screen),
                isFullscreen: fullscreenDisplays.contains(displayID)
            )
        guard shouldShow else {
            hideIndicator(for: displayID)
            return
        }
        let indicator = indicatorPanel(for: displayID)
        let size = indicatorSizes[displayID] ?? indicator.frame.size
        let placement = Self.indicatorPlacement(
            size: size,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            occupancy: measuredMenuBarOccupancy
        )
        if placement.belowMenuBar {
            indicatorBelowMenuBar.insert(displayID)
        } else {
            indicatorBelowMenuBar.remove(displayID)
        }
        if indicator.hasShadow != placement.belowMenuBar {
            indicator.hasShadow = placement.belowMenuBar
            indicator.invalidateShadow()
        }
        if Self.shouldUpdatePanelFrame(current: indicator.frame, target: placement.frame) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            indicator.setFrame(placement.frame, display: true)
            CATransaction.commit()
        }
        if !indicator.isVisible {
            indicator.orderFrontRegardless()
        }
        updateIndicatorVisibility(for: displayID)
    }

    private func panel(for displayID: String) -> NSPanel {
        if let panel = panels[displayID] { return panel }
        let panel = SpaceBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 160, height: 24),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = look(displayID: displayID) == .dark
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.animationBehavior = .none
        panel.isMovable = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true

        let host = SpaceBarHostingView(rootView: SpaceBarView(displayID: displayID, controller: self))
        host.onRightClick = { [weak self, weak host] event in
            guard let self, let host else { return }
            self.showMenu(for: event, in: host, displayID: displayID)
        }
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        panels[displayID] = panel
        return panel
    }

    /// Computes an integral panel frame centered in the menu bar (or below it when notched,
    /// auto-hidden, or crowded) without `NSRect.integral` expanding width or height by 1 pt on odd bars.
    nonisolated static func panelFrame(
        size: CGSize,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        safeAreaTop: CGFloat,
        belowMenuBar: Bool = false,
        anchorMidX: CGFloat? = nil
    ) -> NSRect {
        // Subtract a tiny epsilon before ceiling so floating-point noise like 413.0001 stays 413.
        let width = (max(size.width, 24) - 0.001).rounded(.up)
        let height = (max(size.height, 22) - 0.001).rounded(.up)
        let centerX = anchorMidX ?? screenFrame.midX
        let rawX = (centerX - width / 2).rounded()
        let x: CGFloat
        if anchorMidX != nil {
            let minX = screenFrame.minX + 8
            let maxX = max(minX, screenFrame.maxX - width - 8)
            x = min(max(rawX, minX), maxX)
        } else {
            x = rawX
        }
        let y: CGFloat
        if safeAreaTop > 0 || belowMenuBar {
            y = (visibleFrame.maxY - height - 2).rounded()
        } else {
            let menuBar = screenFrame.maxY - visibleFrame.maxY
            y = (screenFrame.maxY - menuBar + (menuBar - height) / 2).rounded()
        }
        return NSRect(x: x, y: y, width: width, height: height)
    }

    nonisolated static func shouldUpdatePanelFrame(current: CGRect, target: CGRect) -> Bool {
        let tolerance: CGFloat = 0.5
        return abs(current.minX - target.minX) > tolerance
            || abs(current.minY - target.minY) > tolerance
            || abs(current.width - target.width) > tolerance
            || abs(current.height - target.height) > tolerance
    }

    private func place(_ panel: NSPanel, on screen: NSScreen, size: CGSize, displayID: String) {
        let below = placesBelowMenuBar(screen, displayID: displayID)
        let anchorMidX: CGFloat? = if below, !hasNotch(screen),
                                      let indicator = indicatorPanels[displayID],
                                      indicator.isVisible {
            indicator.frame.midX
        } else {
            nil
        }
        let frame = Self.panelFrame(
            size: size,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            safeAreaTop: screen.safeAreaInsets.top,
            belowMenuBar: below,
            anchorMidX: anchorMidX
        )
        let current = panel.frame
        guard Self.shouldUpdatePanelFrame(current: current, target: frame) else { return }
        let sizeChanged = abs(current.width - frame.width) > 0.5 || abs(current.height - frame.height) > 0.5
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrame(frame, display: true)
        if sizeChanged, panel.hasShadow {
            panel.invalidateShadow()
        }
        CATransaction.commit()
    }

    private func menuBarHeight(of screen: NSScreen) -> CGFloat {
        screen.frame.maxY - screen.visibleFrame.maxY
    }

    private func displayUUID(for screen: NSScreen) -> String {
        ScreenManager.displayUUID(for: screen)
    }

    private func displayUUID(containing cgFrame: CGRect) -> String? {
        let center = CGPoint(x: cgFrame.midX, y: cgFrame.midY)
        return NSScreen.screens.first { axRect(of: $0.frame).contains(center) }.map(displayUUID(for:))
    }

    private func screen(forDisplayID displayID: String) -> NSScreen? {
        if displayID == "Main" { return NSScreen.screens.first }
        return NSScreen.screens.first { displayUUID(for: $0) == displayID }
    }
}

/// A pill that must not become key. Becoming key makes Rapto active and
/// leaves two apps drawing their menus into the menu bar at once.
final class SpaceBarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        let hit = super.accessibilityHitTest(point)
        if let contentView, contentView.accessibilityRole() == .toolbar {
            return SpaceBarAccessibility.resolvedHit(hit, fallback: contentView)
        }
        return hit
    }
}

// MARK: - Workaround: Menu bar managers mistaking AXGroup/AXWindow hits for empty menu bar
// Cause: Menu bar managers (such as Dimble) inspect the Accessibility role under the pointer
//        to decide whether a point in the menu bar is empty space where their own context menu
//        should intercept right-clicks. SwiftUI hosting views and `.accessibilityElement(children: .contain)`
//        containers default to generic `AXGroup`, so right-clicking padding or gaps inside the
//        Desktops Bar could be swallowed before reaching Rapto.
// Context: Exposing the Desktops Bar hosting view as `AXToolbar` and falling back from generic
//          `AXGroup`/`AXWindow` hits to that toolbar preserves leaf element roles (`AXButton`,
//          `AXImage`, `AXStaticText`) for VoiceOver while ensuring every pixel of the bar is
//          identified as an interactive toolbar rather than empty menu bar backdrop.
enum SpaceBarAccessibility {
    @MainActor
    static func resolvedHit(_ hit: Any?, fallback: Any) -> Any {
        guard let hit else { return fallback }
        if let role = (hit as? any NSAccessibilityProtocol)?.accessibilityRole(),
           role != .group, role != .window {
            return hit
        }
        return fallback
    }
}

// MARK: - Workaround: Hiding synthetic cursor travel during desktop moves
// Cause: Moving another app's window across desktops on macOS 15+ requires driving the real
//        mouse cursor over the target window's title bar while that app is frontmost. By default,
//        macOS ignores `CGDisplayHideCursor` from a non-frontmost process, leaving the user
//        watching the pointer jump across the screen and back.
// Context: Setting SkyLight's `SetsCursorInBackground` connection property (loaded dynamically via
//          `dlsym` so a future OS change degrades gracefully to a no-op) lets us hide the real
//          cursor during the drag while pinning a click-through `.cursorWindow`-level decoy panel
//          at the user's original pointer position, so the cursor looks completely stationary.
@MainActor
private final class DesktopMoveCursorMask {
    private static let safetyTimeout: TimeInterval = 15.0
    private static let reassertInterval: TimeInterval = 0.016

    private var state = DesktopMoveCursorMaskState()
    private var panel: SpaceBarPanel?
    private var imageView: NSImageView?
    private var safetyTimer: DispatchWorkItem?
    private var reassertTimer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []

    /// Mirrors `state.isSystemCursorHidden` behind a lock so `deinit` can restore cursor visibility
    /// without touching MainActor-isolated state.
    private nonisolated final class HiddenFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var hidden = false

        func set(_ value: Bool) {
            lock.lock()
            hidden = value
            lock.unlock()
        }

        func takeIfHidden() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard hidden else { return false }
            hidden = false
            return true
        }
    }

    private nonisolated let hiddenFlag = HiddenFlag()

    deinit {
        if hiddenFlag.takeIfHidden() {
            CGDisplayShowCursor(CGMainDisplayID())
        }
    }

    func freeze(atAppKitLocation location: CGPoint) {
        let canHide = enableBackgroundCursorControl()
        guard state.beginFreeze(canHideInBackground: canHide) else { return }

        showDecoy(atAppKitLocation: location)

        let hideError = CGDisplayHideCursor(CGMainDisplayID())
        guard hideError == .success else {
            _ = state.endFreeze()
            panel?.orderOut(nil)
            return
        }
        hiddenFlag.set(true)
        startReassertMonitoring()

        safetyTimer?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            self?.unfreeze()
        }
        safetyTimer = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.safetyTimeout, execute: watchdog)
    }

    func unfreeze() {
        safetyTimer?.cancel()
        safetyTimer = nil
        stopReassertMonitoring()
        if state.endFreeze() {
            hiddenFlag.set(false)
            CGDisplayShowCursor(CGMainDisplayID())
        }
        panel?.orderOut(nil)
    }

    /// Reclaims hidden cursor ownership when WindowServer resets cursor visibility on a Space
    /// transition or frontmost app change ("Taking cursor environment"), using a strictly balanced
    /// show+hide pair so our net hide count stays at 1.
    private func reassertHiddenIfNeeded() {
        guard state.shouldReassertHidden(systemCursorVisible: isSystemCursorVisible()) else { return }
        guard enableBackgroundCursorControl() else { return }
        _ = CGDisplayShowCursor(CGMainDisplayID())
        _ = CGDisplayHideCursor(CGMainDisplayID())
        panel?.orderFrontRegardless()
    }

    private func startReassertMonitoring() {
        stopReassertMonitoring()
        let center = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.didActivateApplicationNotification
        ]
        workspaceObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reassertHiddenIfNeeded()
                }
            }
        }
        let timer = Timer(timeInterval: Self.reassertInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reassertHiddenIfNeeded()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        reassertTimer = timer
    }

    private func stopReassertMonitoring() {
        reassertTimer?.invalidate()
        reassertTimer = nil
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    private static let setConnectionPropertyFn: SpaceBarSetConnectionPropertyFn? = {
        guard let sym = dlsym(spaceBarSkyLight, "CGSSetConnectionProperty") else { return nil }
        return unsafeBitCast(sym, to: SpaceBarSetConnectionPropertyFn.self)
    }()

    private static let cursorIsVisibleFn: SpaceBarCursorIsVisibleFn? = {
        let sym = dlsym(spaceBarSkyLight, "CGCursorIsVisible")
            ?? dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)
                .flatMap { dlsym($0, "CGCursorIsVisible") }
        guard let sym else { return nil }
        return unsafeBitCast(sym, to: SpaceBarCursorIsVisibleFn.self)
    }()

    private func isSystemCursorVisible() -> Bool {
        guard let fn = Self.cursorIsVisibleFn else { return false }
        return fn() != 0
    }

    private func enableBackgroundCursorControl() -> Bool {
        guard let setProperty = Self.setConnectionPropertyFn else { return false }
        let connection = SpaceBarMainConnectionID()
        let status = setProperty(connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
        return status == 0
    }

    private func showDecoy(atAppKitLocation location: CGPoint) {
        let systemCursor = NSCursor.currentSystem.flatMap {
            $0.image.size.width > 0 && $0.image.size.height > 0 ? $0 : nil
        }
        let cursor = systemCursor ?? NSCursor.arrow
        let rawScale = (UserDefaults(suiteName: "com.apple.universalaccess")?
            .object(forKey: "mouseDriverCursorSize") as? NSNumber)?.doubleValue ?? 1.0
        guard let frame = DesktopMoveGrabPlanner.decoyCursorPanelFrame(
            appKitMouseLocation: location,
            imageSize: cursor.image.size,
            hotSpot: cursor.hotSpot,
            scale: CGFloat(rawScale)
        ) else { return }

        let decoy = ensurePanel()
        imageView?.image = cursor.image
        imageView?.frame = NSRect(origin: .zero, size: frame.size)
        decoy.setFrame(frame, display: true)
        decoy.orderFrontRegardless()
    }

    private func ensurePanel() -> SpaceBarPanel {
        if let panel { return panel }
        let decoy = SpaceBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 28, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        decoy.isFloatingPanel = true
        decoy.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.cursorWindow)))
        decoy.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        decoy.isOpaque = false
        decoy.backgroundColor = .clear
        decoy.hasShadow = false
        decoy.ignoresMouseEvents = true
        decoy.hidesOnDeactivate = false
        decoy.becomesKeyOnlyIfNeeded = false
        decoy.animationBehavior = .none
        decoy.isMovable = false

        let view = NSImageView(frame: NSRect(x: 0, y: 0, width: 28, height: 40))
        view.imageScaling = .scaleProportionallyUpOrDown
        view.autoresizingMask = [.width, .height]
        decoy.contentView = view

        panel = decoy
        imageView = view
        return decoy
    }
}

/// SwiftUI has no right-click gesture, so the pill catches it here.
final class SpaceBarHostingView<Content: View>: NSHostingView<Content> {
    var onRightClick: ((NSEvent) -> Void)?

    override func accessibilityRole() -> NSAccessibility.Role? {
        .toolbar
    }

    override func accessibilityLabel() -> String? {
        "Rapto Desktops Bar"
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        SpaceBarAccessibility.resolvedHit(super.accessibilityHitTest(point), fallback: self)
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(event)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            onRightClick?(event)
            return
        }
        super.mouseDown(with: event)
    }
}
