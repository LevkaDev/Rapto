//
//  RaptoCommandExecutor.swift
//  Rapto
//
//  Executes parsed CLI commands and `rapto://` URL actions against the running `AppState`.
//

import AppKit
import CoreGraphics
import Foundation

@MainActor
enum RaptoCommandExecutor {

    static func handleCLI(arguments: [String], appState: AppState) -> RaptoControlResponse {
        switch RaptoCommandParser.parse(cliArguments: arguments) {
        case .failure(let error):
            return .failure(error.message, exitCode: error.exitCode)
        case .success(let command):
            return execute(command, appState: appState)
        }
    }

    @discardableResult
    static func handleURL(_ url: URL, appState: AppState) -> Bool {
        switch RaptoCommandParser.parse(url: url) {
        case .failure(let error):
            debugLog("URLScheme", "Rejected \(url.absoluteString): \(error.message)")
            return false
        case .success(let command):
            let response = execute(command, appState: appState)
            debugLog("URLScheme", "Handled \(url.absoluteString) -> ok=\(response.ok)")
            return response.ok
        }
    }

    static func execute(_ command: RaptoCommand, appState: AppState) -> RaptoControlResponse {
        switch command {
        case .help:
            return .success(RaptoCommandParser.helpText + "\n")

        case .version:
            return .success("\(appVersionString())\n")

        case .status(let asJSON):
            return executeStatus(appState: appState, asJSON: asJSON)

        case .doctor(let asJSON):
            return executeDoctor(appState: appState, asJSON: asJSON)

        case .listWindows(let asJSON):
            return executeListWindows(appState: appState, asJSON: asJSON)

        case .listLayouts(let asJSON):
            return executeListLayouts(appState: appState, asJSON: asJSON)

        case .listWorkspaces(let asJSON):
            return executeListWorkspaces(appState: appState, asJSON: asJSON)

        case .setMode(let target):
            return executeSetMode(target, appState: appState)

        case .applyLayout(let query):
            return executeApplyLayout(query: query, appState: appState)

        case .restoreLayout:
            appState.restoreLayoutToOriginal()
            return .success("Restored layout\n")

        case .openWorkspace(let query):
            return executeOpenWorkspace(query: query, appState: appState)

        case .focusWindow(let windowID):
            guard Scripting.focusWindow(id: windowID) else {
                return .failure("Window \(windowID) was not found.")
            }
            return .success("Focused window \(windowID)\n")

        case .focusApp(let query):
            return executeFocusApp(query: query, appState: appState)

        case .focusDirection(let direction):
            appState.focusWindowInDirection(direction.hotkeyDirection)
            return .success("")

        case .focusSlot(let slotNumber):
            appState.focusWindowInSlot(slotNumber - 1)
            return .success("")

        case .swap(let direction):
            appState.swapWithAdjacentSlot(direction: direction.hotkeyDirection)
            return .success("")

        case .move(let direction):
            appState.moveToAdjacentSlot(direction: direction.hotkeyDirection)
            return .success("")

        case .cycleGroup(let next):
            appState.cycleActiveWindowGroup(direction: next ? .forward : .backward)
            return .success("")

        case .toggleFloat:
            appState.toggleFloatingWindow()
            return .success("")

        case .toggleFocusMode:
            appState.toggleFullscreen()
            return .success("")

        case .toggleOverlay:
            appState.toggleOverlay()
            return .success("")

        case .openWindowFlow:
            appState.windowFlow.toggle()
            return .success("")

        case .toggleGroupIndicators:
            appState.toggleGroupIndicatorsVisibility()
            let stateText = appState.groupIndicatorsHidden ? "hidden" : "visible"
            return .success("Group indicators \(stateText)\n")

        case .switchSpace(let target):
            let screen = appState.screenManager.activeScreen()
            let displayID = appState.screenManager.displayIdentifier(for: screen)
            guard appState.spaceBarController.switchDesktop(to: target.spaceBarTarget, onDisplayID: displayID) else {
                return .failure("No matching desktop on the active display.")
            }
            return .success("")

        case .moveWindowToSpace(let target, let app, let windowID, let follow):
            if app != nil || windowID != nil {
                switch appState.spaceBarController.moveWindow(
                    matchingApp: app,
                    windowID: windowID.map { CGWindowID($0) },
                    to: target.spaceBarTarget,
                    followOverride: follow
                ) {
                case .success(let message):
                    return .success("\(message)\n")
                case .failure(let error):
                    return .failure(error.message, exitCode: error.exitCode)
                }
            }
            guard appState.spaceBarController.moveFrontWindow(to: target.spaceBarTarget, followOverride: follow) else {
                return .failure("Could not move the frontmost window to the requested desktop.")
            }
            return .success("")

        case .pause(let action):
            switch action {
            case .pause: appState.isPaused = true
            case .resume: appState.isPaused = false
            case .toggle: appState.isPaused.toggle()
            }
            return .success(appState.isPaused ? "Rapto paused\n" : "Rapto resumed\n")

        case .configExport(let path):
            return executeConfigExport(path: path)

        case .configImport(let path):
            return executeConfigImport(path: path)
        }
    }

