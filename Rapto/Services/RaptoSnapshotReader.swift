import AppKit

extension AppState {
    /// Read once on the main actor. Never sync desktops or refresh window lists for a query.
    func snapshotState() -> RaptoSnapshotState {
        let screens = screenManager.allScreens()
        let displayKeys = screens.map { screenManager.displayIdentifier(for: $0) }
        let spaces = spaceManager.readSnapshot(allowFallback: false)?.displaySpaces
        let separate = NSScreen.screensHaveSeparateSpaces
        let floating = floatingWindowService?.floatingWindowPIDs ?? [:]
        var cachedDesktops: [String: SpaceBarSpace] = [:]
        var displays = zip(screens, displayKeys).map { (screen: NSScreen, key: String) -> RaptoSnapshotState.Display in
            let id = screenManager.identifier(for: screen)
            var display = RaptoSnapshotState.Display(
                id: id, visibleFrame: components(screenManager.visibleCGFrame(for: screen)),
                scale: screen.backingScaleFactor, desktop: nil, desktopID: nil, mode: nil,
                layoutID: nil, slots: nil, windows: nil
            )
            // Two identical panels may have one hardware UUID but different public IDs.
            guard !key.isEmpty, !separate || displayKeys.firstIndex(of: key) == displayKeys.lastIndex(of: key),
                  let info = spaces?[key], !info.currentSpaceID.isEmpty else { return display }
            let spaceID = info.currentSpaceID
            display.desktopID = spaceID
            guard !info.isFullScreen, let index = info.spaceIDs.firstIndex(of: spaceID) else { return display }
            display.desktop = index + 1
            let config = configuration(forSpaceID: spaceID, screenID: id)
            display.mode = config.mode.rawValue
            guard spaceManager.displaySpaces[key]?.currentSpaceID == spaceID,
                  !isScreenPendingResume(id) else { return display }

            // Only a cached, matching desktop can place windows outside the tiling model.
            // With shared Spaces, the bar combines windows from all physical displays.
            let bar = showsSpaceBar && (separate || screens.count == 1)
                ? spaceBarController.displays.first { $0.id == key } : nil
            cachedDesktops[id] = bar?.spaces.first { $0.isCurrent && !$0.isFullScreen && $0.key == spaceID }
            switch config.mode {
            case .manualAssignment, .autoTiling:
                let state = layoutManager.state(forScreenID: id)
                // Pause stops Auto Tiling and clears its slots even when windows remain on screen.
                if isPaused && config.mode == .autoTiling && !state.isActive { break }
                display.readLayout(state, configuration: config, floating: floating)
            case .dragSnap:
                if let templateID = config.dragSnapTemplateID {
                    guard let template = template(withID: templateID) else { return display }
                    display.layoutID = template.id
                    let visible = screenManager.visibleFrame(for: screen)
                    display.slots = template.zones.sorted { $0.fillOrder < $1.fillOrder }.enumerated().map { index, zone in
                        let frame = screenManager.calculateAbsoluteFrame(relativeFrame: zone.relativeFrame, in: visible)
                        return .init(number: index + 1,
                                     frame: components(screenManager.convertToCGCoordinates(frame: frame, for: screen)),
                                     windowIDs: nil, primaryWindowID: nil)
                    }
                } else {
                    display.slots = []
                }
            case .none:
                display.slots = []
            }
            return display
        }
        RaptoSnapshotState.addCachedWindows(to: &displays, desktops: cachedDesktops, floating: floating)
        return RaptoSnapshotState(
            paused: isPaused, settings: .init(windowGap: windowGap, screenEdgeGap: screenEdgeGap),
            displays: displays
        )
    }
}

private func components(_ rect: CGRect) -> [CGFloat] {
    [rect.origin.x, rect.origin.y, rect.width, rect.height]
}

extension RaptoSnapshotState.Display {
    /// An empty layout and a layout still owned by the previous desktop need different answers.
    @MainActor mutating func readLayout(
        _ state: LayoutState, configuration: ScreenConfiguration, floating: [CGWindowID: pid_t]
    ) {
        if state.template == nil && state.slots.isEmpty {
            layoutID = configuration.mode == .manualAssignment ? configuration.templateID : nil
            slots = []
            windows = []
            return
        }
        guard let desktopID, (state.spaceID ?? state.observedSpaceID) == desktopID else { return }
        layoutID = state.template?.id
        var members: [CGWindowID: RaptoSnapshotState.Window] = [:]
        slots = state.slots.sorted { $0.index < $1.index }.map { slot in
            for window in slot.windows {
                members[window.windowID] = .init(
                    windowID: window.windowID, pid: window.ownerPID, bundleID: window.bundleIdentifier,
                    floating: floating[window.windowID] == window.ownerPID
                )
            }
            return .init(number: slot.index + 1, frame: components(slot.frame),
                         windowIDs: slot.windows.map(\.windowID), primaryWindowID: slot.primaryWindow?.windowID)
        }
        windows = members.values.sorted { $0.windowID < $1.windowID }
    }
}

extension RaptoSnapshotState {
    /// The bar can lag behind a move. A window assigned to a slot takes precedence
    /// over its old location in the bar. Never infer a Float's location from its origin.
    @MainActor static func addCachedWindows(
        to displays: inout [Display], desktops: [String: SpaceBarSpace], floating: [CGWindowID: pid_t]
    ) {
        let assigned = Set(displays.flatMap { $0.windows?.map(\.windowID) ?? [] })
        var cachedIDs = Set<CGWindowID>()
        var ambiguous = Set<CGWindowID>()
        for desktop in desktops.values {
            for glyph in desktop.glyphs {
                for window in glyph.windows where !cachedIDs.insert(window.windowID).inserted {
                    ambiguous.insert(window.windowID)
                }
            }
        }
        for index in displays.indices {
            guard let desktop = desktops[displays[index].id] else {
                displays[index].partialWindows = true
                continue
            }
            var windows = displays[index].windows ?? []
            for glyph in desktop.glyphs {
                for window in glyph.windows where !assigned.contains(window.windowID) {
                    if ambiguous.contains(window.windowID) {
                        displays[index].partialWindows = true
                        continue
                    }
                    windows.append(Window(windowID: window.windowID, pid: window.pid,
                                          bundleID: glyph.bundleIdentifier, floating: floating[window.windowID] == window.pid))
                }
            }
            displays[index].windows = windows.sorted { $0.windowID < $1.windowID }
        }
        guard !floating.isEmpty else { return }
        let located = Set(displays.flatMap { $0.windows?.filter(\.floating).map(\.windowID) ?? [] })
        if !floating.keys.allSatisfy(located.contains) {
            for index in displays.indices { displays[index].partialWindows = true }
        }
    }
}
