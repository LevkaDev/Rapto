//
//  ConfigSettings.swift
//  Rapto
//

import AppKit

/// One setting of the settings file and of `rapto config`.
///
/// The app and its stored preferences stay the only place where settings live. A setting
/// here only knows how to read its value from the app and how to change it the way the
/// Settings window does.
@MainActor
struct ConfigSetting {
    let path: String
    let kind: Kind
    /// Nil where the default depends on something else, such as the shortcut style
    let standard: TOMLNode?
    fileprivate let get: (AppState) -> TOMLNode?
    fileprivate let set: (AppState, TOMLNode) -> Void

    nonisolated struct Problem: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    nonisolated enum Kind: Equatable {
        case flag
        case choice([String])
        case number(ClosedRange<Double>)
        case integer(ClosedRange<Int64>)
        /// The name of a standard layout or `custom:<id>`, and `none` where a layout is optional
        case layout(optional: Bool)
        case layouts(custom: Bool)
        case shortcut
        case color
        case zone
        case apps

        /// The one form in which values are compared, or nil for a value of another kind.
        /// Two spellings of one shortcut or color are the same setting, and so are two orders
        /// of a list.
        func normalized(_ node: TOMLNode) -> TOMLNode? {
            switch (self, node) {
            case (.flag, .boolean):
                return node
            case (.choice(let names), .string(let text)):
                return names.contains(text) ? node : nil
            case (.number(let range), _):
                guard let value = node.number, range.contains(value) else { return nil }
                return .number(value)
            case (.integer(let range), .integer(let value)):
                return range.contains(value) ? node : nil
            case (.layout(let optional), .string(let text)):
                if text == Self.noLayout { return optional ? node : nil }
                return Self.layoutID(text).map { .string(Self.layoutName($0)) }
            case (.layouts(let custom), .array(let items)):
                var names: Set<String> = []
                for item in items {
                    guard case .string(let text) = item, let id = Self.layoutID(text),
                          (SettingsProfile.Layout(templateID: id) == nil) == custom else { return nil }
                    names.insert(Self.layoutName(id))
                }
                return .array(names.sorted().map(TOMLNode.string))
            case (.shortcut, .string(let text)):
                if text == Self.noShortcut { return node }
                return HotkeyBinding(configName: text)?.configName.map(TOMLNode.string)
            case (.color, .string(let text)):
                return NSColor.named(configName: text).map { .string($0.configName) }
            case (.zone, .string(let text)):
                return text == Self.fullZone ? node : nil
            case (.zone, .table(let members)):
                guard members.count == 4, let x = members["x"]?.number, let y = members["y"]?.number,
                      let width = members["width"]?.number, let height = members["height"]?.number,
                      x >= 0, y >= 0, width > 0, height > 0, x + width <= 1.0001, y + height <= 1.0001 else { return nil }
                return Self.zone(CGRect(x: x, y: y, width: width, height: height))
            case (.apps, .array(let items)):
                var names: Set<String> = []
                for item in items {
                    guard case .string(let text) = item, !text.isEmpty,
                          !text.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
                    names.insert(text)
                }
                return .array(names.sorted().map(TOMLNode.string))
            default:
                return nil
            }
        }

        /// Ends the sentence "… must be".
        var expectation: String {
            switch self {
            case .flag: "true or false"
            case .choice(let names): names.map { "\"\($0)\"" }.joined(separator: ", ").replacingLastComma()
            case .number(let range): "a number from \(range.lowerBound.formatted()) to \(range.upperBound.formatted())"
            case .integer(let range): "a whole number from \(range.lowerBound) to \(range.upperBound)"
            case .layout(let optional):
                "a layout such as \"halves-vertical\", \"custom:<id>\"" + (optional ? " or \"\(Self.noLayout)\"" : "")
            case .layouts(custom: true): "a list of custom layouts such as [\"custom:<id>\"]"
            case .layouts(custom: false): "a list of standard layouts such as [\"quarters\"]"
            case .shortcut: "a shortcut such as \"ctrl-alt-left\", or \"\(Self.noShortcut)\""
            case .color: "a system color such as \"blue\", or \"#RRGGBB\""
            case .zone: "\"\(Self.fullZone)\" or { x = 0.1, y = 0, width = 0.8, height = 1 }"
            case .apps: "a list of bundle identifiers such as [\"com.example.app\"]"
            }
        }

        /// The value given to `rapto config set`, one or more words.
        func value(from words: [String]) -> TOMLNode? {
            switch self {
            case .flag:
                return words == ["true"] ? .boolean(true) : words == ["false"] ? .boolean(false) : nil
            case .integer:
                return words.count == 1 ? Int64(words[0]).map(TOMLNode.integer).flatMap(normalized) : nil
            case .number:
                return words.count == 1 ? Double(words[0]).map(TOMLNode.number).flatMap(normalized) : nil
            case .apps, .layouts:
                return normalized(.array(words == ["[]"] ? [] : words.map(TOMLNode.string)))
            case .zone where words.count == 4:
                let numbers = words.compactMap(Double.init)
                guard numbers.count == 4 else { return nil }
                return normalized(.table(Dictionary(uniqueKeysWithValues:
                    zip(["x", "y", "width", "height"], numbers.map(TOMLNode.number)))))
            default:
                return words.count == 1 ? normalized(.string(words[0])) : nil
            }
        }

        static let noLayout = "none"
        static let noShortcut = "disabled"
        static let fullZone = "full"
        private static let customPrefix = "custom:"

        static func layoutID(_ name: String) -> UUID? {
            if let layout = SettingsProfile.Layout(rawValue: name) { return layout.templateID }
            guard name.hasPrefix(customPrefix) else { return nil }
            return UUID(uuidString: String(name.dropFirst(customPrefix.count)))
        }

        static func layoutName(_ id: UUID) -> String {
            SettingsProfile.Layout(templateID: id)?.rawValue ?? customPrefix + id.uuidString
        }

        static func zone(_ rect: CGRect) -> TOMLNode {
            // Half a point on the widest display. A dragged zone has more digits than anyone reads.
            func short(_ value: CGFloat) -> TOMLNode { .number((Double(value) * 10_000).rounded() / 10_000) }
            return .table(["x": short(rect.minX), "y": short(rect.minY),
                           "width": short(rect.width), "height": short(rect.height)])
        }
    }
}

