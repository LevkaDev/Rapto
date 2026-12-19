//
//  SpaceManager.swift
//  Rapto
//
//  Service for detecting and monitoring macOS Desktop Spaces.
//

import Foundation
import AppKit
import Combine
import os.log

private let logger = Logger(subsystem: "app.rapto.mac", category: "SpaceManager")

// MARK: - Private CGS API Declarations

private typealias CGSConnectionID = UInt32

@_silgen_name("CGSMainConnectionID")
private func CGSMainConnectionID() -> CGSConnectionID

@_silgen_name("CGSCopyManagedDisplaySpaces")
private func CGSCopyManagedDisplaySpaces(_ connection: CGSConnectionID) -> CFArray?

/// The ID of the active Space (not per display)
@_silgen_name("CGSGetActiveSpace")
private func CGSGetActiveSpace(_ connection: CGSConnectionID) -> UInt64

/// The desktops the given windows are on, as `id64` values
@_silgen_name("CGSCopySpacesForWindows")
private func CGSCopySpacesForWindows(_ connection: CGSConnectionID, _ selector: Int32, _ windows: CFArray) -> CFArray?

/// Selector for `CGSCopySpacesForWindows`: every desktop the window is on
private let allSpacesSelector: Int32 = 7

// With separate Spaces off, macOS reports one desktop list called "Main", even on
// a Mac with one screen. NSScreen.screens.first owns the menu bar. NSScreen.main
// follows the key window and would move the bar whenever focus changed displays.
nonisolated struct SpaceDisplayMapping {
    let displayIDs: [String]
    let screensHaveSeparateSpaces: Bool

    @MainActor static var current: Self {
        Self(
            displayIDs: NSScreen.screens.map(ScreenManager.displayUUID(for:)),
            screensHaveSeparateSpaces: NSScreen.screensHaveSeparateSpaces
        )
    }

    /// Most snapshots already use UUIDs. Avoid looking up screen UUIDs on every window poll.
    @MainActor static func forSnapshot(_ displays: [[String: Any]]) -> Self {
        if NSScreen.screensHaveSeparateSpaces && displays.allSatisfy({
            let id = $0["Display Identifier"] as? String ?? ""
            guard !id.isEmpty, id != "Main", let current = $0["Current Space"] as? [String: Any] else { return false }
            return SpaceManager.spaceKey(from: current) != nil
        }) {
            return Self(displayIDs: [], screensHaveSeparateSpaces: true)
        }
        return .current
    }

    private var primary: String? {
        guard let first = displayIDs.first, !first.isEmpty else { return nil }
        return first
    }

    func normalized(_ displays: [[String: Any]]) -> [[String: Any]] {
        guard let primary else { return displays }
        // Never relabel a real UUID or guess the owner of an incomplete per-display snapshot.
        let anonymousPrimary = displays.count == 1 && (!screensHaveSeparateSpaces || displayIDs.count == 1)
        return displays.compactMap { display in
            let id = display["Display Identifier"] as? String ?? ""
            guard id == "Main" || (id.isEmpty && anonymousPrimary) else { return display }
            if displays.contains(where: { $0["Display Identifier"] as? String == primary }) { return nil }
            var result = display
            result["Display Identifier"] = primary
            return result
        }
    }

    /// Navigation is shared, but window placement and layout storage stay per screen.
    func desktopOwner(for displayID: String) -> String {
        guard let primary, !displayID.isEmpty,
              displayID == "Main" || (!screensHaveSeparateSpaces && displayIDs.contains(displayID)) else {
            return displayID
        }
        return primary
    }

    func windowDisplayID(desktopOwner: String, containingWindow: @autoclosure () -> String?) -> String {
        guard !screensHaveSeparateSpaces, displayIDs.count > 1, let physical = containingWindow(),
              !physical.isEmpty, displayIDs.contains(physical) else { return desktopOwner }
        return physical
    }
}

nonisolated struct DisplaySpaceInfo: Equatable, Sendable {
    let displayID: String
    let spaceIDs: [String]
    let currentSpaceID: String
    let currentSpaceIndex: Int
    var isFullScreen = false
}

nonisolated struct SpaceSnapshot: Equatable, Sendable {
    let displayOrder: [String]
    let displaySpaces: [String: DisplaySpaceInfo]
}

