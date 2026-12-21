#if DEBUG
import Foundation
import Testing
@testable import Rapto

/// Deterministic registration and delivery without global keyboard access.
@MainActor
final class TestHotkeys {
    var held: [HotkeyBinding: UInt32] = [:]
    var rejected: Set<HotkeyBinding> = []
    var stuck: Set<HotkeyBinding> = []
    struct Request: Equatable {
        let key: HotkeyBinding
        let exclusive: Bool
    }

    var requests: [Request] = []
    var released: [HotkeyBinding] = []
    var onRequest: ((HotkeyBinding) -> Void)?

    func register(_ key: HotkeyBinding, exclusive: Bool) -> DirectionalHotkeys.Registration? {
        requests.append(Request(key: key, exclusive: exclusive))
        onRequest?(key)
        guard held[key] == nil, !rejected.contains(key) else { return nil }
        let id = UInt32(requests.count)
        held[key] = id
        return .init(id: id) { [self] in
            guard held[key] == id, !stuck.contains(key) else { return false }
            held[key] = nil
            released.append(key)
            return true
        }
    }

    func install(_ preset: HotkeyPreset, on manager: HotkeyManager,
                 pressed: @escaping (DirectionalHotkeys.Family, HotkeyManager.SwapDirection) -> Void = { _, _ in }) {
        manager.directionalRegisterOverride = register
        for family in DirectionalHotkeys.Family.allCases {
            manager.directional.set(family, from: preset, suspended: manager.isSuspended,
                                    register: manager.registerDirection) { pressed(family, $0) }
        }
    }
}

@MainActor
@Suite("Directional shortcut registration")
struct DirectionalHotkeyTests {
    private let manager = HotkeyManager()
    private let keys = TestHotkeys()
    private var directions: DirectionalHotkeys { manager.directional }
    private let first = HotkeyBinding(keyCode: 0x4F, modifiers: 0)
    private let second = HotkeyBinding(keyCode: 0x50, modifiers: 0)

    @Test("The editor flags every conflicting direction and clears both warnings after repair")
    func conflictWarnings() {
        var preset = HotkeyPreset.rapto
        #expect(DirectionalHotkeys.conflictingBindings(in: preset).isEmpty)
        preset.bindings[.focusUp] = first
        preset.bindings[.moveLeft] = first
        preset.bindings[.swapDown] = first
        #expect(DirectionalHotkeys.conflictingBindings(in: preset) == [.focusUp: first, .moveLeft: first, .swapDown: first])
        preset.bindings[.swapDown] = nil
        #expect(DirectionalHotkeys.conflictingBindings(in: preset) == [.focusUp: first, .moveLeft: first])
        preset.bindings[.moveLeft] = second
        #expect(DirectionalHotkeys.conflictingBindings(in: preset).isEmpty)
    }

    @Test("Each saved conflict lists just the commands sharing that key in a stable order")
    func conflictNames() {
        var preset = HotkeyPreset.rapto
        preset.bindings[.moveUp] = first
        preset.bindings[.focusLeft] = first
        preset.bindings[.swapRight] = first
        preset.bindings[.focusUp] = second
        preset.bindings[.moveDown] = second
        let rows = ShortcutRowsContext(conflicts: DirectionalHotkeys.conflictingBindings(in: preset))
        let shared = ["Focus Left", "Swap Right", "Move Up"]
        #expect(rows.conflictNames(for: .moveUp) == shared)
        #expect(rows.conflictNames(for: .focusLeft) == shared)
        #expect(rows.conflictNames(for: .swapRight) == shared)
        #expect(rows.conflictNames(for: .moveDown) == ["Focus Up", "Move Down"])
        #expect(rows.conflictNames(for: .focusRight).isEmpty)
    }