private extension String {
    nonisolated func replacingLastComma() -> String {
        guard let comma = range(of: ", ", options: .backwards) else { return self }
        return replacingCharacters(in: comma, with: " or ")
    }
}

private extension TOMLNode {
    nonisolated static func number(_ value: Double) -> TOMLNode {
        Int64(exactly: value).map(TOMLNode.integer) ?? .float(value.bitPattern)
    }

    nonisolated var number: Double? {
        switch self {
        case .integer(let value): Double(value)
        case .float(let bits): Double(bitPattern: bits)
        default: nil
        }
    }
}

extension HotkeyBinding {
    private nonisolated static let keyCodePrefix = "keycode"

    /// Like the name in a portable profile, but modifiers can come in any order, and a key
    /// with no name of its own is written as `ctrl-keycode-10`.
    nonisolated init?(configName: String) {
        var parts = configName.lowercased().split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard let key = parts.popLast() else { return nil }
        let code: UInt32
        if parts.last == Self.keyCodePrefix {
            parts.removeLast()
            guard let number = UInt32(key), number < 128, SettingsProfile.keys[number] == nil, !parts.isEmpty else { return nil }
            code = number
        } else {
            guard let number = SettingsProfile.keyCodes[key] else { return nil }
            code = number
        }
        let order = ["ctrl", "alt", "shift", "cmd"]
        guard Set(parts).count == parts.count, parts.allSatisfy(order.contains) else { return nil }
        let modifiers = order.filter(parts.contains)
        // The profile knows the flags and which keys work without a modifier
        guard let flags = HotkeyBinding(profileName: (modifiers + [modifiers.isEmpty ? key : "a"]).joined(separator: "-"))
        else { return nil }
        self.init(keyCode: code, modifiers: flags.modifiers)
    }

    nonisolated var configName: String? {
        if let profileName { return profileName }
        guard keyCode < 128, modifiers != 0, SettingsProfile.keys[keyCode] == nil,
              let name = HotkeyBinding(keyCode: 0, modifiers: modifiers).profileName else { return nil }
        return "\(name.dropLast())\(Self.keyCodePrefix)-\(keyCode)"
    }
}

extension NSColor {
    private nonisolated static let configColors: [(name: String, color: NSColor)] = [
        ("accent", .controlAccentColor), ("blue", .systemBlue), ("brown", .systemBrown), ("cyan", .systemCyan),
        ("gray", .systemGray), ("green", .systemGreen), ("indigo", .systemIndigo), ("mint", .systemMint),
        ("orange", .systemOrange), ("pink", .systemPink), ("purple", .systemPurple), ("red", .systemRed),
        ("teal", .systemTeal), ("yellow", .systemYellow)
    ]