    // MARK: - Inspect Commands

    private struct StatusPayload: Encodable {
        struct DisplayStatus: Encodable {
            let id: String
            let name: String
            let isActive: Bool
            let mode: String
            let modeName: String
            let desktop: Int?
            let desktopCount: Int?
            let layoutID: String?
            let layoutName: String?
        }

        let version: String
        let build: String
        let paused: Bool
        let theme: String
        let activeDisplay: String
        let mode: String
        let modeName: String
        let desktop: Int?
        let desktopCount: Int?
        let layoutID: String?
        let layoutName: String?
        let displays: [DisplayStatus]
    }

    private static func executeStatus(appState: AppState, asJSON: Bool) -> RaptoControlResponse {
        let activeScreen = appState.screenManager.activeScreen()
        let activeID = appState.screenManager.identifier(for: activeScreen)

        let displayStatuses: [StatusPayload.DisplayStatus] = appState.screenManager.allScreens().map { screen in
            let screenID = appState.screenManager.identifier(for: screen)
            let displayID = appState.screenManager.displayIdentifier(for: screen)
            let mode = appState.mode(for: screen)
            let layout = currentLayout(for: screen, screenID: screenID, mode: mode, appState: appState)
            let summary = appState.spaceBarController.desktopSummary(forDisplayID: displayID)
            return StatusPayload.DisplayStatus(
                id: screenID,
                name: screen.localizedName,
                isActive: screenID == activeID,
                mode: mode.rawValue,
                modeName: Scripting.modeName(mode),
                desktop: summary?.currentNumber,
                desktopCount: summary?.totalCount,
                layoutID: layout?.id.uuidString,
                layoutName: layout?.name
            )
        }

        let active = displayStatuses.first(where: \.isActive) ?? displayStatuses.first
        let payload = StatusPayload(
            version: bundleVersion().short,
            build: bundleVersion().build,
            paused: appState.isPaused,
            theme: ThemeManager.shared.current.name,
            activeDisplay: active?.name ?? activeScreen.localizedName,
            mode: active?.mode ?? appState.mode(for: activeScreen).rawValue,
            modeName: active?.modeName ?? Scripting.modeName(appState.mode(for: activeScreen)),
            desktop: active?.desktop,
            desktopCount: active?.desktopCount,
            layoutID: active?.layoutID,
            layoutName: active?.layoutName,
            displays: displayStatuses
        )

        if asJSON {
            return .success(encodeJSON(payload) + "\n")
        }

        var lines: [String] = []
        lines.append("Rapto \(payload.version) (build \(payload.build)) — \(payload.paused ? "Paused" : "Running")")
        lines.append("Theme: \(payload.theme)")
        for display in payload.displays {
            let marker = display.isActive ? "*" : " "
            let desktopPart: String
            if let current = display.desktop, let total = display.desktopCount {
                desktopPart = "Desktop \(current)/\(total)"
            } else {
                desktopPart = "Desktop ?"
            }
            let layoutPart = display.layoutName.map { " · \($0)" } ?? ""
            lines.append("\(marker) \(display.name): \(desktopPart) · \(display.modeName)\(layoutPart)")
        }
        return .success(lines.joined(separator: "\n") + "\n")
    }