/// Supports multi-monitor setups where each display can have independent Spaces
@MainActor
class SpaceManager: ObservableObject {
    
    // MARK: - Published Properties
    
    /// The current Space ID for the primary display (stable UUID string)
    @Published private(set) var currentSpaceID: String = ""
    
    /// The current Space index on primary display (1-based, for display purposes)
    @Published private(set) var currentSpaceIndex: Int = 1
    
    /// Total number of Spaces on the primary display
    @Published private(set) var totalSpaces: Int = 1
    
    /// All known Space IDs on primary display (in order)
    @Published private(set) var allSpaceIDs: [String] = []
    
    /// Per-display Space info (key: display identifier)
    @Published private(set) var displaySpaces: [String: DisplaySpaceInfo] = [:]
    /// Displays in the order macOS lists them, which is how Mission Control counts desktops
    private var displayOrder: [String] = []
    
    // MARK: - Callbacks
    
    /// Called when the active Space changes (passes primary display's space ID for backward compatibility)
    var onSpaceChanged: ((String) -> Void)?
    
    /// Display ID, destination Space ID and whether this display is returning from full screen.
    var onDisplaySpaceChanged: ((String, String, Bool) -> Void)?

    /// Called when the ordered regular (non-fullscreen) desktop IDs change for a display.
    var onRegularSpacesOrderUpdated: ((String, [String]) -> Void)?

    /// Called after an authoritative desktop snapshot has been applied (whether or not Spaces changed).
    var onAuthoritativeSpaceSync: (() -> Void)?

    /// Optional test hook overriding the live CGS desktop query.
    var snapshotProvider: (() -> SpaceSnapshot?)?

    nonisolated enum SyncResult: Equatable, Sendable {
        case changed
        case unchanged
        case unavailable
    }

    private var workspaceObserver: NSObjectProtocol?
    private var isDeliveringNotifications = false
    private var pendingResyncRequested = false
    
    // MARK: - Initialization
    
    init(startMonitoring: Bool = true) {
        if startMonitoring {
            if let snapshot = readSnapshot() {
                applySnapshot(snapshot, notify: false)
            } else {
                setFallbackSpaceInfo()
            }
            setupSpaceChangeObserver()
            logger.info("SpaceManager initialized - current Space: \(self.currentSpaceID) (index \(self.currentSpaceIndex) of \(self.totalSpaces))")
        } else {
            setFallbackSpaceInfo()
        }
    }
    
    nonisolated deinit {
        // The Space observer is never removed: it holds self weakly, and SpaceManager lives as long as the app
    }
    
    // MARK: - Public Methods
    
    /// Re-reads the active desktops and synchronously notifies listeners if any display switched Spaces.
    @discardableResult
    func refresh() -> Bool {
        syncSpaces()
    }
    
    /// Get display name for a Space (e.g., "Desktop 1") with global numbering
    func displayName(forSpaceID spaceID: String) -> String {
        for (displayID, info) in displaySpaces {
            if info.spaceIDs.contains(spaceID) {
                let globalIdx = globalSpaceIndex(forSpaceID: spaceID, onDisplay: displayID)
                if globalIdx > 0 {
                    return "Desktop \(globalIdx)"
                }
            }
        }
        // Fallback: check primary display with local index
        if let index = allSpaceIDs.firstIndex(of: spaceID) {
            return "Desktop \(index + 1)"
        }
        return "Desktop"
    }
    
    var currentSpaceDisplayName: String {
        return displayName(forSpaceID: currentSpaceID)
    }
    
    func currentSpaceID(forDisplayID displayID: String) -> String? {
        return displaySpaces[displayID]?.currentSpaceID
    }

    /// Returns the authoritative current Space ID for `displayID`.
    /// When `screensHaveSeparateSpaces` is `false`, macOS reports one shared desktop
    /// (typically under `"Main"`) for all screens; when `true`, an exact per-display
    /// match is required so partial snapshots never alias another display's desktop.
    func authoritativeSpaceID(
        forDisplayID displayID: String,
        screensHaveSeparateSpaces: Bool = NSScreen.screensHaveSeparateSpaces
    ) -> String? {
        if let exact = displaySpaces[displayID]?.currentSpaceID {
            return exact
        }
        guard !screensHaveSeparateSpaces else {
            return nil
        }
        if let main = displaySpaces["Main"]?.currentSpaceID {
            return main
        }
        if displaySpaces.count == 1, let shared = displaySpaces.values.first?.currentSpaceID {
            return shared
        }
        return nil
    }
    
