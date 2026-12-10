//
//  RaptoCommand.swift
//  Rapto
//
//  Shared command model, CLI argument parser, `rapto://` URL parser, and local socket wire types.
//  Kept side-effect free (`nonisolated`) so every command path can be unit tested cleanly.
//

import Foundation
import Darwin

nonisolated enum RaptoDirection: String, CaseIterable, Sendable, Equatable {
    case left
    case right
    case up
    case down

    static func parse(_ token: String) -> RaptoDirection? {
        switch token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "left", "l", "h", "west": return .left
        case "right", "r", "l-arrow", "east": return .right
        case "up", "u", "k", "north": return .up
        case "down", "d", "j", "south": return .down
        default: return nil
        }
    }
}

nonisolated enum RaptoSpaceTarget: Sendable, Equatable {
    case number(Int)
    case next
    case previous

    static func parse(_ token: String) -> RaptoSpaceTarget? {
        let lower = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "next", "right", "+1": return .next
        case "prev", "previous", "left", "-1": return .previous
        default:
            if let num = Int(lower), num >= 1 {
                return .number(num)
            }
            return nil
        }
    }
}

nonisolated enum RaptoPauseAction: Sendable, Equatable {
    case pause
    case resume
    case toggle
}

nonisolated enum RaptoModeTarget: Sendable, Equatable {
    case mode(String) // matches TilingMode.rawValue
    case cycle

    static func parse(_ token: String) -> RaptoModeTarget? {
        switch token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "manual", "manualassignment", "manual-assignment":
            return .mode("manualAssignment")
        case "auto", "autotiling", "auto-tiling", "auto_tiling":
            return .mode("autoTiling")
        case "snap", "dragsnap", "drag-snap", "drag_snap", "drag-to-snap":
            return .mode("dragSnap")
        case "off", "none", "disabled":
            return .mode("none")
        case "cycle", "next":
            return .cycle
        default:
            return nil
        }
    }
}

nonisolated enum RaptoCommand: Sendable, Equatable {
    case help
    case version
    case status(json: Bool)
    case doctor(json: Bool)
    case listWindows(json: Bool)
    case listSlots(json: Bool)
    case listLayouts(json: Bool)
    case listWorkspaces(json: Bool)
    case setMode(RaptoModeTarget)
    case applyLayout(query: String)
    case restoreLayout
    case openWorkspace(query: String)
    case focusWindow(UInt32)
    case focusApp(String)
    case focusDirection(RaptoDirection)
    case focusSlot(Int)
    case swap(RaptoDirection)
    case swapSlot(slot: Int, otherSlot: Int?, app: String?, windowID: UInt32?)
    case move(RaptoDirection)
    case moveToSlot(slot: Int, app: String?, windowID: UInt32?)
    case cycleGroup(next: Bool)
    case toggleFloat
    case toggleFocusMode
    case toggleOverlay
    case openWindowFlow
    case toggleGroupIndicators
    case switchSpace(RaptoSpaceTarget)
    case moveWindowToSpace(target: RaptoSpaceTarget, app: String?, windowID: UInt32?, follow: Bool?)
    case pause(RaptoPauseAction)
    case configExport(path: String?)
    case configImport(path: String)
}

nonisolated struct RaptoCommandError: Error, Equatable, Sendable {
    let message: String
    let exitCode: Int32

    init(_ message: String, exitCode: Int32 = 2) {
        self.message = message
        self.exitCode = exitCode
    }
}

nonisolated struct RaptoControlRequest: Codable, Sendable, Equatable {
    let argv: [String]
}

nonisolated struct RaptoControlResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let exitCode: Int32
    let stdout: String
    let stderr: String

    static func success(_ output: String = "") -> RaptoControlResponse {
        RaptoControlResponse(ok: true, exitCode: 0, stdout: output, stderr: "")
    }

    static func failure(_ message: String, exitCode: Int32 = 1) -> RaptoControlResponse {
        let normalized = message.hasSuffix("\n") ? message : "\(message)\n"
        return RaptoControlResponse(ok: false, exitCode: exitCode, stdout: "", stderr: normalized)
    }
}