    private struct DoctorCheck: Encodable {
        let id: String
        let status: String // "ok", "warn", "error"
        let message: String
    }

    private struct DoctorPayload: Encodable {
        let version: String
        let build: String
        let ok: Bool
        let checks: [DoctorCheck]
    }

    private static func executeDoctor(appState: AppState, asJSON: Bool) -> RaptoControlResponse {
        var checks: [DoctorCheck] = []

        let hasAccessibility = AXIsProcessTrusted()
        checks.append(DoctorCheck(
            id: "accessibility",
            status: hasAccessibility ? "ok" : "error",
            message: hasAccessibility
                ? "Accessibility permission granted"
                : "Accessibility permission is off (System Settings → Privacy & Security → Accessibility)"
        ))

        let hasScreenRecording = CGPreflightScreenCaptureAccess()
        checks.append(DoctorCheck(
            id: "screenRecording",
            status: "ok",
            message: hasScreenRecording
                ? "Screen Recording granted (Window Flow live previews enabled)"
                : "Screen Recording not granted (optional; only needed for Window Flow previews)"
        ))

        let mruSpaces = MacOSAutoRearrangeSpaces.isEnabled()
        checks.append(DoctorCheck(
            id: "autoRearrangeSpaces",
            status: mruSpaces ? "warn" : "ok",
            message: mruSpaces
                ? "macOS 'Automatically rearrange Spaces based on most recent use' is ON (may shift desktop numbers)"
                : "macOS 'Automatically rearrange Spaces based on most recent use' is off"
        ))

        let displayCount = NSScreen.screens.count
        let separateSpacesConflict = MacOSSeparateSpaces.hasConflict(
            displayCount: displayCount,
            screensHaveSeparateSpaces: NSScreen.screensHaveSeparateSpaces
        )
        checks.append(DoctorCheck(
            id: "separateSpaces",
            status: separateSpacesConflict ? "error" : "ok",
            message: separateSpacesConflict
                ? "'Displays have separate Spaces' is OFF with \(displayCount) displays connected"
                : "Separate Spaces OK (\(displayCount) display\(displayCount == 1 ? "" : "s"))"
        ))

        let conflictingMacTiling = MacOSTiling.enabledOptions()
        checks.append(DoctorCheck(
            id: "macOSTiling",
            status: conflictingMacTiling.isEmpty ? "ok" : "warn",
            message: conflictingMacTiling.isEmpty
                ? "No conflicting macOS built-in window tiling or Stage Manager switches"
                : MacOSTiling.instructions(for: conflictingMacTiling)
        ))

        let cliStatus = CLIInstaller.status()
        checks.append(DoctorCheck(
            id: "cli",
            status: "ok",
            message: cliStatus.summary
        ))

        let allGood = !checks.contains { $0.status == "error" }
        let payload = DoctorPayload(
            version: bundleVersion().short,
            build: bundleVersion().build,
            ok: allGood,
            checks: checks
        )

        if asJSON {
            return RaptoControlResponse(
                ok: allGood,
                exitCode: allGood ? 0 : 1,
                stdout: encodeJSON(payload) + "\n",
                stderr: ""
            )
        }

        var lines: [String] = ["Rapto Doctor (\(payload.version), build \(payload.build))"]
        for check in checks {
            let symbol: String
            switch check.status {
            case "ok": symbol = "[ok]  "
            case "warn": symbol = "[warn]"
            default: symbol = "[fail]"
            }
            lines.append("  \(symbol) \(check.message)")
        }
        return RaptoControlResponse(
            ok: allGood,
            exitCode: allGood ? 0 : 1,
            stdout: lines.joined(separator: "\n") + "\n",
            stderr: ""
        )
    }

