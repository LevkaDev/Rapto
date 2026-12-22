//
//  RaptoCommandExecutor.swift
//  Rapto
//
//  Executes parsed CLI commands and `rapto://` URL actions against the running `AppState`.
//

import AppKit
import CoreGraphics
import Foundation

nonisolated enum RaptoActionResult: Equatable, Sendable {
    case performed(String = "")
    case failed(String)

    var isPerformed: Bool {
        if case .performed = self { return true }
        return false
    }

    var controlResponse: RaptoControlResponse {
        switch self {
        case .performed(let message):
            let output = message.isEmpty ? "" : (message.hasSuffix("\n") ? message : "\(message)\n")
            return .success(output)
        case .failed(let message):
            return .failure(message)
        }
    }
}

@MainActor
enum RaptoCommandExecutor {

    static func handleCLI(arguments: [String], appState: AppState) async -> RaptoControlResponse {
        switch RaptoCommandParser.parse(cliArguments: arguments) {
        case .failure(let error):
            if RaptoControlRequest(argv: arguments).isStrictJSON ||
                (arguments.first?.lowercased() == "snapshot" && arguments.contains("--json")) {
                return RaptoJSONError.failure("invalidArguments", error.message, exitCode: error.exitCode)
            }
            return .failure(error.message, exitCode: error.exitCode)
        case .success(let command):
            switch command {
            case .configApply(let patch):
                return await patch.apply(in: appState)
            case .configFile(let command):
                return await command.run(in: appState)
            case .switchSpace, .moveWindowToSpace:
                let reply = DesktopCommandReply()
                return await reply.run { execute(command, appState: appState, desktopReply: reply) }
            case .listWindows:
                let windows = await Scripting.listWindows(in: appState)
                return execute(command, appState: appState, windows: windows)
            default:
                return execute(command, appState: appState)
            }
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

    nonisolated static let pausedErrorMessage = "Rapto is paused. Resume Rapto before running this command."

    static func execute(
        _ command: RaptoCommand, appState: AppState, windows: [WindowSwitcherEntry]? = nil,
        desktopReply: DesktopCommandReply? = nil
    ) -> RaptoControlResponse {
        if appState.isPaused && !command.isAllowedWhilePaused {
            if case .strict(let action) = command {
                return action.failure("paused", pausedErrorMessage)
            }
            return .failure(pausedErrorMessage)
        }
        if let message = appState.settingsRecoveryMessage {
            switch command {
            case .configExport, .configImport, .configDump, .configPreview:
                return .failure(message)
            default: break
            }
        }
        switch command {
        case .help:
            return .success(RaptoCommandParser.helpText + "\n")

        case .version:
            return .success("\(appVersionString())\n")

        case .status(let asJSON):
            return executeStatus(appState: appState, asJSON: asJSON)

        case .snapshot(let displayID):
            let version = bundleVersion()
            return appState.snapshotSession.response(
                to: appState.snapshotState(), displayID: displayID, version: version.short,
                build: version.build, bundleID: Bundle.main.bundleIdentifier
            )

        case .doctor(let asJSON):
            return executeDoctor(appState: appState, asJSON: asJSON)

        case .listWindows(let asJSON):
            return executeListWindows(windows ?? appState.spaceBarController.switcherWindows(), asJSON: asJSON)

        case .listSlots(let asJSON):
            return executeListSlots(appState: appState, asJSON: asJSON)

        case .listLayouts(let asJSON):
            return executeListLayouts(appState: appState, asJSON: asJSON)

        case .listWorkspaces(let asJSON):
            return executeListWorkspaces(appState: appState, asJSON: asJSON)

        case .strict(let action):
            return action.execute(in: appState)

        case .setMode(let target):
            return executeSetMode(target, appState: appState)

        case .applyLayout(let query):
            return executeApplyLayout(query: query, appState: appState)

        case .restoreLayout:
            return appState.restoreLayoutToOriginal().controlResponse

        case .openWorkspace(let query):
            return executeOpenWorkspace(query: query, appState: appState)

        case .focusWindow(let windowID):
            return executeFocusWindow(windowID: windowID, appState: appState)

        case .focusApp(let query):
            return executeFocusApp(query: query, appState: appState)

        case .focusDirection(let direction):
            return appState.focusWindowInDirection(direction.hotkeyDirection).controlResponse

        case .focusSlot(let slotNumber):
            return appState.focusWindowInSlot(slotNumber - 1).controlResponse

        case .swap(let direction):
            return appState.swapWithAdjacentSlot(direction: direction.hotkeyDirection).controlResponse

        case .swapSlot(let slot, let otherSlot, let app, let windowID):
            return executeSwapSlot(slotNumber: slot, otherSlotNumber: otherSlot, app: app, windowID: windowID, appState: appState)

        case .move(let direction):
            return appState.moveToAdjacentSlot(direction: direction.hotkeyDirection).controlResponse

        case .moveToSlot(let slot, let app, let windowID):
            return executeMoveToSlot(slotNumber: slot, app: app, windowID: windowID, appState: appState)

        case .cycleGroup(let next):
            return appState.cycleActiveWindowGroup(direction: next ? .forward : .backward).controlResponse

        case .toggleFloat:
            return appState.toggleFloatingWindow().controlResponse

        case .toggleFocusMode:
            return appState.toggleFullscreen().controlResponse

        case .toggleOverlay:
            return appState.toggleOverlay().controlResponse

        case .openWindowFlow:
            return appState.windowFlow.toggle().controlResponse

        case .toggleGroupIndicators:
            appState.toggleGroupIndicatorsVisibility()
            let stateText = appState.groupIndicatorsHidden ? "hidden" : "visible"
            return .success("Group indicators \(stateText)\n")

        case .switchSpace(let target):
            let screen = appState.screenForAction()
            let displayID = appState.screenManager.displayIdentifier(for: screen)
            switch appState.spaceBarController.switchDesktopResult(
                to: target.spaceBarTarget, onDisplayID: displayID, reply: desktopReply
            ) {
            case .success(let message):
                return .success("\(message)\n")
            case .failure(let error):
                return .failure(error.message, exitCode: error.exitCode)
            }

        case .moveWindowToSpace(let target, let app, let windowID, let follow):
            let moveResult: Result<String, RaptoCommandError>
            if app != nil || windowID != nil {
                moveResult = appState.spaceBarController.moveWindow(
                    matchingApp: app,
                    windowID: windowID.map { CGWindowID($0) },
                    to: target.spaceBarTarget,
                    followOverride: follow, reply: desktopReply
                )
            } else {
                moveResult = appState.spaceBarController.moveFrontWindowResult(
                    to: target.spaceBarTarget,
                    followOverride: follow, reply: desktopReply
                )
            }
            switch moveResult {
            case .success(let message):
                return .success("\(message)\n")
            case .failure(let error):
                return .failure(error.message, exitCode: error.exitCode)
            }

        case .pause(let action):
            switch action {
            case .pause: appState.isPaused = true
            case .resume: appState.isPaused = false
            case .toggle: appState.isPaused.toggle()
            }
            return .success(appState.isPaused ? "Rapto paused\n" : "Rapto resumed\n")

        case .configExport(let path):
            guard appState.settingsImportState != .awaitingRestart else {
                return .failure(settingsRestartMessage)
            }
            return executeConfigExport(path: path)

        case .configApply:
            return .failure("Use the command line tool to apply a profile.")

        case .configFile:
            return .failure("Use the command line tool to change settings.")

        case .configPreview(let patch):
            guard appState.settingsImportState != .awaitingRestart else {
                return .failure(ProfilePatch.restartMessage)
            }
            return patch.preview(in: appState)

        case .configDump:
            guard appState.settingsImportState != .awaitingRestart else {
                return .failure(ProfilePatch.restartMessage)
            }
            let profile = SettingsProfile(appState: appState)
            guard let data = try? JSONEncoder().encode(profile) else {
                return .failure("Could not read the settings profile.")
            }
            return .success(String(decoding: data, as: UTF8.self))

        case .configImport(let path):
            guard !appState.profileApplyInProgress else {
                return .failure(ProfilePatch.busyMessage)
            }
            return executeConfigImport(path: path, appState: appState) {
                // Give the CLI time to receive the success reply before exiting.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    SettingsBackupPanels.relaunchApp()
                }
            }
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
        let activeScreen = appState.screenForAction()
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

        let scope = appState.windowAccessReader()
        let scoped = WindowAccess.usesScopedPermissions || scope == .limited
        checks.append(DoctorCheck(
            id: "accessibility",
            status: scope.doctorStatus,
            message: scoped ? "Window control — \(scope.title). \(scope.explanation)" : scope == .full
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
        let cliDoctorStatus: String
        switch cliStatus {
        case .conflict, .binaryMissing:
            cliDoctorStatus = "warn"
        case .installed, .pointsElsewhere, .notInstalled:
            cliDoctorStatus = "ok"
        }
        checks.append(DoctorCheck(
            id: "cli",
            status: cliDoctorStatus,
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

    private static func executeListWindows(_ entries: [WindowSwitcherEntry], asJSON: Bool) -> RaptoControlResponse {
        if asJSON {
            return .success(Scripting.windowsJSON(from: entries) + "\n")
        }
        if entries.isEmpty {
            return .success("No open windows\n")
        }
        let lines = entries.map { entry -> String in
            let current = entry.isOnCurrentDesktop ? "*" : " "
            // A document title can contain tabs, line breaks or terminal controls.
            let title = entry.title.components(separatedBy: .controlCharacters).joined(separator: " ")
            let titlePart = title == entry.appName ? "" : " — \(title)"
            let displayPart = entry.displayName.map { " [\($0)]" } ?? ""
            return "\(current) \(entry.window.windowID)\tDesktop \(entry.desktopNumber)\(displayPart)\t\(entry.appName)\(titlePart)"
        }
        return .success(lines.joined(separator: "\n") + "\n")
    }

    private struct SlotWindowPayload: Encodable {
        let windowID: UInt32
        let appName: String
        let title: String
        let isPrimary: Bool
    }

    private struct SlotPayload: Encodable {
        let number: Int
        let windows: [SlotWindowPayload]
    }

    private struct SlotsResponsePayload: Encodable {
        let display: String
        let mode: String
        let modeName: String
        let layoutName: String?
        let slots: [SlotPayload]
    }

    private static func executeListSlots(appState: AppState, asJSON: Bool) -> RaptoControlResponse {
        let screen = appState.screenForAction()
        let screenID = appState.screenManager.identifier(for: screen)
        let mode = appState.mode(for: screen)
        let layoutName = currentLayout(for: screen, screenID: screenID, mode: mode, appState: appState)?.name

        var slots: [SlotPayload] = []
        switch mode {
        case .manualAssignment, .autoTiling:
            let currentSpaceID = appState.spaceID(for: screen)
            let screenState = appState.layoutManager.state(forScreenID: screenID)
            if screenState.isActive && screenState.belongsTo(spaceID: currentSpaceID) {
                slots = screenState.slots.enumerated().map { idx, slot in
                    let primaryID = slot.primaryWindow?.windowID
                    let entries = slot.windows.map { win in
                        SlotWindowPayload(
                            windowID: win.windowID,
                            appName: win.ownerName,
                            title: win.title,
                            isPrimary: win.windowID == primaryID
                        )
                    }
                    return SlotPayload(number: idx + 1, windows: entries)
                }
            }
        case .dragSnap:
            if let template = appState.dragSnapTemplate(for: screen) {
                let sortedZones = template.zones.sorted { $0.fillOrder < $1.fillOrder }
                let screenFrame = appState.screenManager.visibleFrame(for: screen)
                let visibleWindows = appState.windowManager.enumerateWindows().filter {
                    appState.screenManager.identifier(for: appState.screenManager.screen(for: $0)) == screenID
                }
                slots = sortedZones.enumerated().map { idx, zone in
                    let absFrame = appState.screenManager.calculateAbsoluteFrame(relativeFrame: zone.relativeFrame, in: screenFrame)
                    let cgFrame = appState.screenManager.convertToCGCoordinates(frame: absFrame, for: screen)
                    let matched = visibleWindows.filter {
                        DragSnapService.framesClose($0.frame, cgFrame, tolerance: 12)
                    }
                    let entries = matched.enumerated().map { winIdx, win in
                        SlotWindowPayload(
                            windowID: win.windowID,
                            appName: win.ownerName,
                            title: win.title,
                            isPrimary: winIdx == 0
                        )
                    }
                    return SlotPayload(number: idx + 1, windows: entries)
                }
            }
        case .none:
            slots = []
        }

        let payload = SlotsResponsePayload(
            display: screen.localizedName,
            mode: mode.rawValue,
            modeName: Scripting.modeName(mode),
            layoutName: layoutName,
            slots: slots
        )
        if asJSON {
            return .success(encodeJSON(payload) + "\n")
        }

        let layoutPart = layoutName.map { " · \($0)" } ?? ""
        if slots.isEmpty {
            return .success("\(payload.display) · \(payload.modeName)\(layoutPart) (no active slots)\n")
        }
        var lines: [String] = ["\(payload.display) · \(payload.modeName)\(layoutPart)"]
        for slot in slots {
            if slot.windows.isEmpty {
                lines.append("  Slot \(slot.number): (empty)")
            } else {
                let primary = slot.windows.first(where: \.isPrimary) ?? slot.windows[0]
                let titlePart = primary.title.isEmpty || primary.title == primary.appName ? "" : " — \(primary.title)"
                let extras = slot.windows.filter { $0.windowID != primary.windowID }
                let groupPart = extras.isEmpty ? "" : "  (+\(extras.count) grouped: \(extras.map(\.appName).joined(separator: ", ")))"
                lines.append("  Slot \(slot.number): \(primary.appName)\(titlePart)\(groupPart)")
            }
        }
        return .success(lines.joined(separator: "\n") + "\n")
    }

    private static func executeListLayouts(appState: AppState, asJSON: Bool) -> RaptoControlResponse {
        let screen = appState.screenForAction()
        if asJSON {
            return .success(Scripting.desktopJSON(appState: appState, screen: screen) + "\n")
        }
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

    private static func executeFocusWindow(windowID: UInt32, appState: AppState) -> RaptoControlResponse {
        let entries = appState.spaceBarController.switcherWindows()
        guard let entry = entries.first(where: { $0.window.windowID == CGWindowID(windowID) }) else {
            return .failure("Window \(windowID) was not found.")
        }
        switch appState.spaceBarController.focusWindowResult(
            entry.window,
            on: entry.spaceID,
            displayID: entry.displayID,
            isOnCurrentDesktop: entry.isOnCurrentDesktop
        ) {
        case .success:
            return .success("Focused window \(windowID)\n")
        case .failure(let error):
            return .failure(error.message, exitCode: error.exitCode)
        }
    }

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
        switch appState.spaceBarController.focusWindowResult(
            match.window,
            on: match.spaceID,
            displayID: match.displayID,
            isOnCurrentDesktop: match.isOnCurrentDesktop
        ) {
        case .success:
            return .success("Focused \(match.appName) on Desktop \(match.desktopNumber)\n")
        case .failure(let error):
            return .failure(error.message, exitCode: error.exitCode)
        }
    }

    private static func executeMoveToSlot(
        slotNumber: Int,
        app: String?,
        windowID: UInt32?,
        appState: AppState
    ) -> RaptoControlResponse {
        let slotIndex = slotNumber - 1
        let resolved: (window: WindowInfo, screen: NSScreen)?
        if let windowID {
            let live = appState.activeWindowsProvider?() ?? appState.windowManager.enumerateWindows()
            if let win = live.first(where: { $0.windowID == CGWindowID(windowID) }) {
                resolved = (win, appState.screenManager.screen(for: win))
            } else {
                return .failure("Window \(windowID) is not open on the current desktop.")
            }
        } else if let app {
            guard let win = resolveVisibleWindow(matchingApp: app, appState: appState) else {
                return .failure("No open window found for app '\(app)' on the current desktop.")
            }
            resolved = (win, appState.screenManager.screen(for: win))
        } else {
            guard let front = resolveFocusedVisibleWindow(appState: appState) else {
                return .failure("No active window found to move.")
            }
            resolved = front
        }

        guard let target = resolved else {
            return .failure("No active window found to move.")
        }

        if let error = WindowAccess.explicitActionError(pid: target.window.ownerPID) { return .failure(error) }
        let screen = target.screen
        let screenID = appState.screenManager.identifier(for: screen)
        let currentSpaceID = appState.spaceID(for: screen)
        let mode = appState.mode(for: screen)

        switch mode {
        case .manualAssignment, .autoTiling:
            let screenState = appState.layoutManager.state(forScreenID: screenID)
            guard screenState.isActive, screenState.belongsTo(spaceID: currentSpaceID), !screenState.slots.isEmpty else {
                return .failure("No active layout on \(screen.localizedName).")
            }
            guard screenState.slots.indices.contains(slotIndex) else {
                return .failure("Slot \(slotNumber) does not exist on this desktop (available: 1–\(screenState.slots.count)).")
            }

            let result = appState.positionForExplicitMove(target.window, slotIndex: slotIndex, screenID: screenID)
            guard result.isPerformed else { return result.controlResponse }

            // Clear floating state and any pending Dock/fullscreen return so delayed returnPendingWindows()
            // never overrides this explicit user placement.
            appState.unfloatWindowWithoutRestoring(target.window.windowID)

            if screenState.slots[slotIndex].windows.contains(where: { $0.windowID == target.window.windowID }) {
                appState.layoutManager.setActiveWindow(target.window.windowID, in: slotIndex, forScreenID: screenID)
                if let raiseHandler = appState.actionRaiseWindowHandler {
                    _ = raiseHandler(target.window, false)
                } else {
                    appState.accessibilityService.raiseWindow(target.window)
                }
                if mode == .autoTiling {
                    appState.autoTilingService?.markWindowKnown(target.window.windowID, onScreenID: screenID)
                }
                appState.groupIndicatorManager?.updateIndicators()
                return .success("\(target.window.ownerName) is already in Slot \(slotNumber)\n")
            }

            appState.layoutManager.addWindowToSlot(target.window, slotIndex: slotIndex, forScreenID: screenID)
            appState.layoutManager.setActiveWindow(target.window.windowID, in: slotIndex, forScreenID: screenID)
            if let raiseHandler = appState.actionRaiseWindowHandler {
                _ = raiseHandler(target.window, false)
            } else {
                appState.accessibilityService.raiseWindow(target.window)
            }
            appState.layoutManager.saveLayoutInfo(forSpaceID: currentSpaceID, screenID: screenID)
            if mode == .autoTiling {
                appState.autoTilingService?.markWindowKnown(target.window.windowID, onScreenID: screenID)
            }
            appState.groupIndicatorManager?.updateIndicators()
            return .success("Moved \(target.window.ownerName) to Slot \(slotNumber)\n")

        case .dragSnap:
            guard let template = appState.dragSnapTemplate(for: screen) else {
                return .failure("No Drag to Snap layout is selected on \(screen.localizedName). Run 'rapto layout <name>' first.")
            }
            let sortedZones = template.zones.sorted { $0.fillOrder < $1.fillOrder }
            guard sortedZones.indices.contains(slotIndex) else {
                return .failure("Slot \(slotNumber) does not exist in Drag to Snap layout '\(template.name)' (available: 1–\(sortedZones.count)).")
            }
            guard appState.dragSnapService?.snapWindow(target.window, toRelativeFrame: sortedZones[slotIndex].relativeFrame, on: screen) == true else {
                return .failure("Could not snap \(target.window.ownerName) to Slot \(slotNumber).")
            }
            appState.unfloatWindowWithoutRestoring(target.window.windowID)
            return .success("Snapped \(target.window.ownerName) to Slot \(slotNumber)\n")

        case .none:
            return .failure("Current desktop mode is Off. Switch to Manual, Auto Tiling, or Drag to Snap first.")
        }
    }

    private static func executeSwapSlot(
        slotNumber: Int,
        otherSlotNumber: Int?,
        app: String?,
        windowID: UInt32?,
        appState: AppState
    ) -> RaptoControlResponse {
        let targetSlotIndex = slotNumber - 1

        if let otherSlotNumber {
            let screen = appState.screenForAction()
            let screenID = appState.screenManager.identifier(for: screen)
            let currentSpaceID = appState.spaceID(for: screen)
            let mode = appState.mode(for: screen)
            guard mode == .manualAssignment || mode == .autoTiling else {
                return .failure("Swap by slot requires Manual or Auto Tiling mode (use 'rapto move slot \(slotNumber)' in Drag to Snap).")
            }
            let screenState = appState.layoutManager.state(forScreenID: screenID)
            guard screenState.isActive, screenState.belongsTo(spaceID: currentSpaceID), !screenState.slots.isEmpty else {
                return .failure("No active layout on \(screen.localizedName).")
            }
            let otherIndex = otherSlotNumber - 1
            guard screenState.slots.indices.contains(targetSlotIndex),
                  screenState.slots.indices.contains(otherIndex) else {
                return .failure("Slot number out of range (available: 1–\(screenState.slots.count)).")
            }
            if targetSlotIndex == otherIndex {
                return .success("Slot \(slotNumber) is already in place\n")
            }
            return appState.swapSlots(targetSlotIndex, otherIndex, on: screen).controlResponse
        }

        let sourceMatch: (screen: NSScreen, screenID: String, slotIndex: Int, window: WindowInfo)?
        if let windowID {
            sourceMatch = findSlottedWindow(matchingWindowID: CGWindowID(windowID), appState: appState)
            if sourceMatch == nil {
                return .failure("Window \(windowID) is not in a layout slot on the current desktop.")
            }
        } else if let app {
            sourceMatch = findSlottedWindow(matchingApp: app, appState: appState)
            if sourceMatch == nil {
                return .failure("No window for app '\(app)' is in a layout slot on the current desktop.")
            }
        } else {
            guard let focusedPID = appState.frontmostAppPIDProvider?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  let focusedPos = appState.focusedWindowPositionProvider?(focusedPID)
                    ?? appState.accessibilityService.getFocusedWindowPosition(for: focusedPID) else {
                return .failure("No active window found to swap.")
            }
            let screen = appState.screenManager.screen(at: focusedPos) ?? appState.screenForAction()
            let screenID = appState.screenManager.identifier(for: screen)
            let currentSpaceID = appState.spaceID(for: screen)
            let mode = appState.mode(for: screen)
            guard mode == .manualAssignment || mode == .autoTiling else {
                return .failure("Swap by slot requires Manual or Auto Tiling mode (use 'rapto move slot \(slotNumber)' in Drag to Snap).")
            }
            let screenState = appState.layoutManager.state(forScreenID: screenID)
            guard screenState.isActive,
                  screenState.belongsTo(spaceID: currentSpaceID),
                  let sourceIndex = screenState.findSlotIndex(forPID: focusedPID, windowOrigin: focusedPos),
                  let window = appState.focusedMember(of: screenState.slots[sourceIndex].windows, pid: focusedPID) else {
                return .failure("The active window is not in a layout slot.")
            }
            sourceMatch = (screen, screenID, sourceIndex, window)
        }

        guard let source = sourceMatch else {
            return .failure("No window found to swap.")
        }

        let mode = appState.mode(for: source.screen)
        guard mode == .manualAssignment || mode == .autoTiling else {
            return .failure("Swap by slot requires Manual or Auto Tiling mode (use 'rapto move slot \(slotNumber)' in Drag to Snap).")
        }
        let currentSpaceID = appState.spaceID(for: source.screen)
        let screenState = appState.layoutManager.state(forScreenID: source.screenID)
        guard screenState.isActive, screenState.belongsTo(spaceID: currentSpaceID), screenState.slots.indices.contains(targetSlotIndex) else {
            return .failure("Slot \(slotNumber) does not exist on this desktop (available: 1–\(screenState.slots.count)).")
        }
        if source.slotIndex == targetSlotIndex {
            return .success("\(source.window.ownerName) is already in Slot \(slotNumber)\n")
        }

        let swapResult = appState.swapSlots(
            source.slotIndex, targetSlotIndex, on: source.screen, sourceWindowID: source.window.windowID
        )
        guard swapResult.isPerformed else { return swapResult.controlResponse }
        return .success("Swapped \(source.window.ownerName) (Slot \(source.slotIndex + 1)) with Slot \(slotNumber)\n")
    }

    private static func resolveVisibleWindow(matchingApp query: String, appState: AppState) -> WindowInfo? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let activeScreenID = appState.screenManager.identifier(for: appState.screenForAction())
        let windows = appState.activeWindowsProvider?() ?? appState.windowManager.enumerateWindows()

        let matches: (WindowInfo, Bool) -> Bool = { win, exact in
            let ownerLower = win.ownerName.lowercased()
            let bundleLower = win.bundleIdentifier?.lowercased() ?? ""
            return exact
                ? (ownerLower == needle || bundleLower == needle)
                : (ownerLower.contains(needle) || bundleLower.contains(needle))
        }
        let isOnActive: (WindowInfo) -> Bool = { win in
            appState.screenManager.identifier(for: appState.screenManager.screen(for: win)) == activeScreenID
        }

        return windows.first { isOnActive($0) && matches($0, true) }
            ?? windows.first { matches($0, true) }
            ?? windows.first { isOnActive($0) && matches($0, false) }
            ?? windows.first { matches($0, false) }
    }

    private static func resolveFocusedVisibleWindow(appState: AppState) -> (window: WindowInfo, screen: NSScreen)? {
        let windows = appState.activeWindowsProvider?() ?? appState.windowManager.enumerateWindows()
        if let frontID = appState.spaceBarController.frontmostWindowID(),
           let win = windows.first(where: { $0.windowID == frontID }) {
            return (win, appState.screenManager.screen(for: win))
        }
        guard let focusedPID = appState.frontmostAppPIDProvider?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        if let focusedPos = appState.focusedWindowPositionProvider?(focusedPID)
            ?? appState.accessibilityService.getFocusedWindowPosition(for: focusedPID) {
            let screen = appState.screenManager.screen(at: focusedPos) ?? appState.screenForAction()
            let samePID = windows.filter { $0.ownerPID == focusedPID }
            if let closest = samePID.min(by: {
                hypot($0.frame.origin.x - focusedPos.x, $0.frame.origin.y - focusedPos.y)
                    < hypot($1.frame.origin.x - focusedPos.x, $1.frame.origin.y - focusedPos.y)
            }) {
                return (closest, screen)
            }
        }
        if let win = windows.first(where: { $0.ownerPID == focusedPID }) {
            return (win, appState.screenManager.screen(for: win))
        }
        return nil
    }

    private static func findSlottedWindow(
        matchingWindowID windowID: CGWindowID,
        appState: AppState
    ) -> (screen: NSScreen, screenID: String, slotIndex: Int, window: WindowInfo)? {
        for screen in orderedScreensActiveFirst(appState: appState) {
            let screenID = appState.screenManager.identifier(for: screen)
            let state = appState.layoutManager.state(forScreenID: screenID)
            guard state.isActive, state.belongsTo(spaceID: appState.spaceID(for: screen)) else { continue }
            for (slotIndex, slot) in state.slots.enumerated() {
                if let win = slot.windows.first(where: { $0.windowID == windowID }) {
                    return (screen, screenID, slotIndex, win)
                }
            }
        }
        return nil
    }

    private static func findSlottedWindow(
        matchingApp query: String,
        appState: AppState
    ) -> (screen: NSScreen, screenID: String, slotIndex: Int, window: WindowInfo)? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let screens = orderedScreensActiveFirst(appState: appState)
        for exact in [true, false] {
            for screen in screens {
                let screenID = appState.screenManager.identifier(for: screen)
                let state = appState.layoutManager.state(forScreenID: screenID)
                guard state.isActive, state.belongsTo(spaceID: appState.spaceID(for: screen)) else { continue }
                for (slotIndex, slot) in state.slots.enumerated() {
                    for win in slot.windows {
                        let ownerLower = win.ownerName.lowercased()
                        let bundleLower = win.bundleIdentifier?.lowercased() ?? ""
                        let hit = exact
                            ? (ownerLower == needle || bundleLower == needle)
                            : (ownerLower.contains(needle) || bundleLower.contains(needle))
                        if hit {
                            return (screen, screenID, slotIndex, win)
                        }
                    }
                }
            }
        }
        return nil
    }

    private static func orderedScreensActiveFirst(appState: AppState) -> [NSScreen] {
        let active = appState.screenForAction()
        let activeID = appState.screenManager.identifier(for: active)
        let others = appState.screenManager.allScreens().filter {
            appState.screenManager.identifier(for: $0) != activeID
        }
        return [active] + others
    }

    private static func executeSetMode(_ target: RaptoModeTarget, appState: AppState) -> RaptoControlResponse {
        let screen = appState.screenForAction()
        switch target {
        case .cycle:
            appState.cycleMode(on: screen)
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
        guard template.hasValidZones else {
            return .failure("Layout '\(template.name)' has no valid zones.")
        }
        let screen = appState.screenForAction()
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
        guard !workspace.screens.isEmpty else {
            return .failure("Workspace '\(workspace.name)' has no saved screens.")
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

    private static let settingsRestartMessage = "Wait for the app to restart after importing settings."

    static func executeConfigImport(
        path: String, appState: AppState, defaults: UserDefaults = .standard, paths: RaptoStoragePaths = .current,
        scheduleRestart: () -> Void
    ) -> RaptoControlResponse {
        switch appState.settingsImportState {
        case .awaitingRestart: return .failure(settingsRestartMessage)
        case .importing: return .failure("Another settings import is in progress. Try again when it finishes.")
        case .idle: break
        }
        appState.settingsImportState = .importing
        let url = URL(fileURLWithPath: path)
        do {
            let count = try SettingsBackupPanels.importSettingsFileSilently(from: url, defaults: defaults, paths: paths)
            appState.settingsImportState = .awaitingRestart
            scheduleRestart()
            return .success("Imported \(count) settings from \(url.path). Restarting Rapto.\n")
        } catch {
            appState.settingsImportState = .idle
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
            let currentSpaceID = appState.spaceID(for: screen)
            let screenState = appState.layoutManager.state(forScreenID: screenID)
            if screenState.belongsTo(spaceID: currentSpaceID), let live = screenState.template {
                return live
            }
            let config = appState.configuration(forSpaceID: currentSpaceID, screenID: screenID)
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
