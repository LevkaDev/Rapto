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
    /// Keys another process has registered exclusively. As on macOS, only a second exclusive
    /// registration fails. A shared one succeeds.
    var ownedElsewhere: Set<HotkeyBinding> = []
    /// Fail only the shared registration, or only the release of an exclusive one.
    var rejectedShared: Set<HotkeyBinding> = []
    var stuckExclusive: Set<HotkeyBinding> = []
    /// Which of the registrations held now are exclusive
    var heldExclusively: Set<HotkeyBinding> = []
    struct Request: Equatable {
        let key: HotkeyBinding
        let exclusive: Bool
    }

    var requests: [Request] = []
    var released: [HotkeyBinding] = []
    /// Where the two histories stood when `install` finished. Installing probes every key, so
    /// what a test does afterwards is counted from here. The histories themselves stay whole.
    private var installed = (requests: 0, released: 0)
    var requestsSinceInstall: [Request] { Array(requests.dropFirst(installed.requests)) }
    var releasedSinceInstall: [HotkeyBinding] { Array(released.dropFirst(installed.released)) }
    var onRequest: ((HotkeyBinding) -> Void)?

    func register(_ key: HotkeyBinding, exclusive: Bool) -> DirectionalHotkeys.Registration? {
        requests.append(Request(key: key, exclusive: exclusive))
        onRequest?(key)
        guard held[key] == nil, !rejected.contains(key),
              !(exclusive && ownedElsewhere.contains(key)),
              !(!exclusive && rejectedShared.contains(key)) else { return nil }
        let id = UInt32(requests.count)
        held[key] = id
        if exclusive { heldExclusively.insert(key) }
        return .init(id: id) { [self] in
            guard held[key] == id, !stuck.contains(key),
                  !(exclusive && stuckExclusive.contains(key)) else { return false }
            held[key] = nil
            heldExclusively.remove(key)
            released.append(key)
            return true
        }
    }

    /// One ID per request for a key, in order, whether the request succeeded or not. An ID
    /// of a refused request was never registered. `held` has the one in use.
    func ids(for key: HotkeyBinding) -> [UInt32] {
        requests.indices.filter { requests[$0].key == key }.map { UInt32($0 + 1) }
    }

    func install(_ preset: HotkeyPreset, on manager: HotkeyManager,
                 pressed: @escaping (DirectionalHotkeys.Family, HotkeyManager.SwapDirection) -> Void = { _, _ in }) {
        manager.directionalRegisterOverride = register
        for family in DirectionalHotkeys.Family.allCases {
            manager.directional.set(family, from: preset, suspended: manager.isSuspended,
                                    register: manager.registerDirection) { pressed(family, $0) }
        }
        installed = (requests.count, released.count)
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
        // Eight keys are unique: each is probed and then registered once. The two shared by
        // several actions are never requested at all.
        #expect(keys.requests.count == 16 && keys.requests.filter { !$0.exclusive }.count == 8)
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
        #expect(keys.held == initial && keys.requestsSinceInstall.isEmpty && keys.releasedSinceInstall.isEmpty)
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
        keys.onRequest = { _ in #expect(self.keys.releasedSinceInstall.isEmpty) }
        let failure = directions.replace(.rapto, with: next, register: keys.register) {
            Issue.record("Unexpected write")
            return true
        }
        keys.onRequest = nil
        #expect(failure == .registration(second))
        #expect(keys.releasedSinceInstall == [first])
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
        #expect(keys.releasedSinceInstall == [a, first] && !directions.matches(.rapto))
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
        // The refused retry was one probe. The successful one was a probe, released, and the
        // shared registration. The third call found the key active and requested nothing.
        #expect(Array(keys.requests.suffix(from: count)) == [
            .init(key: key, exclusive: true), .init(key: key, exclusive: true), .init(key: key, exclusive: false)
        ])
        #expect(keys.released == released + [key] && keys.heldExclusively.isEmpty)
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
        #expect(app.hotkeyManager.isSuspended && keys.requestsSinceInstall.isEmpty && keys.held.isEmpty)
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

    @Test("A key another process holds for itself is shown as unavailable at start, on resume and on retry")
    func heldByAnotherProcess() throws {
        let key = try #require(HotkeyPreset.rapto.bindings[.focusLeft])
        let other = try #require(HotkeyPreset.rapto.bindings[.focusRight])
        let missing = DirectionalHotkeys.Unavailable(key: key, needsRestart: false)
        var received: [String] = []
        keys.ownedElsewhere = [key]
        keys.install(.rapto, on: manager) { received.append("\($0)-\($1)") }
        // The assignment is still there to see. It is not in use, and nothing was taken for it.
        #expect(directions.unavailable == [.focusLeft: missing] && !directions.matches(.rapto))
        #expect(keys.held.count == 11 && keys.held[key] == nil && keys.heldExclusively.isEmpty)
        #expect(keys.requests.filter { $0.key == key } == [.init(key: key, exclusive: true)])
        #expect(!directions.dispatch(id: try #require(keys.ids(for: key).last)))

        manager.suspendHotkeys()
        manager.resumeHotkeys()
        #expect(directions.unavailable == [.focusLeft: missing] && keys.held[key] == nil)

        // Try Again while the key is still held: one probe, the same result, nothing else moves.
        let held = keys.held
        var count = keys.requests.count
        directions.retry(.focusLeft, key: key, register: keys.register)
        #expect(directions.unavailable == [.focusLeft: missing] && keys.held == held)
        #expect(keys.requests.count == count + 1 && keys.requests.last == .init(key: key, exclusive: true))

        // Try Again once it is free: the probe, then the shared registration that stays.
        keys.ownedElsewhere = []
        count = keys.requests.count
        directions.retry(.focusLeft, key: key, register: keys.register)
        #expect(directions.unavailable.isEmpty && directions.matches(.rapto))
        #expect(Array(keys.requests.suffix(from: count)) == [.init(key: key, exclusive: true), .init(key: key, exclusive: false)])
        #expect(keys.heldExclusively.isEmpty && keys.held.filter { $0.key != key } == held)
        let ids = keys.ids(for: key)
        #expect(keys.held[key] == ids.last)
        // Only the registration in use delivers. No refused request and no probe does.
        for id in ids.dropLast() { #expect(!directions.dispatch(id: id)) }
        #expect(directions.dispatch(id: try #require(ids.last)))
        #expect(directions.dispatch(id: try #require(keys.held[other])))
        #expect(received == ["focus-left", "focus-right"])
        // An active key is never probed again.
        count = keys.requests.count
        directions.retry(.focusLeft, key: key, register: keys.register)
        directions.resume(.focus, register: keys.register)
        #expect(keys.requests.count == count)
    }

    @Test("Every key ends up with a shared registration and no probe stays registered")
    func probesAreReleased() throws {
        let key = try #require(HotkeyPreset.rapto.bindings[.moveUp])
        var received: [String] = []
        keys.install(.rapto, on: manager) { received.append("\($0)-\($1)") }
        #expect(directions.unavailable.isEmpty && directions.matches(.rapto))
        #expect(keys.held.count == 12 && keys.heldExclusively.isEmpty)
        // Each key was probed once and then registered once, shared.
        for binding in keys.held.keys {
            #expect(keys.requests.filter { $0.key == binding }.map(\.exclusive) == [true, false])
        }
        #expect(directions.dispatch(id: try #require(keys.held[key])))
        manager.suspendHotkeys()
        #expect(keys.held.isEmpty)
        manager.resumeHotkeys()
        #expect(keys.held.count == 12 && keys.heldExclusively.isEmpty && directions.matches(.rapto))
        #expect(received == ["move-up"])
    }

    @Test("A probe that cannot be released asks for a restart and is never repeated or delivered")
    func stuckProbe() throws {
        let key = try #require(HotkeyPreset.rapto.bindings[.swapLeft])
        keys.stuckExclusive = [key]
        keys.install(.rapto, on: manager) { _, _ in Issue.record("Delivered through a registration that should not be in use") }
        let uncertain = DirectionalHotkeys.Unavailable(key: key, needsRestart: true)
        #expect(directions.unavailable == [.swapLeft: uncertain] && !directions.matches(.rapto))
        // The reference is kept, so that it can still be let go of. It delivers nothing.
        let id = try #require(keys.held[key])
        #expect(keys.heldExclusively == [key] && !directions.dispatch(id: id))
        let count = keys.requests.count
        directions.retry(.swapLeft, key: key, register: keys.register)
        directions.resume(.swap, register: keys.register)
        manager.suspendHotkeys()
        manager.resumeHotkeys()
        // Every other key came back. This one was not requested again while it is uncertain.
        #expect(keys.requests.suffix(from: count).allSatisfy { $0.key != key })
        #expect(keys.held[key] == id && directions.unavailable == [.swapLeft: uncertain])
        keys.stuckExclusive = []
        manager.suspendHotkeys()
        #expect(keys.held.isEmpty)
        manager.resumeHotkeys()
        #expect(directions.unavailable.isEmpty && directions.matches(.rapto) && keys.heldExclusively.isEmpty)
        #expect(!directions.dispatch(id: id))
    }

    @Test("If the shared registration fails after the probe, nothing stays registered and a retry recovers")
    func sharedRegistrationFails() throws {
        let key = try #require(HotkeyPreset.rapto.bindings[.moveDown])
        keys.rejectedShared = [key]
        keys.install(.rapto, on: manager)
        #expect(directions.unavailable == [.moveDown: .init(key: key, needsRestart: false)])
        #expect(keys.held[key] == nil && keys.heldExclusively.isEmpty && keys.held.count == 11)
        #expect(keys.requests.filter { $0.key == key }.map(\.exclusive) == [true, false])
        keys.rejectedShared = []
        directions.retry(.moveDown, key: key, register: keys.register)
        #expect(directions.unavailable.isEmpty && directions.matches(.rapto) && keys.heldExclusively.isEmpty)
    }

    @Test("A saved custom shortcut that another process holds is reported after settings are loaded again")
    func heldAfterRestore() throws {
        let store = TestDefaults(prefix: "shortcut-held")
        defer { store.remove() }
        let storage = HotkeyPresetStorage(userDefaults: store.defaults)
        storage.savePresetType(.custom)
        storage.saveBasePresetType(.rapto)
        storage.saveCustomBindings([.focusLeft: first])
        let bytes = try #require(store.defaults.data(forKey: "customHotkeyBindings"))
        // A new start: nothing remembers how the key was once taken. Only the saved preset is there.
        let preset = HotkeyPresetStorage(userDefaults: store.defaults).loadCurrentPreset()
        try #require(preset.bindings[.focusLeft] == first)
        keys.ownedElsewhere = [first]
        keys.install(preset, on: manager)
        #expect(directions.unavailable == [.focusLeft: .init(key: first, needsRestart: false)])
        #expect(keys.held.count == 11 && keys.heldExclusively.isEmpty)
        #expect(store.defaults.data(forKey: "customHotkeyBindings") == bytes)
        keys.ownedElsewhere = []
        directions.retry(.focusLeft, key: first, register: keys.register)
        #expect(directions.matches(preset) && keys.heldExclusively.isEmpty)
        #expect(store.defaults.data(forKey: "customHotkeyBindings") == bytes)
    }

    @Test("A key added by a profile is still registered directly, and a key freed by a repair is probed")
    func directAndCascade() throws {
        keys.install(.rapto, on: manager)
        // Added through a replacement: one exclusive registration, kept as it is.
        var next = HotkeyPreset.rapto
        next.bindings[.focusLeft] = first
        var count = keys.requests.count
        let released = keys.released
        #expect(directions.replace(.rapto, with: next, register: keys.register) { true } == nil)
        #expect(Array(keys.requests.suffix(from: count)) == [.init(key: first, exclusive: true)])
        #expect(keys.heldExclusively == [first] && keys.released.count == released.count + 1)
        manager.suspendHotkeys()
        count = keys.requests.count
        manager.resumeHotkeys()
        #expect(keys.requests.suffix(from: count).filter { $0.key == first } == [.init(key: first, exclusive: true)])
        #expect(keys.heldExclusively == [first] && directions.matches(next))

        // A duplicate in another family is repaired while its key is held elsewhere.
        directions.reset()
        var duplicate = HotkeyPreset.rapto
        duplicate.bindings[.swapDown] = second
        duplicate.bindings[.moveLeft] = second
        keys.install(duplicate, on: manager)
        #expect(keys.held[second] == nil && !keys.requests.contains { $0.key == second })
        keys.ownedElsewhere = [second]
        var repaired = duplicate
        repaired.bindings[.swapDown] = HotkeyPreset.rapto.bindings[.swapDown]
        directions.set(.swap, from: repaired, suspended: false, register: keys.register) { _ in }
        #expect(directions.unavailable == [.moveLeft: .init(key: second, needsRestart: false)])
        #expect(keys.requests.filter { $0.key == second } == [.init(key: second, exclusive: true)])
        // Refreshing one family while suspended requests nothing.
        manager.suspendHotkeys()
        count = keys.requests.count
        directions.set(.move, from: repaired, suspended: true, register: keys.register) { _ in }
        #expect(keys.requests.count == count && keys.held.isEmpty)
    }

    @Test("Resetting a preset frees keys previously assigned to a different family")
    func reset() {
        var old = HotkeyPreset.rapto
        old.bindings[.focusLeft] = HotkeyPreset.rapto.bindings[.swapLeft]
        old.bindings[.swapLeft] = HotkeyPreset.rapto.bindings[.focusLeft]
        keys.install(old, on: manager)
        directions.reset()
        #expect(keys.releasedSinceInstall.count == 12 && keys.held.isEmpty)
        keys.install(.rapto, on: manager)
        #expect(keys.held.count == 12 && directions.matches(.rapto))
    }
}
#endif
