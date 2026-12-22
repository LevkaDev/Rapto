//
//  RaptoCommand.swift
//  Rapto
//
//  Shared command model, CLI argument parser, `rapto://` URL parser, and local socket wire types.
//  Kept side-effect free (`nonisolated`) so every command path can be unit tested cleanly.
//

import Foundation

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

nonisolated enum RaptoCommand: Sendable, Equatable {
    case help
    case version
    case status(json: Bool)
    case snapshot(displayID: String?)
    case doctor(json: Bool)
    case listWindows(json: Bool)
    case listSlots(json: Bool)
    case listLayouts(json: Bool)
    case listWorkspaces(json: Bool)
    case strict(StrictAction)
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
    case configDump
    case configPreview(ProfilePatch)
    case configApply(ProfilePatch)
    case configFile(ConfigFileCommand)

    /// While Rapto is paused, only read-only inspection, settings export, and pause/resume stay allowed.
    /// Every command that arranges, focuses, moves, or restarts window management is blocked.
    var isAllowedWhilePaused: Bool {
        switch self {
        case .help,
             .version,
             .status,
             .snapshot,
             .doctor,
             .listWindows,
             .listSlots,
             .listLayouts,
             .listWorkspaces,
             .pause,
             .configDump,
             .configPreview,
             .configExport,
             // Checks for itself: reading works while paused, changing does not
             .configFile:
            return true
        case .strict,
             .setMode,
             .applyLayout,
             .restoreLayout,
             .openWorkspace,
             .focusWindow,
             .focusApp,
             .focusDirection,
             .focusSlot,
             .swap,
             .swapSlot,
             .move,
             .moveToSlot,
             .cycleGroup,
             .toggleFloat,
             .toggleFocusMode,
             .toggleOverlay,
             .openWindowFlow,
             .toggleGroupIndicators,
             .switchSpace,
             .moveWindowToSpace,
             .configApply,
             .configImport:
            return false
        }
    }
}

nonisolated struct RaptoCommandError: Error, Equatable, Sendable {
    let message: String
    let exitCode: Int32

    init(_ message: String, exitCode: Int32 = 2) {
        self.message = message
        self.exitCode = exitCode
    }
}