    nonisolated convenience init?(hex: String) {
        guard hex.hasPrefix("#"), hex.count == 7 || hex.count == 9,
              hex.dropFirst().allSatisfy(\.isHexDigit), var value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        if hex.count == 7 { value = value << 8 | 0xFF }
        func part(_ shift: UInt32) -> CGFloat { CGFloat(value >> shift & 0xFF) / 255 }
        self.init(srgbRed: part(24), green: part(16), blue: part(8), alpha: part(0))
    }

    nonisolated static func named(configName: String) -> NSColor? {
        configColors.first { $0.name == configName }?.color ?? NSColor(hex: configName)
    }

    /// A system color keeps its name, since it differs between light and dark. Any other
    /// color is written as it looks in sRGB; the app keeps its exact value.
    nonisolated var configName: String {
        if type == .catalog, let known = Self.configColors.first(where: {
            $0.color.catalogNameComponent == catalogNameComponent && $0.color.colorNameComponent == colorNameComponent
        }) { return known.name }
        guard let color = usingColorSpace(.sRGB) else { return "accent" }
        func byte(_ value: CGFloat) -> String { String(format: "%02X", Int((min(max(value, 0), 1) * 255).rounded())) }
        let alpha = byte(color.alphaComponent)
        return "#" + byte(color.redComponent) + byte(color.greenComponent) + byte(color.blueComponent)
            + (alpha == "FF" ? "" : alpha)
    }
}

/// Every setting the file and the command line can change, and the one way to change them.
@MainActor
enum ConfigSettings {
    typealias Values = [String: TOMLNode]
    typealias Problem = ConfigSetting.Problem

    static let stylePath = "shortcuts.style"
    static let shortcutPrefix = "shortcuts."
    private static let swapPath = "dragging.swapRequiresOption"
    private static let movePath = "dragging.moveRequiresShift"

