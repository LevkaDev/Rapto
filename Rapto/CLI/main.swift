//
//  main.swift
//  rapto (CLI)
//
//  Lightweight command-line client bundled at `Rapto.app/Contents/Helpers/rapto`.
//  Communicates with the running Rapto app over its owner-only local Unix domain socket.
//

import Foundation
import Darwin

private let localHelpText = """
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

private func writeOut(_ text: String) {
    guard !text.isEmpty, let data = text.data(using: .utf8) else { return }
    FileHandle.standardOutput.write(data)
}

private func writeErr(_ text: String) {
    guard !text.isEmpty, let data = text.data(using: .utf8) else { return }
    FileHandle.standardError.write(data)
}

private func resolvedExecutableURL() -> URL {
    let raw = CommandLine.arguments.first ?? ""
    if raw.contains("/") {
        return URL(fileURLWithPath: raw).resolvingSymlinksInPath()
    }
    var bufSize: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &bufSize)
    var buffer = [CChar](repeating: 0, count: Int(bufSize))
    if _NSGetExecutablePath(&buffer, &bufSize) == 0 {
        let path = String(cString: buffer)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath()
    }
    return URL(fileURLWithPath: raw)
}

private func bundledVersionString() -> String? {
    // Contents/MacOS/rapto -> Contents/Info.plist
    let contentsDir = resolvedExecutableURL()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let infoPlist = contentsDir.appendingPathComponent("Info.plist")
    guard let data = try? Data(contentsOf: infoPlist),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let short = plist["CFBundleShortVersionString"] as? String else {
        return nil
    }
    let build = plist["CFBundleVersion"] as? String ?? "0"
    return "Rapto \(short) (build \(build))"
}

/// Resolves relative file paths in `config export <path>` and `config import <path>` against the shell cwd
/// because the running Rapto app executes with `/` as its working directory.
private func resolveRelativePaths(in args: [String]) -> [String] {
    guard args.count == 3,
          args[0].lowercased() == "config",
          ["export", "import"].contains(args[1].lowercased()) else {
        return args
    }
    var updated = args
    let rawPath = args[2]
    let expanded = (rawPath as NSString).expandingTildeInPath
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    updated[2] = URL(fileURLWithPath: expanded, relativeTo: cwd).standardizedFileURL.path
    return updated
}

// MARK: - Entrypoint

let args = Array(CommandLine.arguments.dropFirst())

if args.isEmpty || ["help", "-h", "--help"].contains(args[0].lowercased()) {
    writeOut(localHelpText + "\n")
    exit(0)
}

if ["version", "-v", "--version"].contains(args[0].lowercased()) {
    if let version = bundledVersionString() {
        writeOut(version + "\n")
        exit(0)
    }
}

// The app's own parser. It must answer without a running app, so it comes before any socket.
if args == [TOMLTreeReply.command] {
    exit(ConfigDocumentTree.run())
}

let resolvedArgs = resolveRelativePaths(in: args)
let target = RaptoControlClient.resolveSocketTarget(
    environment: ProcessInfo.processInfo.environment,
    executablePath: resolvedExecutableURL().path
)
if args.count >= 2, args[0].lowercased() == "config", ["validate", "apply"].contains(args[1].lowercased()) {
    let result = ConfigProfile.run(Array(args.dropFirst()), target: target)
    writeOut(result.stdout)
    writeErr(result.stderr)
    exit(result.exitCode)
}
if args.count >= 2, args[0].lowercased() == "config", args[1].lowercased() == "dump" {
    let result = ConfigDump.run(Array(args.dropFirst(2)), target: target)
    writeErr(result.stderr)
    exit(result.exitCode)
}
let response = RaptoControlClient.send(arguments: resolvedArgs, to: target)
writeOut(response.stdout)
writeErr(response.stderr)
exit(response.exitCode)