nonisolated enum RaptoCommandParser {

    static let helpText = """
    Usage: rapto <command> [options]

    Inspect:
      status [--json]                   Show active display, desktop, mode, layout, and pause state
      snapshot [--display <id>] --json  Show layouts, slots, and windows on one or all displays
      doctor [--json]                   Check permissions and conflicting macOS Spaces/tiling settings
      windows [--json]                  List open windows across all desktops
      slots [--json]                    List slots and their windows on the active desktop
      layouts [--json]                  List available layouts and the active layout
      workspaces [--json]               List saved workspaces

    Strict actions (put all options before the command):
      --strict [--json] --if-session <uuid> --display <id> --if-desktop <id> mode <manual|auto|snap|off>
      --strict [--json] --if-session <uuid> --display <id> --if-desktop <id> layout <uuid>
      Use IDs from snapshot --json and layouts --json. Read a new snapshot before the next change.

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
    \(RaptoControlRequest.settingsHelp)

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

        if RaptoControlRequest(argv: rawArgs).isStrict {
            return StrictAction.parse(rawArgs).map(RaptoCommand.strict)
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
        case "snapshot":
            return parseSnapshot(rest)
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

    private static func parseSnapshot(_ args: [String]) -> Result<RaptoCommand, RaptoCommandError> {
        let usage = RaptoCommandError("Usage: rapto snapshot [--display <id>] --json")
        var json = false
        var displayID: String?
        var options = args.makeIterator()
        while let option = options.next() {
            switch option {
            case "--json" where !json:
                json = true
            case "--display" where displayID == nil:
                guard let id = options.next(), !id.isEmpty, !id.hasPrefix("-"), !id.contains(where: \.isWhitespace) else {
                    return .failure(usage)
                }
                displayID = id
            default:
                return .failure(usage)
            }
        }
        guard json else { return .failure(usage) }
        return .success(.snapshot(displayID: displayID))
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
        let usage = "Usage: rapto config <export [path]|import <path>|dump [path]|validate <path>|apply <path> [--dry-run]|init|status|list|get <setting>|set <setting> <value>|reset <setting>>"
        let choices = "export, import, dump, validate, apply, init, status, list, get, set or reset"
        guard let subcommand = args.first?.lowercased() else {
            return .failure(RaptoCommandError(usage))
        }
        let rest = Array(args.dropFirst())
        switch subcommand {
        case "dump":
            // Only a matching CLI can render this reply. The output path is
            // local to that client and must never reach the app.
            guard rest == Array(SettingsProfile.request.dropFirst(2)) else {
                return .failure(RaptoCommandError("Use the matching \(ProfileAppName.current) command line tool for config dump."))
            }
            return .success(.configDump)
        case "apply":
            let writing = rest.first == "--write"
            do {
                let patch = try ProfilePatch(arguments: ["config", "apply"] + rest, writing: writing)
                return .success(writing ? .configApply(patch) : .configPreview(patch))
            } catch let error as ProfilePatch.Invalid {
                return .failure(RaptoCommandError(error.message))
            } catch {
                return .failure(RaptoCommandError("Invalid profile request. Use the matching \(ProfileAppName.current) tool."))
            }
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
        case _ where ConfigFileCommand.names.contains(subcommand):
            return ConfigFileCommand.parse(subcommand, rest).map(RaptoCommand.configFile)
        default:
            return .failure(RaptoCommandError("Unknown config subcommand '\(subcommand)'. Expected \(choices)."))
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
            let key = item.name.lowercased()
            if query[key] != nil {
                return .failure(RaptoCommandError("Duplicate query parameter '\(item.name)'."))
            }
            query[key] = item.value ?? ""
        }

        // Security: never allow external web links to overwrite settings or export files on disk.
        if action == "config" {
            return .failure(RaptoCommandError("Settings import/export is only available from the command line."))
        }

        switch action {
        case "mode":
            if let error = validateAllowedQueryKeys(query, allowed: ["set", "value"], action: action) {
                return .failure(error)
            }
            guard pathSegments.count <= 1 else {
                return .failure(RaptoCommandError("Too many path segments in rapto://mode URL."))
            }
            let token: String
            switch singleURLValue(from: query, keys: ["set", "value"], pathValue: pathSegments.first, label: "mode") {
            case .failure(let error): return .failure(error)
            case .success(let value): token = value ?? ""
            }
            guard let target = RaptoModeTarget.parse(token) else {
                return .failure(RaptoCommandError("Invalid mode '\(token)'. Expected manual, auto, snap, off, or cycle."))
            }
            return .success(.setMode(target))

        case "layout":
            if let error = validateAllowedQueryKeys(query, allowed: ["restore", "apply", "id", "name"], action: action) {
                return .failure(error)
            }
            let pathTarget = pathSegments.isEmpty ? nil : pathSegments.joined(separator: "/")
            if query["restore"] != nil {
                let restoreFlag: Bool?
                switch parseOptionalStrictBool(from: query, key: "restore") {
                case .failure(let error): return .failure(error)
                case .success(let value): restoreFlag = value
                }
                guard restoreFlag == true else {
                    return .failure(RaptoCommandError("Expected restore=true in rapto://layout URL."))
                }
                let hasLayoutTarget = query["apply"] != nil || query["id"] != nil || query["name"] != nil
                let hasConflictingPath = pathTarget != nil && pathTarget?.lowercased() != "restore"
                if hasLayoutTarget || hasConflictingPath {
                    return .failure(RaptoCommandError("Cannot combine restore with a layout name or ID."))
                }
                return .success(.restoreLayout)
            }
            if pathSegments.count == 1 && pathSegments[0].lowercased() == "restore" && query.isEmpty {
                return .success(.restoreLayout)
            }
            let rawTarget: String
            switch singleURLValue(from: query, keys: ["apply", "id", "name"], pathValue: pathTarget, label: "layout") {
            case .failure(let error): return .failure(error)
            case .success(let value): rawTarget = value ?? ""
            }
            let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return .failure(RaptoCommandError("Missing layout name or ID in rapto://layout URL."))
            }
            return .success(.applyLayout(query: trimmed))

        case "workspace":
            if let error = validateAllowedQueryKeys(query, allowed: ["open", "id", "name"], action: action) {
                return .failure(error)
            }
            let pathTarget = pathSegments.isEmpty ? nil : pathSegments.joined(separator: "/")
            let rawTarget: String
            switch singleURLValue(from: query, keys: ["open", "id", "name"], pathValue: pathTarget, label: "workspace") {
            case .failure(let error): return .failure(error)
            case .success(let value): rawTarget = value ?? ""
            }
            let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return .failure(RaptoCommandError("Missing workspace name or ID in rapto://workspace URL."))
            }
            return .success(.openWorkspace(query: trimmed))

        case "space", "desktop":
            if query["move"] != nil || query["move-window"] != nil {
                if let error = validateAllowedQueryKeys(query, allowed: ["move", "move-window", "app", "window", "follow"], action: action) {
                    return .failure(error)
                }
                guard pathSegments.isEmpty else {
                    return .failure(RaptoCommandError("Cannot combine a desktop path segment with move query parameters."))
                }
                let moveToken: String
                switch singleURLValue(from: query, keys: ["move", "move-window"], pathValue: nil, label: "desktop target") {
                case .failure(let error): return .failure(error)
                case .success(let value): moveToken = value ?? ""
                }
                guard let target = RaptoSpaceTarget.parse(moveToken) else {
                    return .failure(RaptoCommandError("Invalid desktop target '\(moveToken)'."))
                }
                let windowTarget: (app: String?, windowID: UInt32?)
                switch parseOptionalURLTarget(from: query) {
                case .failure(let error): return .failure(error)
                case .success(let value): windowTarget = value
                }
                let follow: Bool?
                switch parseOptionalStrictBool(from: query, key: "follow") {
                case .failure(let error): return .failure(error)
                case .success(let value): follow = value
                }
                return .success(.moveWindowToSpace(target: target, app: windowTarget.app, windowID: windowTarget.windowID, follow: follow))
            }
            if let error = validateAllowedQueryKeys(query, allowed: ["switch", "to"], action: action) {
                return .failure(error)
            }
            guard pathSegments.count <= 1 else {
                return .failure(RaptoCommandError("Too many path segments in rapto://\(action) URL."))
            }
            let token: String
            switch singleURLValue(from: query, keys: ["switch", "to"], pathValue: pathSegments.first, label: "desktop target") {
            case .failure(let error): return .failure(error)
            case .success(let value): token = value ?? ""
            }
            guard let target = RaptoSpaceTarget.parse(token) else {
                return .failure(RaptoCommandError("Invalid desktop target '\(token)'."))
            }
            return .success(.switchSpace(target))

        case "move-to-space", "move-to-desktop":
            if let error = validateAllowedQueryKeys(query, allowed: ["to", "desktop", "app", "window", "follow"], action: action) {
                return .failure(error)
            }
            guard pathSegments.count <= 1 else {
                return .failure(RaptoCommandError("Too many path segments in rapto://\(action) URL."))
            }
            let token: String
            switch singleURLValue(from: query, keys: ["to", "desktop"], pathValue: pathSegments.first, label: "desktop target") {
            case .failure(let error): return .failure(error)
            case .success(let value): token = value ?? ""
            }
            guard let target = RaptoSpaceTarget.parse(token) else {
                return .failure(RaptoCommandError("Invalid desktop target '\(token)'."))
            }
            let windowTarget: (app: String?, windowID: UInt32?)
            switch parseOptionalURLTarget(from: query) {
            case .failure(let error): return .failure(error)
            case .success(let value): windowTarget = value
            }
            let follow: Bool?
            switch parseOptionalStrictBool(from: query, key: "follow") {
            case .failure(let error): return .failure(error)
            case .success(let value): follow = value
            }
            return .success(.moveWindowToSpace(target: target, app: windowTarget.app, windowID: windowTarget.windowID, follow: follow))

        case "focus":
            if let error = validateAllowedQueryKeys(query, allowed: ["app", "window", "id", "slot", "direction"], action: action) {
                return .failure(error)
            }
            let selectorCount =
                (query["app"] != nil ? 1 : 0)
                + (query["window"] != nil ? 1 : 0)
                + (query["id"] != nil ? 1 : 0)
                + (query["slot"] != nil ? 1 : 0)
                + (query["direction"] != nil ? 1 : 0)
                + (pathSegments.isEmpty ? 0 : 1)
            guard selectorCount == 1 else {
                return .failure(RaptoCommandError(
                    selectorCount == 0
                        ? "Missing target in rapto://focus URL."
                        : "Specify only one target in rapto://focus URL."
                ))
            }
            if query["app"] != nil {
                switch parseOptionalURLApp(from: query) {
                case .failure(let error): return .failure(error)
                case .success(let app?): return .success(.focusApp(app))
                case .success(nil): return .failure(RaptoCommandError("App name cannot be empty."))
                }
            }
            if query["window"] != nil || query["id"] != nil {
                switch parseOptionalURLWindowID(from: query, keys: ["window", "id"]) {
                case .failure(let error): return .failure(error)
                case .success(let windowID?): return .success(.focusWindow(windowID))
                case .success(nil): return .failure(RaptoCommandError("Expected a numeric window ID."))
                }
            }
            if let slotRaw = query["slot"] {
                return parseSlotNumber(slotRaw).map { .focusSlot($0) }
            }
            if let dirRaw = query["direction"] {
                guard let direction = RaptoDirection.parse(dirRaw) else {
                    return .failure(RaptoCommandError("Invalid direction '\(dirRaw)' for rapto://focus."))
                }
                return .success(.focusDirection(direction))
            }
            if pathSegments[0].lowercased() == "app" {
                let appName = pathSegments.dropFirst().joined(separator: "/").trimmingCharacters(in: .whitespacesAndNewlines)
                guard pathSegments.count >= 2, !appName.isEmpty else {
                    return .failure(RaptoCommandError("App name cannot be empty."))
                }
                return .success(.focusApp(appName))
            }
            if pathSegments[0].lowercased() == "slot" {
                guard pathSegments.count == 2 else {
                    return .failure(RaptoCommandError("Invalid rapto://focus/slot URL."))
                }
                return parseSlotNumber(pathSegments[1]).map { .focusSlot($0) }
            }
            guard pathSegments.count == 1 else {
                return .failure(RaptoCommandError("Invalid rapto://focus URL."))
            }
            let token = pathSegments[0]
            if let direction = RaptoDirection.parse(token) {
                return .success(.focusDirection(direction))
            }
            if let windowID = UInt32(token) {
                return .success(.focusWindow(windowID))
            }
            return .failure(RaptoCommandError("Invalid rapto://focus URL."))

        case "swap":
            if let error = validateAllowedQueryKeys(query, allowed: ["slot", "with", "other", "app", "window", "direction"], action: action) {
                return .failure(error)
            }
            let windowTarget: (app: String?, windowID: UInt32?)
            switch parseOptionalURLTarget(from: query) {
            case .failure(let error): return .failure(error)
            case .success(let value): windowTarget = value
            }
            if query["with"] != nil && query["other"] != nil {
                return .failure(RaptoCommandError("Specify either with or other, not both."))
            }
            let queryOtherRaw = query["with"] ?? query["other"]

            if let slotRaw = query["slot"] {
                guard pathSegments.isEmpty && query["direction"] == nil else {
                    return .failure(RaptoCommandError("Cannot combine slot query parameter with a path or direction in rapto://swap."))
                }
                let slot: Int
                switch parseSlotNumber(slotRaw) {
                case .failure(let error): return .failure(error)
                case .success(let value): slot = value
                }
                var otherSlot: Int?
                if let queryOtherRaw {
                    switch parseSlotNumber(queryOtherRaw) {
                    case .failure(let error): return .failure(error)
                    case .success(let value): otherSlot = value
                    }
                }
                if otherSlot != nil && (windowTarget.app != nil || windowTarget.windowID != nil) {
                    return .failure(RaptoCommandError("Cannot combine a second slot number with app or window."))
                }
                return .success(.swapSlot(slot: slot, otherSlot: otherSlot, app: windowTarget.app, windowID: windowTarget.windowID))
            }
            if pathSegments.first?.lowercased() == "slot" {
                guard query["direction"] == nil, (2...3).contains(pathSegments.count) else {
                    return .failure(RaptoCommandError("Invalid rapto://swap/slot URL."))
                }
                let slot: Int
                switch parseSlotNumber(pathSegments[1]) {
                case .failure(let error): return .failure(error)
                case .success(let value): slot = value
                }
                var otherSlot: Int?
                if pathSegments.count == 3 {
                    guard queryOtherRaw == nil else {
                        return .failure(RaptoCommandError("Specify the second slot either in the path or as a query parameter, not both."))
                    }
                    switch parseSlotNumber(pathSegments[2]) {
                    case .failure(let error): return .failure(error)
                    case .success(let value): otherSlot = value
                    }
                } else if let queryOtherRaw {
                    switch parseSlotNumber(queryOtherRaw) {
                    case .failure(let error): return .failure(error)
                    case .success(let value): otherSlot = value
                    }
                }
                if otherSlot != nil && (windowTarget.app != nil || windowTarget.windowID != nil) {
                    return .failure(RaptoCommandError("Cannot combine a second slot number with app or window."))
                }
                return .success(.swapSlot(slot: slot, otherSlot: otherSlot, app: windowTarget.app, windowID: windowTarget.windowID))
            }
            if queryOtherRaw != nil {
                return .failure(RaptoCommandError("The 'with'/'other' parameter requires a slot in rapto://swap."))
            }
            if windowTarget.app != nil || windowTarget.windowID != nil {
                return .failure(RaptoCommandError("Directional rapto://swap does not support app or window parameters; use rapto://swap/slot/<1-9> instead."))
            }
            guard pathSegments.count <= 1 else {
                return .failure(RaptoCommandError("Too many path segments in rapto://swap URL."))
            }
            let token: String
            switch singleURLValue(from: query, keys: ["direction"], pathValue: pathSegments.first, label: "direction") {
            case .failure(let error): return .failure(error)
            case .success(let value): token = value ?? ""
            }
            guard let direction = RaptoDirection.parse(token) else {
                return .failure(RaptoCommandError("Invalid direction '\(token)' for rapto://swap."))
            }
            return .success(.swap(direction))

        case "move":
            if let error = validateAllowedQueryKeys(query, allowed: ["slot", "app", "window", "direction"], action: action) {
                return .failure(error)
            }
            let windowTarget: (app: String?, windowID: UInt32?)
            switch parseOptionalURLTarget(from: query) {
            case .failure(let error): return .failure(error)
            case .success(let value): windowTarget = value
            }
            if let slotRaw = query["slot"] {
                guard pathSegments.isEmpty && query["direction"] == nil else {
                    return .failure(RaptoCommandError("Cannot combine slot query parameter with a path or direction in rapto://move."))
                }
                return parseSlotNumber(slotRaw).map { slot in
                    .moveToSlot(slot: slot, app: windowTarget.app, windowID: windowTarget.windowID)
                }
            }
            if pathSegments.first?.lowercased() == "slot" {
                guard query["direction"] == nil, pathSegments.count == 2 else {
                    return .failure(RaptoCommandError("Invalid rapto://move/slot URL."))
                }
                return parseSlotNumber(pathSegments[1]).map { slot in
                    .moveToSlot(slot: slot, app: windowTarget.app, windowID: windowTarget.windowID)
                }
            }
            if windowTarget.app != nil || windowTarget.windowID != nil {
                return .failure(RaptoCommandError("Directional rapto://move does not support app or window parameters; use rapto://move/slot/<1-9> instead."))
            }
            guard pathSegments.count <= 1 else {
                return .failure(RaptoCommandError("Too many path segments in rapto://move URL."))
            }
            let token: String
            switch singleURLValue(from: query, keys: ["direction"], pathValue: pathSegments.first, label: "direction") {
            case .failure(let error): return .failure(error)
            case .success(let value): token = value ?? ""
            }
            guard let direction = RaptoDirection.parse(token) else {
                return .failure(RaptoCommandError("Invalid direction '\(token)' for rapto://move."))
            }
            return .success(.move(direction))

        case "group":
            if let error = validateAllowedQueryKeys(query, allowed: ["direction"], action: action) {
                return .failure(error)
            }
            guard pathSegments.count <= 1 else {
                return .failure(RaptoCommandError("Too many path segments in rapto://group URL."))
            }
            let token: String
            switch singleURLValue(from: query, keys: ["direction"], pathValue: pathSegments.first, label: "direction") {
            case .failure(let error): return .failure(error)
            case .success(let value): token = (value ?? "next").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            switch token {
            case "next", "right": return .success(.cycleGroup(next: true))
            case "prev", "previous", "left": return .success(.cycleGroup(next: false))
            default:
                return .failure(RaptoCommandError("Invalid direction '\(token)' for rapto://group."))
            }

        case "float":
            if let error = validateToggleOnlyURL(query: query, pathSegments: pathSegments, action: action) {
                return .failure(error)
            }
            return .success(.toggleFloat)

        case "focus-mode":
            if let error = validateToggleOnlyURL(query: query, pathSegments: pathSegments, action: action) {
                return .failure(error)
            }
            return .success(.toggleFocusMode)

        case "flow", "window-flow":
            if let error = validateNoArgumentURL(query: query, pathSegments: pathSegments, action: action) {
                return .failure(error)
            }
            return .success(.openWindowFlow)

        case "overlay":
            if let error = validateToggleOnlyURL(query: query, pathSegments: pathSegments, action: action) {
                return .failure(error)
            }
            return .success(.toggleOverlay)

        case "indicators":
            if let error = validateToggleOnlyURL(query: query, pathSegments: pathSegments, action: action) {
                return .failure(error)
            }
            return .success(.toggleGroupIndicators)

        case "pause":
            if let error = validateAllowedQueryKeys(query, allowed: ["toggle"], action: action) {
                return .failure(error)
            }
            let pathToggle: Bool
            if pathSegments.isEmpty {
                pathToggle = false
            } else if pathSegments.count == 1 && pathSegments[0].lowercased() == "toggle" {
                pathToggle = true
            } else {
                return .failure(RaptoCommandError("Invalid path in rapto://pause URL."))
            }
            let queryToggle: Bool?
            switch parseOptionalStrictBool(from: query, key: "toggle") {
            case .failure(let error): return .failure(error)
            case .success(let value): queryToggle = value
            }
            if pathToggle && queryToggle == false {
                return .failure(RaptoCommandError("Conflicting toggle values in rapto://pause URL."))
            }
            if pathToggle || queryToggle == true {
                return .success(.pause(.toggle))
            }
            return .success(.pause(.pause))

        case "resume":
            if let error = validateNoArgumentURL(query: query, pathSegments: pathSegments, action: action) {
                return .failure(error)
            }
            return .success(.pause(.resume))

        default:
            return .failure(RaptoCommandError("Unknown rapto:// action '\(action)'."))
        }
    }

    private static func validateAllowedQueryKeys(
        _ query: [String: String],
        allowed: Set<String>,
        action: String
    ) -> RaptoCommandError? {
        if let unknown = query.keys.filter({ !allowed.contains($0) }).sorted().first {
            return RaptoCommandError("Unknown parameter '\(unknown)' for rapto://\(action).")
        }
        return nil
    }

    private static func validateNoArgumentURL(
        query: [String: String],
        pathSegments: [String],
        action: String
    ) -> RaptoCommandError? {
        if let error = validateAllowedQueryKeys(query, allowed: [], action: action) {
            return error
        }
        if !pathSegments.isEmpty {
            return RaptoCommandError("Unexpected path in rapto://\(action) URL.")
        }
        return nil
    }

    private static func validateToggleOnlyURL(
        query: [String: String],
        pathSegments: [String],
        action: String
    ) -> RaptoCommandError? {
        if let error = validateAllowedQueryKeys(query, allowed: [], action: action) {
            return error
        }
        if pathSegments.isEmpty || (pathSegments.count == 1 && pathSegments[0].lowercased() == "toggle") {
            return nil
        }
        return RaptoCommandError("Unexpected path in rapto://\(action) URL.")
    }

    private static func singleURLValue(
        from query: [String: String],
        keys: [String],
        pathValue: String?,
        label: String
    ) -> Result<String?, RaptoCommandError> {
        var values: [String] = []
        for key in keys {
            if let value = query[key] {
                values.append(value)
            }
        }
        if let pathValue {
            values.append(pathValue)
        }
        if values.count > 1 {
            return .failure(RaptoCommandError("Specify only one \(label)."))
        }
        return .success(values.first)
    }

    private static func parseOptionalURLApp(from query: [String: String]) -> Result<String?, RaptoCommandError> {
        guard let raw = query["app"] else { return .success(nil) }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(RaptoCommandError("App name cannot be empty."))
        }
        return .success(trimmed)
    }

    private static func parseOptionalURLWindowID(
        from query: [String: String],
        keys: [String] = ["window"]
    ) -> Result<UInt32?, RaptoCommandError> {
        let present = keys.compactMap { key in query[key].map { (key, $0) } }
        guard present.count <= 1 else {
            return .failure(RaptoCommandError("Specify only one window ID parameter."))
        }
        guard let (_, raw) = present.first else {
            return .success(nil)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = UInt32(trimmed) else {
            return .failure(RaptoCommandError("Invalid window ID '\(raw)'. Expected a numeric window ID."))
        }
        return .success(parsed)
    }

    private static func parseOptionalURLTarget(
        from query: [String: String]
    ) -> Result<(app: String?, windowID: UInt32?), RaptoCommandError> {
        let app: String?
        switch parseOptionalURLApp(from: query) {
        case .failure(let error): return .failure(error)
        case .success(let value): app = value
        }
        let windowID: UInt32?
        switch parseOptionalURLWindowID(from: query) {
        case .failure(let error): return .failure(error)
        case .success(let value): windowID = value
        }
        if app != nil && windowID != nil {
            return .failure(RaptoCommandError("Specify either app or window, not both."))
        }
        return .success((app, windowID))
    }

    private static func parseSlotNumber(_ raw: String) -> Result<Int, RaptoCommandError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slot = Int(trimmed), (1...9).contains(slot) else {
            return .failure(RaptoCommandError("Slot number must be between 1 and 9."))
        }
        return .success(slot)
    }

    private static func parseOptionalStrictBool(
        from query: [String: String],
        key: String
    ) -> Result<Bool?, RaptoCommandError> {
        guard let raw = query[key] else { return .success(nil) }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on": return .success(true)
        case "0", "false", "no", "off": return .success(false)
        default:
            return .failure(RaptoCommandError("Invalid boolean value '\(raw)' for '\(key)'. Expected true or false."))
        }
    }
}
