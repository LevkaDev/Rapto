//
//  main.swift
//  rapto (CLI)
//
//  Lightweight command-line client bundled at `Rapto.app/Contents/Helpers/rapto`.
//  Communicates with the running Rapto app over its owner-only local Unix domain socket.
//

import Foundation
import Darwin

private struct ControlRequest: Encodable {
    let argv: [String]
}

private struct ControlResponse: Decodable {
    let ok: Bool
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

private let maxUnixSocketPathBytes = 103

private let localHelpText = """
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

private func socketPath(isDebug: Bool) -> String {
    let filename = isDebug ? "control-debug.sock" : "control.sock"
    let preferred = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Rapto", isDirectory: true)
        .appendingPathComponent(filename)
        .path
    if preferred.utf8.count <= maxUnixSocketPathBytes {
        return preferred
    }
    let suffix = isDebug ? "debug" : "release"
    return "/tmp/rapto-\(getuid())-\(suffix).sock"
}

private func candidateSocketPaths() -> [String] {
    if let override = ProcessInfo.processInfo.environment["RAPTO_SOCKET"], !override.isEmpty {
        return [override]
    }
    let exePath = resolvedExecutableURL().path
    let preferDebug = ProcessInfo.processInfo.environment["RAPTO_DEBUG"] == "1"
        || exePath.contains("Rapto Debug.app")
        || exePath.contains("/Build/Products/Debug/")
    if preferDebug {
        return [socketPath(isDebug: true), socketPath(isDebug: false)]
    }
    return [socketPath(isDebug: false), socketPath(isDebug: true)]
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

private func sendRequest(_ args: [String], toSocket path: String) -> ControlResponse? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var noSigPipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8CString)
    guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
        return nil
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
        rawBuffer.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
    }

    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return nil }

    guard var payload = try? JSONEncoder().encode(ControlRequest(argv: args)) else {
        return nil
    }
    payload.append(0x0A)

    let sentAll: Bool = payload.withUnsafeBytes { rawBuffer in
        guard let base = rawBuffer.baseAddress else { return false }
        var total = 0
        while total < payload.count {
            let written = write(fd, base.advanced(by: total), payload.count - total)
            if written <= 0 {
                if written < 0 && errno == EINTR { continue }
                return false
            }
            total += written
        }
        return true
    }
    guard sentAll else { return nil }

    var responseData = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while responseData.count < 4 * 1024 * 1024 {
        let count = read(fd, &chunk, chunk.count)
        if count < 0 {
            if errno == EINTR { continue }
            break
        }
        if count == 0 { break }
        responseData.append(chunk, count: count)
        if let newlineIndex = responseData.firstIndex(of: 0x0A) {
            responseData = responseData.prefix(upTo: newlineIndex)
            break
        }
    }

    guard !responseData.isEmpty else { return nil }
    return try? JSONDecoder().decode(ControlResponse.self, from: responseData)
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

let resolvedArgs = resolveRelativePaths(in: args)

for path in candidateSocketPaths() {
    if let response = sendRequest(resolvedArgs, toSocket: path) {
        writeOut(response.stdout)
        writeErr(response.stderr)
        exit(response.exitCode)
    }
}

writeErr("Rapto is not running. Start it with: open -a Rapto\n")
exit(1)
