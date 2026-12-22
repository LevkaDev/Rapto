//
//  ConfigFileCommand.swift
//  Rapto
//

import Foundation

/// `rapto config init`, `status`, `list`, `get`, `set` and `reset`. The last four work on the
/// app's settings, so they need no file.
nonisolated enum ConfigFileCommand: Equatable {
    enum Existing: Equatable { case refuse, use, replace }

    case initialize(Existing)
    case status
    case list
    case get(String)
    case set(String, [String])
    case reset(String)

    nonisolated static let names = ["init", "status", "list", "get", "set", "reset"]

    nonisolated static func parse(_ name: String, _ rest: [String]) -> Result<Self, RaptoCommandError> {
        switch (name, rest.count) {
        case ("init", 0): return .success(.initialize(.refuse))
        case ("init", 1) where rest[0] == "--use-existing": return .success(.initialize(.use))
        case ("init", 1) where rest[0] == "--replace": return .success(.initialize(.replace))
        case ("status", 0): return .success(.status)
        case ("list", 0): return .success(.list)
        case ("get", 1): return .success(.get(rest[0]))
        case ("set", 2...): return .success(.set(rest[0], Array(rest.dropFirst())))
        case ("reset", 1): return .success(.reset(rest[0]))
        default: break
        }
        let arguments = switch name {
        case "init": " [--use-existing|--replace]"
        case "get", "reset": " <setting>"
        case "set": " <setting> <value>"
        default: ""
        }
        return .failure(RaptoCommandError("Usage: rapto config \(name)\(arguments)"))
    }

    @MainActor func run(in app: AppState) async -> RaptoControlResponse {
        switch self {
        case .status:
            return Self.describe(app.configFile)
        case .list:
            let values = ConfigSettings.values(in: app)
            let lines = ConfigSettings.all.compactMap { setting in values[setting.path].map { "\(setting.path) = \($0.literal)" } }
            return .success(lines.joined(separator: "\n") + "\n")
        case .get(let path):
            guard ConfigSettings.byPath[path] != nil else { return Self.unknown(path) }
            guard let value = ConfigSettings.values(in: app)[path] else {
                return .failure("\(path) has a value that cannot be written as text.")
            }
            return .success(value.literal + "\n")
        case .initialize(let existing):
            if let message = Self.obstacle(in: app) { return .failure(message) }
            return await Self.initialize(app.configFile, existing)
        case .set(let path, let words):
            guard let setting = ConfigSettings.byPath[path] else { return Self.unknown(path) }
            guard let value = setting.kind.value(from: words) else {
                return .failure("\(path) must be \(setting.kind.expectation).", exitCode: 2)
            }
            return await Self.change(path, to: value, in: app)
        case .reset(let path):
            guard ConfigSettings.byPath[path] != nil else { return Self.unknown(path) }
            guard let value = ConfigSettings.standard(path, in: app) else { return .failure("\(path) has no default.") }
            return await Self.change(path, to: value, in: app)
        }
    }

    @MainActor private static func change(_ path: String, to value: TOMLNode, in app: AppState) async -> RaptoControlResponse {
        // An edit of the file that is still on its way was made earlier, so it goes first
        await app.configFile.syncNow()
        if let message = obstacle(in: app) { return .failure(message) }
        do throws(ConfigSetting.Problem) {
            try ConfigSettings.apply([path: value], in: app)
        } catch {
            return .failure(error.message, exitCode: 2)
        }
        let now = ConfigSettings.values(in: app)[path]
        guard ConfigSettings.same(path, now, value) else {
            return .failure("\(path) stayed \(now?.literal ?? "as it was"). macOS or Rapto did not accept the change.")
        }
        await app.configFile.syncNow()
        var warning = ""
        if case .problem(let message) = app.configFile.status { warning = "The settings file was not updated. \(message)\n" }
        return RaptoControlResponse(ok: true, exitCode: 0, stdout: "\(path) = \(value.literal)\n", stderr: warning)
    }

    @MainActor private static func initialize(_ file: ConfigFile, _ existing: Existing) async -> RaptoControlResponse {
        if file.isEnabled, file.exists, existing == .refuse { return describe(file) }
        if file.exists, existing == .refuse {
            return .failure("\(file.displayPath) already exists. Add --use-existing to apply it, or --replace to write your current settings over it.")
        }
        guard file.exists || existing != .use else { return .failure("\(file.displayPath) does not exist.") }
        if existing == .use {
            await file.adopt()
        } else {
            do {
                try file.create()
            } catch {
                return .failure((error as? ConfigSetting.Problem)?.message ?? "Could not write \(file.displayPath). \(error.localizedDescription)")
            }
        }
        return describe(file)
    }

    @MainActor private static func describe(_ file: ConfigFile) -> RaptoControlResponse {
        switch file.status {
        case .off: .success("No settings file. Create one with: rapto config init\n")
        case .synced: .success("\(file.displayPath) is up to date.\n")
        case .waiting(let message): .success("\(file.displayPath): \(message)\n")
        case .problem(let message): .failure(message)
        }
    }

    @MainActor private static func obstacle(in app: AppState) -> String? {
        if app.isPaused { return RaptoCommandExecutor.pausedErrorMessage }
        if let message = app.settingsRecoveryMessage { return message }
        if app.settingsImportState == .awaitingRestart { return ProfilePatch.restartMessage }
        return app.settingsImportState != .idle || app.profileApplyInProgress ? ProfilePatch.busyMessage : nil
    }

    private nonisolated static func unknown(_ path: String) -> RaptoControlResponse {
        .failure("\(path) is not a Rapto setting. See: rapto config list", exitCode: 2)
    }
}
