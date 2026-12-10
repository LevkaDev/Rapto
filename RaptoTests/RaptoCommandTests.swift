import Testing
import Foundation
import Darwin
@testable import Rapto

@Suite("CLI & URL Scheme")
struct RaptoCommandTests {

    @Test("Parses inspect, control, and dotfiles CLI commands and rejects invalid input")
    func cliParsing() {
        #expect(RaptoCommandParser.parse(cliArguments: []) == .success(.help))
        #expect(RaptoCommandParser.parse(cliArguments: ["--help"]) == .success(.help))
        #expect(RaptoCommandParser.parse(cliArguments: ["--version"]) == .success(.version))

        #expect(RaptoCommandParser.parse(cliArguments: ["status"]) == .success(.status(json: false)))
        #expect(RaptoCommandParser.parse(cliArguments: ["status", "--json"]) == .success(.status(json: true)))
        #expect(RaptoCommandParser.parse(cliArguments: ["doctor", "--json"]) == .success(.doctor(json: true)))
        #expect(RaptoCommandParser.parse(cliArguments: ["windows", "--json"]) == .success(.listWindows(json: true)))
        #expect(RaptoCommandParser.parse(cliArguments: ["slots"]) == .success(.listSlots(json: false)))
        #expect(RaptoCommandParser.parse(cliArguments: ["slots", "--json"]) == .success(.listSlots(json: true)))
        #expect(RaptoCommandParser.parse(cliArguments: ["layouts"]) == .success(.listLayouts(json: false)))
        #expect(RaptoCommandParser.parse(cliArguments: ["workspaces"]) == .success(.listWorkspaces(json: false)))

        #expect(RaptoCommandParser.parse(cliArguments: ["mode", "auto"]) == .success(.setMode(.mode("autoTiling"))))
        #expect(RaptoCommandParser.parse(cliArguments: ["mode", "manual"]) == .success(.setMode(.mode("manualAssignment"))))
        #expect(RaptoCommandParser.parse(cliArguments: ["mode", "snap"]) == .success(.setMode(.mode("dragSnap"))))
        #expect(RaptoCommandParser.parse(cliArguments: ["mode", "off"]) == .success(.setMode(.mode("none"))))
        #expect(RaptoCommandParser.parse(cliArguments: ["mode", "cycle"]) == .success(.setMode(.cycle)))

        #expect(RaptoCommandParser.parse(cliArguments: ["layout", "restore"]) == .success(.restoreLayout))
        #expect(RaptoCommandParser.parse(cliArguments: ["layout", "2", "Columns"]) == .success(.applyLayout(query: "2 Columns")))
        #expect(RaptoCommandParser.parse(cliArguments: ["layout", "apply", "2 Columns"]) == .success(.applyLayout(query: "2 Columns")))

        #expect(RaptoCommandParser.parse(cliArguments: ["workspace", "Work"]) == .success(.openWorkspace(query: "Work")))
        #expect(RaptoCommandParser.parse(cliArguments: ["workspace", "open", "Deep", "Work"]) == .success(.openWorkspace(query: "Deep Work")))

        #expect(RaptoCommandParser.parse(cliArguments: ["space", "2"]) == .success(.switchSpace(.number(2))))
        #expect(RaptoCommandParser.parse(cliArguments: ["space", "next"]) == .success(.switchSpace(.next)))
        #expect(RaptoCommandParser.parse(cliArguments: ["space", "prev"]) == .success(.switchSpace(.previous)))

        #expect(RaptoCommandParser.parse(cliArguments: ["move-to-space", "3"]) == .success(.moveWindowToSpace(target: .number(3), app: nil, windowID: nil, follow: nil)))
        #expect(RaptoCommandParser.parse(cliArguments: ["move-to-space", "next", "--follow"]) == .success(.moveWindowToSpace(target: .next, app: nil, windowID: nil, follow: true)))
        #expect(RaptoCommandParser.parse(cliArguments: ["move-to-space", "prev", "--stay"]) == .success(.moveWindowToSpace(target: .previous, app: nil, windowID: nil, follow: false)))
        #expect(RaptoCommandParser.parse(cliArguments: ["move-to-space", "4", "--app", "Slack", "--stay"]) == .success(.moveWindowToSpace(target: .number(4), app: "Slack", windowID: nil, follow: false)))
        #expect(RaptoCommandParser.parse(cliArguments: ["move-to-space", "2", "--window", "9001", "--follow"]) == .success(.moveWindowToSpace(target: .number(2), app: nil, windowID: 9001, follow: true)))

        #expect(RaptoCommandParser.parse(cliArguments: ["focus", "4242"]) == .success(.focusWindow(4242)))
        #expect(RaptoCommandParser.parse(cliArguments: ["focus", "--app", "Slack"]) == .success(.focusApp("Slack")))
        #expect(RaptoCommandParser.parse(cliArguments: ["focus", "app", "Rakuten", "Viber"]) == .success(.focusApp("Rakuten Viber")))
        #expect(RaptoCommandParser.parse(cliArguments: ["focus", "left"]) == .success(.focusDirection(.left)))
        #expect(RaptoCommandParser.parse(cliArguments: ["focus", "slot", "3"]) == .success(.focusSlot(3)))
        #expect(RaptoCommandParser.parse(cliArguments: ["swap", "right"]) == .success(.swap(.right)))
        #expect(RaptoCommandParser.parse(cliArguments: ["swap", "slot", "1"]) == .success(.swapSlot(slot: 1, otherSlot: nil, app: nil, windowID: nil)))
        #expect(RaptoCommandParser.parse(cliArguments: ["swap", "slot", "1", "3"]) == .success(.swapSlot(slot: 1, otherSlot: 3, app: nil, windowID: nil)))
        #expect(RaptoCommandParser.parse(cliArguments: ["swap", "slot", "2", "--app", "Terminal"]) == .success(.swapSlot(slot: 2, otherSlot: nil, app: "Terminal", windowID: nil)))
        #expect(RaptoCommandParser.parse(cliArguments: ["swap", "slot", "2", "--window", "808"]) == .success(.swapSlot(slot: 2, otherSlot: nil, app: nil, windowID: 808)))
        #expect(RaptoCommandParser.parse(cliArguments: ["move", "up"]) == .success(.move(.up)))
        #expect(RaptoCommandParser.parse(cliArguments: ["move", "slot", "2"]) == .success(.moveToSlot(slot: 2, app: nil, windowID: nil)))
        #expect(RaptoCommandParser.parse(cliArguments: ["move", "slot", "3", "--app", "Slack"]) == .success(.moveToSlot(slot: 3, app: "Slack", windowID: nil)))
        #expect(RaptoCommandParser.parse(cliArguments: ["move", "--window", "515", "slot", "1"]) == .success(.moveToSlot(slot: 1, app: nil, windowID: 515)))
        #expect(RaptoCommandParser.parse(cliArguments: ["group", "next"]) == .success(.cycleGroup(next: true)))
        #expect(RaptoCommandParser.parse(cliArguments: ["group", "prev"]) == .success(.cycleGroup(next: false)))

        #expect(RaptoCommandParser.parse(cliArguments: ["float"]) == .success(.toggleFloat))
        #expect(RaptoCommandParser.parse(cliArguments: ["focus-mode"]) == .success(.toggleFocusMode))
        #expect(RaptoCommandParser.parse(cliArguments: ["flow"]) == .success(.openWindowFlow))
        #expect(RaptoCommandParser.parse(cliArguments: ["overlay"]) == .success(.toggleOverlay))
        #expect(RaptoCommandParser.parse(cliArguments: ["indicators"]) == .success(.toggleGroupIndicators))

        #expect(RaptoCommandParser.parse(cliArguments: ["pause"]) == .success(.pause(.pause)))
        #expect(RaptoCommandParser.parse(cliArguments: ["pause", "--toggle"]) == .success(.pause(.toggle)))
        #expect(RaptoCommandParser.parse(cliArguments: ["resume"]) == .success(.pause(.resume)))

        #expect(RaptoCommandParser.parse(cliArguments: ["config", "export"]) == .success(.configExport(path: nil)))
        #expect(RaptoCommandParser.parse(cliArguments: ["config", "export", "/tmp/rapto.json"]) == .success(.configExport(path: "/tmp/rapto.json")))
        #expect(RaptoCommandParser.parse(cliArguments: ["config", "import", "/tmp/rapto.json"]) == .success(.configImport(path: "/tmp/rapto.json")))

        // Invalid invocations
        if case .success = RaptoCommandParser.parse(cliArguments: ["unknown-cmd"]) {
            Issue.record("Expected failure for unknown command")
        }
        if case .success = RaptoCommandParser.parse(cliArguments: ["focus", "slot", "0"]) {
            Issue.record("Expected failure for slot 0")
        }
        if case .success = RaptoCommandParser.parse(cliArguments: ["mode", "bogus"]) {
            Issue.record("Expected failure for bogus mode")
        }
        if case .success = RaptoCommandParser.parse(cliArguments: ["config", "import"]) {
            Issue.record("Expected failure for missing config import path")
        }
        if case .success = RaptoCommandParser.parse(cliArguments: ["move-to-space", "2", "--app", "Slack", "--window", "42"]) {
            Issue.record("Expected failure when both --app and --window are given")
        }
        if case .success = RaptoCommandParser.parse(cliArguments: ["move", "slot", "0"]) {
            Issue.record("Expected failure for move slot 0")
        }
        if case .success = RaptoCommandParser.parse(cliArguments: ["move", "slot", "1", "2"]) {
            Issue.record("Expected failure when two slots are passed to move")
        }
        if case .success = RaptoCommandParser.parse(cliArguments: ["swap", "slot", "1", "3", "--app", "Slack"]) {
            Issue.record("Expected failure when combining two slots and --app in swap")
        }
    }

