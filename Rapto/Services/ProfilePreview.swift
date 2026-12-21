//
//  ProfilePreview.swift
//  Rapto
//

#if DEBUG
import Foundation

extension ProfilePatch {
    @MainActor func currentValues(in app: AppState) -> [String: String] {
        let current = SettingsProfile(appState: app, shortcuts: [:])
        let preferences = app.autoTilingPreferences
        var old = [
            "general.defaultModeForNewSpaces": current.defaultModeForNewSpaces.rawValue,
            "appearance.windowGap": current.windowGap.map(String.init) ?? String(describing: app.windowGap),
            "appearance.screenEdgeGap": current.screenEdgeGap.map(String.init) ?? String(describing: app.screenEdgeGap),
            "appearance.highlightActiveWindow": String(current.highlightActiveWindow),
            "appearance.disableHighlightInDragSnapMode": String(current.disableHighlightInDragSnapMode),
            "autoTiling.maxWindows": String(preferences.maxWindows)
        ]
        for count in 1...8 {
            let key = String(count)
            let fallback = preferences.templateID(for: count) == nil ? "unassigned" : "custom or unavailable"
            old["autoTiling.layouts." + key] = current.layouts[key]?.rawValue ?? fallback
        }
        return old
    }

    func differences(from old: [String: String]) -> [(path: String, description: String)] {
        Self.paths.compactMap { path in
            guard let value = fields[path], let previous = old[path], previous != value.text else { return nil }
            return (path, "\(path): \(previous) → \(value.text)")
        }
    }

    @MainActor func preview(in app: AppState) -> RaptoControlResponse {
        let old = currentValues(in: app)
        let preferences = app.autoTilingPreferences
        let localLimits = app.screenConfigurations.values.compactMap { config in
            config.autoTilingMaxWindows.map { preferences.effectiveWindowCount(for: 8, maxWindows: $0) }
        }
        var bindings: [HotkeyAction: HotkeyBinding] = [:]
        if includesShortcuts {
            let storage = HotkeyPresetStorage(userDefaults: app.layoutManager.storageDefaults)
            guard let stored = storage.profileState(active: app.activeHotkeyPreset) else {
                return .failure(Self.shortcutsMessage)
            }
            bindings = stored.bindings
        }
        let layouts = app.templateHotkeys.map { HotkeyBinding(keyCode: $0.keyCode, modifiers: $0.modifiers) }
        return compare(old: old, explicitModes: app.screenConfigurations.count,
                       localLimits: localLimits, bindings: bindings, layoutKeys: layouts,
                       shortcutWarning: shortcutBlocker(in: app))
    }

    var includesShortcuts: Bool { fields.keys.contains { $0.hasPrefix("shortcuts.") } }

    /// Applying a profile needs the current shortcuts for rollback, even if
    /// the profile would disable one of them. Preview never probes new keys.
    @MainActor func shortcutBlocker(in app: AppState) -> String? {
        guard includesShortcuts else { return nil }
        if app.isPaused { return "Rapto is paused. Resume Rapto before applying this profile." }
        if app.isRecordingShortcut { return "Finish recording the shortcut in Settings before applying this profile." }
        if app.hotkeyManager.isSuspended {
            return "Resume shortcuts before applying this profile. If Rapto pauses shortcuts for this terminal, use another terminal."
        }
        let unavailable = app.hotkeyManager.directional.unavailable
        guard !unavailable.isEmpty else { return nil }
        let names = HotkeyAction.allCases.compactMap { action -> String? in
            guard let key = unavailable[action]?.key else { return nil }
            return "\(action.displayName) (\(key.profileName ?? key.displayString))"
        }
        let advice = unavailable.values.contains(where: \.needsRestart)
            ? "Restart \(ProfileAppName.current) and check Settings > Shortcuts."
            : "Try again in Settings > Shortcuts or omit the shortcuts from the profile."
        let subject = names.joined(separator: ", ")
        let verb = names.count == 1 ? "is" : "are"
        return "Cannot apply this profile while \(subject) \(verb) unavailable. \(advice)"
    }

