//
//  SettingsProfile.swift
//  Rapto and rapto
//

import Foundation

nonisolated enum ProfileAppName {
#if DEBUG
    static let isDebugBuild = true
#else
    static let isDebugBuild = false
#endif

    static let importRestartMessage = "Wait for \(current) to restart after importing settings."
    static let shortcutRecoveryMessage = "Couldn’t confirm that your shortcuts were saved. Restart \(current) and check your shortcuts before making more changes."

    static let current = resolve(
        bundleID: Bundle.main.bundleIdentifier,
        displayName: Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
        bundleName: Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
    )

    static func resolve(bundleID: String?, displayName: String?, bundleName: String?,
                        debugBuild: Bool = isDebugBuild) -> String {
        let isDebug = bundleID == RaptoControlPaths.debugBundleID
        let isApp = isDebug || bundleID == RaptoControlPaths.releaseBundleID
        if isApp, let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            // Keep the spelling used by existing clients that match the full error message.
            return name.replacingOccurrences(of: " (Debug)", with: " Debug")
        }

        // A standalone CLI or test runner needs the name of the matching app.
        let name = isApp ? bundleName?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let base = name.flatMap { $0.isEmpty ? nil : $0 } ?? "Rapto"
        let includeDebug = isApp ? isDebug : debugBuild
        return includeDebug ? "\(base) Debug" : base
    }
}

extension RaptoControlRequest {
    nonisolated static var settingsHelp: String {
        """
          config export [path]              Export settings JSON to stdout or a file
          config import <path>              Import settings JSON (keeps a safety backup and restarts Rapto)
          config dump [path]                Export portable settings as TOML to stdout or a new file
          config validate <path>            Check a TOML profile without running Rapto
          config apply <path> --dry-run     Preview changes and shortcut conflicts within Rapto
          config apply <path>               Back up settings and apply a TOML profile
          config list                       List every setting with its value
          config get <setting>              Show one setting, such as appearance.windowGap
          config set <setting> <value>      Change one setting (separate the items of a list with spaces)
          config reset <setting>            Return one setting to its default
          config init                       Create a settings file that stays in step with Rapto
          config status                     Show whether the settings file is in use and up to date

          [shortcuts] can change the 12 directional focus, swap and move shortcuts.
          When you run config dump, Rapto lists any shortcuts it skips, including
          reserved keys and every action that shares a key in this section.
          Omit a shortcut to keep it or use "disabled" to clear it. A conflict blocks
          the whole profile. Rapto registers new shortcuts only when you apply the file.
          If a current shortcut is unavailable, --dry-run tells you which one.
          Check Settings > Shortcuts before applying the profile again.
          Undo individual changes in Settings. For a full restore, use config import
          with the printed JSON backup path. This replaces newer settings too.
          If Rapto cannot confirm recovery, restart \(ProfileAppName.current) before importing.
        """
    }
}

