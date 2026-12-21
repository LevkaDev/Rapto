#if DEBUG
import AppKit
import Testing
@testable import Rapto

@MainActor
@Suite("Profile layout updates")
struct ProfileLayoutTests {
    private func configure(_ app: AppState, mode: TilingMode, limit: Int? = nil) -> (NSScreen, String) {
        let screen = app.screenManager.activeScreen()
        let id = app.screenManager.identifier(for: screen)
        let key = ConfigurationKey.make(spaceID: app.spaceID(for: screen), screenID: id)
        app.screenConfigurations[key] = ScreenConfiguration(mode: mode, autoTilingMaxWindows: limit)
        return (screen, id)
    }

    private func window(_ id: CGWindowID, frame: CGRect) -> WindowInfo {
        WindowInfo(windowID: id, ownerPID: pid_t(id), title: "", ownerName: "Example", frame: frame)
    }

    @Test("Manual keeps the resized divider and moves each group member once, even with Snap Back stopped")
    func manual() throws {
        let app = AppState(startServices: false)
        let (screen, id) = configure(app, mode: .manualAssignment)
        let visible = app.screenManager.visibleCGFrame(for: screen)
        app.updateGapValues(windowGap: 0, screenEdgeGap: 0)
        let split = visible.divided(atDistance: floor(visible.width * 0.7), from: .minXEdge)
        let group = [window(910001, frame: split.slice), window(910002, frame: split.slice)]
        let template = PredefinedTemplates.halvesVertical
        app.layoutManager.setLayoutWithSlots(template: template, slots: [
            Slot(id: template.zones[0].id, index: 0, frame: split.slice, windows: group),
            Slot(id: template.zones[1].id, index: 1, frame: split.remainder)
        ], forScreenID: id, spaceID: app.spaceID(for: screen))
        app.layoutManager.setMode(.idle)
        let snap = SnapBackService(accessibilityService: app.accessibilityService, screenManager: app.screenManager,
                                   windowManager: app.windowManager, layoutManager: app.layoutManager, observeMouseEvents: false)
        app.snapBackService = snap
        snap.enumerateWindowsProvider = { group }
        var frames: [CGRect] = []
        snap.setFrameHandler = { _, frame in
            frames.append(frame)
            return true
        }

        let old = app.updateGapValues(windowGap: 12, screenEdgeGap: 20)
        #expect(frames.isEmpty)
        app.reapplyProfileLayout(previousGaps: old, previousPreferences: app.autoTilingPreferences)
        let slots = app.layoutManager.state(forScreenID: id).slots
        try #require(slots.count == 2)
        #expect(frames == [slots[0].frame, slots[0].frame])
        #expect(abs(slots[0].frame.minX - visible.minX - 20) < 0.01)
        #expect(abs(slots[0].frame.maxX - split.slice.maxX + 6) < 0.01)
        #expect(abs(slots[1].frame.minX - split.slice.maxX - 6) < 0.01)
        #expect(abs(slots[1].frame.maxX - visible.maxX + 20) < 0.01)

        // The Settings controls still defer changes together while paused.
        let beforePause = app.screenManager.currentGaps
        app.isPaused = true
        app.setWindowGap(8)
        app.setScreenEdgeGap(0)
        #expect(app.pendingGapsBeforePause == beforePause)
        #expect(frames.count == 2)
        app.isPaused = false
        #expect(app.pendingGapsBeforePause == nil)
        #expect(frames.count == 4)
        #expect(abs((frames.last?.maxX ?? 0) - split.slice.maxX + 4) < 0.01)
    }