    func displayName(forSpaceID spaceID: String, onDisplay displayID: String) -> String {
        // macOS numbers Spaces globally: Display 1 has 1,2,3; Display 2 has 4,5, etc.
        let globalIndex = globalSpaceIndex(forSpaceID: spaceID, onDisplay: displayID)
        if globalIndex > 0 {
            return "Desktop \(globalIndex)"
        }
        return displayName(forSpaceID: spaceID)
    }
    
    /// Calculate global Space index (1-based) across all displays
    /// macOS numbers Spaces globally, so Display 1's spaces are 1,2,3 and Display 2's start at 4
    func globalSpaceIndex(forSpaceID spaceID: String, onDisplay targetDisplayID: String) -> Int {
        // All physical displays on a shared desktop use the same numbering.
        if displayOrder.count == 1, let info = displaySpaces[targetDisplayID] {
            return info.spaceIDs.firstIndex(of: spaceID).map { $0 + 1 } ?? 0
        }
        let sortedDisplayIDs = displayOrder
        
        var globalIndex = 0
        for displayID in sortedDisplayIDs {
            guard let info = displaySpaces[displayID] else { continue }
            
            if displayID == targetDisplayID {
                if let localIndex = info.spaceIDs.firstIndex(of: spaceID) {
                    return globalIndex + localIndex + 1
                }
                return 0 // Space not found on this display
            } else {
                globalIndex += info.spaceIDs.count
            }
        }
        return 0
    }
    
    var allDisplayIDs: [String] {
        return Array(displaySpaces.keys)
    }
    
    // MARK: - Private Methods
    
