import Testing
import Foundation
import Darwin
@testable import Rapto

@Suite("CLI & URL Scheme")
struct RaptoCommandTests {

    @Test("Profile requests stay with the matching build even when the tool is copied")
    func profileRouting() {
        typealias Target = RaptoControlClient.SocketTarget
        let automatic = Target.auto(primary: "/release", fallback: "/debug")
        let debug = Target.explicitDebug("/debug")
        let release = Target.explicitRelease("/release")
        let custom = Target.explicitSocket("/fixture")
        #expect(automatic.profileTarget(debugBuild: false) == release)
        #expect(automatic.profileTarget(debugBuild: true) == debug)
        #expect(release.profileTarget(debugBuild: false) == release)
        #expect(release.profileTarget(debugBuild: true) == nil)
        #expect(debug.profileTarget(debugBuild: true) == debug)
        #expect(debug.profileTarget(debugBuild: false) == nil)
        for build in [false, true] {
            #expect(custom.profileTarget(debugBuild: build) == custom)
            #expect(automatic.profileTarget(debugBuild: build)?.candidatePaths.count == 1)
        }
        #expect(automatic.candidatePaths == ["/release", "/debug"])
    }

    @Test("Profile commands are listed in both builds and blocked in URLs")
    func profileAvailability() throws {
        let help = RaptoCommandParser.helpText
        #expect(!help.contains("Debug only"))
        for verb in ["dump", "validate", "apply"] {
            #expect(help.contains("config " + verb))
            let url = try #require(URL(string: "rapto://config/" + verb))
            #expect(throws: RaptoCommandError.self) { try RaptoCommandParser.parse(url: url).get() }
        }
        #expect(help.contains("config apply <path> --dry-run"))
        let patch = try ProfilePatch(["appearance.windowGap": .integer(12)])
        let preview = try patch.arguments()
        let write = try patch.arguments(writing: true)
        #expect(RaptoCommandParser.parse(cliArguments: SettingsProfile.request) == .success(.configDump))
        #expect(RaptoCommandParser.parse(cliArguments: preview) == .success(.configPreview(patch)))
        #expect(RaptoCommandParser.parse(cliArguments: write) == .success(.configApply(patch)))
    }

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

    @Test("Snapshot accepts all displays or an exact display ID in either flag order, even while paused")
    func snapshotParsing() throws {
        let all = try RaptoCommandParser.parse(cliArguments: ["snapshot", "--json"]).get()
        #expect(all == .snapshot(displayID: nil))
        #expect(all.isAllowedWhilePaused)

        let id = "display-ABC-42"
        for args in [["--display", id, "--json"], ["--json", "--display", id]] {
            let command = try RaptoCommandParser.parse(cliArguments: ["snapshot"] + args).get()
            #expect(command == .snapshot(displayID: id))
            #expect(command.isAllowedWhilePaused)
        }
    }