    @Test("Duplicates within and across families never register, even during a partial setup or resume")
    func conflictingDirections() throws {
        var preset = HotkeyPreset.rapto
        preset.bindings[.focusLeft] = first
        preset.bindings[.swapRight] = first
        preset.bindings[.moveUp] = second
        preset.bindings[.moveDown] = second
        let unaffected = try #require(preset.bindings[.focusRight])
        var received: [String] = []
        manager.directionalRegisterOverride = keys.register
        for family in [DirectionalHotkeys.Family.swap, .move, .focus, .swap, .move] {
            directions.set(family, from: preset, suspended: false, register: keys.register) {
                received.append("\(family)-\($0)")
            }
        }
        #expect(keys.requests.count == 8)
        #expect(!directions.matches(preset))
        for _ in 0..<2 {
            #expect(keys.held.count == 8)
            #expect(keys.held[first] == nil && keys.held[second] == nil)
            #expect(directions.dispatch(id: try #require(keys.held[unaffected])))
            manager.suspendHotkeys()
            manager.resumeHotkeys()
        }
        #expect(received == ["focus-right", "focus-right"])
        #expect(!keys.requests.contains { $0.key == first || $0.key == second })
    }

    @Test("A partial refresh cannot route a shared key to the wrong family")
    func partialRefresh() throws {
        var received: [String] = []
        keys.install(.rapto, on: manager) { received.append("\($0)-\($1)") }
        let key = try #require(HotkeyPreset.rapto.bindings[.focusLeft])
        let oldID = try #require(keys.held[key])
        var exchanged = HotkeyPreset.rapto
        exchanged.bindings[.focusLeft] = exchanged.bindings[.swapRight]
        exchanged.bindings[.swapRight] = key
        directions.set(.swap, from: exchanged, suspended: false, register: keys.register) { _ in
            Issue.record("Ambiguous shortcut dispatched")
        }
        #expect(keys.held[key] == nil)
        #expect(!directions.dispatch(id: oldID))
        directions.set(.swap, from: .rapto, suspended: false, register: keys.register) { _ in }
        #expect(directions.matches(.rapto))
        #expect(directions.dispatch(id: try #require(keys.held[key])))
        #expect(received == ["focus-left"])
    }

    @Test("A failed unregister cannot route an old ID to a conflicting shortcut")
    func staleRegistration() throws {
        let key = try #require(HotkeyPreset.rapto.bindings[.focusLeft])
        keys.install(.rapto, on: manager) { _, _ in Issue.record("Stale shortcut dispatched") }
        let id = try #require(keys.held[key])
        var preset = HotkeyPreset.rapto
        preset.bindings[.moveRight] = key
        keys.stuck.insert(key)
        directions.set(.move, from: preset, suspended: false, register: keys.register) { _ in
            Issue.record("Stale shortcut moved a window")
        }
        #expect(keys.held[key] == id && !directions.dispatch(id: id))
        #expect(!directions.matches(preset))
        keys.stuck.removeAll()
        manager.suspendHotkeys()
        manager.resumeHotkeys()
        #expect(keys.held[key] == nil && !directions.dispatch(id: id))
    }

    @Test("A profile cannot introduce a duplicate or treat an incomplete preset as active")
    func conflictingReplacement() throws {
        var duplicate = HotkeyPreset.rapto
        duplicate.bindings[.focusUp] = duplicate.bindings[.swapDown]
        keys.install(.rapto, on: manager)
        let original = keys.held
        let rejected = directions.replace(.rapto, with: duplicate, register: keys.register) {
            Issue.record("Stored a conflicting shortcut")
            return true
        }
        #expect(rejected == .unavailable && keys.held == original && directions.matches(.rapto))
        directions.reset()
        keys.install(duplicate, on: manager)
        let repair = directions.replace(duplicate, with: .rapto, register: keys.register) {
            Issue.record("Stored changes without verifying the prior registrations")
            return true
        }
        #expect(repair == .unavailable && !directions.matches(duplicate))
    }

