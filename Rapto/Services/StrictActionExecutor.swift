import AppKit

extension StrictAction {
    enum TargetError: String, Error {
        case notFound, ambiguousTarget, staleState

        var message: String {
            switch self {
            case .notFound: "The display is no longer connected."
            case .ambiguousTarget: "The display or desktop is ambiguous."
            case .staleState: "The desktop changed or is not ready. Read a new snapshot."
            }
        }
    }

    /// The public display ID and the key used by Spaces are different on some Macs.
    /// Two identical displays may have distinct public IDs and share a hardware UUID.
    func resolve(
        screens: [(id: String, key: String)], spaces: SpaceSnapshot?, cached: [String: DisplaySpaceInfo],
        separate: Bool
    ) -> Result<Int, TargetError> {
        Self.resolve(displayID: displayID, desktopID: desktopID, screens: screens, spaces: spaces, cached: cached, separate: separate)
    }

    static func resolve(
        displayID: String, desktopID: String, screens: [(id: String, key: String)],
        spaces: SpaceSnapshot?, cached: [String: DisplaySpaceInfo], separate: Bool
    ) -> Result<Int, TargetError> {
        let matches = screens.indices.filter { screens[$0].id == displayID }
        guard let index = matches.first else { return .failure(.notFound) }
        guard matches.count == 1 else { return .failure(.ambiguousTarget) }
        let key = screens[index].key
        guard !key.isEmpty, let spaces else { return .failure(.staleState) }
        if separate && (screens.filter({ $0.key == key }).count != 1 || spaces.displayOrder.filter({ $0 == key }).count > 1) {
            return .failure(.ambiguousTarget)
        }
        guard let live = spaces.displaySpaces[key], live.displayID == key, !live.isFullScreen,
              live.currentSpaceID == desktopID, live.spaceIDs.contains(desktopID),
              let known = cached[key], known.displayID == key, known.currentSpaceID == desktopID,
              known.spaceIDs.contains(desktopID), !known.isFullScreen else {
            return .failure(.staleState)
        }
        guard live.spaceIDs.firstIndex(of: desktopID) == live.spaceIDs.lastIndex(of: desktopID) else {
            return .failure(.ambiguousTarget)
        }
        return .success(index)
    }

    private var layoutID: UUID? {
        if case .layout(let id) = operation { return id }
        return nil
    }

    func failure(_ code: String, _ message: String) -> RaptoControlResponse {
        guard json else { return .failure(message) }
        return RaptoJSONError.failure(code, message, displayID: displayID, sessionID: sessionID,
                                      desktopID: desktopID, layoutID: layoutID)
    }

    private func success(_ status: StrictActionReply.Status, mode: String) -> RaptoControlResponse {
        guard json else { return .success(status.rawValue + "\n") }
        let reply = StrictActionReply(schemaVersion: 1, sessionID: sessionID, displayID: displayID,
                                      desktopID: desktopID, status: status, mode: mode, layoutID: layoutID)
        guard let data = try? JSONEncoder().encode(reply) else {
            return failure("outcomeUnknown", "Could not report the result. Check the current state.")
        }
        return .success(String(decoding: data, as: UTF8.self) + "\n")
    }

    @MainActor private func target(in app: AppState) -> Result<NSScreen, TargetError> {
        let manager = app.screenManager
        let screens = manager.allScreens()
        let ids = screens.map { (manager.identifier(for: $0), manager.displayIdentifier(for: $0)) }
        let spaces = app.spaceManager.readSnapshot(allowFallback: false)
        return resolve(screens: ids, spaces: spaces, cached: app.spaceManager.displaySpaces,
                       separate: NSScreen.screensHaveSeparateSpaces).map { screens[$0] }
    }