    private func setupSpaceChangeObserver() {
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                self?.handleSpaceChange()
            }
        }
    }
    
    // MARK: - Workaround: the on-screen window list can hold windows of other desktops
    // Cause: While macOS animates between desktops (and in Mission Control), the windows of every
    //        desktop are on screen at once, and `CGWindowListCopyWindowInfo` lists them all.
    // Context: Rapto took them for windows that had just opened on the current desktop, moved them
    //          into its slots and raised them, which also switched the desktop. Ask macOS which
    //          desktop each window is on and leave out the ones no display shows.
    nonisolated struct HiddenDesktopWindowsResult: Equatable, Sendable {
        let hiddenWindowIDs: Set<CGWindowID>
        /// Display identifiers present in the exact CGS snapshot used to compute `hiddenWindowIDs`
        /// (`nil` when shared Spaces `"Main"` covers all displays or CGS returned no snapshot).
        let snapshotDisplayIDs: Set<String>?
    }

    /// Returns the windows among `windowIDs` on desktops no display currently shows, together with
    /// the exact set of display identifiers reported by that CGS snapshot so callers can detect
    /// displays transiently omitted from a partial snapshot.
    func hiddenDesktopWindows(among windowIDs: Set<CGWindowID>) -> HiddenDesktopWindowsResult {
        guard !windowIDs.isEmpty else {
            return HiddenDesktopWindowsResult(hiddenWindowIDs: [], snapshotDisplayIDs: nil)
        }
        let connection = CGSMainConnectionID()
        guard let raw = Self.managedDisplays(connection: connection) else {
            return HiddenDesktopWindowsResult(hiddenWindowIDs: [], snapshotDisplayIDs: nil)
        }
        let mapping = SpaceDisplayMapping.forSnapshot(raw)
        let (shownSpaces, snapshotDisplayIDs) = Self.visibleDesktops(in: raw, mapping: mapping)
        let hidden = windowIDs.filter { windowID in
            let windows = [NSNumber(value: windowID)] as CFArray
            let spaces = CGSCopySpacesForWindows(connection, allSpacesSelector, windows) as? [NSNumber] ?? []
            return Self.isOnHiddenDesktop(windowSpaces: spaces.map(\.uint64Value), shownSpaces: shownSpaces)
        }
        return HiddenDesktopWindowsResult(hiddenWindowIDs: hidden, snapshotDisplayIDs: snapshotDisplayIDs)
    }

    nonisolated static func visibleDesktops(
        in raw: [[String: Any]], mapping: SpaceDisplayMapping
    ) -> (spaceIDs: Set<UInt64>, displayIDs: Set<String>?) {
        let displays = mapping.normalized(raw)
        var displayIDs = Set<String>()
        var shownSpaces = Set<UInt64>()
        for display in displays {
            guard let current = display["Current Space"] as? [String: Any],
                  let id64 = (current["id64"] as? NSNumber)?.uint64Value else {
                continue
            }
            shownSpaces.insert(id64)
            if let displayID = display["Display Identifier"] as? String {
                displayIDs.insert(displayID)
            }
        }
        let shared = !mapping.screensHaveSeparateSpaces && displays.count == 1 && !shownSpaces.isEmpty
        return (shownSpaces, shared ? nil : displayIDs)
    }

    /// The windows among `windowIDs` that are only on desktops no display shows now.
    func windowsOnHiddenDesktops(among windowIDs: Set<CGWindowID>) -> Set<CGWindowID> {
        hiddenDesktopWindows(among: windowIDs).hiddenWindowIDs
    }

    /// A window with no known desktop counts as shown: leaving out a real new window is worse
    /// than the rare extra one.
    nonisolated static func isOnHiddenDesktop(windowSpaces: [UInt64], shownSpaces: Set<UInt64>) -> Bool {
        guard !windowSpaces.isEmpty, !shownSpaces.isEmpty else { return false }
        return shownSpaces.isDisjoint(with: windowSpaces)
    }

    /// Returns the subset of `windowIDs` that live on desktops other than `displayID`'s current desktop.
    /// Windows with an empty CGS space list (such as minimized windows on macOS) are NOT included so
    /// minimized windows remain preserved in their Manual slots.
    func windowsNotOnCurrentDesktop(among windowIDs: Set<CGWindowID>, displayID: String) -> Set<CGWindowID> {
        guard !windowIDs.isEmpty else { return [] }
        let connection = CGSMainConnectionID()
        guard let displays = Self.managedDisplays(connection: connection) else { return [] }
        let mapping = SpaceDisplayMapping.forSnapshot(displays)
        guard let currentSpaceID64 = Self.currentSpaceID64(
            forDisplayID: displayID,
            in: mapping.normalized(displays),
            screensHaveSeparateSpaces: mapping.screensHaveSeparateSpaces
        ) else {
            return []
        }
        return windowIDs.filter { windowID in
            let windows = [NSNumber(value: windowID)] as CFArray
            let spaces = CGSCopySpacesForWindows(connection, allSpacesSelector, windows) as? [NSNumber] ?? []
            return Self.isOnHiddenDesktop(windowSpaces: spaces.map(\.uint64Value), shownSpaces: [currentSpaceID64])
        }
    }

    nonisolated static func currentSpaceID64(
        forDisplayID displayID: String,
        in rawDisplays: [[String: Any]],
        screensHaveSeparateSpaces: Bool
    ) -> UInt64? {
        func extractID64(_ display: [String: Any]) -> UInt64? {
            let current = display["Current Space"] as? [String: Any]
            return (current?["id64"] as? NSNumber)?.uint64Value
                ?? (current?["ManagedSpaceID"] as? NSNumber)?.uint64Value
        }
        if let match = rawDisplays.first(where: { ($0["Display Identifier"] as? String) == displayID }),
           let id64 = extractID64(match) {
            return id64
        }
        guard !screensHaveSeparateSpaces else { return nil }
        if let main = rawDisplays.first(where: { ($0["Display Identifier"] as? String) == "Main" }),
           let id64 = extractID64(main) {
            return id64
        }
        if rawDisplays.count == 1, let only = rawDisplays.first {
            return extractID64(only)
        }
        return nil
    }

    // MARK: - Workaround: activeSpaceDidChangeNotification can come a second after the new desktop shows
    /// Reads the live desktop of every display through the single transition path.
    /// If one changed, handles it synchronously so late macOS notifications do not duplicate or miss it.
    /// - Returns: true if any display's current desktop changed.
    @discardableResult
    func catchUpWithDesktopChange() -> Bool {
        syncSpaces()
    }

    /// Processes a macOS `activeSpaceDidChangeNotification` through the shared sync path.
    func handleSpaceChange() {
        _ = syncSpaces()
    }

    /// Reads the current snapshot and applies it through the single diff + callback path.
    @discardableResult
    func syncSpaces() -> Bool {
        syncSpacesResult() == .changed
    }

    /// Reads the current snapshot and distinguishes a real transition, no change, and an unreadable Spaces query.
    /// Re-entrant calls made while delivering callbacks are queued and processed strictly in order afterward.
    @discardableResult
    func syncSpacesResult() -> SyncResult {
        if isDeliveringNotifications {
            pendingResyncRequested = true
            return .unchanged
        }
        guard let snapshot = readSnapshot(),
              !snapshot.displayOrder.isEmpty,
              !snapshot.displaySpaces.isEmpty else {
            if displaySpaces.isEmpty {
                setFallbackSpaceInfo()
            }
            return .unavailable
        }
        return applySnapshot(snapshot, notify: true) ? .changed : .unchanged
    }

    /// Applies `snapshot` and optionally notifies listeners synchronously when any display changed Spaces.
    /// State properties are updated before firing callbacks, and nested `refresh()` / `syncSpaces()` calls
    /// are drained sequentially after the current callbacks finish so transitions never arrive out of order.
    @discardableResult
    func applySnapshot(_ snapshot: SpaceSnapshot, notify: Bool) -> Bool {
        guard !snapshot.displayOrder.isEmpty, !snapshot.displaySpaces.isEmpty else {
            if displaySpaces.isEmpty {
                setFallbackSpaceInfo()
            }
            return false
        }

        var anyChange = applySingleSnapshot(snapshot, notify: notify)

        if notify {
            while pendingResyncRequested {
                pendingResyncRequested = false
                guard let nextSnapshot = readSnapshot(),
                      !nextSnapshot.displayOrder.isEmpty,
                      !nextSnapshot.displaySpaces.isEmpty else {
                    break
                }
                if applySingleSnapshot(nextSnapshot, notify: true) {
                    anyChange = true
                }
            }
            onAuthoritativeSpaceSync?()
        }

        return anyChange
    }

    private func applySingleSnapshot(_ snapshot: SpaceSnapshot, notify: Bool) -> Bool {
        let previousSpaceID = currentSpaceID
        let previousDisplaySpaces = displaySpaces

        let newDisplaySpaces = snapshot.displaySpaces
        let newDisplayOrder = snapshot.displayOrder.filter { newDisplaySpaces[$0] != nil }
        guard let primaryDisplayID = newDisplayOrder.first,
              let primaryInfo = newDisplaySpaces[primaryDisplayID] else {
            if displaySpaces.isEmpty {
                setFallbackSpaceInfo()
            }
            return false
        }

        if allSpaceIDs != primaryInfo.spaceIDs { allSpaceIDs = primaryInfo.spaceIDs }
        if totalSpaces != primaryInfo.spaceIDs.count { totalSpaces = primaryInfo.spaceIDs.count }
        if currentSpaceID != primaryInfo.currentSpaceID { currentSpaceID = primaryInfo.currentSpaceID }
        if currentSpaceIndex != primaryInfo.currentSpaceIndex { currentSpaceIndex = primaryInfo.currentSpaceIndex }

        if displayOrder != newDisplayOrder { displayOrder = newDisplayOrder }
        if displaySpaces != newDisplaySpaces { displaySpaces = newDisplaySpaces }

        let primaryChanged = currentSpaceID != previousSpaceID
        // A shared desktop is numbered once, but each physical screen restores its own layout.
        let sharedScreens = newDisplaySpaces.keys.filter { !newDisplayOrder.contains($0) }.sorted()
        let changedDisplays: [(displayID: String, previousSpaceID: String?, newSpaceID: String)] = (newDisplayOrder + sharedScreens).compactMap { displayID in
            guard let info = newDisplaySpaces[displayID] else { return nil }
            let previousID = previousDisplaySpaces[displayID]?.currentSpaceID
            guard previousID != info.currentSpaceID else { return nil }
            return (displayID, previousID, info.currentSpaceID)
        }

        if notify {
            let wasDelivering = isDeliveringNotifications
            isDeliveringNotifications = true
            defer { isDeliveringNotifications = wasDelivering }

            if primaryChanged {
                logger.info("Space changed: \(previousSpaceID) -> \(self.currentSpaceID) (\(self.currentSpaceDisplayName))")
                onSpaceChanged?(currentSpaceID)
            }
            for change in changedDisplays {
                logger.info("Display \(change.displayID) Space changed: \(change.previousSpaceID ?? "none") -> \(change.newSpaceID)")
                let fromFullScreen = previousDisplaySpaces[change.displayID]?.isFullScreen == true
                    && newDisplaySpaces[change.displayID]?.isFullScreen == false
                    && newDisplaySpaces[change.displayID]?.spaceIDs.contains(change.newSpaceID) == true
                onDisplaySpaceChanged?(change.displayID, change.newSpaceID, fromFullScreen)
            }
            for displayID in newDisplayOrder {
                guard let info = newDisplaySpaces[displayID] else { continue }
                if previousDisplaySpaces[displayID]?.spaceIDs != info.spaceIDs {
                    onRegularSpacesOrderUpdated?(displayID, info.spaceIDs)
                }
            }
        }

        logger.debug("Updated Space info: \(newDisplaySpaces.count) displays, primary has \(self.totalSpaces) spaces")
        return primaryChanged || !changedDisplays.isEmpty
    }

    /// Reads the current desktops without applying the result or notifying observers.
    func readSnapshot(allowFallback: Bool = true) -> SpaceSnapshot? {
        if let snapshotProvider {
            return snapshotProvider()
        }
        return readLiveSpaceSnapshot(allowFallback: allowFallback)
    }

    static func managedDisplays(connection: UInt32) -> [[String: Any]]? {
        CGSCopyManagedDisplaySpaces(connection) as? [[String: Any]]
    }

    private func readLiveSpaceSnapshot(allowFallback: Bool) -> SpaceSnapshot? {
        let connection = CGSMainConnectionID()
        debugLog("SpaceManager"," readLiveSpaceSnapshot called, connection=\(connection)")
        
        guard let spacesArray = Self.managedDisplays(connection: connection) else {
            logger.warning("Failed to get managed display spaces")
            debugLog("SpaceManager"," CGSCopyManagedDisplaySpaces returned nil!")
            return nil
        }
        
        debugLog("SpaceManager"," Got \(spacesArray.count) display(s)")
        
        let activeSpaceID = allowFallback ? CGSGetActiveSpace(connection) : 0
        if allowFallback {
            debugLog("SpaceManager"," CGSGetActiveSpace returned: \(activeSpaceID)")
        }

        return Self.parseLiveSpaceSnapshot(
            rawDisplays: spacesArray, activeSpaceID: activeSpaceID, mapping: .forSnapshot(spacesArray),
            allowFallback: allowFallback
        )
    }

    /// Parses the raw `CGSCopyManagedDisplaySpaces` array into a `SpaceSnapshot`.
    /// Only falls back to the global `activeSpaceID` when a single display entry is present,
    /// so a malformed secondary display entry never inherits another display's active Space.
    nonisolated static func parseLiveSpaceSnapshot(
        rawDisplays: [[String: Any]],
        activeSpaceID: UInt64,
        mapping: SpaceDisplayMapping,
        allowFallback: Bool = true
    ) -> SpaceSnapshot {
        // Structure: [{ "Display Identifier": "...", "Spaces": [...], "Current Space": {...} }, ...]
        var newDisplaySpaces: [String: DisplaySpaceInfo] = [:]
        var newDisplayOrder: [String] = []
        // A single CGS entry can also mean that one of two independent displays is missing.
        let allowGlobalActiveFallback = allowFallback && rawDisplays.count == 1 && activeSpaceID != 0
            && (!mapping.screensHaveSeparateSpaces || mapping.displayIDs.count == 1)

        for (displayIndex, displayInfo) in mapping.normalized(rawDisplays).enumerated() {
            guard let spaces = displayInfo["Spaces"] as? [[String: Any]],
                  let currentSpaceInfo = displayInfo["Current Space"] as? [String: Any] else {
                continue
            }

            let displayID = displayInfo["Display Identifier"] as? String ?? "display-\(displayIndex)"

            var displaySpaceIDs: [String] = []
            var fullScreenIDs = Set<String>()
            var canonicalKeyByNumericID: [UInt64: String] = [:]
            for space in spaces {
                // Type 0 = regular desktop, Type 4 = fullscreen app
                let spaceType = space["type"] as? Int ?? 0
                if let spaceID = extractSpaceID(from: space, fallbackID: nil) {
                    if let managedID = (space["ManagedSpaceID"] as? NSNumber)?.uint64Value {
                        canonicalKeyByNumericID[managedID] = spaceID
                    }
                    if let id64 = (space["id64"] as? NSNumber)?.uint64Value {
                        canonicalKeyByNumericID[id64] = spaceID
                    }
                    if spaceType == 0 {
                        displaySpaceIDs.append(spaceID)
                    } else if spaceType == 4 {
                        fullScreenIDs.insert(spaceID)
                    }
                }
            }

            let resolvedCurrentSpaceID: String?
            if let uuid = currentSpaceInfo["uuid"] as? String, !uuid.isEmpty {
                resolvedCurrentSpaceID = uuid
            } else if let numericID = (currentSpaceInfo["ManagedSpaceID"] as? NSNumber)?.uint64Value
                ?? (currentSpaceInfo["id64"] as? NSNumber)?.uint64Value {
                // Current Space can omit the UUID that the bar reads from the full list.
                resolvedCurrentSpaceID = canonicalKeyByNumericID[numericID] ?? "space-\(numericID)"
            } else if allowGlobalActiveFallback {
                resolvedCurrentSpaceID = canonicalKeyByNumericID[activeSpaceID] ?? "space-\(activeSpaceID)"
            } else {
                resolvedCurrentSpaceID = nil
            }
            guard let displayCurrentSpaceID = resolvedCurrentSpaceID else {
                continue
            }

            if displaySpaceIDs.isEmpty && allowFallback {
                displaySpaceIDs = [displayCurrentSpaceID]
            }

            let displayCurrentIndex = displaySpaceIDs.firstIndex(of: displayCurrentSpaceID).map { $0 + 1 } ?? 1

            let info = DisplaySpaceInfo(
                displayID: displayID,
                spaceIDs: displaySpaceIDs,
                currentSpaceID: displayCurrentSpaceID,
                currentSpaceIndex: displayCurrentIndex,
                isFullScreen: currentSpaceInfo["type"] as? Int == 4 || fullScreenIDs.contains(displayCurrentSpaceID)
            )
            newDisplaySpaces[displayID] = info
            newDisplayOrder.append(displayID)
        }

        if !mapping.screensHaveSeparateSpaces, rawDisplays.count == 1, let shared = newDisplaySpaces.values.first {
            for id in mapping.displayIDs where !id.isEmpty && id != shared.displayID {
                newDisplaySpaces[id] = DisplaySpaceInfo(
                    displayID: id, spaceIDs: shared.spaceIDs,
                    currentSpaceID: shared.currentSpaceID, currentSpaceIndex: shared.currentSpaceIndex,
                    isFullScreen: shared.isFullScreen
                )
            }
        }
        return SpaceSnapshot(displayOrder: newDisplayOrder, displaySpaces: newDisplaySpaces)
    }
    
    /// Returns nil only if fallbackID is nil and no ID found in spaceInfo
    private nonisolated static func extractSpaceID(from spaceInfo: [String: Any], fallbackID: UInt64?) -> String? {
        if let key = Self.spaceKey(from: spaceInfo) {
            return key
        } else if let fallback = fallbackID {
            return "space-\(fallback)"
        }
        return nil
    }

    /// The key Rapto stores a desktop's mode and layout under.
    nonisolated static func spaceKey(from spaceInfo: [String: Any]) -> String? {
        // uuid may exist but be empty string for the first Space
        if let uuid = spaceInfo["uuid"] as? String, !uuid.isEmpty {
            return uuid
        } else if let managedID = spaceInfo["ManagedSpaceID"] as? Int {
            return "space-\(managedID)"
        } else if let id64 = spaceInfo["id64"] as? Int {
            return "space-\(id64)"
        }
        return nil
    }
    
    /// Set fallback values when CGS APIs fail
    private func setFallbackSpaceInfo() {
        if currentSpaceID.isEmpty {
            currentSpaceID = "default-space"
            allSpaceIDs = [currentSpaceID]
        }
        currentSpaceIndex = 1
        totalSpaces = 1
    }
}