    /// In the order of the file.
    static let all: [ConfigSetting] = [
        make("general.launchAtLogin", .flag, .boolean(false),
             get: { .boolean($0.startsServices && LaunchAtLoginManager.shared.isEnabled) },
             set: { app, value in if app.startsServices { LaunchAtLoginManager.shared.isEnabled = value == .boolean(true) } }),
        flag("general.showsMenuBarIcon", \.showsMenuBarIcon, true),
        flag("general.showsHints", \.showsHints, true),
        make("general.automaticUpdateChecks", .flag, .boolean(true),
             get: { app in
                 let saved = app.layoutManager.storageDefaults
                 return .boolean(saved.object(forKey: "SUEnableAutomaticChecks") == nil || saved.bool(forKey: "SUEnableAutomaticChecks"))
             },
             set: { app, value in
                 if app.startsServices { UpdaterManager.shared.automaticChecksEnabled = value == .boolean(true) }
                 else { app.layoutManager.storageDefaults.set(value == .boolean(true), forKey: "SUEnableAutomaticChecks") }
             }),
        make("general.defaultModeForNewSpaces", .choice(SettingsProfile.Mode.allCases.map(\.rawValue)), .string("none"),
             get: { .string(name(of: $0.defaultModeForNewSpaces).rawValue) },
             set: { app, value in
                 guard let mode = TilingMode.allCases.first(where: { .string(name(of: $0).rawValue) == value }) else { return }
                 app.defaultModeForNewSpaces = mode
             }),
        make("general.defaultLayoutForNewSpaces", .layout(optional: true), .string(ConfigSetting.Kind.noLayout),
             get: { .string($0.defaultTemplateForNewSpaces.map(ConfigSetting.Kind.layoutName) ?? ConfigSetting.Kind.noLayout) },
             set: { app, value in app.defaultTemplateForNewSpaces = value.text.flatMap(ConfigSetting.Kind.layoutID) }),

        flag("desktopsBar.enabled", \.showsSpaceBar, true),
        choice("desktopsBar.presentation", \.spaceBarPresentation, .automatic),
        choice("desktopsBar.style", \.spaceBarStyle, .dark),
        flag("desktopsBar.goWithMovedWindow", \.spaceBarMoveFollowsWindow, false),

        flag(swapPath, \.swapRequiresOption, true),
        flag(movePath, \.moveRequiresShift, false),

        flag("grouping.enabled", \.isGroupingEnabled, true),
        flag("grouping.autoGroupSameApp", \.autoGroupSameApp, true),
        flag("grouping.scrollToSwitch", \.enableScrollToSwitch, true),
        flag("grouping.newWindowsFollowAppDisplay", \.redirectNewWindowsToAppMonitor, true),
        choice("grouping.badge.size", \.groupIndicatorSize, .large),
        choice("grouping.badge.position", \.groupIndicatorPosition, .right),
        choice("grouping.badge.orientation", \.groupIndicatorOrientation, .horizontal),
        flag("grouping.badge.hidden", \.groupIndicatorsHidden, false),

        flag("focusMode.enabled", \.focusModeEnabled, true),
        make("focusMode.zone", .zone, .string(ConfigSetting.Kind.fullZone),
             get: { $0.focusModeZone.map(ConfigSetting.Kind.zone) ?? .string(ConfigSetting.Kind.fullZone) },
             set: { app, value in
                 guard case .table(let rect) = value else { app.focusModeZone = nil; return }
                 func side(_ name: String) -> Double { rect[name]?.number ?? 0 }
                 app.focusModeZone = CGRect(x: side("x"), y: side("y"), width: side("width"), height: side("height"))
             }),
        flag("focusMode.doubleClick", \.focusModeDoubleTapEnabled, true),
        choice("focusMode.doubleClickModifier", \.focusModeDoubleTapModifier, .option),

        flag("floating.doubleClick", \.floatingDoubleTapEnabled, false),
        choice("floating.doubleClickModifier", \.floatingDoubleTapModifier, .optionCommand),

        make("manual.snapBack", .flag, .boolean(true),
             get: { .boolean($0.snapBackUserPreference) },
             set: { app, value in
                 // The choice for one display. With several, Rapto keeps Snap Back on and saves nothing itself.
                 app.snapBackUserPreference = value == .boolean(true)
                 if app.startsServices {
                     app.layoutManager.storageDefaults.set(app.snapBackUserPreference, forKey: AppState.snapBackPreferenceKey)
                 }
                 app.syncSnapBackForMonitorCount()
             }),
        flag("manual.minimizeOthersOnApply", \.minimizeOthersOnApply, false),

        make("appearance.visualStyle", .choice(RaptoTheme.builtInThemes.map(\.id)), .string(RaptoTheme.liquidGlassID),
             get: { .string(ThemeManager.resolve(id: $0.layoutManager.storageDefaults.string(forKey: ThemeManager.defaultsKey)).id) },
             set: { app, value in
                 guard let id = value.text else { return }
                 if app.startsServices { ThemeManager.shared.select(id: id) }
                 else { app.layoutManager.storageDefaults.set(id, forKey: ThemeManager.defaultsKey) }
             }),
        make("appearance.settingsTheme", .choice(SettingsTheme.allCases.map(\.rawValue)), .string(SettingsTheme.system.rawValue),
             get: { app in
                 let saved = app.layoutManager.storageDefaults.string(forKey: SettingsTheme.defaultsKey)
                 return .string((saved.flatMap(SettingsTheme.init) ?? .system).rawValue)
             },
             set: { app, value in
                 app.layoutManager.storageDefaults.set(value.text, forKey: SettingsTheme.defaultsKey)
                 if app.startsServices { SettingsWindowController.shared.applyTheme() }
             }),
        number("appearance.windowGap", \.windowGap, 0...24, Double(AppState.defaultGap)),
        number("appearance.screenEdgeGap", \.screenEdgeGap, 0...24, Double(AppState.defaultGap)),
        flag("appearance.highlightActiveWindow", \.highlightActiveWindow, true),
        flag("appearance.disableHighlightInDragSnapMode", \.disableHighlightInDragSnapMode, true),
        make("appearance.highlightColor", .color, .string("blue"),
             get: { .string($0.highlightColor.configName) },
             set: { app, value in
                 if let color = value.text.flatMap(NSColor.named(configName:)) { app.highlightColor = color }
             }),
        number("appearance.highlightBorderWidth", \.highlightBorderWidth, 0.5...64, 2),

        make("autoTiling.maxWindows", .integer(range(AutoTilingPreferences.maxWindowsRange)),
             .integer(Int64(AutoTilingPreferences.default.maxWindows)),
             get: { .integer(Int64($0.autoTilingPreferences.maxWindows)) },
             set: { app, value in if let count = value.number { app.autoTilingPreferences.maxWindows = Int(count) } })
    ] + (1...8).map { count in
        make("autoTiling.layouts.\(count)", .layout(optional: false),
             AutoTilingPreferences.default.templateID(for: count).map { .string(ConfigSetting.Kind.layoutName($0)) },
             get: { $0.autoTilingPreferences.templateID(for: count).map { .string(ConfigSetting.Kind.layoutName($0)) } },
             set: { app, value in
                 app.autoTilingPreferences.setTemplateID(value.text.flatMap(ConfigSetting.Kind.layoutID), for: count)
             })
    } + [
        make("windowFlow.backdrop", .choice(WindowFlowTheme.allCases.map(\.rawValue)), .string(WindowFlowTheme.azure.rawValue),
             get: { app in
                 let saved = app.layoutManager.storageDefaults.string(forKey: WindowFlowController.themeDefaultsKey)
                 return .string((saved.flatMap(WindowFlowTheme.init) ?? .azure).rawValue)
             },
             set: { app, value in setWindowFlow(value.text, WindowFlowController.themeDefaultsKey, in: app) }),
        make("windowFlow.overlayWithoutPreviews", .flag, .boolean(false),
             get: { .boolean($0.layoutManager.storageDefaults.bool(forKey: WindowFlowController.iconOverlayScrimDefaultsKey)) },
             set: { app, value in setWindowFlow(value == .boolean(true), WindowFlowController.iconOverlayScrimDefaultsKey, in: app) }),

        make("layouts.hidden", .layouts(custom: false), .array([]),
             get: { app in names(PredefinedTemplates.all.map(\.id).filter(app.hiddenStandardTemplateIDs.contains)) },
             set: { app, value in
                 let hidden = ids(value)
                 for template in PredefinedTemplates.all where hidden.contains(template.id) != app.hiddenStandardTemplateIDs.contains(template.id) {
                     if hidden.contains(template.id) { app.hideStandardTemplate(template) } else { app.unhideStandardTemplate(template) }
                 }
             }),
        make("dragSnap.topBarLayouts", .layouts(custom: true), .array([]),
             get: { app in names(app.dragSnapPickerCustomLayouts.map(\.id)) },
             set: { app, value in
                 let pinned = ids(value)
                 for template in app.customTemplates where pinned.contains(template.id) != app.isInDragSnapPicker(template) {
                     app.toggleInDragSnapPicker(template)
                 }
             }),

        // Shortcuts are read and changed together, see `shortcuts(in:)` and `newShortcuts`
        make(stylePath, .choice([HotkeyPresetType.rapto, .vimStyle].map(\.rawValue)), .string(HotkeyPresetType.rapto.rawValue),
             get: { _ in nil }, set: { _, _ in })
    ] + HotkeyAction.allCases.map { action in
        make(shortcutPrefix + action.rawValue, .shortcut, nil, get: { _ in nil }, set: { _, _ in })
    } + [
        make("apps.ignored", .apps, names(AppState.defaultIgnoredApps),
             get: { names($0.ignoredApps) },
             set: { app, value in
                 let next = texts(value)
                 for name in app.ignoredApps.subtracting(next) { app.removeIgnoredApp(name) }
                 for name in next.subtracting(app.ignoredApps) { app.addIgnoredApp(name) }
             }),
        make("apps.passthrough", .apps, names(AppState.defaultPassthroughApps),
             get: { names($0.passthroughApps) },
             set: { app, value in
                 let next = texts(value)
                 for name in app.passthroughApps.subtracting(next) { app.removePassthroughApp(name) }
                 for name in next.subtracting(app.passthroughApps) { app.addPassthroughApp(name) }
             })
    ]