    @Test("A restored conflict stays editable and clearing one assignment reactivates the other",
          arguments: [HotkeyPresetType.rapto, .vimStyle], [false, true])
    func restoredConflict(base: HotkeyPresetType, profileCopy: Bool) async throws {
        let source = TestDefaults(prefix: "shortcut-source")
        let target = TestDefaults(prefix: "shortcut-target")
        let root = URL(fileURLWithPath: source.name, isDirectory: true)
        defer {
            source.remove()
            target.remove()
            try? FileManager.default.removeItem(at: root)
        }
        let paths = RaptoStoragePaths(applicationSupport: root, build: .debug)
        let original = HotkeyPresetStorage(userDefaults: source.defaults)
        let key = try #require(HotkeyPreset.preset(for: base).bindings[.swapRight])
        original.savePresetType(.custom)
        original.saveBasePresetType(base)
        original.saveCustomBindings([.focusLeft: key])
        let bytes = try #require(source.defaults.data(forKey: "customHotkeyBindings"))
        let data: Data
        if profileCopy {
            let copy = try await ProfileSafetyCopy(defaults: source.defaults, paths: paths).prepare()
            data = try Data(contentsOf: copy.url)
        } else {
            data = try SettingsBackupPanels.exportData(from: source.defaults, paths: paths)
        }
        let archive = try SettingsBackup.read(data)
        try SettingsBackup.apply(archive, to: target.defaults, templatesFile: paths.templatesFile)
        let store = HotkeyPresetStorage(userDefaults: target.defaults)
        let restored = store.loadState()
        #expect(restored.bindings[.focusLeft] == key && restored.bindings[.swapRight] == key)
        keys.install(restored.preset, on: manager)
        #expect(keys.held.count == 10 && keys.held[key] == nil)
        #expect(target.defaults.data(forKey: "customHotkeyBindings") == bytes)

        let repaired = restored.updating([.focusLeft: .cleared])
        try #require(store.save(repaired, replacing: restored) == .saved)
        directions.reset()
        var received: [String] = []
        keys.install(store.loadCurrentPreset(), on: manager) { received.append("\($0)-\($1)") }
        #expect(directions.matches(repaired.preset))
        #expect(directions.dispatch(id: try #require(keys.held[key])))
        #expect(received == ["swap-right"])
    }

    @Test("An exchange across families retains both IDs and dispatches the new actions after resume")
    func exchange() throws {
        var received: [String] = []
        keys.install(.rapto, on: manager) { received.append("\($0)-\($1)") }
        let initial = keys.held
        try #require(initial.count == 12)
        var new = HotkeyPreset.rapto
        let a = try #require(new.bindings[.focusLeft])
        let b = try #require(new.bindings[.moveUp])
        new.bindings[.focusLeft] = b
        new.bindings[.moveUp] = a
        let result = directions.replace(.rapto, with: new, register: keys.register) { true }
        #expect(result == nil)
        #expect(keys.held == initial && keys.requests.count == 12 && keys.released.isEmpty)
        for _ in 0..<2 {
            #expect(directions.dispatch(id: try #require(keys.held[a])))
            #expect(directions.dispatch(id: try #require(keys.held[b])))
            manager.suspendHotkeys()
            #expect(keys.held.isEmpty)
            manager.resumeHotkeys()
            #expect(directions.matches(new))
        }
        #expect(received == ["move-up", "focus-left", "move-up", "focus-left"])
    }

    @Test("A newly enabled family keeps its callback and exclusive registration on resume")
    func enable() throws {
        let empty = HotkeyPreset(type: .custom, bindings: [:])
        var count = 0
        keys.install(empty, on: manager) { family, direction in
            if family == .swap && direction == .right { count += 1 }
        }
        let next = HotkeyPreset(type: .custom, bindings: [.swapRight: first])
        #expect(directions.replace(empty, with: next, register: keys.register) { true } == nil)
        manager.suspendHotkeys()
        manager.resumeHotkeys()
        #expect(keys.requests.map(\.exclusive) == [true, true])
        #expect(directions.dispatch(id: try #require(keys.held[first])))
        #expect(count == 1)
        #expect(directions.replace(next, with: empty, register: keys.register) { true } == nil)
        #expect(keys.held.isEmpty && directions.matches(empty))
    }