    @Test("A profile rescales Manual slots from their saved gaps when preferences have moved ahead")
    func manualSavedGaps() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(startServices: false, customTemplateStorage: CustomTemplateStorage(storageDirectory: root))
        let (screen, id) = configure(app, mode: .manualAssignment)
        let space = app.spaceID(for: screen)
        let manager = try #require(app.layoutManager)
        let visible = app.screenManager.visibleCGFrame(for: screen)
        let split = visible.divided(atDistance: floor(visible.width * 0.75), from: .minXEdge)
        let template = PredefinedTemplates.halvesVertical
        app.updateGapValues(windowGap: 0, screenEdgeGap: 0)
        let pair = [window(910001, frame: split.slice), window(910002, frame: split.remainder)]
        manager.setLayoutWithSlots(template: template, slots: [
            Slot(id: template.zones[0].id, index: 0, frame: split.slice, windows: [pair[0]]),
            Slot(id: template.zones[1].id, index: 1, frame: split.remainder, windows: [pair[1]])
        ], forScreenID: id, spaceID: space)
        manager.setMode(.idle)
        let snap = SnapBackService(accessibilityService: app.accessibilityService, screenManager: app.screenManager,
                                   windowManager: app.windowManager, layoutManager: manager, observeMouseEvents: false)
        app.snapBackService = snap
        snap.enumerateWindowsProvider = { pair }
        var moves: [CGRect] = []
        snap.setFrameHandler = { _, frame in moves.append(frame); return true }