    static let byPath = Dictionary(uniqueKeysWithValues: all.map { ($0.path, $0) })

    /// The apps someone uses are theirs to share. A new file only shows how to list them.
    static func isLeftOutOfNewFile(_ path: String) -> Bool { path.hasPrefix("apps.") }

    // MARK: - Reading

    /// Everything the app has now. A value that cannot be written, such as a shortcut on an
    /// unknown key, is left out.
    static func values(in app: AppState) -> Values {
        var result = shortcuts(in: app)
        for setting in all { if let value = setting.get(app) { result[setting.path] = value } }
        return result
    }

    private static func shortcuts(in app: AppState) -> Values {
        let state = app.shortcutEditorState
        var result: Values = [stylePath: .string(state.base.rawValue)]
        for action in HotkeyAction.allCases {
            guard let key = state.bindings[action] else {
                result[shortcutPrefix + action.rawValue] = .string(ConfigSetting.Kind.noShortcut)
                continue
            }
            if let name = key.configName { result[shortcutPrefix + action.rawValue] = .string(name) }
        }
        return result
    }

    /// The default of one setting. A shortcut goes back to the one of the current style.
    static func standard(_ path: String, in app: AppState) -> TOMLNode? {
        guard path.hasPrefix(shortcutPrefix), path != stylePath else { return byPath[path]?.standard }
        let bindings = HotkeyPresetState(selecting: app.shortcutEditorState.base).bindings
        return HotkeyAction(rawValue: String(path.dropFirst(shortcutPrefix.count))).map { action in
            .string(bindings[action]?.configName ?? ConfigSetting.Kind.noShortcut)
        }
    }