    @Test("A failed second reservation releases only the new key and never calls persistence")
    func busy() {
        keys.install(.rapto, on: manager)
        let old = keys.held
        var next = HotkeyPreset.rapto
        next.bindings[.focusLeft] = first
        next.bindings[.moveUp] = second
        keys.rejected.insert(second)
        keys.onRequest = { _ in #expect(self.keys.released.isEmpty) }
        let failure = directions.replace(.rapto, with: next, register: keys.register) {
            Issue.record("Unexpected write")
            return true
        }
        keys.onRequest = nil
        #expect(failure == .registration(second))
        #expect(keys.released == [first])
        #expect(keys.held == old && directions.matches(.rapto))
    }

    @Test("If removing an old shortcut fails, restore earlier removals and verify every registration")
    func releaseFailure() throws {
        keys.install(.rapto, on: manager)
        let old = keys.held
        var next = HotkeyPreset.rapto
        let a = try #require(next.bindings[.focusLeft])
        let b = try #require(next.bindings[.focusRight])
        next.bindings[.focusLeft] = first
        next.bindings[.focusRight] = nil
        keys.stuck.insert(b)
        let failure = directions.replace(.rapto, with: next, register: keys.register) {
            Issue.record("Unexpected write")
            return true
        }
        #expect(failure == .recovery)
        #expect(keys.held[a] != old[a] && keys.held[b] == old[b])
        #expect(keys.released == [a, first] && !directions.matches(.rapto))
        keys.stuck.removeAll()
        manager.suspendHotkeys()
        manager.resumeHotkeys()
        #expect(directions.matches(.rapto))
    }

    @Test("Partial startup or resume cannot be mistaken for a complete active preset")
    func incomplete() throws {
        let key = try #require(HotkeyPreset.rapto.bindings[.swapRight])
        keys.rejected.insert(key)
        keys.install(.rapto, on: manager)
        #expect(!directions.matches(.rapto))
        #expect(directions.unavailable.mapValues(\.key) == [.swapRight: key])
        #expect(directions.replace(.rapto, with: .vimStyle, register: keys.register) { true } == .unavailable)
        manager.suspendHotkeys()
        let count = keys.requests.count
        directions.retry(.swapRight, key: key, register: keys.register)
        #expect(directions.unavailable.isEmpty && keys.requests.count == count)
        keys.rejected.removeAll()
        manager.resumeHotkeys()
        #expect(directions.unavailable.isEmpty && directions.matches(.rapto))
    }

    @Test("An unavailable direction names its layout until the layout shortcut is cleared")
    func layoutConflictMessage() throws {
        let key = try #require(HotkeyPreset.rapto.bindings[.focusLeft])
        let ownID = EditableHotkeyRow.rowID(for: .focusLeft)
        let layout = PredefinedTemplates.halvesVertical
        let layoutID = TemplateShortcutRow.rowID(for: layout.id)
        let own = RaptoShortcut(rowID: ownID, name: "Focus Left", binding: key)
        var rows = ShortcutRowsContext(shortcuts: [
            own,
            RaptoShortcut(rowID: layoutID, name: layout.name, binding: key)
        ])
        keys.rejected.insert(key)
        keys.install(.rapto, on: manager)
        let issue = try #require(directions.unavailable[.focusLeft])
        let requests = keys.requests
        let message = rows.retryMessage(for: .focusLeft, key: issue.key)
        #expect(message == "This shortcut is already used by “Halves Vertical” in Rapto.")
        #expect(message == HotkeyConflictDetector.shared.blockReason(
            for: key, rowID: ownID, current: key, shortcuts: rows.shortcuts
        ))

