import AppKit
import ApplicationServices
import Darwin
import os

struct DesktopMoveEnvironment {
    enum Method: String { case window, process }

    let version: OperatingSystemVersion
    let displayCount: Int
    let separateSpaces: Bool

    @MainActor static var current: Self {
        Self(version: ProcessInfo.processInfo.operatingSystemVersion,
             displayCount: NSScreen.screens.count, separateSpaces: NSScreen.screensHaveSeparateSpaces)
    }

    // Re-evaluate the configuration on every request, including after a hot plug.
    var method: Method {
        guard version.majorVersion == 27, version.minorVersion == 3 else { return .window }
        return displayCount == 1 || (displayCount == 2 && separateSpaces) ? .process : .window
    }
}

/// A process assignment can move windows on both displays. Require two complete,
/// independent desktop lists and keep the physical display identities across the move.
struct DualDesktopLayout: Equatable {
    private struct Display: Equatable {
        let id: String
        let bounds: CGRect
        let current: UInt64
        let order: [UInt64]
        let desktops: Set<UInt64>
    }

    private let owner: Display
    private let other: Display
    var bounds: [CGRect] { [owner.bounds, other.bounds] }

    init?(frames: [(String, CGRect)], raw: [[String: Any]]?, displayID: String,
          source: UInt64, target: UInt64, current: UInt64) {
        guard let raw, raw.count == 2, frames.count == 2, source != target,
              frames[0].0 != frames[1].0, frames[0].1.intersection(frames[1].1).isEmpty else { return nil }
        var seen = Set<UInt64>()
        var displays = [Display]()
        for (id, frame) in frames {
            guard !id.isEmpty, id != "Main", !frame.isEmpty, !frame.isInfinite,
                  let row = raw.first(where: { $0["Display Identifier"] as? String == id }),
                  let active = row["Current Space"] as? [String: Any],
                  let live = (active["id64"] as? NSNumber)?.uint64Value,
                  let spaces = row["Spaces"] as? [[String: Any]] else { return nil }
            var order = [UInt64]()
            var desktops = Set<UInt64>()
            for space in spaces {
                guard let number = (space["id64"] as? NSNumber)?.uint64Value, number != 0, seen.insert(number).inserted,
                      let kind = space["type"] as? Int else { return nil }
                order.append(number)
                if kind == 0 { desktops.insert(number) }
            }
            guard desktops.contains(live) else { return nil }
            displays.append(Display(id: id, bounds: frame, current: live, order: order, desktops: desktops))
        }
        guard let owner = displays.first(where: { $0.id == displayID }), owner.current == current,
              owner.desktops.contains(source), owner.desktops.contains(target),
              let other = displays.first(where: { $0.id != displayID }) else { return nil }
        self.owner = owner
        self.other = other
    }
}

// MARK: - Workaround: WindowManager declines per-window transfers on macOS 27.3
// Cause: The bridge can accept a request without actually moving the window.
// Context: Assignment affects the entire PID. Only the selected window may need
// to change desktops. A second instance can have the same Dock rule but a different PID.
@MainActor
enum SingleWindowDesktopMove {
    private typealias Assign = @convention(c) (UInt32, pid_t, UInt64) -> Void
    private static let logger = Logger(subsystem: "app.rapto.mac", category: "SpaceBar")

    static func unbound(_ bundle: String, bindings: Any?) -> Bool {
        guard !bundle.isEmpty, let rules = bindings as? [String: Any] else { return false }
        return !rules.keys.contains { $0.caseInsensitiveCompare(bundle) == .orderedSame }
    }

    private static func hasNoDockRule(_ bundle: String) -> Bool {
        let domain = "com.apple.spaces" as CFString
        guard CFPreferencesAppSynchronize(domain) else { return false }
        return unbound(bundle, bindings: CFPreferencesCopyAppValue("app-bindings" as CFString, domain))
    }

    struct WindowSnapshot: Equatable {
        var siblings = Set<CGWindowID>()
        var frames = [CGWindowID: CGRect]()
        var auxiliaryPanel: CGWindowID?

        func confirms(_ after: Self?, selected: CGWindowID, readAX: () -> Set<CGWindowID>?) -> Bool {
            guard after == self else { return false }
            guard auxiliaryPanel != nil else { return true }
            // AX may drop the selected document on a hidden desktop. A newly
            // accessible panel or any other unexpected window invalidates the move.
            guard let ids = readAX() else { return false }
            return ids.isSubset(of: siblings.union([selected]))
        }
    }

