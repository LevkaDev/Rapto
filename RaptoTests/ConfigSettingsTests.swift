import AppKit
import Testing
@testable import Rapto

@MainActor
@Suite("Settings of the file and the command line")
struct ConfigSettingsTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func isolatedApp() -> AppState {
        AppState(startServices: false, customTemplateStorage: CustomTemplateStorage(storageDirectory: root))
    }

    private func message(_ changes: ConfigSettings.Values, in app: AppState) -> String? {
        do throws(ConfigSetting.Problem) { try ConfigSettings.check(changes, in: app); return nil } catch { return error.message }
    }

    @Test("Every setting has a value the file can hold and take back")
    func complete() {
        let app = isolatedApp()
        let values = ConfigSettings.values(in: app)
        #expect(ConfigSettings.all.count == 113)
        #expect(Set(values.keys) == Set(ConfigSettings.all.map(\.path)))
        for setting in ConfigSettings.all {
            #expect(setting.kind.normalized(values[setting.path]!) != nil, "\(setting.path)")
            #expect(ConfigSettings.standard(setting.path, in: app) != nil, "\(setting.path)")
        }
    }

    @Test("The defaults are the ones a fresh app starts with")
    func standards() {
        let app = isolatedApp()
        let values = ConfigSettings.values(in: app)
        // The passthrough list gets its default while saved settings are loaded, which a test skips
        for setting in ConfigSettings.all where setting.path != "apps.passthrough" {
            #expect(ConfigSettings.same(setting.path, values[setting.path], ConfigSettings.standard(setting.path, in: app)),
                    "\(setting.path): \(values[setting.path]!)")
        }
    }

    @Test("Every setting changes the app and nothing else")
    func changes() throws {
        let app = isolatedApp()
        let zones = [Zone(relativeFrame: CGRect(x: 0, y: 0, width: 1, height: 1), fillOrder: 0)]
        let custom = GridTemplate(name: "Mine", icon: "square", zones: zones)
        app.customTemplates = [custom]
        let own: [String: TOMLNode] = [
            "general.defaultLayoutForNewSpaces": .string("custom:\(custom.id.uuidString)"),
            "focusMode.zone": .table(["x": .float(0.125.bitPattern), "y": .integer(0), "width": .float(0.75.bitPattern), "height": .integer(1)]),
            "appearance.windowGap": .integer(10), "appearance.screenEdgeGap": .float(2.5.bitPattern),
            "appearance.highlightBorderWidth": .integer(5), "appearance.highlightColor": .string("#11223380"),
            "autoTiling.maxWindows": .integer(3),
            "layouts.hidden": .array([.string("quarters"), .string("full")]),
            "dragSnap.topBarLayouts": .array([.string("custom:\(custom.id.uuidString)")]),
            "apps.ignored": .array([.string("com.example.one")]), "apps.passthrough": .array([.string("com.example.two")])
        ]
        // macOS keeps this one, so a test only checks that it leaves the login items alone
        for setting in ConfigSettings.all where setting.path != "general.launchAtLogin" && !setting.path.hasPrefix("shortcuts.") {
            let before = ConfigSettings.values(in: app)
            var next = own[setting.path]
            if next == nil, case .boolean(let flag)? = before[setting.path] { next = .boolean(!flag) }
            if next == nil, case .choice(let names) = setting.kind { next = names.map(TOMLNode.string).first { $0 != before[setting.path] } }
            if next == nil { next = .string(before[setting.path] == .string("quarters") ? "full" : "quarters") }
            var change = [setting.path: next!]
            if setting.path == "dragging.swapRequiresOption" { change["dragging.moveRequiresShift"] = .boolean(true) }
            if setting.path == "dragging.moveRequiresShift" { change = [setting.path: .boolean(false), "dragging.swapRequiresOption": .boolean(true)] }
            try ConfigSettings.apply(change, in: app)
            let after = ConfigSettings.values(in: app)
            for (path, value) in after {
                #expect(ConfigSettings.same(path, value, change[path] ?? before[path]), "\(setting.path) → \(path)")
            }
        }
        #expect(!app.isApplyingProfile)
    }

    @Test("One wrong value stops the whole change")
    func refused() {
        let app = isolatedApp()
        let good: ConfigSettings.Values = ["general.showsHints": .boolean(false)]
        for (path, value, text) in [
            ("general.showsHint", TOMLNode.boolean(true), "not a Rapto setting"),
            ("general.showsHints", .string("no"), "true or false"),
            ("appearance.windowGap", .integer(25), "a number from 0 to 24"),
            ("desktopsBar.style", .string("Dark"), "\"dark\", \"glass\" or \"plain\""),
            ("autoTiling.layouts.2", .string("none"), "a layout"),
            ("autoTiling.layouts.2", .string("custom:\(UUID().uuidString)"), "no layout"),
            ("dragSnap.topBarLayouts", .array([.string("custom:\(UUID().uuidString)")]), "no layout"),
            ("appearance.highlightColor", .string("#12345"), "#RRGGBB"),
            ("shortcuts.focus_left", .string("cmd-q"), "reserved"),
            ("shortcuts.focus_left", .string("left"), "a shortcut"),
            ("dragging.swapRequiresOption", .boolean(false), "cannot both be false")
        ] {
            let changes = good.merging([path: value]) { $1 }
            #expect(message(changes, in: app)?.contains(text) == true, "\(path): \(message(changes, in: app) ?? "accepted")")
            #expect(throws: ConfigSetting.Problem.self) { try ConfigSettings.apply(changes, in: app) }
            #expect(app.showsHints)
        }
    }

    @Test("Shortcuts change together, so two of them can be exchanged")
    func shortcuts() throws {
        let app = isolatedApp()
        let before = ConfigSettings.values(in: app)
        let left = before["shortcuts.focus_left"]!, right = before["shortcuts.focus_right"]!
        #expect(message(["shortcuts.focus_left": right], in: app)?.contains("already used by shortcuts.focus_right") == true)
        try ConfigSettings.apply(["shortcuts.focus_left": right, "shortcuts.focus_right": left], in: app)
        #expect(ConfigSettings.values(in: app)["shortcuts.focus_left"] == right)
        #expect(ConfigSettings.standard("shortcuts.focus_left", in: app) == left)

        try ConfigSettings.apply(["shortcuts.style": .string("Vim Style"), "shortcuts.open_overlay": .string("disabled")], in: app)
        let vim = HotkeyPreset.vimStyle.bindings
        #expect(app.shortcutEditorState.bindings[.focusLeft] == vim[.focusLeft])
        #expect(app.shortcutEditorState.bindings[.openOverlay] == nil)
        #expect(app.shortcutEditorState.base == .vimStyle)
    }

    @Test("Shortcut names forgive the order of modifiers and cover keys without a name")
    func shortcutNames() {
        #expect(HotkeyBinding(configName: "shift-ctrl-Left") == HotkeyBinding(profileName: "ctrl-shift-left"))
        #expect(HotkeyBinding(configName: "f5") == HotkeyBinding(profileName: "f5"))
        let odd = HotkeyBinding(configName: "ctrl-alt-keycode-10")
        #expect(odd?.keyCode == 10 && odd?.configName == "ctrl-alt-keycode-10")
        for name in ["left", "ctrl-ctrl-a", "ctrl-", "", "keycode-10", "ctrl-keycode-0", "hyper-a"] {
            #expect(HotkeyBinding(configName: name) == nil, "\(name)")
        }
        for style in [HotkeyPresetType.rapto, .vimStyle] {
            for key in HotkeyPreset.preset(for: style).bindings.values {
                #expect(key.configName.flatMap(HotkeyBinding.init(configName:)) == key)
            }
        }
    }

    @Test("A color keeps its system name or its sRGB look")
    func colors() {
        #expect(NSColor.systemBlue.configName == "blue" && NSColor.controlAccentColor.configName == "accent")
        #expect(NSColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1).configName == "#FF8000")
        #expect(NSColor.named(configName: "#ff800080")?.configName == "#FF800080")
        #expect(ConfigSettings.same("appearance.highlightColor", .string("#ff0000"), .string("#FF0000FF")))
    }

    @Test("Values given as words in Terminal")
    func words() {
        func value(_ path: String, _ words: String...) -> TOMLNode? { ConfigSettings.byPath[path]?.kind.value(from: words) }
        #expect(value("general.showsHints", "false") == .boolean(false))
        #expect(value("general.showsHints", "off") == nil)
        #expect(value("appearance.windowGap", "8") == .integer(8))
        #expect(value("appearance.windowGap", "nan") == nil)
        #expect(value("apps.ignored", "b.app", "a.app") == .array([.string("a.app"), .string("b.app")]))
        #expect(value("apps.ignored", "[]") == .array([]))
        #expect(value("focusMode.zone", "0.1", "0", "0.8", "1") == ConfigSetting.Kind.zone(CGRect(x: 0.1, y: 0, width: 0.8, height: 1)))
        #expect(value("focusMode.zone", "0.5", "0", "0.8", "1") == nil)
        #expect(value("focusMode.zone", "full") == .string("full"))
    }
}