        rows.shortcuts[1] = RaptoShortcut(rowID: layoutID, name: "Reading", binding: key)
        #expect(rows.retryMessage(for: .focusLeft, key: issue.key).contains("“Reading”"))
        rows.shortcuts.removeLast()
        #expect(rows.retryMessage(for: .focusLeft, key: issue.key) ==
            "This shortcut is unavailable. If another app is using it, free it and try again.")
        #expect(keys.requests == requests && directions.unavailable[.focusLeft] == issue)
        keys.rejected.remove(key)
        directions.retry(.focusLeft, key: key, register: keys.register)
        #expect(directions.unavailable.isEmpty && directions.matches(.rapto))
    }

    @Test("A retry ignores stale rows and conflicts and routes only the recovered action")
    func retry() throws {
        let focus = try #require(HotkeyPreset.rapto.bindings[.focusUp])
        let move = try #require(HotkeyPreset.rapto.bindings[.moveRight])
        keys.rejected = [focus, move]
        var received: [String] = []
        keys.install(.rapto, on: manager) { received.append("\($0)-\($1)") }
        #expect(directions.unavailable.mapValues(\.key) == [.focusUp: focus, .moveRight: move])
        var duplicate = HotkeyPreset.rapto
        duplicate.bindings[.swapDown] = focus
        directions.set(.swap, from: duplicate, suspended: false, register: keys.register) { _ in }
        #expect(directions.unavailable.mapValues(\.key) == [.moveRight: move])
        let count = keys.requests.count
        directions.retry(.focusUp, key: focus, register: keys.register)
        directions.retry(.moveRight, key: focus, register: keys.register)
        #expect(keys.requests.count == count)
        directions.set(.swap, from: .rapto, suspended: false, register: keys.register) { _ in }
        #expect(directions.unavailable.mapValues(\.key) == [.focusUp: focus, .moveRight: move])
        keys.rejected.removeAll()
        directions.retry(.focusUp, key: focus, register: keys.register)
        #expect(directions.unavailable.mapValues(\.key) == [.moveRight: move] && keys.held[move] == nil)
        #expect(directions.dispatch(id: try #require(keys.held[focus])))
        #expect(received == ["focus-up"])
        directions.set(.move, from: .rapto, suspended: false, register: keys.register) { _ in }
        #expect(directions.unavailable.isEmpty && directions.matches(.rapto))
    }

    @Test("Retry restores just the missing shortcut after each kind of suspension",
          arguments: ["pause", "recording", "passthrough"])
    func retryAfterResume(_ reason: String) throws {
        let app = AppState(startServices: false)
        let manager = app.hotkeyManager
        let original = app.shortcutEditorState
        let before = app.saveShortcutEdit(original.updating([.focusLeft: first]), replacing: original)
        try #require(before.bindings[.focusLeft] == first)
        let key = first
        keys.install(before.preset, on: manager)
        switch reason {
        case "pause":
            app.isPaused = true
            app.checkPassthroughState()
        case "recording":
            app.isRecordingShortcut = true
        default:
            app.passthroughApps = ["example.terminal"]
            app.checkPassthroughState(frontmostBundleID: "example.terminal")
        }
        try #require(manager.isSuspended && keys.held.isEmpty)
        keys.rejected.insert(key)
        app.isPaused = false
        app.isRecordingShortcut = false
        app.checkPassthroughState(frontmostBundleID: "example.editor")
        let missing = DirectionalHotkeys.Unavailable(key: key, needsRestart: false)
        try #require(!manager.isSuspended && manager.directional.unavailable == [.focusLeft: missing])
        let held = keys.held
        let count = keys.requests.count
        let released = keys.released
        try #require(held.count == 11)
        app.retryShortcut(.focusLeft, key: key)
        #expect(manager.directional.unavailable == [.focusLeft: missing] && keys.held == held)
        keys.rejected.remove(key)
        app.retryShortcut(.focusLeft, key: key)
        #expect(manager.directional.unavailable.isEmpty && manager.directional.matches(before.preset))
        app.retryShortcut(.focusLeft, key: key)
        #expect(keys.requests.count == count + 2 && keys.released == released)
        #expect(keys.requests.suffix(2).allSatisfy { $0.key == key && !$0.exclusive })
        #expect(keys.held.filter { $0.key != key } == held)
        #expect(app.shortcutEditorState == before)
    }

    @Test("Switching apps during recording and recovering settings both prevent a retry")
    func overlappingSuspensions() throws {
        let app = AppState(startServices: false)
        keys.install(.rapto, on: app.hotkeyManager)
        let key = try #require(HotkeyPreset.rapto.bindings[.focusLeft])
        app.passthroughApps = ["example.terminal"]
        keys.rejected.insert(key)
        app.checkPassthroughState(frontmostBundleID: "example.terminal")
        app.isRecordingShortcut = true
        app.checkPassthroughState(frontmostBundleID: "example.editor")
        app.retryShortcut(.focusLeft, key: key)
        #expect(app.hotkeyManager.isSuspended && keys.requests.count == 12 && keys.held.isEmpty)
        app.isRecordingShortcut = false
        #expect(app.hotkeyManager.directional.unavailable[.focusLeft]?.key == key)
        keys.rejected.removeAll()
        let count = keys.requests.count
        app.shortcutRecoveryState = app.shortcutEditorState
        app.retryShortcut(.focusLeft, key: key)
        app.shortcutRecoveryState = nil
        app.settingsImportState = .awaitingRestart
        app.retryShortcut(.focusLeft, key: key)
        #expect(keys.requests.count == count && keys.held[key] == nil)
    }

    @Test("A failed unregister blocks dispatch and requests a restart instead of another registration")
    func uncertainOnResume() throws {
        let app = AppState(startServices: false)
        keys.install(.rapto, on: app.hotkeyManager)
        let manager = app.hotkeyManager
        let key = try #require(HotkeyPreset.rapto.bindings[.focusLeft])
        let oldID = try #require(keys.held[key])
        keys.stuck.insert(key)
        manager.suspendHotkeys()
        manager.resumeHotkeys()
        #expect(!manager.directional.dispatch(id: oldID))
        #expect(manager.directional.unavailable[.focusLeft]?.needsRestart == true)
        let count = keys.requests.count
        app.retryShortcut(.focusLeft, key: key)
        #expect(keys.requests.count == count)
        keys.stuck.remove(key)
        manager.suspendHotkeys()
        manager.resumeHotkeys()
        #expect(manager.directional.unavailable.isEmpty && manager.directional.matches(.rapto))
    }

    @Test("Rollback must detect a competing owner even if the original key was shared")
    func interruptedRestore() throws {
        keys.install(.rapto, on: manager)
        let a = try #require(HotkeyPreset.rapto.bindings[.focusLeft])
        var next = HotkeyPreset.rapto
        next.bindings[.focusLeft] = nil
        let failure = directions.replace(.rapto, with: next, register: { key, exclusive in
            if key == a && exclusive { return nil }
            return keys.register(key, exclusive: exclusive)
        }, persist: { false })
        #expect(failure == .recovery && !directions.matches(.rapto))
    }

    @Test("Resetting a preset frees keys previously assigned to a different family")
    func reset() {
        var old = HotkeyPreset.rapto
        old.bindings[.focusLeft] = HotkeyPreset.rapto.bindings[.swapLeft]
        old.bindings[.swapLeft] = HotkeyPreset.rapto.bindings[.focusLeft]
        keys.install(old, on: manager)
        directions.reset()
        keys.install(.rapto, on: manager)
        #expect(keys.released.count == 12 && directions.matches(.rapto))
    }
}
#endif
