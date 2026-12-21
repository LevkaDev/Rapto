//
//  SettingsProfile+App.swift
//  Rapto
//

#if DEBUG
import Carbon
import Foundation

extension HotkeyBinding {
    private nonisolated static let profileFlags = [(controlKey, "ctrl"), (optionKey, "alt"), (shiftKey, "shift"), (cmdKey, "cmd")]

    nonisolated init?(profileName: String) {
        guard let parts = SettingsProfile.shortcutParts(profileName) else { return nil }
        var flags: UInt32 = 0
        for (flag, name) in Self.profileFlags where parts.modifiers.contains(name) {
            flags |= UInt32(flag)
        }
        self.init(keyCode: parts.code, modifiers: flags)
    }

    nonisolated var profileName: String? {
        guard let key = SettingsProfile.keys[keyCode],
              modifiers != 0 || Self.functionKeyCodes.contains(keyCode) else { return nil }
        var remaining = modifiers
        var parts: [String] = []
        for (flag, name) in Self.profileFlags where remaining & UInt32(flag) != 0 {
            parts.append(name)
            remaining &= ~UInt32(flag)
        }
        guard remaining == 0 else { return nil }
        return (parts + [key]).joined(separator: "-")
    }
}

extension SettingsProfile.Layout {
    nonisolated var templateID: UUID {
        switch self {
        case .full: PredefinedTemplates.full.id
        case .halvesVertical: PredefinedTemplates.halvesVertical.id
        case .halvesHorizontal: PredefinedTemplates.halvesHorizontal.id
        case .thirdsVertical: PredefinedTemplates.thirdsVertical.id
        case .onePlusTwoLeft: PredefinedTemplates.onePlusTwoLeft.id
        case .onePlusTwoRight: PredefinedTemplates.onePlusTwoRight.id
        case .quarters: PredefinedTemplates.quarters.id
        case .centerFocus: PredefinedTemplates.centerFocus.id
        case .centerSplitSidebars: PredefinedTemplates.centerSplitSidebars.id
        case .centerWide: PredefinedTemplates.centerWide.id
        case .centerLeftSplit: PredefinedTemplates.centerLeftSplit.id
        case .centerRightSplit: PredefinedTemplates.centerRightSplit.id
        case .columns4: PredefinedTemplates.columns4.id
        }
    }

    nonisolated init?(templateID: UUID) {
        let id = PredefinedTemplates.canonicalID(for: templateID)
        guard let layout = Self.allCases.first(where: { $0.templateID == id }) else { return nil }
        self = layout
    }
}

extension SettingsProfile {
    /// Capture one main-actor view of the global settings. Re-loading preferences
    /// here could run migrations or substitute a layout for the active display.
    @MainActor init(appState: AppState, shortcuts: [String: String]? = nil) {
        let mode: Mode = switch appState.defaultModeForNewSpaces {
        case .none: .none
        case .manualAssignment: .manual
        case .autoTiling: .autoTiling
        case .dragSnap: .dragSnap
        }
        let preferences = appState.autoTilingPreferences
        var layouts: [String: Layout] = [:]
        for count in 1...8 {
            layouts[String(count)] = preferences.templateID(for: count).flatMap(Layout.init(templateID:))
        }
        let storage = HotkeyPresetStorage(userDefaults: appState.layoutManager.storageDefaults)
        func gap(_ value: CGFloat) -> Int? {
            guard let gap = Int(exactly: value), Self.gaps.contains(gap) else { return nil }
            return gap
        }
        let max = preferences.maxWindows
        self.init(
            schema: 1, defaultModeForNewSpaces: mode,
            windowGap: gap(appState.windowGap), screenEdgeGap: gap(appState.screenEdgeGap),
            highlightActiveWindow: appState.highlightActiveWindow,
            disableHighlightInDragSnapMode: appState.disableHighlightInDragSnapMode,
            maxWindows: AutoTilingPreferences.maxWindowsRange.contains(max) ? max : nil,
            layouts: layouts, shortcuts: shortcuts ?? storage.profileShortcuts(active: appState.activeHotkeyPreset)
        )
    }
}
#endif