    private static func executeListWindows(appState: AppState, asJSON: Bool) -> RaptoControlResponse {
        if asJSON {
            return .success(Scripting.windowsJSON() + "\n")
        }
        let entries = appState.spaceBarController.switcherWindows()
        if entries.isEmpty {
            return .success("No open windows\n")
        }
        let lines = entries.map { entry -> String in
            let current = entry.isOnCurrentDesktop ? "*" : " "
            let titlePart = entry.title.isEmpty ? "" : " — \(entry.title)"
            let displayPart = entry.displayName.map { " [\($0)]" } ?? ""
            return "\(current) \(entry.window.windowID)\tDesktop \(entry.desktopNumber)\(displayPart)\t\(entry.appName)\(titlePart)"
        }
        return .success(lines.joined(separator: "\n") + "\n")
    }

    private static func executeListLayouts(appState: AppState, asJSON: Bool) -> RaptoControlResponse {
        if asJSON {
            return .success(Scripting.desktopJSON() + "\n")
        }
        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let mode = appState.mode(for: screen)
        let activeID = currentLayout(for: screen, screenID: screenID, mode: mode, appState: appState)?.id
        let lines = appState.listedTemplates.map { template -> String in
            let marker = template.id == activeID ? "*" : " "
            return "\(marker) \(template.name)\t(\(template.id.uuidString))"
        }
        return .success(lines.joined(separator: "\n") + "\n")
    }

    private static func executeListWorkspaces(appState: AppState, asJSON: Bool) -> RaptoControlResponse {
        if asJSON {
            return .success(Scripting.workspacesJSON() + "\n")
        }
        if appState.workspaces.isEmpty {
            return .success("No saved workspaces\n")
        }
        let lines = appState.workspaces.map { ws -> String in
            "  \(ws.name)\t(\(ws.id.uuidString))"
        }
        return .success(lines.joined(separator: "\n") + "\n")
    }

    // MARK: - Action Commands

    private static func executeFocusApp(query: String, appState: AppState) -> RaptoControlResponse {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let entries = appState.spaceBarController.switcherWindows()
        let matches: (WindowSwitcherEntry, Bool) -> Bool = { entry, exact in
            let nameLower = entry.appName.lowercased()
            let bundleLower = NSRunningApplication(processIdentifier: entry.window.pid)?.bundleIdentifier?.lowercased() ?? ""
            return exact
                ? (nameLower == needle || bundleLower == needle)
                : (nameLower.contains(needle) || bundleLower.contains(needle))
        }
        let match = entries.first { $0.isOnCurrentDesktop && matches($0, true) }
            ?? entries.first { matches($0, true) }
            ?? entries.first { $0.isOnCurrentDesktop && matches($0, false) }
            ?? entries.first { matches($0, false) }
        guard let match else {
            return .failure("No open window found for app '\(query)'.")
        }
        appState.spaceBarController.focusWindow(match.window, on: match.spaceID, displayID: match.displayID)
        return .success("Focused \(match.appName) on Desktop \(match.desktopNumber)\n")
    }

    private static func executeSetMode(_ target: RaptoModeTarget, appState: AppState) -> RaptoControlResponse {
        let screen = appState.screenManager.activeScreen()
        switch target {
        case .cycle:
            appState.cycleMode()
            let now = appState.mode(for: screen)
            return .success("Mode set to \(Scripting.modeName(now))\n")
        case .mode(let raw):
            guard let mode = TilingMode(rawValue: raw) else {
                return .failure("Unknown mode '\(raw)'.")
            }
            appState.setMode(mode, for: screen)
            return .success("Mode set to \(Scripting.modeName(mode))\n")
        }
    }