    static func same(_ path: String, _ first: TOMLNode?, _ second: TOMLNode?) -> Bool {
        guard let first, let second, let kind = byPath[path]?.kind else { return false }
        return kind.normalized(first) == kind.normalized(second)
    }

    // MARK: - Changing

    /// Applies all of the changes, or throws and applies none of them.
    static func apply(_ changes: Values, in app: AppState) throws(Problem) {
        let keys = try check(changes, in: app)
        if let keys, keys.next != keys.old {
            // The only step that can fail, so it goes first
            guard app.saveShortcutEdit(keys.next, replacing: keys.old) == keys.next else {
                throw Problem(app.settingsRecoveryMessage ?? "Could not save the shortcuts. Try again.")
            }
        }

        let gaps = app.screenManager.currentGaps, tiling = app.autoTilingPreferences
        // Windows are arranged once, after the last value
        app.isApplyingProfile = true
        // Swapping or moving always needs its key, and the app turns the other one back on
        // when both go off. So the one that goes on is set first.
        let first = changes[movePath] == .boolean(true) ? movePath : swapPath
        for setting in all.filter({ $0.path == first }) + all.filter({ $0.path != first }) where changes[setting.path] != nil {
            guard let value = setting.kind.normalized(changes[setting.path]!) else { continue }
            setting.set(app, value)
        }
        app.isApplyingProfile = false
        if changes.keys.contains(where: { $0.hasPrefix("appearance.") }) { app.updateHighlightForCurrentMode() }
        app.reapplyProfileLayout(previousGaps: gaps, previousPreferences: tiling)
    }

    /// Finds everything wrong with the changes before any of them is made.
    @discardableResult
    static func check(_ changes: Values, in app: AppState) throws(Problem) -> (old: HotkeyPresetState, next: HotkeyPresetState)? {
        let layouts = Set(app.allTemplates.map(\.id))
        for path in changes.keys.sorted() {
            guard let kind = byPath[path]?.kind else { throw Problem("\(path) is not a Rapto setting.") }
            guard let value = kind.normalized(changes[path]!) else { throw Problem("\(path) must be \(kind.expectation).") }
            switch kind {
            case .layout, .layouts:
                let names = kind == .layouts(custom: true) || kind == .layouts(custom: false) ? texts(value) : [value.text ?? ""]
                if let lost = names.sorted().first(where: { ConfigSetting.Kind.layoutID($0).map(layouts.contains) == false }) {
                    throw Problem("\(path): there is no layout \"\(lost)\" on this Mac.")
                }
            default: break
            }
        }
        let swap = changes[swapPath] ?? .boolean(app.swapRequiresOption), move = changes[movePath] ?? .boolean(app.moveRequiresShift)
        if changes[swapPath] != nil || changes[movePath] != nil, swap == .boolean(false), move == .boolean(false) {
            throw Problem("\(swapPath) and \(movePath) cannot both be false. Rapto needs one of them to tell a swap from a move.")
        }
        return try newShortcuts(changes, in: app)
    }