    /// The destination display comes first. Inspect the entire PID, even on the other display.
    static func siblingsOnTarget(
        of id: CGWindowID, pid: pid_t, selectedSpace: UInt64, target: UInt64,
        rows: [[String: Any]]?, displays: [CGRect], bundleID: String? = nil,
        ordered: (CGWindowID) -> Bool, spaces: (CGWindowID) -> [UInt64]?
    ) -> WindowSnapshot? {
        guard let rows, pid > 0, selectedSpace != 0, target != 0, id != 0,
              let destination = displays.first, displays.count <= 2 else { return nil }
        var snapshot = WindowSnapshot()
        var seen = Set<CGWindowID>()
        var overlays: [Int: [Int: CGRect]] = [:]
        for row in rows {
            guard let owner = row[kCGWindowOwnerPID as String] as? NSNumber else { return nil }
            guard owner.int32Value == pid else { continue }
            guard let number = row[kCGWindowNumber as String] as? NSNumber,
                  let layer = row[kCGWindowLayer as String] as? NSNumber else { return nil }
            let candidate = number.uint32Value
            guard candidate != 0, seen.insert(candidate).inserted else { return nil }
            if candidate != id, !(0...8).contains(layer.intValue) {
                // Higher layers can include panels on a different desktop. On two
                // displays exempt only inactive popup strips on the owner's screen
                // (e.g. a cached, single-line tooltip), never an arbitrary panel.
                if displays.count == 2 {
                    guard layer.intValue >= Int(CGWindowLevelForKey(.popUpMenuWindow)),
                          row[kCGWindowIsOnscreen as String] as? Bool != true,
                          let bounds = row[kCGWindowBounds as String] as? [String: Any],
                          let strip = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                          !strip.isEmpty, strip.height <= 44, destination.contains(strip) else { return nil }
                }
                continue
            }
            guard let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary), !frame.isEmpty else { return nil }
            // Windows on hidden desktops can be ordered in even when not on screen.
            // A minimized document may still have a desktop, so membership alone is insufficient.
            if ordered(candidate) {
                guard layer.intValue == 0, spaces(candidate) == [candidate == id ? selectedSpace : target] else { return nil }
                if displays.count == 2 {
                    guard destination.contains(frame) else { return nil }
                    snapshot.frames[candidate] = frame
                }
                if candidate != id { snapshot.siblings.insert(candidate) }
                continue
            }
            guard candidate != id, row[kCGWindowIsOnscreen as String] as? Bool != true,
                  spaces(candidate) == [],
                  let index = displays.firstIndex(where: { $0.contains(frame) }) else { return nil }
            let display = displays[index]
            let local = frame.offsetBy(dx: -display.minX, dy: -display.minY)
            if layer.intValue == 0 && isAppKitSurface(local, screen: display.size) { continue }
            // Path Finder (Setapp) parks one 400-point floating panel at the
            // primary display's bottom left, even when its document is elsewhere.
            let pathFinderPanel = bundleID == "com.cocoatech.PathFinder-setapp" && display.origin == .zero
                && local == CGRect(x: 0, y: display.height - 400, width: 400, height: 400)
            // Orca keeps an 84-by-77 floating panel at a variable position.
            // Require it on the selected display and verify its ID and frame after the move.
            let orcaPanel = bundleID == "com.stablyai.orca" && index == 0
                && frame.size == CGSize(width: 84, height: 77)
            if layer.intValue == 3, pathFinderPanel || orcaPanel {
                guard snapshot.auxiliaryPanel == nil else { return nil }
                snapshot.auxiliaryPanel = candidate
                snapshot.frames[candidate] = frame
                continue
            }
            guard (2...4).contains(layer.intValue), overlays[index]?[layer.intValue] == nil else { return nil }
            overlays[index, default: [:]][layer.intValue] = local
        }
        guard seen.contains(id) else { return nil }
        // A single centered panel can have paired backings on the other display.
        // Backings alone do not identify an overlay.
        var panels = 0
        for (index, layers) in overlays {
            let size = displays[index].size
            let bounds = CGRect(origin: .zero, size: size)
            guard layers[2] == bounds, layers[4] == bounds else { return nil }
            if let panel = layers[3] {
                guard isInactivePanel(panel, screen: size) else { return nil }
                panels += 1
            }
        }
        guard overlays.isEmpty || (panels == 1 && snapshot.auxiliaryPanel == nil) else { return nil }
        return snapshot
    }

    // AX may omit windows on other desktops, including the selected window when
    // bringing it back to the current desktop. Require every local window in both lists.
    static func matchesAccessibility(
        _ ids: Set<CGWindowID>, selected: CGWindowID, siblings: Set<CGWindowID>,
        source: UInt64, target: UInt64, current: UInt64
    ) -> Bool {
        guard ids.isSubset(of: siblings.union([selected])) else { return false }
        if source == current && !ids.contains(selected) { return false }
        if target == current && !siblings.isSubset(of: ids) { return false }
        return true
    }

    // Some apps keep a centered panel between two full-display surfaces. Require
    // the whole group. A lone hidden palette might be a real second window.
    private static func isInactivePanel(_ panel: CGRect, screen: CGSize) -> Bool {
        let display = CGRect(origin: .zero, size: screen)
        guard panel.minX > 0, panel.minY > 0, panel.maxX < display.maxX,
              panel.maxY < display.maxY else { return false }
        // The panel sits slightly above center, with 45% of the free height above it.
        return abs(panel.midX - display.midX) <= 1
            && abs(panel.minY - (screen.height - panel.height) * 0.45) <= 1
    }

    // AppKit keeps menu backings and offscreen utility surfaces at the left edge.
    // Size alone never exempts a window, it must also be unordered and have no Space.
    private static func isAppKitSurface(_ frame: CGRect, screen: CGSize) -> Bool {
        guard frame.minX == 0 else { return false }
        if frame.minY == 0, frame.width == screen.width, (20...44).contains(frame.height) { return true }
        return frame.minY == screen.height - 500 && frame.width == frame.height
            && (frame.width == 500 || frame.width == 64)
    }

    // Both messages go to the same connection in order. Never wait for the landing
    // while the assignment is held, even when a command is cancelled or Rapto pauses.
    static func send(pid: pid_t, target: UInt64, assign: (pid_t, UInt64) -> Void) {
        defer { assign(pid, 0) }
        assign(pid, target)
    }

    struct Assignment {
        let siblings: Set<CGWindowID>
        let confirm: (DirectDesktopMove.Outcome) -> Bool
    }

    static func submit(
        window: SpaceBarWindowRef, source: UInt64, target: UInt64, current: UInt64, bundleID: String?,
        displays: [CGRect], connection: UInt32, library: UnsafeMutableRawPointer,
        readAX: @escaping () -> Set<CGWindowID>?,
        ordered: @escaping (CGWindowID) -> Bool, spaces: @escaping (CGWindowID) -> [UInt64]?,
        stillCurrent: () -> Bool
    ) -> Assignment? {
        guard DesktopMoveEnvironment.current.method == .process, displays.count == NSScreen.screens.count,
              AccessibilityService.allowsWindowControl(), !Task.isCancelled,
              connection != 0, source != target, target != 0,
              window.pid > 0, window.pid != getpid(),
              let app = NSRunningApplication(processIdentifier: window.pid),
              app.activationPolicy == .regular, !app.isHidden,
              let bundle = app.bundleIdentifier, bundleID == nil || bundleID == bundle,
              let symbol = dlsym(library, "SLSProcessAssignToSpace") else { return nil }
        guard hasNoDockRule(bundle) else {
            logger.notice("Single-window move skipped for \(window.windowID): Dock assignment or unreadable preferences")
            return nil
        }
        guard let ids = readAX(), !app.isTerminated else {
            logger.notice("Single-window move skipped for \(window.windowID): unavailable or ineligible AX window")
            return nil
        }
        func snapshot(selectedSpace: UInt64) -> WindowSnapshot? {
            let rows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            return siblingsOnTarget(
                of: window.windowID, pid: window.pid, selectedSpace: selectedSpace, target: target,
                rows: rows as? [[String: Any]], displays: displays, bundleID: bundle, ordered: ordered, spaces: spaces
            )
        }
        guard let before = snapshot(selectedSpace: source) else {
            logger.notice("Single-window move skipped for \(window.windowID): ambiguous window list or desktop membership")
            return nil
        }
        guard matchesAccessibility(ids, selected: window.windowID, siblings: before.siblings,
                                   source: source, target: target, current: current) else {
            logger.notice("Single-window move skipped for \(window.windowID): Accessibility window list differs")
            return nil
        }
        // The Dock assignment may have changed while waiting for Accessibility.
        guard stillCurrent(), !Task.isCancelled, !app.isTerminated, !app.isHidden,
              hasNoDockRule(bundle) else { return nil }
        let assign = unsafeBitCast(symbol, to: Assign.self)
        send(pid: window.pid, target: target) { assign(connection, $0, $1) }
        // Never repeat the move or update slots if the owner's window set changed
        // during verification, even when the selected window stayed on its source.
        return Assignment(siblings: before.siblings) { result in
            guard result != .unconfirmed, !app.isTerminated, app.bundleIdentifier == bundle,
                  DesktopMoveEnvironment.current.method == .process, hasNoDockRule(bundle) else { return false }
            let after = snapshot(selectedSpace: result == .landed ? target : source)
            return before.confirms(after, selected: window.windowID, readAX: readAX)
        }
    }
}