    @Test("Parses path-style and query-style rapto:// URLs and blocks config URLs for safety")
    func urlSchemeParsing() throws {
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://mode/auto"))) == .success(.setMode(.mode("autoTiling"))))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://mode?set=snap"))) == .success(.setMode(.mode("dragSnap"))))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://layout/restore"))) == .success(.restoreLayout))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://layout?apply=2%20Columns"))) == .success(.applyLayout(query: "2 Columns")))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://workspace/Deep%20Work"))) == .success(.openWorkspace(query: "Deep Work")))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://space/2"))) == .success(.switchSpace(.number(2))))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://move-to-space/next?follow=false"))) == .success(.moveWindowToSpace(target: .next, app: nil, windowID: nil, follow: false)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://move-to-space/4?app=Slack&follow=false"))) == .success(.moveWindowToSpace(target: .number(4), app: "Slack", windowID: nil, follow: false)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://focus/slot/4"))) == .success(.focusSlot(4)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://focus?app=Slack"))) == .success(.focusApp("Slack")))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://focus/app/Rakuten%20Viber"))) == .success(.focusApp("Rakuten Viber")))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://focus?window=777"))) == .success(.focusWindow(777)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://swap/right"))) == .success(.swap(.right)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://swap/slot/1"))) == .success(.swapSlot(slot: 1, otherSlot: nil, app: nil, windowID: nil)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://swap/slot/1/3"))) == .success(.swapSlot(slot: 1, otherSlot: 3, app: nil, windowID: nil)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://swap/slot/2?app=Terminal"))) == .success(.swapSlot(slot: 2, otherSlot: nil, app: "Terminal", windowID: nil)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://swap?slot=1&with=2"))) == .success(.swapSlot(slot: 1, otherSlot: 2, app: nil, windowID: nil)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://move/slot/2"))) == .success(.moveToSlot(slot: 2, app: nil, windowID: nil)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://move/slot/3?app=Slack"))) == .success(.moveToSlot(slot: 3, app: "Slack", windowID: nil)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://move?slot=1&window=42"))) == .success(.moveToSlot(slot: 1, app: nil, windowID: 42)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://group/prev"))) == .success(.cycleGroup(next: false)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://float"))) == .success(.toggleFloat))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://flow"))) == .success(.openWindowFlow))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://pause?toggle=1"))) == .success(.pause(.toggle)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://resume"))) == .success(.pause(.resume)))

        // Security: external URLs must never import or export settings files
        if case .success = RaptoCommandParser.parse(url: try #require(URL(string: "rapto://config/import?path=/tmp/x.json"))) {
            Issue.record("rapto://config URLs must be rejected")
        }
        if case .success = RaptoCommandParser.parse(url: try #require(URL(string: "https://rapto.app/mode/auto"))) {
            Issue.record("Non-rapto URL scheme must be rejected")
        }
    }