    private static func executeApplyLayout(query: String, appState: AppState) -> RaptoControlResponse {
        guard let template = resolveLayout(query: query, appState: appState) else {
            return .failure("Layout '\(query)' was not found. Run 'rapto layouts' to see available layouts.")
        }
        let screen = appState.screenManager.activeScreen()
        switch appState.mode(for: screen) {
        case .manualAssignment:
            appState.applyTemplateToScreen(template: template, screen: screen)
            return .success("Applied layout '\(template.name)'\n")
        case .dragSnap:
            appState.setDragSnapTemplate(template, for: screen)
            return .success("Set Drag to Snap layout to '\(template.name)'\n")
        case .autoTiling, .none:
            return .failure("Current desktop mode (\(Scripting.modeName(appState.mode(for: screen)))) does not use manual layouts.")
        }
    }

    private static func executeOpenWorkspace(query: String, appState: AppState) -> RaptoControlResponse {
        guard let workspace = resolveWorkspace(query: query, appState: appState) else {
            return .failure("Workspace '\(query)' was not found. Run 'rapto workspaces' to list saved workspaces.")
        }
        DispatchQueue.main.async {
            appState.requestOpenWorkspace(workspace)
        }
        return .success("Opening workspace '\(workspace.name)'\n")
    }

    private static func executeConfigExport(path: String?) -> RaptoControlResponse {
        do {
            let data = try SettingsBackupPanels.exportData()
            if let path {
                let url = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: url, options: .atomic)
                return .success("Exported settings to \(url.path)\n")
            }
            let text = String(decoding: data, as: UTF8.self)
            return .success(text.hasSuffix("\n") ? text : "\(text)\n")
        } catch {
            return .failure("Could not export settings: \(error.localizedDescription)")
        }
    }

    private static func executeConfigImport(path: String) -> RaptoControlResponse {
        let url = URL(fileURLWithPath: path)
        do {
            let count = try SettingsBackupPanels.importSettingsFileSilently(from: url)
            // Reply before restarting so the CLI receives the success output cleanly.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                SettingsBackupPanels.relaunchApp()
            }
            return .success("Imported \(count) settings from \(url.path). Restarting Rapto.\n")
        } catch {
            return .failure("Could not import settings: \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private static func resolveLayout(query: String, appState: AppState) -> GridTemplate? {
        if let uuid = UUID(uuidString: query), let byID = appState.template(withID: uuid) {
            return byID
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = appState.listedTemplates.first(where: { $0.name.lowercased() == needle }) {
            return exact
        }
        if let exactAny = appState.allTemplates.first(where: { $0.name.lowercased() == needle }) {
            return exactAny
        }
        return appState.listedTemplates.first(where: { $0.name.lowercased().contains(needle) })
    }

    private static func resolveWorkspace(query: String, appState: AppState) -> Workspace? {
        if let uuid = UUID(uuidString: query),
           let byID = appState.workspaces.first(where: { $0.id == uuid }) {
            return byID
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = appState.workspaces.first(where: { $0.name.lowercased() == needle }) {
            return exact
        }
        return appState.workspaces.first(where: { $0.name.lowercased().contains(needle) })
    }

    private static func currentLayout(
        for screen: NSScreen,
        screenID: String,
        mode: TilingMode,
        appState: AppState
    ) -> GridTemplate? {
        switch mode {
        case .manualAssignment:
            if let live = appState.layoutManager.state(forScreenID: screenID).template {
                return live
            }
            let config = appState.configuration(forSpaceID: appState.spaceID(for: screen), screenID: screenID)
            return config.templateID.flatMap { appState.template(withID: $0) }
        case .dragSnap:
            return appState.dragSnapTemplate(for: screen)
        case .autoTiling, .none:
            return nil
        }
    }

    private static func bundleVersion() -> (short: String, build: String) {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return (short, build)
    }

    private static func appVersionString() -> String {
        let info = bundleVersion()
        return "Rapto \(info.short) (build \(info.build))"
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

private extension RaptoDirection {
    var hotkeyDirection: HotkeyManager.SwapDirection {
        switch self {
        case .left: return .left
        case .right: return .right
        case .up: return .up
        case .down: return .down
        }
    }
}

private extension RaptoSpaceTarget {
    var spaceBarTarget: SpaceBarMoveTarget {
        switch self {
        case .number(let number): return .number(number)
        case .next: return .next
        case .previous: return .previous
        }
    }
}
