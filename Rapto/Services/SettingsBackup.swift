//
//  SettingsBackup.swift
//  Rapto
//
//  Saves the user's settings to one JSON file and puts them back from it.
//
//  An import replaces the stored settings and Rapto restarts, so the file goes
//  through the same loading and migration code as settings after an update.
//
//  Rules that keep old files readable:
//  - a new setting gets a key in `settingKeys` and a type in `expectedValueKind(forKey:)`;
//    a file without it leaves the default
//  - keys the app does not know are ignored
//  - the meaning of a stored key never changes; if it must, raise `formatVersion`
//    and convert older files in `SettingsBackup.read`
//

import Darwin
import Foundation

nonisolated enum SettingsBackup {

    /// Raised only when files of the previous format need converting on import.
    static let formatVersion = 1

    static let appName = "Rapto"

    enum ValueKind: Equatable {
        case bool
        case nonNegativeNumber
        case string
        case stringArray
        case numberDictionary
        case jsonData
        case binaryData
    }

    /// Everything a file carries. Anything not listed stays on this Mac: window positions
    /// remembered per desktop, onboarding and What's New marks, update checks, logging.
    static let settingKeys: [String] = [
        // General
        "showsMenuBarIcon", "showsHints", "dismissedAutoRearrangeSpacesWarning", "dismissedSeparateSpacesWarning",
        "windowGap", "screenEdgeGap", "redirectNewWindowsToAppMonitor",
        "defaultModeForNewSpaces", "defaultTemplateForNewSpaces",
        "isGroupingEnabled", "enableScrollToSwitch", "autoGroupSameApp",
        "groupIndicatorSize", "groupIndicatorPosition", "groupIndicatorOrientation", "groupIndicatorsHidden",
        "swapRequiresOption", "moveRequiresShift", "minimizeOthersOnApply", "snapBackEnabled",
        "autoTilingPreferences", "SUEnableAutomaticChecks",
        // Appearance
        "appTheme", "settingsTheme", "showsSpaceBar", "spaceBarPresentation", "spaceBarStyle", "spaceBarMoveFollowsWindow",
        "highlightActiveWindow", "highlightColor", "highlightBorderWidth", "disableHighlightInDragSnapMode",
        "focusModeEnabled", "focusModeZone", "focusModeDoubleTapEnabled", "focusModeDoubleTapModifier",
        "floatingDoubleTapEnabled", "floatingDoubleTapModifier",
        // Shortcuts
        "hotkeyPresetType", "hotkeyBasePresetType", "customHotkeyBindings", "templateHotkeys",
        // Apps
        "ignoredApps", "passthroughApps",
        // Layouts
        "hiddenStandardTemplateIDs", "dragSnapPickerTemplateIDs",
        // Tied to this Mac's displays and desktops. On another Mac they match nothing
        // and the defaults for new desktops apply.
        "screenConfigurations_v1", "workspaces.v1"
    ]

    static func expectedValueKind(forKey key: String) -> ValueKind? {
        switch key {
        case "showsMenuBarIcon", "showsHints",
             "dismissedAutoRearrangeSpacesWarning", "dismissedSeparateSpacesWarning",
             "redirectNewWindowsToAppMonitor",
             "isGroupingEnabled", "enableScrollToSwitch", "autoGroupSameApp",
             "groupIndicatorsHidden",
             "swapRequiresOption", "moveRequiresShift", "minimizeOthersOnApply", "snapBackEnabled",
             "SUEnableAutomaticChecks",
             "showsSpaceBar", "spaceBarMoveFollowsWindow",
             "highlightActiveWindow", "disableHighlightInDragSnapMode",
             "focusModeEnabled", "focusModeDoubleTapEnabled", "floatingDoubleTapEnabled":
            return .bool

        case "windowGap", "screenEdgeGap", "highlightBorderWidth":
            return .nonNegativeNumber

        case "defaultModeForNewSpaces", "defaultTemplateForNewSpaces",
             "groupIndicatorSize", "groupIndicatorPosition", "groupIndicatorOrientation",
             "appTheme", "settingsTheme",
             "spaceBarPresentation", "spaceBarStyle",
             "focusModeDoubleTapModifier", "floatingDoubleTapModifier",
             "hotkeyPresetType", "hotkeyBasePresetType":
            return .string

        case "ignoredApps", "passthroughApps",
             "hiddenStandardTemplateIDs", "dragSnapPickerTemplateIDs":
            return .stringArray

        case "focusModeZone":
            return .numberDictionary

        case "autoTilingPreferences", "customHotkeyBindings", "templateHotkeys",
             "screenConfigurations_v1", "workspaces.v1":
            return .jsonData

        case "highlightColor":
            return .binaryData

        default:
            return nil
        }
    }

    struct Archive {
        var appVersion: String
        var exportedAt: Date?
        /// Values ready for UserDefaults, only for keys in `settingKeys`
        var settings: [String: Any]
        /// Contents of the custom layouts file. Nil when the file says nothing about them.
        var customTemplates: Data?
    }

    enum ExportError: LocalizedError, Equatable {
        case unreadableCustomTemplates(path: String, reason: String)
        case invalidCustomTemplates(path: String, reason: String)

        var errorDescription: String? {
            switch self {
            case .unreadableCustomTemplates(let path, let reason):
                return "Could not read your custom layouts file (\(reason)). Save a copy of \(path) before trying again."
            case .invalidCustomTemplates(let path, let reason):
                return "Your custom layouts file is damaged (\(reason)) and cannot be backed up safely. Save a copy of \(path) before trying again."
            }
        }
    }

    enum ImportError: LocalizedError, Equatable {
        case notASettingsFile
        case newerFormat
        case invalidField(field: String, reason: String)

        var errorDescription: String? {
            switch self {
            case .notASettingsFile:
                return "This is not a Rapto settings file"
            case .newerFormat:
                return "This file was saved by a newer version of Rapto. Update Rapto and try again"
            case .invalidField(let field, let reason):
                return "The settings file has a damaged '\(field)' field (\(reason)). Your current settings were not changed."
            }
        }
    }

    static let maxFileSize = 10 * 1024 * 1024

    // MARK: - Export

    static func export(from defaults: UserDefaults, templatesFile: URL, appVersion: String, date: Date = Date()) throws -> Data {
        var settings: [String: Any] = [:]
        for key in settingKeys {
            guard let value = defaults.object(forKey: key), let json = jsonValue(from: value) else { continue }
            settings[key] = json
        }
        var root: [String: Any] = [
            "app": appName,
            "format": formatVersion,
            "appVersion": appVersion,
            "exportedAt": ISO8601DateFormatter().string(from: date),
            "settings": settings
        ]
        root["customTemplates"] = try readCustomTemplatesForExport(at: templatesFile)
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    // MARK: - Import

    static func read(_ data: Data) throws -> Archive {
        guard data.count <= maxFileSize,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["app"] as? String == appName,
              let format = root["format"] as? Int, format >= 1,
              let stored = root["settings"] as? [String: Any] else {
            throw ImportError.notASettingsFile
        }
        guard format <= formatVersion else { throw ImportError.newerFormat }

        var settings: [String: Any] = [:]
        for key in settingKeys {
            guard let json = stored[key] else { continue }
            guard let value = defaultsValue(from: json) else {
                throw ImportError.invalidField(field: key, reason: "value could not be read")
            }
            if let expectedKind = expectedValueKind(forKey: key),
               let mismatchReason = validate(value, against: expectedKind) {
                throw ImportError.invalidField(field: key, reason: mismatchReason)
            }
            settings[key] = value
        }

        var templates: Data?
        if let rawTemplates = root["customTemplates"] {
            guard let text = rawTemplates as? String else {
                throw ImportError.invalidField(field: "customTemplates", reason: "expected layout JSON text")
            }
            let templateData = Data(text.utf8)
            if let errorReason = validateCustomTemplatesData(templateData) {
                throw ImportError.invalidField(field: "customTemplates", reason: errorReason)
            }
            templates = templateData
        }

        return Archive(
            appVersion: root["appVersion"] as? String ?? "",
            exportedAt: (root["exportedAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) },
            settings: settings,
            customTemplates: templates
        )
    }

    /// Replaces the stored settings with the archive's. A listed setting the archive
    /// does not have goes back to its default.
    static func apply(_ archive: Archive, to defaults: UserDefaults, templatesFile: URL) throws {
        if let templates = archive.customTemplates {
            try FileManager.default.createDirectory(
                at: templatesFile.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try templates.write(to: templatesFile, options: .atomic)
        }
        preserveLocalGaps(before: archive, in: defaults)
        for key in settingKeys {
            if let value = archive.settings[key] {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        // Resolve desktop keys only after the restart has migrated old display IDs.
        // The outgoing process can still save a layout while the CLI sends its reply.
        defaults.set([String: String](), forKey: pendingManualLayoutsKey)
    }

    private static func preserveLocalGaps(before archive: Archive, in defaults: UserDefaults) {
        // A running app has settled both values at launch. Never infer them from the incoming file.
        guard defaults.object(forKey: "windowGap") != nil, defaults.object(forKey: "screenEdgeGap") != nil else { return }
        let previous = ScreenManager.GapSettings(
            windowGap: AppState.loadedGap(forKey: "windowGap", from: defaults),
            screenEdgeGap: AppState.loadedGap(forKey: "screenEdgeGap", from: defaults)
        )
        let fallback = AppState.gapForInstallWithoutSavedGap(hasCompletedOnboarding: defaults.bool(forKey: "hasCompletedOnboarding"))
        func incoming(_ key: String) -> CGFloat {
            (archive.settings[key] as? NSNumber).map { CGFloat($0.doubleValue) } ?? fallback
        }
        guard previous.windowGap != incoming("windowGap") || previous.screenEdgeGap != incoming("screenEdgeGap") else { return }
        WindowLayoutManager.stampMissingGaps(previous, in: defaults)
    }

    /// Local restore state, never part of a backup. An empty map means a fresh import.
    static let pendingManualLayoutsKey = "pendingManualLayoutImports_v1"

    static func storePendingManualLayouts(_ pending: [String: String], in defaults: UserDefaults) {
        if pending.isEmpty {
            defaults.removeObject(forKey: pendingManualLayoutsKey)
        } else {
            defaults.set(pending, forKey: pendingManualLayoutsKey)
        }
    }

    // MARK: - Validation

    /// Distinguishes a missing custom_templates.json on a fresh install from read errors
    /// and corrupted files so safety backups never silently replace damaged layouts with `[]`.
    private static func readCustomTemplatesForExport(at templatesFile: URL) throws -> String {
        var st = stat()
        if Darwin.lstat(templatesFile.path, &st) != 0 {
            if errno == ENOENT || errno == ENOTDIR {
                return "[]"
            }
            let reason = strerror(errno).map { String(cString: $0) } ?? "cannot access file"
            throw ExportError.unreadableCustomTemplates(path: templatesFile.path, reason: reason)
        }

        let data: Data
        do {
            data = try Data(contentsOf: templatesFile)
        } catch {
            throw ExportError.unreadableCustomTemplates(path: templatesFile.path, reason: error.localizedDescription)
        }

        guard let text = String(data: data, encoding: .utf8) else {
            throw ExportError.invalidCustomTemplates(path: templatesFile.path, reason: "file is not valid UTF-8 text")
        }
        if let reason = validateCustomTemplatesData(data) {
            throw ExportError.invalidCustomTemplates(path: templatesFile.path, reason: reason)
        }
        return text
    }

    private static func validateCustomTemplatesData(_ data: Data) -> String? {
        guard (try? JSONSerialization.jsonObject(with: data)) is [Any] else {
            return "expected a JSON list of layouts"
        }
        let templates: [GridTemplate]
        do {
            templates = try JSONDecoder().decode([GridTemplate].self, from: data)
        } catch {
            return "one or more layouts could not be decoded"
        }
        for template in templates {
            if template.zones.isEmpty {
                return "layout '\(template.name)' has no zones"
            }
            if !template.hasValidZones {
                return "layout '\(template.name)' has invalid zone dimensions"
            }
        }
        return nil
    }

    private static func validate(_ value: Any, against kind: ValueKind) -> String? {
        switch kind {
        case .bool:
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return "expected true or false"
            }
            return nil

        case .nonNegativeNumber:
            guard let number = value as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite,
                  number.doubleValue >= 0 else {
                return "expected a non-negative number"
            }
            return nil

        case .string:
            guard value is String else { return "expected text" }
            return nil

        case .stringArray:
            guard let list = value as? [Any], list.allSatisfy({ $0 is String }) else {
                return "expected a list of strings"
            }
            return nil

        case .numberDictionary:
            guard let dict = value as? [String: Any],
                  dict.values.allSatisfy({ item in
                      guard let number = item as? NSNumber,
                            CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
                      return number.doubleValue.isFinite
                  }) else {
                return "expected a dictionary of numbers"
            }
            return nil

        case .jsonData:
            guard let data = value as? Data,
                  (try? JSONSerialization.jsonObject(with: data)) != nil else {
                return "expected valid JSON data"
            }
            return nil

        case .binaryData:
            guard value is Data else { return "expected binary data" }
            return nil
        }
    }

    // MARK: - Values

    private static let jsonMarker = "$json"
    private static let dataMarker = "$data"

    // MARK: - Workaround: stored JSON is kept as text
    // Reading JSON and writing it again changes some fractions in the last digit
    // (0.04039062499999996 comes back as 0.040390624999999958), so data that is
    // already JSON travels as its own text, byte for byte, not as nested JSON.

    /// The text of data that is JSON, nil for anything else
    private static func jsonText(_ data: Data) -> String? {
        guard (try? JSONSerialization.jsonObject(with: data)) != nil else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func jsonData(from text: String) -> Data? {
        let data = Data(text.utf8)
        return (try? JSONSerialization.jsonObject(with: data)) != nil ? data : nil
    }

    /// A UserDefaults value as JSON. Stored data that is JSON goes in as text,
    /// other data (an archived color) as base64.
    static func jsonValue(from value: Any) -> Any? {
        switch value {
        case let data as Data:
            if let text = jsonText(data) {
                return [jsonMarker: text]
            }
            return [dataMarker: data.base64EncodedString()]
        case let list as [Any]:
            let converted = list.compactMap { jsonValue(from: $0) }
            return converted.count == list.count ? converted : nil
        case let dictionary as [String: Any]:
            let converted = dictionary.compactMapValues { jsonValue(from: $0) }
            return converted.count == dictionary.count ? converted : nil
        case is String, is NSNumber:
            return value
        default:
            return nil
        }
    }

    static func defaultsValue(from json: Any) -> Any? {
        switch json {
        case let dictionary as [String: Any]:
            if dictionary.count == 1, let text = dictionary[jsonMarker] {
                return (text as? String).flatMap { jsonData(from: $0) }
            }
            if dictionary.count == 1, let encoded = dictionary[dataMarker] {
                return (encoded as? String).flatMap { Data(base64Encoded: $0) }
            }
            let converted = dictionary.compactMapValues { defaultsValue(from: $0) }
            return converted.count == dictionary.count ? converted : nil
        case let list as [Any]:
            let converted = list.compactMap { defaultsValue(from: $0) }
            return converted.count == list.count ? converted : nil
        case is String, is NSNumber:
            return json
        default:
            return nil
        }
    }
}