    @Test("Snapshot requires JSON and rejects missing, repeated or unknown options")
    func invalidSnapshotArguments() {
        for args in [
            [], ["--display", "screen-0"], ["--json", "--json"], ["--json", "--display"],
            ["--display", "--json"], ["--json", "--display", ""], ["--display", "  ", "--json"],
            ["--json", "--display", "--json"], ["--json", "--display", "A", "--display", "B"],
            ["--json", "extra"], ["--json", "--unknown"]
        ] {
            guard case .failure(let error) = RaptoCommandParser.parse(cliArguments: ["snapshot"] + args) else {
                Issue.record("Unexpectedly accepted snapshot arguments \(args)")
                continue
            }
            #expect(error.exitCode == 2)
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

    @Test("Rejects invalid, conflicting, or unsupported rapto:// query parameters instead of falling back to the active window")
    func urlSchemeStrictValidation() throws {
        let invalidURLs = [
            // Invalid or empty window / app / follow values must not silently fall back to the active window
            "rapto://move-to-space/2?window=unknown",
            "rapto://move-to-space/2?window=",
            "rapto://move-to-space/2?app=",
            "rapto://move-to-space/2?app=%20%20",
            "rapto://move-to-space/2?app=Slack&window=42",
            "rapto://move-to-space/2?follow=maybe",
            "rapto://move-to-space/2?win=42",
            "rapto://space?move=2&window=bad",
            "rapto://space?move=2&app=Slack&window=42",
            "rapto://space?move=2&follow=maybe",
            "rapto://space/2?app=Safari",
            "rapto://move?slot=2&window=bad",
            "rapto://move/slot/2?window=",
            "rapto://move/slot/2?app=",
            "rapto://move/slot/2?app=Slack&window=42",
            "rapto://move/slot/2?window=10&window=20",
            // Directional move/swap must reject app/window rather than silently ignoring them
            "rapto://move/left?app=Safari",
            "rapto://move/up?window=42",
            "rapto://swap/left?app=Safari",
            "rapto://swap/right?window=42",
            "rapto://swap/left?with=2",
            // Swap slot validation
            "rapto://swap?slot=1&window=bad",
            "rapto://swap?slot=1&app=",
            "rapto://swap?slot=1&with=",
            "rapto://swap?slot=1&with=bad",
            "rapto://swap/slot/1/3?app=Safari",
            "rapto://swap/slot/1/3?with=2",
            // Focus validation
            "rapto://focus?window=bad",
            "rapto://focus?app=",
            "rapto://focus?slot=99",
            "rapto://focus/left?window=bad",
            "rapto://focus?app=Slack&window=777",
            "rapto://focus/slot/4?app=Slack",
            // Strict boolean flags and stray parameters
            "rapto://pause?toggle=maybe",
            "rapto://pause?toggle=",
            "rapto://pause/toggle?toggle=false",
            "rapto://layout?restore=maybe",
            "rapto://layout?restore=false",
            "rapto://float?app=Safari",
            "rapto://mode/auto?foo=bar",
            "rapto://snapshot",
            "rapto://snapshot?json=1&display=screen-0"
        ]

        for raw in invalidURLs {
            let url = try #require(URL(string: raw))
            if case .success(let command) = RaptoCommandParser.parse(url: url) {
                Issue.record("Expected \(raw) to be rejected, but parsed as \(command)")
            }
        }

        // Valid URLs without explicit window/app and valid boolean variants still work
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://move-to-space/2"))) == .success(.moveWindowToSpace(target: .number(2), app: nil, windowID: nil, follow: nil)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://space?move=2&follow=true"))) == .success(.moveWindowToSpace(target: .number(2), app: nil, windowID: nil, follow: true)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://move/left"))) == .success(.move(.left)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://pause"))) == .success(.pause(.pause)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://pause?toggle=0"))) == .success(.pause(.pause)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://pause/toggle"))) == .success(.pause(.toggle)))
        #expect(RaptoCommandParser.parse(url: try #require(URL(string: "rapto://layout?restore=true"))) == .success(.restoreLayout))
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

    #if !RAPTO_HEADLESS_TESTS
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
    #endif

    @Test("RaptoControlClient isolates explicit Debug/Release/socket targets and aligns timeouts with server")
    func controlClientSocketTargetResolution() {
        let home = URL(fileURLWithPath: "/Users/example")
        let releasePath = RaptoControlPaths.socketPath(bundleID: RaptoControlPaths.releaseBundleID, homeDirectory: home, uid: 501)
        let debugPath = RaptoControlPaths.socketPath(bundleID: RaptoControlPaths.debugBundleID, homeDirectory: home, uid: 501)

        // Explicit RAPTO_SOCKET never falls back
        let custom = RaptoControlClient.resolveSocketTarget(
            environment: ["RAPTO_SOCKET": "/tmp/custom.sock", "RAPTO_DEBUG": "1"],
            executablePath: "/Applications/Rapto.app/Contents/Helpers/rapto",
            homeDirectory: home,
            uid: 501
        )
        #expect(custom == .explicitSocket("/tmp/custom.sock"))
        #expect(custom.candidatePaths == ["/tmp/custom.sock"])

        // RAPTO_DEBUG=1 targets Debug only and must never fall back to Release
        let envDebug = RaptoControlClient.resolveSocketTarget(
            environment: ["RAPTO_DEBUG": "1"],
            executablePath: "/Applications/Rapto.app/Contents/Helpers/rapto",
            homeDirectory: home,
            uid: 501
        )
        #expect(envDebug == .explicitDebug(debugPath))
        #expect(envDebug.candidatePaths == [debugPath])

        // RAPTO_DEBUG=0 targets Release only and must never fall back to Debug
        let envRelease = RaptoControlClient.resolveSocketTarget(
            environment: ["RAPTO_DEBUG": "0"],
            executablePath: "/Applications/Rapto Debug.app/Contents/Helpers/rapto",
            homeDirectory: home,
            uid: 501
        )
        #expect(envRelease == .explicitRelease(releasePath))
        #expect(envRelease.candidatePaths == [releasePath])

        // Debug binary targets Debug only
        let debugBundle = RaptoControlClient.resolveSocketTarget(
            environment: [:],
            executablePath: "/Applications/Rapto Debug.app/Contents/Helpers/rapto",
            homeDirectory: home,
            uid: 501
        )
        #expect(debugBundle == .explicitDebug(debugPath))
        #expect(debugBundle.candidatePaths == [debugPath])

        let derivedDebug = RaptoControlClient.resolveSocketTarget(
            environment: [:],
            executablePath: "/tmp/DerivedData/Build/Products/Debug/rapto",
            homeDirectory: home,
            uid: 501
        )
        #expect(derivedDebug == .explicitDebug(debugPath))
        #expect(derivedDebug.candidatePaths == [debugPath])

        // Release binary without explicit env tries Release first, then Debug only if connect fails
        let auto = RaptoControlClient.resolveSocketTarget(
            environment: [:],
            executablePath: "/Applications/Rapto.app/Contents/Helpers/rapto",
            homeDirectory: home,
            uid: 501
        )
        #expect(auto == .auto(primary: releasePath, fallback: debugPath))
        #expect(auto.candidatePaths == [releasePath, debugPath])

        // Client read timeout must exceed server handler timeout (so 6s+ slow replies succeed and server timeouts arrive cleanly)
        #expect(RaptoControlServer.defaultHandlerTimeoutSeconds >= 10)
        #expect(RaptoControlClient.defaultReadTimeoutSeconds > RaptoControlServer.defaultHandlerTimeoutSeconds)
    }

    #if !RAPTO_HEADLESS_TESTS
    @Test("RaptoControlClient falls back only on pre-connect errors and never retries a second socket after sending")
    func controlClientFallbackAndNoDuplicateDelivery() throws {
        final class AtomicCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() {
                lock.lock()
                value += 1
                lock.unlock()
            }
            var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }

        struct SocketSetupError: Error {}

        func startRawSocketServer(at path: String, onAccept: @escaping @Sendable (Int32) -> Void) throws -> (fd: Int32, stop: () -> Void) {
            unlink(path)
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw SocketSetupError() }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(path.utf8CString)
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                raw.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
            }
            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0, listen(fd, 4) == 0 else {
                close(fd)
                unlink(path)
                throw SocketSetupError()
            }

            DispatchQueue.global(qos: .userInitiated).async {
                let clientFD = accept(fd, nil, nil)
                guard clientFD >= 0 else { return }
                onAccept(clientFD)
                close(clientFD)
            }

            return (fd, {
                shutdown(fd, SHUT_RDWR)
                close(fd)
                unlink(path)
            })
        }

        // 1. Pre-connect failure (missing primary socket) falls back to live secondary
        let missingPrimary = "/tmp/rapto-missing-\(UUID().uuidString.prefix(8)).sock"
        let secondaryPath = "/tmp/rapto-sec-\(UUID().uuidString.prefix(8)).sock"
        let secondaryHits = AtomicCounter()
        let secondaryServer = RaptoControlServer(socketPath: secondaryPath) { request in
            secondaryHits.increment()
            return .success("secondary:\(request.argv.joined(separator: ","))")
        }
        #expect(secondaryServer.start())
        defer { secondaryServer.stop() }

        let fallbackResponse = RaptoControlClient.send(
            arguments: ["status"],
            to: .auto(primary: missingPrimary, fallback: secondaryPath),
            readTimeout: 2.0
        )
        #expect(fallbackResponse.ok)
        #expect(fallbackResponse.stdout == "secondary:status")
        #expect(secondaryHits.count == 1)

        // 2. Primary reads request and drops connection without replying -> must NOT retry secondary
        let dropPrimaryPath = "/tmp/rapto-drop-\(UUID().uuidString.prefix(8)).sock"
        let dropPrimaryReceived = DispatchSemaphore(value: 0)
        let dropServer = try startRawSocketServer(at: dropPrimaryPath) { clientFD in
            var buf = [UInt8](repeating: 0, count: 1024)
            _ = read(clientFD, &buf, buf.count)
            dropPrimaryReceived.signal()
            // Close immediately without sending a response
        }
        defer { dropServer.stop() }

        let dropResponse = RaptoControlClient.send(
            arguments: ["pause", "--toggle"],
            to: .auto(primary: dropPrimaryPath, fallback: secondaryPath),
            readTimeout: 2.0
        )
        #expect(dropPrimaryReceived.wait(timeout: .now() + 2.0) == .success)
        #expect(!dropResponse.ok)
        #expect(dropResponse.exitCode != 0)
        #expect(dropResponse.stderr.contains("unknown"))
        #expect(secondaryHits.count == 1)

        let strictPath = "/tmp/rapto-strict-\(UUID().uuidString.prefix(8)).sock"
        let strictServer = try startRawSocketServer(at: strictPath) { fd in
            var buffer = [UInt8](repeating: 0, count: 1024)
            _ = read(fd, &buffer, buffer.count)
        }
        defer { strictServer.stop() }
        let strict = RaptoControlClient.send(
            arguments: ["--strict", "--json", "--if-session", UUID().uuidString, "--display", "screen-A",
                        "--if-desktop", "space-37", "mode", "manual"],
            to: .auto(primary: strictPath, fallback: secondaryPath), readTimeout: 2
        )
        #expect(strict.exitCode == 1)
        #expect(strict.stdout.isEmpty)
        let error = try JSONDecoder().decode(RaptoJSONError.self, from: Data(strict.stderr.utf8))
        #expect(error.code == "outcomeUnknown")
        #expect(secondaryHits.count == 1)

        // 3. Primary reads request and stalls past client read timeout -> must NOT retry secondary
        let stallPrimaryPath = "/tmp/rapto-stall-\(UUID().uuidString.prefix(8)).sock"
        let releaseStall = DispatchSemaphore(value: 0)
        let stallServer = try startRawSocketServer(at: stallPrimaryPath) { clientFD in
            var buf = [UInt8](repeating: 0, count: 1024)
            _ = read(clientFD, &buf, buf.count)
            _ = releaseStall.wait(timeout: .now() + 2.0)
        }
        defer {
            releaseStall.signal()
            stallServer.stop()
        }

        let timeoutResponse = RaptoControlClient.send(
            arguments: ["pause", "--toggle"],
            to: .auto(primary: stallPrimaryPath, fallback: secondaryPath),
            readTimeout: 0.2
        )
        #expect(!timeoutResponse.ok)
        #expect(timeoutResponse.exitCode != 0)
        #expect(timeoutResponse.stderr.contains("timed out"))
        #expect(secondaryHits.count == 1)

        // 4. Slow reply within timeout succeeds on primary without touching secondary
        let slowPrimaryPath = "/tmp/rapto-slow-\(UUID().uuidString.prefix(8)).sock"
        let slowServer = try startRawSocketServer(at: slowPrimaryPath) { clientFD in
            var buf = [UInt8](repeating: 0, count: 1024)
            _ = read(clientFD, &buf, buf.count)
            Thread.sleep(forTimeInterval: 0.25)
            if var data = try? JSONEncoder().encode(RaptoControlResponse.success("slow-ok\n")) {
                data.append(0x0A)
                data.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        _ = write(clientFD, base, data.count)
                    }
                }
            }
        }
        defer { slowServer.stop() }

        let slowResponse = RaptoControlClient.send(
            arguments: ["status"],
            to: .auto(primary: slowPrimaryPath, fallback: secondaryPath),
            readTimeout: 2.0
        )
        #expect(slowResponse.ok)
        #expect(slowResponse.stdout == "slow-ok\n")
        #expect(secondaryHits.count == 1)
    }

    @Test("RaptoControlServer returns a clean timeout failure without racing late handler completion")
    func controlServerTimeoutHandling() throws {
        let socketPath = "/tmp/rapto-timeout-\(UUID().uuidString.prefix(8)).sock"
        let handlerDone = DispatchSemaphore(value: 0)
        let server = RaptoControlServer(socketPath: socketPath, handlerTimeout: 0.15) { _ in
            try? await Task.sleep(for: .milliseconds(350))
            handlerDone.signal()
            return .success("late-reply")
        }
        #expect(server.start())
        defer { server.stop() }

        let response = RaptoControlClient.send(
            arguments: ["status"],
            to: .explicitSocket(socketPath),
            readTimeout: 2.0
        )
        #expect(!response.ok)
        #expect(response.exitCode != 0)
        #expect(response.stderr.contains("Timed out"))

        // Let the slow handler finish cleanly so late ReplySlot.store runs before the test exits
        #expect(handlerDone.wait(timeout: .now() + 2.0) == .success)
    }

    @Test("Bundled rapto CLI binary honors RAPTO_SOCKET and exits non-zero when server drops connection")
    func bundledCLIBinaryTransportSafety() throws {
        let cliBinary = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rapto")
        guard FileManager.default.isExecutableFile(atPath: cliBinary.path) else {
            return
        }

        func runCLI(_ args: [String], env: [String: String]) throws -> (status: Int32, stdout: String, stderr: String) {
            let process = Process()
            process.executableURL = cliBinary
            process.arguments = args
            var mergedEnv = env
            mergedEnv["LLVM_PROFILE_FILE"] = "/dev/null"
            process.environment = mergedEnv
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe
            try process.run()
            process.waitUntilExit()
            let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (process.terminationStatus, stdout, stderr)
        }

        let socketPath = "/tmp/rapto-cli-bin-\(UUID().uuidString.prefix(8)).sock"
        let server = RaptoControlServer(socketPath: socketPath) { request in
            .success("bin:\(request.argv.joined(separator: ","))\n")
        }
        #expect(server.start())
        defer { server.stop() }

        let okResult = try runCLI(["status"], env: ["RAPTO_SOCKET": socketPath])
        #expect(okResult.status == 0)
        #expect(okResult.stdout == "bin:status\n")
        #expect(okResult.stderr.isEmpty)

        server.stop()
        let downResult = try runCLI(["status"], env: ["RAPTO_SOCKET": socketPath])
        #expect(downResult.status != 0)
        #expect(downResult.stderr.contains(socketPath))

        // Drop connection right after reading request -> binary must exit non-zero and report unknown outcome
        let dropPath = "/tmp/rapto-cli-drop-\(UUID().uuidString.prefix(8)).sock"
        unlink(dropPath)
        let dropFD = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(dropFD >= 0)
        defer {
            shutdown(dropFD, SHUT_RDWR)
            close(dropFD)
            unlink(dropPath)
        }
        var dropAddr = sockaddr_un()
        dropAddr.sun_family = sa_family_t(AF_UNIX)
        let dropPathBytes = Array(dropPath.utf8CString)
        withUnsafeMutableBytes(of: &dropAddr.sun_path) { raw in
            raw.copyBytes(from: dropPathBytes.map { UInt8(bitPattern: $0) })
        }
        let dropBound = withUnsafePointer(to: &dropAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(dropFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(dropBound == 0)
        #expect(listen(dropFD, 4) == 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let clientFD = accept(dropFD, nil, nil)
            guard clientFD >= 0 else { return }
            var buf = [UInt8](repeating: 0, count: 1024)
            _ = read(clientFD, &buf, buf.count)
            close(clientFD)
        }

        let dropResult = try runCLI(["pause", "--toggle"], env: ["RAPTO_SOCKET": dropPath])
        #expect(dropResult.status != 0)
        #expect(dropResult.stderr.contains("unknown"))
    }
    #endif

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

    @Test("CLIInstaller never deletes or overwrites an existing file, folder, or foreign symlink")
    func cliInstallerProtectsExistingItems() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("rapto-cli-safety-\(UUID().uuidString)", isDirectory: true)
        let fakeBinary = tempRoot.appendingPathComponent("Rapto.app/Contents/Helpers/rapto")
        try fm.createDirectory(at: fakeBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        try Data("#!/bin/sh\n".utf8).write(to: fakeBinary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBinary.path)

        // 1. Existing regular file
        let fileBinDir = tempRoot.appendingPathComponent("bin-file", isDirectory: true)
        try fm.createDirectory(at: fileBinDir, withIntermediateDirectories: true)
        let existingFile = fileBinDir.appendingPathComponent("rapto")
        let sentinel = Data("keep-me".utf8)
        try sentinel.write(to: existingFile)

        #expect(
            CLIInstaller.status(bundledBinary: fakeBinary, candidateDirectories: [fileBinDir.path])
                == .conflict(linkPath: existingFile.path, kind: .regularFile)
        )
        if case .success = CLIInstaller.install(bundledBinary: fakeBinary, candidateDirectories: [fileBinDir.path], replaceExistingRaptoLink: true) {
            Issue.record("install() must not overwrite an existing regular file")
        }
        if case .success = CLIInstaller.uninstall(bundledBinary: fakeBinary, candidateDirectories: [fileBinDir.path]) {
            Issue.record("uninstall() must not remove an existing regular file")
        }
        #expect(try Data(contentsOf: existingFile) == sentinel)

        // 2. Existing non-empty directory
        let dirBinDir = tempRoot.appendingPathComponent("bin-dir", isDirectory: true)
        let existingDir = dirBinDir.appendingPathComponent("rapto", isDirectory: true)
        let nestedFile = existingDir.appendingPathComponent("important.txt")
        try fm.createDirectory(at: existingDir, withIntermediateDirectories: true)
        try sentinel.write(to: nestedFile)

        #expect(
            CLIInstaller.status(bundledBinary: fakeBinary, candidateDirectories: [dirBinDir.path])
                == .conflict(linkPath: existingDir.path, kind: .directory)
        )
        if case .success = CLIInstaller.install(bundledBinary: fakeBinary, candidateDirectories: [dirBinDir.path], replaceExistingRaptoLink: true) {
            Issue.record("install() must not delete an existing directory")
        }
        if case .success = CLIInstaller.uninstall(bundledBinary: fakeBinary, candidateDirectories: [dirBinDir.path]) {
            Issue.record("uninstall() must not delete an existing directory")
        }
        #expect(try Data(contentsOf: nestedFile) == sentinel)
        #expect(!fm.fileExists(atPath: existingDir.appendingPathComponent("rapto").path))

        // 3. Existing foreign symlink (non-Rapto executable)
        let foreignBinDir = tempRoot.appendingPathComponent("bin-foreign", isDirectory: true)
        try fm.createDirectory(at: foreignBinDir, withIntermediateDirectories: true)
        let foreignTarget = tempRoot.appendingPathComponent("other-tool")
        try Data("#!/bin/sh\n".utf8).write(to: foreignTarget)
        let foreignLink = foreignBinDir.appendingPathComponent("rapto")
        try fm.createSymbolicLink(atPath: foreignLink.path, withDestinationPath: foreignTarget.path)

        #expect(
            CLIInstaller.status(bundledBinary: fakeBinary, candidateDirectories: [foreignBinDir.path])
                == .conflict(linkPath: foreignLink.path, kind: .foreignSymlink(destination: foreignTarget.standardizedFileURL.path))
        )
        if case .success = CLIInstaller.install(bundledBinary: fakeBinary, candidateDirectories: [foreignBinDir.path], replaceExistingRaptoLink: true) {
            Issue.record("install() must not overwrite a foreign symlink")
        }
        if case .success = CLIInstaller.uninstall(bundledBinary: fakeBinary, candidateDirectories: [foreignBinDir.path]) {
            Issue.record("uninstall() must not remove a foreign symlink")
        }
        #expect((try? fm.destinationOfSymbolicLink(atPath: foreignLink.path)) == foreignTarget.path)

        // 4. Existing foreign app bundle symlink with another CFBundleIdentifier
        let impostorBinDir = tempRoot.appendingPathComponent("bin-impostor", isDirectory: true)
        try fm.createDirectory(at: impostorBinDir, withIntermediateDirectories: true)
        let impostorBinary = tempRoot.appendingPathComponent("Impostor/Rapto.app/Contents/Helpers/rapto")
        try fm.createDirectory(at: impostorBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: impostorBinary)
        let impostorPlist = tempRoot.appendingPathComponent("Impostor/Rapto.app/Contents/Info.plist")
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.notrapto"],
            format: .xml,
            options: 0
        )
        try plistData.write(to: impostorPlist)
        let impostorLink = impostorBinDir.appendingPathComponent("rapto")
        try fm.createSymbolicLink(atPath: impostorLink.path, withDestinationPath: impostorBinary.path)

        #expect(
            CLIInstaller.status(bundledBinary: fakeBinary, candidateDirectories: [impostorBinDir.path])
                == .conflict(linkPath: impostorLink.path, kind: .foreignSymlink(destination: impostorBinary.standardizedFileURL.path))
        )

        // 5. Existing dangling foreign symlink
        let danglingBinDir = tempRoot.appendingPathComponent("bin-dangling", isDirectory: true)
        try fm.createDirectory(at: danglingBinDir, withIntermediateDirectories: true)
        let missingTarget = tempRoot.appendingPathComponent("missing-other-tool").path
        let danglingLink = danglingBinDir.appendingPathComponent("rapto")
        try fm.createSymbolicLink(atPath: danglingLink.path, withDestinationPath: missingTarget)

        #expect(
            CLIInstaller.status(bundledBinary: fakeBinary, candidateDirectories: [danglingBinDir.path])
                == .conflict(linkPath: danglingLink.path, kind: .foreignSymlink(destination: URL(fileURLWithPath: missingTarget).standardizedFileURL.path))
        )
        if case .success = CLIInstaller.install(bundledBinary: fakeBinary, candidateDirectories: [danglingBinDir.path], replaceExistingRaptoLink: true) {
            Issue.record("install() must not overwrite a dangling foreign symlink")
        }
        if case .success = CLIInstaller.uninstall(bundledBinary: fakeBinary, candidateDirectories: [danglingBinDir.path]) {
            Issue.record("uninstall() must not remove a dangling foreign symlink")
        }
        #expect((try? fm.destinationOfSymbolicLink(atPath: danglingLink.path)) == missingTarget)
    }

    @Test("CLIInstaller updates verified Rapto symlinks only with opt-in, surfaces PATH shadowing, and guards TOCTOU")
    func cliInstallerVerifiedLinksShadowingAndTOCTOU() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("rapto-cli-toctou-\(UUID().uuidString)", isDirectory: true)
        let releaseBinary = tempRoot.appendingPathComponent("Rapto.app/Contents/Helpers/rapto")
        let debugBinary = tempRoot.appendingPathComponent("Rapto Debug.app/Contents/Helpers/rapto")
        let dir1 = tempRoot.appendingPathComponent("dir1", isDirectory: true)
        let dir2 = tempRoot.appendingPathComponent("dir2", isDirectory: true)
        try fm.createDirectory(at: releaseBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: debugBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir1, withIntermediateDirectories: true)
        try fm.createDirectory(at: dir2, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        try Data("#!/bin/sh\n".utf8).write(to: releaseBinary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: releaseBinary.path)
        try Data("#!/bin/sh\n".utf8).write(to: debugBinary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: debugBinary.path)

        // Verified dangling Rapto symlink (moved/deleted old Rapto.app) requires explicit opt-in to replace
        let staleRaptoPath = tempRoot.appendingPathComponent("Moved/Rapto.app/Contents/Helpers/rapto").standardizedFileURL.path
        let link1 = dir1.appendingPathComponent("rapto")
        try fm.createSymbolicLink(atPath: link1.path, withDestinationPath: staleRaptoPath)

        #expect(
            CLIInstaller.status(bundledBinary: releaseBinary, candidateDirectories: [dir1.path])
                == .pointsElsewhere(linkPath: link1.path, destination: staleRaptoPath)
        )
        if case .success = CLIInstaller.install(bundledBinary: releaseBinary, candidateDirectories: [dir1.path], replaceExistingRaptoLink: false) {
            Issue.record("install() must require replaceExistingRaptoLink to replace another Rapto link")
        }
        #expect((try? fm.destinationOfSymbolicLink(atPath: link1.path)) == staleRaptoPath)

        #expect(
            CLIInstaller.install(bundledBinary: releaseBinary, candidateDirectories: [dir1.path], replaceExistingRaptoLink: true)
                == .success(link1.path)
        )
        #expect(
            CLIInstaller.status(bundledBinary: releaseBinary, candidateDirectories: [dir1.path])
                == .installed(linkPath: link1.path)
        )

        // PATH shadowing: conflict in dir1 must not be hidden by matching link in dir2
        let link2 = dir2.appendingPathComponent("rapto")
        try fm.removeItem(at: link1)
        try Data("other".utf8).write(to: link1)
        try fm.createSymbolicLink(atPath: link2.path, withDestinationPath: releaseBinary.standardizedFileURL.path)

        #expect(
            CLIInstaller.status(bundledBinary: releaseBinary, candidateDirectories: [dir1.path, dir2.path])
                == .conflict(linkPath: link1.path, kind: .regularFile)
        )

        // TOCTOU 1: regular file appears between status() and fresh install
        try fm.removeItem(at: link1)
        try fm.removeItem(at: link2)
        let racedContent = Data("appeared-mid-flight".utf8)
        let raceFresh = CLIInstaller.install(bundledBinary: releaseBinary, candidateDirectories: [dir1.path]) {
            try? racedContent.write(to: link1)
        }
        if case .success = raceFresh {
            Issue.record("Fresh install must fail if a file appears before symlink creation")
        }
        #expect(try Data(contentsOf: link1) == racedContent)

        // TOCTOU 2: verified Rapto link replaced by a regular file right before update
        try fm.removeItem(at: link1)
        try fm.createSymbolicLink(atPath: link1.path, withDestinationPath: debugBinary.standardizedFileURL.path)
        let raceUpdate = CLIInstaller.install(
            bundledBinary: releaseBinary,
            candidateDirectories: [dir1.path],
            replaceExistingRaptoLink: true
        ) {
            try? fm.removeItem(at: link1)
            try? racedContent.write(to: link1)
        }
        if case .success = raceUpdate {
            Issue.record("Update must fail if target changes to a file before replacement")
        }
        #expect(try Data(contentsOf: link1) == racedContent)

        // TOCTOU 3: verified Rapto link replaced by a foreign symlink right before uninstall
        try fm.removeItem(at: link1)
        try fm.createSymbolicLink(atPath: link1.path, withDestinationPath: releaseBinary.standardizedFileURL.path)
        let foreignPath = tempRoot.appendingPathComponent("foreign-bin").path
        let raceUninstall = CLIInstaller.uninstall(bundledBinary: releaseBinary, candidateDirectories: [dir1.path]) {
            try? fm.removeItem(at: link1)
            try? fm.createSymbolicLink(atPath: link1.path, withDestinationPath: foreignPath)
        }
        if case .success = raceUninstall {
            Issue.record("Uninstall must fail if target changes to a foreign link before unlink")
        }
        #expect((try? fm.destinationOfSymbolicLink(atPath: link1.path)) == foreignPath)
    }

    @Test("CLIInstaller privileged shell commands protect files, folders, foreign links, and races")
    func cliInstallerPrivilegedShellCommands() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("rapto-cli-priv-\(UUID().uuidString)", isDirectory: true)
        let releaseBinary = tempRoot.appendingPathComponent("Rapto.app/Contents/Helpers/rapto")
        let debugBinary = tempRoot.appendingPathComponent("Rapto Debug.app/Contents/Helpers/rapto")
        try fm.createDirectory(at: releaseBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: debugBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        try Data("#!/bin/sh\n".utf8).write(to: releaseBinary)
        try Data("#!/bin/sh\n".utf8).write(to: debugBinary)

        func runShell(_ command: String) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }

        // Fresh install creates missing parent dir and symlink
        let freshLink = tempRoot.appendingPathComponent("nested/bin/rapto")
        let freshCmd = try #require(
            CLIInstaller.privilegedInstallShellCommand(
                binaryPath: releaseBinary.path,
                linkPath: freshLink.path,
                expectedRawTarget: nil
            )
        )
        #expect(try runShell(freshCmd) == 0)
        #expect((try? fm.destinationOfSymbolicLink(atPath: freshLink.path)) == releaseBinary.path)

        // Fresh install refuses regular file and leaves contents intact
        let fileLink = tempRoot.appendingPathComponent("priv-file/rapto")
        try fm.createDirectory(at: fileLink.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sentinel = Data("do-not-delete".utf8)
        try sentinel.write(to: fileLink)
        let fileCmd = try #require(
            CLIInstaller.privilegedInstallShellCommand(
                binaryPath: releaseBinary.path,
                linkPath: fileLink.path,
                expectedRawTarget: nil
            )
        )
        #expect(try runShell(fileCmd) != 0)
        #expect(try Data(contentsOf: fileLink) == sentinel)

        // Fresh install refuses non-empty directory and does not create a nested link inside it
        let dirLink = tempRoot.appendingPathComponent("priv-dir/rapto", isDirectory: true)
        let nested = dirLink.appendingPathComponent("keep.txt")
        try fm.createDirectory(at: dirLink, withIntermediateDirectories: true)
        try sentinel.write(to: nested)
        let dirCmd = try #require(
            CLIInstaller.privilegedInstallShellCommand(
                binaryPath: releaseBinary.path,
                linkPath: dirLink.path,
                expectedRawTarget: nil
            )
        )
        #expect(try runShell(dirCmd) != 0)
        #expect(try Data(contentsOf: nested) == sentinel)
        #expect(!fm.fileExists(atPath: dirLink.appendingPathComponent("rapto").path))

        // Verified update succeeds on matching Rapto link (with space in path) and refuses swapped file
        let updateLink = tempRoot.appendingPathComponent("priv-update/rapto")
        try fm.createDirectory(at: updateLink.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: updateLink.path, withDestinationPath: debugBinary.path)
        let updateCmd = try #require(
            CLIInstaller.privilegedInstallShellCommand(
                binaryPath: releaseBinary.path,
                linkPath: updateLink.path,
                expectedRawTarget: debugBinary.path
            )
        )
        #expect(try runShell(updateCmd) == 0)
        #expect((try? fm.destinationOfSymbolicLink(atPath: updateLink.path)) == releaseBinary.path)

        // Re-running with stale expected target fails cleanly
        #expect(try runShell(updateCmd) != 0)
        #expect((try? fm.destinationOfSymbolicLink(atPath: updateLink.path)) == releaseBinary.path)

        // Verified uninstall succeeds on matching link and refuses non-symlink
        let uninstallCmd = try #require(
            CLIInstaller.privilegedUninstallShellCommand(
                linkPath: updateLink.path,
                expectedRawTarget: releaseBinary.path
            )
        )
        #expect(try runShell(uninstallCmd) == 0)
        #expect(!fm.fileExists(atPath: updateLink.path))

        try sentinel.write(to: updateLink)
        #expect(try runShell(uninstallCmd) != 0)
        #expect(try Data(contentsOf: updateLink) == sentinel)
    }

    @Test("SettingsSearch finds Command Line Tool section by CLI, URL scheme, and dotfiles terms")
    func settingsSearchIncludesCLI() {
        for query in ["cli", "terminal", "rapto://", "dotfiles"] {
            let results = SettingsSearch.filter(query: query)
            #expect(results.contains { $0.id == "general.cli" && $0.tab == .general })
        }
    }
}