    private static func newShortcuts(_ changes: Values, in app: AppState) throws(Problem) -> (old: HotkeyPresetState, next: HotkeyPresetState)? {
        let old = app.shortcutEditorState
        var start = old
        if let name = changes[stylePath]?.text, let style = HotkeyPresetType(rawValue: name), style != old.base {
            start = HotkeyPresetState(selecting: style)
        }
        var edits: [HotkeyAction: HotkeyBinding] = [:]
        for action in HotkeyAction.allCases {
            guard let name = changes[shortcutPrefix + action.rawValue]?.text else { continue }
            edits[action] = HotkeyBinding(configName: name) ?? .cleared
        }
        guard start != old || !edits.isEmpty else { return nil }
        let next = start.updating(edits)
        let layoutKeys = app.templateHotkeys.map { HotkeyBinding(keyCode: $0.keyCode, modifiers: $0.modifiers) }
        for action in HotkeyAction.allCases {
            guard let key = edits[action], !key.isCleared else { continue }
            let field = "\(shortcutPrefix)\(action.rawValue) (\(key.displayString))"
            if HotkeyConflictDetector.shared.isSystemCritical(key) {
                throw Problem("\(field) is reserved by macOS. Choose another shortcut.")
            }
            if let other = HotkeyAction.allCases.first(where: { $0 != action && next.bindings[$0] == key }) {
                throw Problem("\(field) is already used by \(shortcutPrefix)\(other.rawValue).")
            }
            if layoutKeys.contains(key) {
                throw Problem("\(field) is already used by a layout shortcut.")
            }
        }
        return (old, next)
    }

    // MARK: - Building the table

    private static func make(
        _ path: String, _ kind: ConfigSetting.Kind, _ standard: TOMLNode?,
        get: @escaping (AppState) -> TOMLNode?, set: @escaping (AppState, TOMLNode) -> Void
    ) -> ConfigSetting {
        ConfigSetting(path: path, kind: kind, standard: standard, get: get, set: set)
    }

    private static func flag(_ path: String, _ key: ReferenceWritableKeyPath<AppState, Bool>, _ standard: Bool) -> ConfigSetting {
        make(path, .flag, .boolean(standard), get: { .boolean($0[keyPath: key]) }, set: { app, value in
            let flag = value == .boolean(true)
            if app[keyPath: key] != flag { app[keyPath: key] = flag }
        })
    }

    private static func choice<Choice: RawRepresentable & CaseIterable>(
        _ path: String, _ key: ReferenceWritableKeyPath<AppState, Choice>, _ standard: Choice
    ) -> ConfigSetting where Choice.RawValue == String {
        make(path, .choice(Choice.allCases.map(\.rawValue)), .string(standard.rawValue),
             get: { .string($0[keyPath: key].rawValue) },
             set: { app, value in
                 if let next = value.text.flatMap(Choice.init(rawValue:)), app[keyPath: key].rawValue != next.rawValue {
                     app[keyPath: key] = next
                 }
             })
    }

    private static func number(
        _ path: String, _ key: ReferenceWritableKeyPath<AppState, CGFloat>, _ range: ClosedRange<Double>, _ standard: Double
    ) -> ConfigSetting {
        make(path, .number(range), .number(standard), get: { .number(Double($0[keyPath: key])) }, set: { app, value in
            if let next = value.number, app[keyPath: key] != CGFloat(next) { app[keyPath: key] = CGFloat(next) }
        })
    }

    private static func range(_ range: ClosedRange<Int>) -> ClosedRange<Int64> {
        Int64(range.lowerBound)...Int64(range.upperBound)
    }

    private static func name(of mode: TilingMode) -> SettingsProfile.Mode {
        switch mode {
        case .none: .none
        case .manualAssignment: .manual
        case .autoTiling: .autoTiling
        case .dragSnap: .dragSnap
        }
    }

    private static func names(_ list: some Sequence<String>) -> TOMLNode { .array(list.sorted().map(TOMLNode.string)) }
    private static func names(_ ids: [UUID]) -> TOMLNode { names(ids.map(ConfigSetting.Kind.layoutName)) }
    private static func ids(_ value: TOMLNode) -> Set<UUID> { Set(texts(value).compactMap(ConfigSetting.Kind.layoutID)) }
    private static func texts(_ value: TOMLNode) -> Set<String> {
        guard case .array(let items) = value else { return [] }
        return Set(items.compactMap(\.text))
    }

    private static func setWindowFlow(_ value: Any?, _ key: String, in app: AppState) {
        app.layoutManager.storageDefaults.set(value, forKey: key)
        if app.didCreateWindowFlow { app.windowFlow.loadSavedLook() }
    }
}

private extension TOMLNode {
    nonisolated var text: String? {
        if case .string(let text) = self { text } else { nil }
    }
}