/// Only portable settings cross the socket. In particular there is no user text
/// to escape, no desktop identity, and no path or reference to a settings backup.
nonisolated struct SettingsProfile: Codable, Equatable, Sendable {
    static let request = ["config", "dump", "--profile-v1"]
    static let gaps = [0, 4, 8, 12, 16, 20, 24]
    static let layoutKeys = (1...8).map(String.init)
    static let actions = [
        "focus_left", "focus_down", "focus_up", "focus_right",
        "swap_left", "swap_down", "swap_up", "swap_right",
        "move_left", "move_down", "move_up", "move_right"
    ]

    enum Mode: String, Codable, CaseIterable {
        case none, manual
        case autoTiling = "auto-tiling"
        case dragSnap = "drag-to-snap"
    }

    enum Layout: String, Codable, CaseIterable {
        case full, quarters
        case halvesVertical = "halves-vertical"
        case halvesHorizontal = "halves-horizontal"
        case thirdsVertical = "thirds-vertical"
        case onePlusTwoLeft = "one-plus-two-left"
        case onePlusTwoRight = "one-plus-two-right"
        case centerFocus = "center-focus"
        case centerSplitSidebars = "center-split-sidebars"
        case centerWide = "center-wide"
        case centerLeftSplit = "center-left-split"
        case centerRightSplit = "center-right-split"
        case columns4 = "columns-4"
    }

    let schema: Int
    let defaultModeForNewSpaces: Mode
    let windowGap: Int?
    let screenEdgeGap: Int?
    let highlightActiveWindow: Bool
    let disableHighlightInDragSnapMode: Bool
    let maxWindows: Int?
    // Keep wire keys as strings until validated. Decoding "01" and "1" as
    // integers would silently merge two different assignments.
    let layouts: [String: Layout]
    let shortcuts: [String: String]

    static let reservedShortcuts: Set<String> = ["cmd-tab", "cmd-q", "cmd-w"]

    struct ShortcutOwners {
        private var owners: [String: String] = [:]

        /// A cleared assignment never claims a key, even when several are cleared.
        mutating func record(_ key: String, for action: String) -> String? {
            guard key != "disabled" else { return nil }
            return owners.updateValue(action, forKey: key)
        }
    }

    /// Read only known keys in schema order. An omitted assignment is distinct
    /// from a deliberately cleared shortcut, which has the value "disabled".
    func render() -> (toml: String, skipped: [String])? {
        guard schema == 1, windowGap.map(Self.gaps.contains) != false,
              screenEdgeGap.map(Self.gaps.contains) != false,
              maxWindows.map((2...8).contains) != false,
              layouts.keys.allSatisfy(Self.layoutKeys.contains),
              shortcuts.keys.allSatisfy(Self.actions.contains),
              shortcuts.values.allSatisfy(Self.validShortcut) else { return nil }

        var lines = [
            "schema = 1", "", "[general]",
            "defaultModeForNewSpaces = \"\(defaultModeForNewSpaces.rawValue)\"",
            "", "[appearance]"
        ]
        var skipped: [String] = []
        func number(_ section: String, _ key: String, _ value: Int?) {
            if let value { lines.append("\(key) = \(value)") }
            else { skipped.append("\(section).\(key)") }
        }
        number("appearance", "windowGap", windowGap)
        number("appearance", "screenEdgeGap", screenEdgeGap)
        lines.append("highlightActiveWindow = \(highlightActiveWindow)")
        lines.append("disableHighlightInDragSnapMode = \(disableHighlightInDragSnapMode)")
        if maxWindows != nil { lines += ["", "[autoTiling]"] }
        number("autoTiling", "maxWindows", maxWindows)
        if !layouts.isEmpty { lines += ["", "[autoTiling.layouts]"] }
        for count in Self.layoutKeys {
            if let layout = layouts[count] { lines.append("\(count) = \"\(layout.rawValue)\"") }
            else { skipped.append("autoTiling.layouts.\(count)") }
        }
        // Check the whole map before emitting the first owner of a shared key.
        // Picking a winner would turn an ambiguous shortcut into an active one.
        var excluded = Self.reservedShortcuts
        var owners = ShortcutOwners()
        for (action, key) in shortcuts {
            if owners.record(key, for: action) != nil { excluded.insert(key) }
        }
        let portable = shortcuts.filter { !excluded.contains($0.value) }
        if !portable.isEmpty { lines += ["", "[shortcuts]"] }
        for action in Self.actions {
            if let value = portable[action] { lines.append("\(action) = \"\(value)\"") }
            else { skipped.append("shortcuts.\(action)") }
        }
        return (lines.joined(separator: "\n") + "\n", skipped)
    }

    // Fixed US positions, independent of the current input source and display labels.
    static let keys: [UInt32: String] = [
        0x00: "a", 0x01: "s", 0x02: "d", 0x03: "f", 0x04: "h", 0x05: "g",
        0x06: "z", 0x07: "x", 0x08: "c", 0x09: "v", 0x0B: "b", 0x0C: "q",
        0x0D: "w", 0x0E: "e", 0x0F: "r", 0x10: "y", 0x11: "t", 0x12: "1",
        0x13: "2", 0x14: "3", 0x15: "4", 0x16: "6", 0x17: "5", 0x18: "equal",
        0x19: "9", 0x1A: "7", 0x1B: "minus", 0x1C: "8", 0x1D: "0", 0x1E: "rightbracket",
        0x1F: "o", 0x20: "u", 0x21: "leftbracket", 0x22: "i", 0x23: "p", 0x24: "return",
        0x25: "l", 0x26: "j", 0x27: "quote", 0x28: "k", 0x29: "semicolon", 0x2A: "backslash",
        0x2B: "comma", 0x2C: "slash", 0x2D: "n", 0x2E: "m", 0x2F: "period", 0x30: "tab",
        0x31: "space", 0x32: "grave", 0x33: "delete", 0x35: "escape",
        0x41: "decimal", 0x43: "multiply", 0x45: "plus", 0x47: "clear", 0x4B: "divide",
        0x4C: "enter", 0x4E: "subtract", 0x51: "numequal", 0x52: "num0", 0x53: "num1",
        0x54: "num2", 0x55: "num3", 0x56: "num4", 0x57: "num5", 0x58: "num6",
        0x59: "num7", 0x5B: "num8", 0x5C: "num9",
        0x73: "home", 0x74: "pageup", 0x75: "forwarddelete", 0x77: "end", 0x79: "pagedown",
        0x7B: "left", 0x7C: "right", 0x7D: "down", 0x7E: "up",
        0x7A: "f1", 0x78: "f2", 0x63: "f3", 0x76: "f4", 0x60: "f5", 0x61: "f6",
        0x62: "f7", 0x64: "f8", 0x65: "f9", 0x6D: "f10", 0x67: "f11", 0x6F: "f12",
        0x69: "f13", 0x6B: "f14", 0x71: "f15", 0x6A: "f16", 0x40: "f17", 0x4F: "f18",
        0x50: "f19", 0x5A: "f20"
    ]

    static let keyCodes = Dictionary(uniqueKeysWithValues: keys.map { ($1, $0) })

    static func validShortcut(_ value: String) -> Bool {
        value == "disabled" || shortcutParts(value) != nil
    }

    static func shortcutParts(_ value: String) -> (code: UInt32, modifiers: [String])? {
        var key = value[...]
        var modifiers: [String] = []
        for name in ["ctrl", "alt", "shift", "cmd"] where key.hasPrefix(name + "-") {
            modifiers.append(name)
            key = key.dropFirst(name.count + 1)
        }
        guard let code = keyCodes[String(key)],
              !modifiers.isEmpty || (key.first == "f" && Int(key.dropFirst()) != nil) else { return nil }
        return (code, modifiers)
    }
}
