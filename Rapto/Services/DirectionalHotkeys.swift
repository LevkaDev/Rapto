//
//  DirectionalHotkeys.swift
//  Rapto
//

import Combine

/// Carbon identifies a physical shortcut by its registration ID. Keep
/// registrations separate from the actions that currently use them.
final class DirectionalHotkeys: ObservableObject {
    typealias Direction = HotkeyManager.SwapDirection
    typealias Handler = (Direction) -> Void
    typealias Register = (HotkeyBinding) -> Registration?

    struct Registration {
        let id: UInt32
        let release: () -> Bool
    }

    enum Family: CaseIterable {
        case focus, swap, move

        var actions: (HotkeyAction, HotkeyAction, HotkeyAction, HotkeyAction) {
            switch self {
            case .focus: (.focusLeft, .focusRight, .focusUp, .focusDown)
            case .swap: (.swapLeft, .swapRight, .swapUp, .swapDown)
            case .move: (.moveLeft, .moveRight, .moveUp, .moveDown)
            }
        }

        func assignments(_ preset: HotkeyPreset) -> [Assignment] {
            let (left, right, up, down) = actions
            return preset.directionBindings(left: left, right: right, up: up, down: down).map {
                Assignment(family: self, action: $0.action, direction: $0.direction, key: $0.binding)
            }
        }
    }

    struct Assignment: Equatable {
        let family: Family
        let action: HotkeyAction
        let direction: Direction
        let key: HotkeyBinding
    }

    /// Keep every requested assignment for verification, but route only unique keys.
    private struct Assignments {
        let families: [Family: [Assignment]]
        let byKey: [HotkeyBinding: Assignment]

        init(_ families: [Family: [Assignment]], excluding conflicts: Set<HotkeyBinding> = []) {
            self.families = families
            let groups = Dictionary(grouping: families.values.joined(), by: \.key)
            byKey = groups.compactMapValues { items in
                guard items.count == 1, let item = items.first, !conflicts.contains(item.key) else { return nil }
                return item
            }
        }
    }

    private var handlers: [Family: Handler] = [:]
    private var stored = Assignments([:])
    private var active: [HotkeyBinding: Registration] = [:]
    private var uncertain: Set<HotkeyBinding> = []

    struct Unavailable: Equatable {
        let key: HotkeyBinding
        let needsRestart: Bool
    }

    // Paused and duplicate shortcuts also have no active ID. Only report
    // failures for unique bindings that should currently be working.
    @Published private(set) var unavailable: [HotkeyAction: Unavailable] = [:]

    /// Settings must show both sides of a conflict, including an inherited binding.
    static func conflictingBindings(in preset: HotkeyPreset) -> [HotkeyAction: HotkeyBinding] {
        var owners: [HotkeyBinding: HotkeyAction] = [:]
        var conflicts: [HotkeyAction: HotkeyBinding] = [:]
        for family in Family.allCases {
            let (left, right, up, down) = family.actions
            for action in [left, right, up, down] {
                guard let key = preset.bindings[action] else { continue }
                if let other = owners.updateValue(action, forKey: key) {
                    conflicts[other] = key
                    conflicts[action] = key
                }
            }
        }
        return conflicts
    }

    func dispatch(id: UInt32) -> Bool {
        // A failed unregister can still deliver events for a now ambiguous key.
        guard let key = active.first(where: { $0.value.id == id })?.key,
              !uncertain.contains(key), let item = stored.byKey[key],
              let handler = handlers[item.family] else { return false }
        handler(item.direction)
        return true
    }

    func set(_ family: Family, from preset: HotkeyPreset, suspended: Bool,
             register: Register, handler: @escaping Handler) {
        handlers[family] = handler
        // Inspect the entire preset before the first registration. Layout changes
        // can also refresh just swap and move while focus retains older bindings.
        var families = stored.families
        families[family] = family.assignments(preset)
        let previous = stored.byKey
        stored = Assignments(families, excluding: Set(Self.conflictingBindings(in: preset).values))
        for key in Array(active.keys) where stored.byKey[key] == nil { release(key) }
        if !unavailable.isEmpty {
            let remaining = unavailable.filter { stored.byKey[$0.value.key]?.action == $0.key }
            if remaining != unavailable { unavailable = remaining }
        }
        guard !suspended else { return }
        resume(family, register: register)
        // Removing a duplicate can unlock a shortcut in a different family.
        for (key, item) in stored.byKey where item.family != family && previous[key] == nil {
            acquire(item, register: register)
        }
    }

    private func acquire(_ item: Assignment, register: Register) {
        // A failed unregister leaves a reference we cannot safely reuse or
        // register a second time. Dispatch also ignores its old ID.
        let uncertainID = uncertain.contains(item.key)
        if !uncertainID && active[item.key] == nil {
            active[item.key] = register(item.key)
        }
        let issue = uncertainID || active[item.key] == nil
            ? Unavailable(key: item.key, needsRestart: uncertainID) : nil
        if unavailable[item.action] != issue { unavailable[item.action] = issue }
    }

    func retry(_ action: HotkeyAction, key: HotkeyBinding, register: Register) {
        guard unavailable[action]?.key == key, let item = stored.byKey[key], item.action == action,
              active[key] == nil, !uncertain.contains(key) else { return }
        acquire(item, register: register)
    }

    private func release(_ key: HotkeyBinding) {
        guard let entry = active[key] else { return }
        guard entry.release() else {
            uncertain.insert(key)
            return
        }
        uncertain.remove(key)
        active[key] = nil
    }

    func suspend() {
        if !unavailable.isEmpty { unavailable.removeAll() }
        for key in Array(active.keys) { release(key) }
    }

    func reset() {
        suspend()
        stored = Assignments([:])
        handlers.removeAll()
    }

    func resume(_ family: Family, register: Register) {
        for item in stored.families[family] ?? [] where stored.byKey[item.key] != nil {
            acquire(item, register: register)
        }
    }

#if DEBUG
    func matches(_ preset: HotkeyPreset) -> Bool {
        var count = 0
        for family in Family.allCases {
            let expected = family.assignments(preset)
            guard handlers[family] != nil, stored.families[family] == expected,
                  expected.allSatisfy({ active[$0.key] != nil }) else { return false }
            count += expected.count
        }
        return uncertain.isEmpty && count == stored.byKey.count && count == active.count
    }
#endif
}