    /// Compare the final assignments, so exchanging two keys does not look
    /// like two conflicts. Never register even a temporary shortcut here.
    @MainActor func shortcutChanges(
        bindings: [HotkeyAction: HotkeyBinding], layoutKeys: [HotkeyBinding]
    ) throws(Invalid) -> (final: [HotkeyAction: HotkeyBinding], lines: [String]) {
        guard includesShortcuts else { return (bindings, []) }
        var final = bindings
        var requested: [HotkeyAction] = []
        for name in SettingsProfile.actions {
            guard let value = fields["shortcuts." + name], let action = HotkeyAction(rawValue: name) else { continue }
            requested.append(action)
            if value.text == "disabled" {
                final[action] = nil
            } else if let binding = HotkeyBinding(profileName: value.text) {
                final[action] = binding
            } else {
                throw Invalid("Cannot interpret shortcuts.\(name).")
            }
        }
        let remaining = HotkeyAction.allCases.filter { !requested.contains($0) }
        for action in requested + remaining {
            guard let key = final[action] else { continue }
            let field = "shortcuts.\(action.rawValue) (\(key.displayString))"
            if HotkeyConflictDetector.shared.isSystemCritical(key) {
                throw Invalid("\(field) uses a reserved system shortcut. Choose another key or disabled.")
            }
            if let other = HotkeyAction.allCases.first(where: { $0 != action && final[$0] == key }) {
                throw Invalid("\(field) conflicts with \(other.displayName). Choose a different shortcut.")
            }
            if layoutKeys.contains(key) {
                throw Invalid("\(field) conflicts with a layout shortcut. Choose a different shortcut.")
            }
        }

        guard Set(layoutKeys).count == layoutKeys.count,
              !layoutKeys.contains(where: { HotkeyConflictDetector.shared.isSystemCritical($0) }) else {
            throw Invalid("shortcuts.conflict: Check for duplicate or reserved layout shortcuts in Settings.")
        }
        var changes: [String] = []
        func label(_ key: HotkeyBinding?) -> String {
            guard let key else { return "disabled" }
            guard let name = key.profileName else { return "unsupported shortcut" }
            return "\(name) (\(key.displayString))"
        }
        for action in requested where bindings[action] != final[action] {
            changes.append("shortcuts.\(action.rawValue): \(label(bindings[action])) → \(label(final[action]))")
        }
        return (final, changes)
    }

    @MainActor func compare(
        old: [String: String], explicitModes: Int, localLimits: [Int],
        bindings: [HotkeyAction: HotkeyBinding], layoutKeys: [HotkeyBinding], shortcutWarning: String? = nil
    ) -> RaptoControlResponse {
        let differences = differences(from: old)
        var changes = differences.map(\.description)
        var warnings: [String] = []
        let affectsTiling = differences.contains { $0.path.hasPrefix("autoTiling.") }
        let affectsGaps = differences.contains { $0.path.hasSuffix("Gap") }
        // A matching global value does not mean every desktop uses it.
        if fields["general.defaultModeForNewSpaces"] != nil {
            warnings.append("Only desktops without a saved mode inherit the default. Saved modes kept: \(explicitModes).")
        }
        if fields.keys.contains(where: { $0.hasPrefix("autoTiling.") }), !localLimits.isEmpty {
            let limits = Set(localLimits).sorted().map(String.init).joined(separator: ", ")
            warnings.append("Local Auto Tiling limits take precedence and would stay in place: \(limits).")
        }
        if affectsTiling || affectsGaps {
            warnings.append("Applying these settings could move or resize \(affectsGaps ? "tiled windows" : "windows in Auto Tiling").")
        }
        if includesShortcuts {
            do {
                changes += try shortcutChanges(bindings: bindings, layoutKeys: layoutKeys).lines
            } catch {
                return .failure(error.message, exitCode: 2)
            }
            if let shortcutWarning { warnings.append(shortcutWarning) }
            warnings.append("Preview does not register shortcuts. Another app may already use a proposed shortcut.")
        }
        if changes.isEmpty { changes.append("No differences.") }
        return RaptoControlResponse(ok: true, exitCode: 0,
                                    stdout: Self.previewHeader + changes.joined(separator: "\n") + "\n",
                                    stderr: warnings.map { $0 + "\n" }.joined())
    }
}
#endif