    @Test("Control socket path separates Release and Debug and stays within macOS sun_path limit")
    func controlSocketPaths() {
        let shortHome = URL(fileURLWithPath: "/Users/example")
        let releasePath = RaptoControlPaths.socketPath(bundleID: RaptoControlPaths.releaseBundleID, homeDirectory: shortHome, uid: 501)
        let debugPath = RaptoControlPaths.socketPath(bundleID: RaptoControlPaths.debugBundleID, homeDirectory: shortHome, uid: 501)
        #expect(releasePath.hasSuffix("/control.sock"))
        #expect(debugPath.hasSuffix("/control-debug.sock"))
        #expect(releasePath != debugPath)

        let veryLongHome = URL(fileURLWithPath: "/Users/" + String(repeating: "a", count: 90))
        let fallbackPath = RaptoControlPaths.socketPath(bundleID: RaptoControlPaths.releaseBundleID, homeDirectory: veryLongHome, uid: 501)
        #expect(fallbackPath.utf8.count <= RaptoControlPaths.maxUnixSocketPathBytes)
        #expect(fallbackPath == "/tmp/rapto-501-release.sock")
    }

    @Test("RaptoControlServer enforces 0600 permissions, handles JSON round-trip, and removes socket on stop")
    func controlServerSocketRoundTrip() throws {
        let socketPath = "/tmp/rapto-test-\(UUID().uuidString.prefix(8)).sock"
        let server = RaptoControlServer(socketPath: socketPath) { request in
            .success("echo:\(request.argv.joined(separator: ","))")
        }
        #expect(server.start())
        defer { server.stop() }

        let attrs = try FileManager.default.attributesOfItem(atPath: socketPath)
        let posixPerms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posixPerms == 0o600)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(connected == 0)