    /// Check the live Space and the model used by the existing handlers in one main-actor turn.
    /// Never sync a pending desktop switch or fall back to the screen under the pointer.
    @MainActor func execute(in app: AppState) -> RaptoControlResponse {
        guard sessionID == app.snapshotSession.id else {
            return failure("staleState", "The Rapto session changed. Read a new snapshot.")
        }
        guard UserSession.isActive, !UserSession.isScreenLocked, !SpaceBarController.isDrivingMouse,
              !app.isScreenPendingResume(displayID),
              app.pendingWorkspaceOpen?.targets.contains(where: { $0.screenID == displayID }) != true else {
            return failure("staleState", TargetError.staleState.message)
        }
        guard app.windowAccessReader() != .denied else {
            return failure("permissionDenied", "Rapto needs permission to control windows.")
        }
        let screen: NSScreen
        switch target(in: app) {
        case .failure(let error): return failure(error.rawValue, error.message)
        case .success(let resolved): screen = resolved
        }
        let state = app.layoutManager.state(forScreenID: displayID)
        if state.template != nil || !state.slots.isEmpty {
            guard (state.spaceID ?? state.observedSpaceID) == desktopID else {
                return failure("staleState", TargetError.staleState.message)
            }
        }
        let config = app.configuration(forSpaceID: desktopID, screenID: displayID)
        let mode = config.mode
        let expected: TilingMode
        let status: StrictActionReply.Status
        guard !Task.isCancelled else { return failure("timeout", "The request timed out.") }
        switch operation {
        case .mode(let raw):
            guard let next = TilingMode(rawValue: raw) else { return failure("unsupported", "Unknown mode.") }
            // Reapplying an active mode clears its layout. A default for new desktops
            // alone does not mean the service has been activated on this desktop.
            let key = ConfigurationKey.make(spaceID: desktopID, screenID: displayID)
            let active: Bool
            switch next {
            case .none: active = true
            case .manualAssignment: active = state.isActive
            case .dragSnap: active = app.dragSnapService?.isActive(forScreenID: displayID) == true
            case .autoTiling: active = state.isActive || app.autoTilingService?.isActive(forScreenID: displayID) == true
            }
            if mode == next && (active || app.screenConfigurations[key] != nil) {
                return success(.unchanged, mode: raw)
            }
            app.setMode(next, for: screen)
            expected = next
            status = next == .autoTiling || next == .manualAssignment ? .accepted : .completed
        case .layout(let id):
            let layouts = app.allTemplates.filter { $0.id == id }
            guard let layout = layouts.first else { return failure("notFound", "Layout ID was not found.") }
            guard layouts.count == 1 else { return failure("ambiguousTarget", "Layout ID is ambiguous.") }
            guard layout.hasValidZones else { return failure("unsupported", "Layout has no valid zones.") }
            expected = mode
            switch mode {
            case .manualAssignment:
                if state.isActive, state.template?.id == id { return success(.unchanged, mode: mode.rawValue) }
                app.applyTemplateToScreen(template: layout, screen: screen)
                // Window movement can finish after the layout has been recorded.
                status = .accepted
            case .dragSnap:
                if config.dragSnapTemplateID == id { return success(.unchanged, mode: mode.rawValue) }
                app.setDragSnapTemplate(layout, forSpaceKey: desktopID, screenID: displayID)
                status = .completed
            case .none, .autoTiling:
                return failure("unsupported", "Choose Manual or Drag to Snap before selecting a layout.")
            }
        }
        // A timeout or desktop switch after dispatch cannot undo a window move.
        guard case .success = target(in: app), !Task.isCancelled,
              app.configuration(forSpaceID: desktopID, screenID: displayID).mode == expected else {
            return failure("outcomeUnknown", "The target changed during the action. Read a new snapshot.")
        }
        if let layoutID {
            let confirmed: Bool
            if mode == .manualAssignment {
                let placed = app.layoutManager.state(forScreenID: displayID)
                confirmed = placed.isActive && placed.spaceID == desktopID && placed.template?.id == layoutID
            } else {
                confirmed = app.configuration(forSpaceID: desktopID, screenID: displayID).dragSnapTemplateID == layoutID
            }
            guard confirmed else {
                return failure("outcomeUnknown", "Could not confirm the layout. Read a new snapshot.")
            }
        }
        return success(status, mode: expected.rawValue)
    }
}
