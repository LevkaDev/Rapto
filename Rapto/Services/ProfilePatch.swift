//
//  ProfilePatch.swift
//  Rapto and rapto
//

#if DEBUG
import Foundation

/// A partial profile. Missing fields are never filled from defaults. Validate
/// the same closed set of paths and typed values on both sides of the socket.
nonisolated struct ProfilePatch: Equatable, Sendable {
    enum Value: Codable, Equatable, Sendable {
        case integer(Int), boolean(Bool), string(String)

        var text: String {
            switch self {
            case .integer(let value): String(value)
            case .boolean(let value): String(value)
            case .string(let value): value
            }
        }
    }

    struct Invalid: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    static let sections = ["general", "appearance", "autoTiling", "autoTiling.layouts", "shortcuts"]
    static let paths = [
        "general.defaultModeForNewSpaces", "appearance.windowGap", "appearance.screenEdgeGap",
        "appearance.highlightActiveWindow", "appearance.disableHighlightInDragSnapMode", "autoTiling.maxWindows"
    ] + SettingsProfile.layoutKeys.map { "autoTiling.layouts." + $0 }
        + SettingsProfile.actions.map { "shortcuts." + $0 }

    let fields: [String: Value]

    init(_ fields: [String: Value]) throws {
        guard !fields.isEmpty else { throw Invalid("Include at least one setting after schema = 1.") }
        var owners = SettingsProfile.ShortcutOwners()
        for path in fields.keys.sorted() {
            guard let value = fields[path] else { continue }
            try Self.validate(path, value)
            if path.hasPrefix("shortcuts."), let other = owners.record(value.text, for: path) {
                throw Invalid("\(path) and \(other) both use \(value.text). Choose different shortcuts.")
            }
        }
        self.fields = fields
    }

    /// nil represents an unsupported source type such as a date or float.
    static func validate(_ path: String, _ value: Value?) throws {
        guard paths.contains(path) else {
            let name = path.utf8.prefix(80).map { (33...126).contains($0) ? $0 : 63 }
            throw Invalid("Unknown setting '\(String(decoding: name, as: UTF8.self))'. Check spelling and case.")
        }
        switch path {
        case "general.defaultModeForNewSpaces":
            guard case .string(let mode) = value, SettingsProfile.Mode(rawValue: mode) != nil else {
                throw Invalid("\(path) must be one of \(SettingsProfile.Mode.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
        case "appearance.windowGap", "appearance.screenEdgeGap":
            guard case .integer(let gap) = value, SettingsProfile.gaps.contains(gap) else {
                throw Invalid("\(path) must be an integer from 0 to 24 in steps of 4.")
            }
        case "appearance.highlightActiveWindow", "appearance.disableHighlightInDragSnapMode":
            guard case .boolean = value else { throw Invalid("\(path) must be true or false.") }
        case "autoTiling.maxWindows":
            guard case .integer(let count) = value, (2...8).contains(count) else {
                throw Invalid("\(path) must be an integer from 2 to 8.")
            }
        case _ where path.hasPrefix("autoTiling.layouts."):
            guard case .string(let name) = value, SettingsProfile.Layout(rawValue: name) != nil else {
                let choices = SettingsProfile.Layout.allCases.map(\.rawValue).joined(separator: ", ")
                throw Invalid("\(path) must name a built-in layout. Choose from \(choices).")
            }
        default:
            guard case .string(let name) = value, SettingsProfile.validShortcut(name) else {
                throw Invalid("\(path) requires a physical US key with modifiers in ctrl-alt-shift-cmd order, a function key or disabled.")
            }
            if SettingsProfile.reservedShortcuts.contains(name) {
                throw Invalid("\(path) uses a reserved system shortcut. Choose another key or disabled.")
            }
        }
    }

    static let prefix = ["config", "apply", "--dry-run", "--profile-v1"]
    static let writePrefix = ["config", "apply", "--write", "--profile-v1"]
    static let previewHeader = "Profile preview (schema 1). Nothing was changed.\n"
    static let restartMessage = ProfileAppName.importRestartMessage
    static let recoveryMessage = "If the disk is full, free up space. Restart \(ProfileAppName.current) before checking or restoring your settings."
    static let shortcutsMessage = "Could not verify the current shortcuts. Check Shortcuts in Settings."

    func arguments(writing: Bool = false) throws -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let payload = try encoder.encode(fields)
        let argv = (writing ? Self.writePrefix : Self.prefix) + [String(decoding: payload, as: UTF8.self)]
        let request = try encoder.encode(RaptoControlRequest(argv: argv))
        guard request.count + 1 <= RaptoControlRequest.maxRequestBytes else {
            throw Invalid("Profile exceeds the command size limit.")
        }
        return argv
    }

    init(arguments: [String], writing: Bool = false) throws {
        let prefix = writing ? Self.writePrefix : Self.prefix
        guard arguments.count == prefix.count + 1, arguments.starts(with: prefix),
              let payload = arguments.last, payload.utf8.count < RaptoControlRequest.maxRequestBytes else {
            throw Invalid("Use the matching Rapto Debug command line tool for this profile.")
        }
        let fields = try JSONDecoder().decode([String: Value].self, from: Data(payload.utf8))
        try self.init(fields)
        // Codable ignores extra members and can merge duplicate JSON keys.
        // Require the exact encoding produced by the versioned client.
        guard try self.arguments(writing: writing).last?.utf8.elementsEqual(payload.utf8) == true else {
            throw Invalid("Invalid profile request.")
        }
    }
}
#endif