        var payload = try JSONEncoder().encode(RaptoControlRequest(argv: ["status", "--json"]))
        payload.append(0x0A)
        payload.withUnsafeBytes { raw in
            _ = write(fd, raw.baseAddress!, raw.count)
        }

        var responseData = Data()
        var chunk = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count <= 0 { break }
            responseData.append(chunk, count: count)
            if let nl = responseData.firstIndex(of: 0x0A) {
                responseData = responseData.prefix(upTo: nl)
                break
            }
        }

        let response = try JSONDecoder().decode(RaptoControlResponse.self, from: responseData)
        #expect(response.ok)
        #expect(response.exitCode == 0)
        #expect(response.stdout == "echo:status,--json")

        server.stop()
        #expect(!FileManager.default.fileExists(atPath: socketPath))
    }

    @Test("CLIInstaller installs, detects external links, updates, and uninstalls cleanly in an isolated bin dir")
    func cliInstallerLifecycle() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("rapto-cli-test-\(UUID().uuidString)", isDirectory: true)
        let binDir = tempRoot.appendingPathComponent("bin", isDirectory: true)
        let fakeBinary = tempRoot.appendingPathComponent("Rapto.app/Contents/Helpers/rapto")
        let otherBinary = tempRoot.appendingPathComponent("Other.app/Contents/Helpers/rapto")
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: otherBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        try Data("#!/bin/sh\n".utf8).write(to: fakeBinary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBinary.path)
        try Data("#!/bin/sh\n".utf8).write(to: otherBinary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: otherBinary.path)

        let dirs = [binDir.path]
        let expectedLink = binDir.appendingPathComponent("rapto").path

        #expect(CLIInstaller.status(bundledBinary: fakeBinary, candidateDirectories: dirs) == .notInstalled(suggestedPath: expectedLink))

        let installResult = CLIInstaller.install(bundledBinary: fakeBinary, candidateDirectories: dirs)
        #expect(installResult == .success(expectedLink))
        #expect(CLIInstaller.status(bundledBinary: fakeBinary, candidateDirectories: dirs) == .installed(linkPath: expectedLink))

        // Checking against another app bundle detects pointsElsewhere
        #expect(CLIInstaller.status(bundledBinary: otherBinary, candidateDirectories: dirs) == .pointsElsewhere(linkPath: expectedLink, destination: fakeBinary.standardizedFileURL.path))

        let uninstallResult = CLIInstaller.uninstall(bundledBinary: fakeBinary, candidateDirectories: dirs)
        #expect(uninstallResult == .success(expectedLink))
        #expect(CLIInstaller.status(bundledBinary: fakeBinary, candidateDirectories: dirs) == .notInstalled(suggestedPath: expectedLink))
    }

    @Test("SettingsSearch finds Command Line Tool section by CLI, URL scheme, and dotfiles terms")
    func settingsSearchIncludesCLI() {
        for query in ["cli", "terminal", "rapto://", "dotfiles"] {
            let results = SettingsSearch.filter(query: query)
            #expect(results.contains { $0.id == "general.cli" && $0.tab == .general })
        }
    }
}