        // A desktop waiting to resume can still have frames from before a preferences change.
        app.updateGapValues(windowGap: 4, screenEdgeGap: 4)
        let patch = try ProfilePatch(["appearance.windowGap": .integer(12), "appearance.screenEdgeGap": .integer(8)])
        let reply = await patch.apply(in: app)
        try #require(reply.profileApplyV1 == .applied, "\(reply.stderr)")
        try #require(moves.count == 2)
        #expect(abs(moves[0].minX - visible.minX - 8) < 0.01)
        #expect(abs(moves[0].maxX - split.slice.maxX + 6) < 0.01)
        #expect(abs(moves[1].minX - split.slice.maxX - 6) < 0.01)
        #expect(abs(moves[1].maxX - visible.maxX + 8) < 0.01)
        manager.saveLayoutInfo(forSpaceID: space, screenID: id)
        let saved = try #require(manager.loadSavedLayout(forSpaceID: space, screenID: id))
        #expect(!saved.wasRescaled && saved.info.gaps == app.screenManager.currentGaps)
        #expect(saved.info.slots.compactMap(\.frame) == moves)
    }

    @Test("Changing profile gaps preserves a legacy divider on a hidden desktop")
    func hiddenLegacyDivider() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(startServices: false, customTemplateStorage: CustomTemplateStorage(storageDirectory: root))
        let (screen, id) = configure(app, mode: .none)
        let visible = app.screenManager.visibleCGFrame(for: screen)
        let divider = visible.minX + floor(visible.width * 0.7)
        let manager = try #require(app.layoutManager)
        let template = PredefinedTemplates.halvesVertical
        let space = "hidden"
        let key = WindowLayoutManager.storageKey(forSpaceID: space, screenID: id)
        let left = CGRect(x: visible.minX + 4, y: visible.minY + 4,
                          width: divider - visible.minX - 6, height: visible.height - 8)
        let right = CGRect(x: divider + 2, y: visible.minY + 4,
                           width: visible.maxX - divider - 6, height: visible.height - 8)
        let slots = [left, right].enumerated().map { index, frame in
            SavedLayoutInfo.SavedSlotInfo(slotID: template.zones[index].id, index: index,
                ownerName: nil, bundleIdentifier: nil, frame: frame, groupBundleIDs: nil,
                groupPIDs: nil, groupWindowIDs: nil)
        }
        let legacy = SavedLayoutInfo(templateID: template.id, slots: slots, visibleFrame: visible)
        let original = try JSONEncoder().encode(legacy)
        manager.storageDefaults.set(original, forKey: key)
        manager.saveManualLayoutFromSavedInfo(forSpaceID: space, screenID: id)
        let patch = try ProfilePatch(["appearance.windowGap": .integer(12), "appearance.screenEdgeGap": .integer(8)])
        #expect(patch.preview(in: app).ok)
        let cancelled = await patch.apply(in: app) { _ in app.pauseGeneration &+= 1 }
        #expect(cancelled.profileApplyV1 == .rejected)
        #expect(manager.storageDefaults.data(forKey: key) == original)
        let response = await patch.apply(in: app)
        try #require(response.profileApplyV1 == .applied, "\(response.stderr)")

        let loaded = try #require(manager.loadSavedLayout(forSpaceID: space, screenID: id))
        let manual = try #require(manager.loadManualLayout(forSpaceID: space, screenID: id))
        #expect(loaded.gapsChanged && manual.gapsChanged)
        let frames = loaded.info.slots.compactMap(\.frame)
        try #require(frames.count == 2)
        #expect(frames == manual.slots.map(\.frame))
        #expect(abs(frames[0].minX - visible.minX - 8) < 0.01)
        #expect(abs(frames[0].maxX - divider + 6) < 0.01)
        #expect(abs(frames[1].minX - divider - 6) < 0.01)
        #expect(abs(frames[1].maxX - visible.maxX + 8) < 0.01)
    }

    private final class Tiling: AutoTilingService {
        var requests = 0

        override func redistributeWindows(forScreenID screenID: String, savedSpaceID: String?) {
            requests += 1
            super.redistributeWindows(forScreenID: screenID, savedSpaceID: savedSpaceID)
        }
    }

    @Test("Auto Tiling uses the final settings once and keeps the display limit", arguments: [false, true])
    func autoTiling(changeGaps: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(startServices: false, customTemplateStorage: CustomTemplateStorage(storageDirectory: root))
        let (screen, id) = configure(app, mode: .autoTiling, limit: 2)
        let visible = app.screenManager.visibleCGFrame(for: screen)
        let windows = (910001...910003).map { window(CGWindowID($0), frame: visible) }
        let service = Tiling(accessibilityService: app.accessibilityService, screenManager: app.screenManager,
                             windowManager: app.windowManager, layoutManager: app.layoutManager, observeSystemEvents: false)
        app.autoTilingService = service
        service.getMaxWindowsForScreen = { [weak app] in app?.autoTilingMaxWindows(forScreenID: $0) }
        service.isWindowEligibleOverride = { _ in true }
        service.enumerateWindowsProvider = { windows }
        app.layoutManager.existingWindowIDs = { Set(windows.map(\.windowID)) }
        var batches: [[CGRect]] = []
        service.batchSetFramesHandler = { targets in
            batches.append(targets.map(\.frame))
            return Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, true) })
        }
        service.startDynamic(forScreenID: id, skipInitialRedistribute: true)
        defer { service.stop() }

        var fields: [String: ProfilePatch.Value] = [
            "autoTiling.maxWindows": .integer(8), "autoTiling.layouts.2": .string("halves-horizontal")
        ]
        if changeGaps {
            fields["appearance.windowGap"] = .integer(12)
            fields["appearance.screenEdgeGap"] = .integer(20)
        }
        let patch = try ProfilePatch(fields)
        let reply = await patch.apply(in: app)
        try #require(reply.ok, "\(reply.stderr)")
        let result = app.layoutManager.state(forScreenID: id)
        #expect(result.template?.id == PredefinedTemplates.halvesHorizontal.id)
        #expect(app.autoTilingMaxWindows(forScreenID: id) == 2)
        #expect(app.autoTilingPreferences.maxWindows == 8)
        #expect(app.windowGap == (changeGaps ? 12 : AppState.defaultGap))
        #expect(app.screenEdgeGap == (changeGaps ? 20 : AppState.defaultGap))
        let frames = result.slots.map(\.frame).sorted { $0.minY < $1.minY }
        try #require(frames.count == 2)
        #expect(abs(frames[0].minX - visible.minX - app.screenEdgeGap) < 0.01)
        #expect(abs(frames[1].minY - frames[0].maxY - app.windowGap) < 0.01)
        #expect(batches.map(\.count) == [3])
        #expect(service.requests == 1)

        app.layoutManager.setMode(.idle)
        let limitOnly = try ProfilePatch(["autoTiling.maxWindows": .integer(4)])
        let highlightOnly = try ProfilePatch(["appearance.highlightActiveWindow": .boolean(false)])
        for update in [patch, limitOnly, highlightOnly] {
            let response = await update.apply(in: app)
            #expect(response.ok, "\(response.stderr)")
        }
        #expect(service.requests == 1)
        #expect(batches.count == 1)
    }

    @Test("Profile limits fill every available slot through 4 → 2 → 3 → 4", arguments: [1, 2, 3, 4])
    func globalLimit(count: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(startServices: false, customTemplateStorage: CustomTemplateStorage(storageDirectory: root))
        let (screen, id) = configure(app, mode: .autoTiling)
        let visible = app.screenManager.visibleCGFrame(for: screen)
        let windows = (0..<count).map { window(CGWindowID(910001 + $0), frame: visible) }
        let service = Tiling(accessibilityService: app.accessibilityService, screenManager: app.screenManager,
                             windowManager: app.windowManager, layoutManager: app.layoutManager, observeSystemEvents: false)
        app.autoTilingService = service
        service.isWindowEligibleOverride = { _ in true }
        service.enumerateWindowsProvider = { windows }
        app.layoutManager.existingWindowIDs = { Set(windows.map(\.windowID)) }
        service.batchSetFramesHandler = { targets in
            Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, true) })
        }
        service.startDynamic(forScreenID: id, skipInitialRedistribute: true)
        defer { service.stop() }
        let limits = [4, 2, 3, 4]
        for limit in limits {
            app.layoutManager.setMode(.idle)
            let patch = try ProfilePatch([
                "autoTiling.maxWindows": .integer(limit), "autoTiling.layouts.1": .string("full")
            ])
            let reply = await patch.apply(in: app)
            try #require(reply.profileApplyV1 == .applied, "\(reply.stderr)")
            let slots = app.layoutManager.state(forScreenID: id).slots
            #expect(slots.count == min(count, limit))
            #expect(slots.allSatisfy { !$0.isEmpty })
            #expect(slots.flatMap(\.windows).map(\.windowID).sorted() == windows.map(\.windowID))
            #expect(slots.contains { $0.windows.count > 1 } == (count > limit))
        }
        #expect(service.requests == limits.count)
    }

    @Test("Drag to Snap applies both gaps together and keeps the earliest pending gaps")
    func dragSnap() {
        let app = AppState(startServices: false)
        let (screen, id) = configure(app, mode: .dragSnap)
        let manager = app.screenManager
        let zone = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        func frame() -> CGRect {
            let rect = manager.calculateAbsoluteFrame(relativeFrame: zone, in: manager.visibleFrame(for: screen))
            return manager.convertToCGCoordinates(frame: rect, for: screen)
        }
        let snapped = window(910001, frame: frame())
        let service = DragSnapService(accessibilityService: app.accessibilityService, screenManager: manager,
                                      windowManager: app.windowManager, observeMouseEvents: false)
        app.dragSnapService = service
        service.seedSnappedWindowForTesting(window: snapped, relativeFrame: zone, zoneFrame: snapped.frame, screenID: id)
        service.start(forScreenID: id)
        defer { service.stop() }
        var frames: [CGRect] = []
        var enumerations = 0
        service.enumerateWindowsProvider = {
            enumerations += 1
            return [snapped]
        }
        service.setFrameHandler = { _, target in frames.append(target) }

        func apply(_ value: CGFloat) {
            let old = app.updateGapValues(windowGap: value, screenEdgeGap: value)
            app.reapplyProfileLayout(previousGaps: old, previousPreferences: app.autoTilingPreferences)
        }
        apply(12)
        let expected = frame()
        let original = manager.currentGaps
        app.pendingResumeScreenIDs = [id]
        apply(16)
        apply(20)
        #expect(enumerations == 1)
        #expect(frames == [expected])
        #expect(app.pendingGapsBeforePauseByScreen[id] == original)
    }
}
#endif