nonisolated enum RaptoControlPaths {
    static let releaseBundleID = "app.rapto.mac"
    static let debugBundleID = "app.rapto.mac.debug"
    /// `sockaddr_un.sun_path` holds 104 bytes on macOS including the trailing NUL.
    static let maxUnixSocketPathBytes = 103

    static func socketFilename(forBundleID bundleID: String?) -> String {
        bundleID == debugBundleID ? "control-debug.sock" : "control.sock"
    }

    static func socketPath(
        bundleID: String? = Bundle.main.bundleIdentifier,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        uid: uid_t = getuid()
    ) -> String {
        let filename = socketFilename(forBundleID: bundleID)
        let preferred = homeDirectory
            .appendingPathComponent("Library/Application Support/Rapto", isDirectory: true)
            .appendingPathComponent(filename)
            .path
        if preferred.utf8.count <= maxUnixSocketPathBytes {
            return preferred
        }
        let suffix = bundleID == debugBundleID ? "debug" : "release"
        return "/tmp/rapto-\(uid)-\(suffix).sock"
    }
}

nonisolated enum RaptoCommandParser {

    static let helpText = """
    Usage: rapto <command> [options]

    Inspect:
      status [--json]                   Show active display, desktop, mode, layout, and pause state
      doctor [--json]                   Check permissions and conflicting macOS Spaces/tiling settings
      windows [--json]                  List open windows across all desktops
      slots [--json]                    List slots and their windows on the active desktop
      layouts [--json]                  List available layouts and the active layout
      workspaces [--json]               List saved workspaces

    Control:
      mode <manual|auto|snap|off|cycle> Change the active desktop's tiling mode
      layout <name|id|restore>          Apply a layout by name or UUID, or restore the current layout
      workspace <name|id>               Open a saved workspace by name or UUID
      space <number|next|prev>          Switch to a desktop on the active display
      move-to-space <n|next|prev> [--app <name>|--window <id>] [--follow|--stay]
                                        Move the frontmost (or named) app/window to another desktop
      focus <window-id|left|right|up|down|slot 1-9|--app <name>>
                                        Focus a window, app by name, adjacent slot, or numbered slot
      swap <left|right|up|down|slot 1-9 [1-9] [--app <name>|--window <id>]>
                                        Swap with an adjacent slot, a numbered slot, or two slots directly
      move <left|right|up|down|slot 1-9 [--app <name>|--window <id>]>
                                        Move the frontmost (or named) window to an adjacent or numbered slot
      group <next|prev>                 Cycle windows stacked in the active group
      float                             Toggle floating state for the frontmost window
      focus-mode                        Toggle Focus Mode (expand/restore focused window)
      flow                              Toggle Window Flow 3D switcher
      overlay                           Toggle the Layout Overlay
      indicators                        Toggle group indicator visibility
      pause [--toggle]                  Pause Rapto (or toggle pause state)
      resume                            Resume Rapto

    Settings (dotfiles & Git):
      config export [path]              Export settings JSON to stdout or a file
      config import <path>              Import settings JSON (keeps a safety backup and restarts Rapto)

    General:
      help, --help, -h                  Show this help
      version, --version, -v            Show Rapto version

    URL scheme (Shortcuts, Stream Deck, BetterTouchTool, Alfred):
      rapto://mode/auto                 rapto://layout/restore
      rapto://workspace/Work            rapto://space/2
      rapto://focus/left                rapto://swap/right
      rapto://float                     rapto://flow
      rapto://pause?toggle=1            rapto://resume
    """

    // MARK: - CLI Parsing

    static func parse(cliArguments rawArgs: [String]) -> Result<RaptoCommand, RaptoCommandError> {
        guard !rawArgs.isEmpty else {
            return .success(.help)
        }

        let command = rawArgs[0].lowercased()
        let rest = Array(rawArgs.dropFirst())

        switch command {
        case "help", "-h", "--help":
            return .success(.help)
        case "version", "-v", "--version":
            return .success(.version)

        case "status":
            return parseInspectFlag(rest).map { .status(json: $0) }
        case "doctor":
            return parseInspectFlag(rest).map { .doctor(json: $0) }
        case "windows":
            return parseInspectFlag(rest).map { .listWindows(json: $0) }
        case "slots":
            return parseInspectFlag(rest).map { .listSlots(json: $0) }
        case "layouts":
            return parseInspectFlag(rest).map { .listLayouts(json: $0) }
        case "workspaces":
            return parseInspectFlag(rest).map { .listWorkspaces(json: $0) }

        case "mode":
            guard let token = rest.first, rest.count == 1 else {
                return .failure(RaptoCommandError("Usage: rapto mode <manual|auto|snap|off|cycle>"))
            }
            guard let target = RaptoModeTarget.parse(token) else {
                return .failure(RaptoCommandError("Unknown mode '\(token)'. Expected manual, auto, snap, off, or cycle."))
            }
            return .success(.setMode(target))

        case "layout":
            guard !rest.isEmpty else {
                return .failure(RaptoCommandError("Usage: rapto layout <name|id|restore>"))
            }
            if rest.count == 1 && rest[0].lowercased() == "restore" {
                return .success(.restoreLayout)
            }
            if rest.count >= 2 && rest[0].lowercased() == "apply" {
                let query = rest.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !query.isEmpty else {
                    return .failure(RaptoCommandError("Usage: rapto layout <name|id|restore>"))
                }
                return .success(.applyLayout(query: query))
            }
            let query = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return .success(.applyLayout(query: query))

        case "workspace":
            guard !rest.isEmpty else {
                return .failure(RaptoCommandError("Usage: rapto workspace <name|id>"))
            }
            let tokens = (rest.count >= 2 && rest[0].lowercased() == "open") ? Array(rest.dropFirst()) : rest
            let query = tokens.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                return .failure(RaptoCommandError("Usage: rapto workspace <name|id>"))
            }
            return .success(.openWorkspace(query: query))

        case "space", "desktop":
            guard let token = rest.first, rest.count == 1 else {
                return .failure(RaptoCommandError("Usage: rapto space <number|next|prev>"))
            }
            guard let target = RaptoSpaceTarget.parse(token) else {
                return .failure(RaptoCommandError("Invalid desktop target '\(token)'. Expected a number (1+), next, or prev."))
            }
            return .success(.switchSpace(target))

        case "move-to-space", "move-to-desktop":
            return parseMoveToSpace(rest)

        case "focus":
            return parseFocus(rest)

        case "swap":
            return parseSwap(rest)

        case "move":
            return parseMove(rest)

        case "group":
            guard let token = rest.first, rest.count == 1 else {
                return .failure(RaptoCommandError("Usage: rapto group <next|prev>"))
            }
            switch token.lowercased() {
            case "next", "right": return .success(.cycleGroup(next: true))
            case "prev", "previous", "left": return .success(.cycleGroup(next: false))
            default:
                return .failure(RaptoCommandError("Usage: rapto group <next|prev>"))
            }

        case "float":
            guard rest.isEmpty || (rest.count == 1 && rest[0].lowercased() == "toggle") else {
                return .failure(RaptoCommandError("Usage: rapto float [toggle]"))
            }
            return .success(.toggleFloat)

        case "focus-mode":
            guard rest.isEmpty || (rest.count == 1 && rest[0].lowercased() == "toggle") else {
                return .failure(RaptoCommandError("Usage: rapto focus-mode [toggle]"))
            }
            return .success(.toggleFocusMode)

        case "flow", "window-flow":
            guard rest.isEmpty else {
                return .failure(RaptoCommandError("Usage: rapto flow"))
            }
            return .success(.openWindowFlow)

        case "overlay":
            guard rest.isEmpty || (rest.count == 1 && rest[0].lowercased() == "toggle") else {
                return .failure(RaptoCommandError("Usage: rapto overlay"))
            }
            return .success(.toggleOverlay)

        case "indicators":
            guard rest.isEmpty || (rest.count == 1 && rest[0].lowercased() == "toggle") else {
                return .failure(RaptoCommandError("Usage: rapto indicators"))
            }
            return .success(.toggleGroupIndicators)

        case "pause":
            if rest.isEmpty {
                return .success(.pause(.pause))
            }
            if rest.count == 1 && (rest[0] == "--toggle" || rest[0].lowercased() == "toggle") {
                return .success(.pause(.toggle))
            }
            return .failure(RaptoCommandError("Usage: rapto pause [--toggle]"))

        case "resume":
            guard rest.isEmpty else {
                return .failure(RaptoCommandError("Usage: rapto resume"))
            }
            return .success(.pause(.resume))

        case "config":
            return parseConfig(rest)

        default:
            return .failure(RaptoCommandError("Unknown command '\(rawArgs[0])'. Run 'rapto --help' for usage."))
        }
    }

    private static func parseInspectFlag(_ args: [String]) -> Result<Bool, RaptoCommandError> {
        if args.isEmpty { return .success(false) }
        if args.count == 1 && args[0] == "--json" { return .success(true) }
        return .failure(RaptoCommandError("Unexpected arguments: \(args.joined(separator: " ")). Supported flag: --json"))
    }

    private static func parseMoveToSpace(_ args: [String]) -> Result<RaptoCommand, RaptoCommandError> {
        var targetToken: String?
        var appName: String?
        var windowID: UInt32?
        var follow: Bool?

        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--follow":
                follow = true
            case "--stay", "--no-follow":
                follow = false
            case "--app", "-a":
                guard index + 1 < args.count else {
                    return .failure(RaptoCommandError("Missing app name after '\(arg)'."))
                }
                index += 1
                let value = args[index].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else {
                    return .failure(RaptoCommandError("App name cannot be empty."))
                }
                appName = value
            case "--window", "-w":
                guard index + 1 < args.count, let parsed = UInt32(args[index + 1]) else {
                    return .failure(RaptoCommandError("Expected a numeric window ID after '\(arg)'."))
                }
                index += 1
                windowID = parsed
            default:
                if arg.hasPrefix("-") {
                    return .failure(RaptoCommandError("Unknown option '\(arg)'. Expected --app, --window, --follow, or --stay."))
                }
                if targetToken != nil {
                    return .failure(RaptoCommandError("Usage: rapto move-to-space <number|next|prev> [--app <name>|--window <id>] [--follow|--stay]"))
                }
                targetToken = arg
            }
            index += 1
        }

        if appName != nil && windowID != nil {
            return .failure(RaptoCommandError("Specify either --app or --window, not both."))
        }
        guard let token = targetToken, let target = RaptoSpaceTarget.parse(token) else {
            return .failure(RaptoCommandError("Usage: rapto move-to-space <number|next|prev> [--app <name>|--window <id>] [--follow|--stay]"))
        }
        return .success(.moveWindowToSpace(target: target, app: appName, windowID: windowID, follow: follow))
    }

    private static func parseFocus(_ args: [String]) -> Result<RaptoCommand, RaptoCommandError> {
        guard !args.isEmpty else {
            return .failure(RaptoCommandError("Usage: rapto focus <window-id|left|right|up|down|slot 1-9|--app <name>>"))
        }
        if args.count >= 2 && (args[0] == "--app" || args[0] == "-a" || args[0].lowercased() == "app") {
            let name = args.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                return .failure(RaptoCommandError("App name cannot be empty."))
            }
            return .success(.focusApp(name))
        }
        if args.count == 2 && args[0].lowercased() == "slot" {
            guard let slot = Int(args[1]), (1...9).contains(slot) else {
                return .failure(RaptoCommandError("Slot number must be between 1 and 9."))
            }
            return .success(.focusSlot(slot))
        }
        if args.count == 1 {
            let token = args[0]
            if let direction = RaptoDirection.parse(token) {
                return .success(.focusDirection(direction))
            }
            if let windowID = UInt32(token) {
                return .success(.focusWindow(windowID))
            }
        }
        return .failure(RaptoCommandError("Usage: rapto focus <window-id|left|right|up|down|slot 1-9|--app <name>>"))
    }

    private static func parseMove(_ args: [String]) -> Result<RaptoCommand, RaptoCommandError> {
        guard !args.isEmpty else {
            return .failure(RaptoCommandError("Usage: rapto move <left|right|up|down|slot 1-9 [--app <name>|--window <id>]>"))
        }
        if args.count == 1, let direction = RaptoDirection.parse(args[0]) {
            return .success(.move(direction))
        }
        return parseSlotAction(args, allowSecondSlot: false).map { parsed in
            .moveToSlot(slot: parsed.slot, app: parsed.app, windowID: parsed.windowID)
        }
    }

    private static func parseSwap(_ args: [String]) -> Result<RaptoCommand, RaptoCommandError> {
        guard !args.isEmpty else {
            return .failure(RaptoCommandError("Usage: rapto swap <left|right|up|down|slot 1-9 [1-9] [--app <name>|--window <id>]>"))
        }
        if args.count == 1, let direction = RaptoDirection.parse(args[0]) {
            return .success(.swap(direction))
        }
        return parseSlotAction(args, allowSecondSlot: true).map { parsed in
            .swapSlot(slot: parsed.slot, otherSlot: parsed.otherSlot, app: parsed.app, windowID: parsed.windowID)
        }
    }

    private struct ParsedSlotAction {
        let slot: Int
        let otherSlot: Int?
        let app: String?
        let windowID: UInt32?
    }

    private static func parseSlotAction(
        _ args: [String],
        allowSecondSlot: Bool
    ) -> Result<ParsedSlotAction, RaptoCommandError> {
        let usage = allowSecondSlot
            ? "Usage: rapto swap <left|right|up|down|slot 1-9 [1-9] [--app <name>|--window <id>]>"
            : "Usage: rapto move <left|right|up|down|slot 1-9 [--app <name>|--window <id>]>"
        var sawSlotKeyword = false
        var slotNumbers: [Int] = []
        var appName: String?
        var windowID: UInt32?

        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--app", "-a":
                guard index + 1 < args.count else {
                    return .failure(RaptoCommandError("Missing app name after '\(arg)'."))
                }
                index += 1
                let value = args[index].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else {
                    return .failure(RaptoCommandError("App name cannot be empty."))
                }
                appName = value
            case "--window", "-w":
                guard index + 1 < args.count, let parsed = UInt32(args[index + 1]) else {
                    return .failure(RaptoCommandError("Expected a numeric window ID after '\(arg)'."))
                }
                index += 1
                windowID = parsed
            default:
                if arg.hasPrefix("-") {
                    return .failure(RaptoCommandError("Unknown option '\(arg)'. Expected --app or --window."))
                }
                if !sawSlotKeyword && arg.lowercased() == "slot" {
                    sawSlotKeyword = true
                } else if sawSlotKeyword, let parsed = Int(arg) {
                    guard (1...9).contains(parsed) else {
                        return .failure(RaptoCommandError("Slot number must be between 1 and 9."))
                    }
                    slotNumbers.append(parsed)
                } else {
                    return .failure(RaptoCommandError(usage))
                }
            }
            index += 1
        }

        guard sawSlotKeyword, let firstSlot = slotNumbers.first else {
            return .failure(RaptoCommandError(usage))
        }
        let maxSlots = allowSecondSlot ? 2 : 1
        guard slotNumbers.count <= maxSlots else {
            return .failure(RaptoCommandError(usage))
        }
        let secondSlot = slotNumbers.count == 2 ? slotNumbers[1] : nil
        if appName != nil && windowID != nil {
            return .failure(RaptoCommandError("Specify either --app or --window, not both."))
        }
        if secondSlot != nil && (appName != nil || windowID != nil) {
            return .failure(RaptoCommandError("Cannot combine a second slot number with --app or --window."))
        }
        return .success(ParsedSlotAction(slot: firstSlot, otherSlot: secondSlot, app: appName, windowID: windowID))
    }

    private static func parseConfig(_ args: [String]) -> Result<RaptoCommand, RaptoCommandError> {
        guard let subcommand = args.first?.lowercased() else {
            return .failure(RaptoCommandError("Usage: rapto config <export [path]|import <path>>"))
        }
        let rest = Array(args.dropFirst())
        switch subcommand {
        case "export":
            if rest.isEmpty {
                return .success(.configExport(path: nil))
            }
            if rest.count == 1 {
                return .success(.configExport(path: rest[0]))
            }
            return .failure(RaptoCommandError("Usage: rapto config export [path]"))
        case "import":
            guard rest.count == 1, !rest[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(RaptoCommandError("Usage: rapto config import <path>"))
            }
            return .success(.configImport(path: rest[0]))
        default:
            return .failure(RaptoCommandError("Unknown config subcommand '\(subcommand)'. Expected export or import."))
        }
    }

    // MARK: - `rapto://` URL Parsing

    static func parse(url: URL) -> Result<RaptoCommand, RaptoCommandError> {
        guard let scheme = url.scheme?.lowercased(), scheme == "rapto" else {
            return .failure(RaptoCommandError("Unsupported URL scheme '\(url.scheme ?? "")'."))
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .failure(RaptoCommandError("Malformed rapto:// URL."))
        }

        let action = (components.host ?? "").lowercased()
        let pathSegments = url.pathComponents.filter { $0 != "/" }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            query[item.name.lowercased()] = item.value ?? ""
        }

        // Security: never allow external web links to overwrite settings or export files on disk.
        if action == "config" {
            return .failure(RaptoCommandError("Settings import/export is only available from the command line."))
        }

        switch action {
        case "mode":
            let token = query["set"] ?? query["value"] ?? pathSegments.first ?? ""
            guard let target = RaptoModeTarget.parse(token) else {
                return .failure(RaptoCommandError("Invalid mode '\(token)'. Expected manual, auto, snap, off, or cycle."))
            }
            return .success(.setMode(target))

        case "layout":
            if query["restore"] == "1" || query["restore"]?.lowercased() == "true"
                || pathSegments.first?.lowercased() == "restore" {
                return .success(.restoreLayout)
            }
            let target = query["apply"] ?? query["id"] ?? query["name"] ?? pathSegments.joined(separator: "/")
            let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return .failure(RaptoCommandError("Missing layout name or ID in rapto://layout URL."))
            }
            return .success(.applyLayout(query: trimmed))

        case "workspace":
            let target = query["open"] ?? query["id"] ?? query["name"] ?? pathSegments.joined(separator: "/")
            let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return .failure(RaptoCommandError("Missing workspace name or ID in rapto://workspace URL."))
            }
            return .success(.openWorkspace(query: trimmed))

        case "space", "desktop":
            if let moveToken = query["move"] ?? query["move-window"] {
                guard let target = RaptoSpaceTarget.parse(moveToken) else {
                    return .failure(RaptoCommandError("Invalid desktop target '\(moveToken)'."))
                }
                let app = query["app"].flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                let windowID = query["window"].flatMap(UInt32.init)
                return .success(.moveWindowToSpace(target: target, app: app, windowID: windowID, follow: parseOptionalBool(query["follow"])))
            }
            let token = query["switch"] ?? query["to"] ?? pathSegments.first ?? ""
            guard let target = RaptoSpaceTarget.parse(token) else {
                return .failure(RaptoCommandError("Invalid desktop target '\(token)'."))
            }
            return .success(.switchSpace(target))

        case "move-to-space", "move-to-desktop":
            let token = query["to"] ?? query["desktop"] ?? pathSegments.first ?? ""
            guard let target = RaptoSpaceTarget.parse(token) else {
                return .failure(RaptoCommandError("Invalid desktop target '\(token)'."))
            }
            let app = query["app"].flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let windowID = query["window"].flatMap(UInt32.init)
            return .success(.moveWindowToSpace(target: target, app: app, windowID: windowID, follow: parseOptionalBool(query["follow"])))

        case "focus":
            if let appRaw = query["app"]?.trimmingCharacters(in: .whitespacesAndNewlines), !appRaw.isEmpty {
                return .success(.focusApp(appRaw))
            }
            if pathSegments.count >= 2 && pathSegments[0].lowercased() == "app" {
                let appName = pathSegments.dropFirst().joined(separator: "/").trimmingCharacters(in: .whitespacesAndNewlines)
                if !appName.isEmpty {
                    return .success(.focusApp(appName))
                }
            }
            if let winRaw = query["window"] ?? query["id"], let windowID = UInt32(winRaw) {
                return .success(.focusWindow(windowID))
            }
            if let slotRaw = query["slot"], let slot = Int(slotRaw), (1...9).contains(slot) {
                return .success(.focusSlot(slot))
            }
            if pathSegments.count == 2 && pathSegments[0].lowercased() == "slot",
               let slot = Int(pathSegments[1]), (1...9).contains(slot) {
                return .success(.focusSlot(slot))
            }
            let dirToken = query["direction"] ?? pathSegments.first ?? ""
            if let direction = RaptoDirection.parse(dirToken) {
                return .success(.focusDirection(direction))
            }
            if let windowID = UInt32(dirToken) {
                return .success(.focusWindow(windowID))
            }
            return .failure(RaptoCommandError("Invalid rapto://focus URL."))

        case "swap":
            let app = query["app"].flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let windowID = query["window"].flatMap(UInt32.init)
            if app != nil && windowID != nil {
                return .failure(RaptoCommandError("Specify either app or window, not both."))
            }
            if let slotRaw = query["slot"] {
                guard let slot = Int(slotRaw), (1...9).contains(slot) else {
                    return .failure(RaptoCommandError("Slot number must be between 1 and 9."))
                }
                var otherSlot: Int?
                if let withRaw = query["with"] ?? query["other"], !withRaw.isEmpty {
                    guard let parsed = Int(withRaw), (1...9).contains(parsed) else {
                        return .failure(RaptoCommandError("Slot number must be between 1 and 9."))
                    }
                    otherSlot = parsed
                }
                if otherSlot != nil && (app != nil || windowID != nil) {
                    return .failure(RaptoCommandError("Cannot combine a second slot number with app or window."))
                }
                return .success(.swapSlot(slot: slot, otherSlot: otherSlot, app: app, windowID: windowID))
            }
            if pathSegments.first?.lowercased() == "slot" && (2...3).contains(pathSegments.count) {
                guard let slot = Int(pathSegments[1]), (1...9).contains(slot) else {
                    return .failure(RaptoCommandError("Slot number must be between 1 and 9."))
                }
                var otherSlot: Int?
                if pathSegments.count == 3 {
                    guard let parsed = Int(pathSegments[2]), (1...9).contains(parsed) else {
                        return .failure(RaptoCommandError("Slot number must be between 1 and 9."))
                    }
                    otherSlot = parsed
                }
                if otherSlot != nil && (app != nil || windowID != nil) {
                    return .failure(RaptoCommandError("Cannot combine a second slot number with app or window."))
                }
                return .success(.swapSlot(slot: slot, otherSlot: otherSlot, app: app, windowID: windowID))
            }
            let token = query["direction"] ?? pathSegments.first ?? ""
            guard let direction = RaptoDirection.parse(token) else {
                return .failure(RaptoCommandError("Invalid direction '\(token)' for rapto://swap."))
            }
            return .success(.swap(direction))

        case "move":
            let app = query["app"].flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let windowID = query["window"].flatMap(UInt32.init)
            if app != nil && windowID != nil {
                return .failure(RaptoCommandError("Specify either app or window, not both."))
            }
            if let slotRaw = query["slot"] {
                guard let slot = Int(slotRaw), (1...9).contains(slot) else {
                    return .failure(RaptoCommandError("Slot number must be between 1 and 9."))
                }
                return .success(.moveToSlot(slot: slot, app: app, windowID: windowID))
            }
            if pathSegments.count == 2 && pathSegments[0].lowercased() == "slot" {
                guard let slot = Int(pathSegments[1]), (1...9).contains(slot) else {
                    return .failure(RaptoCommandError("Slot number must be between 1 and 9."))
                }
                return .success(.moveToSlot(slot: slot, app: app, windowID: windowID))
            }
            let token = query["direction"] ?? pathSegments.first ?? ""
            guard let direction = RaptoDirection.parse(token) else {
                return .failure(RaptoCommandError("Invalid direction '\(token)' for rapto://move."))
            }
            return .success(.move(direction))

        case "group":
            let token = (query["direction"] ?? pathSegments.first ?? "next").lowercased()
            switch token {
            case "next", "right": return .success(.cycleGroup(next: true))
            case "prev", "previous", "left": return .success(.cycleGroup(next: false))
            default:
                return .failure(RaptoCommandError("Invalid direction '\(token)' for rapto://group."))
            }

        case "float":
            return .success(.toggleFloat)

        case "focus-mode":
            return .success(.toggleFocusMode)

        case "flow", "window-flow":
            return .success(.openWindowFlow)

        case "overlay":
            return .success(.toggleOverlay)

        case "indicators":
            return .success(.toggleGroupIndicators)

        case "pause":
            if parseOptionalBool(query["toggle"]) == true || pathSegments.first?.lowercased() == "toggle" {
                return .success(.pause(.toggle))
            }
            return .success(.pause(.pause))

        case "resume":
            return .success(.pause(.resume))

        default:
            return .failure(RaptoCommandError("Unknown rapto:// action '\(action)'."))
        }
    }

    private static func parseOptionalBool(_ raw: String?) -> Bool? {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default: return nil
        }
    }
}
