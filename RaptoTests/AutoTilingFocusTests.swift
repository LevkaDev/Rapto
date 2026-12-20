import AppKit
import Testing
@testable import Rapto

@MainActor
@Suite("Auto Tiling keyboard focus")
struct AutoTilingFocusTests {
    private final class Windows: WindowManager {
        override func enumerateWindows(includeIgnored: Bool = false) -> [WindowInfo] { [] }
    }

    private final class Access: AccessibilityService {
        var raised: [CGWindowID] = []
        var activated: [CGWindowID] = []
        var moved: [CGWindowID] = []
        var afterMove: (() -> Void)?
        var cache: [CGWindowID: AXUIElement] = [:]

        override func batchGetAXWindows(for windows: [WindowInfo]) -> [CGWindowID: AXUIElement] { cache }

        override func batchSetWindowFrames(
            _ targets: [BatchFrameTarget], onWillMove: (() -> Void)? = nil
        ) -> [CGWindowID: Bool] {
            moved = targets.map(\.window.windowID)
            afterMove?()
            return Dictionary(uniqueKeysWithValues: moved.map { ($0, true) })
        }

        override func raiseWindow(_ window: WindowInfo) -> Bool {
            activated.append(window.windowID)
            raised.append(window.windowID)
            return true
        }

        override func raiseWindowSilently(_ window: WindowInfo) -> Bool {
            raised.append(window.windowID)
            return true
        }

        override func raiseWindow(axWindow: AXUIElement) -> Bool {
            guard let id = cache.first(where: { $0.value === axWindow })?.key else { return false }
            raised.append(id)
            return true
        }
    }

    @MainActor
    private final class Scene {
        let access = Access(configureSystemTimeout: false, allowsWindowControl: false)
        let layout: WindowLayoutManager
        let service: AutoTilingService
        let screenID: String
        let windows: [WindowInfo]

        init(singleApp: Bool = false) throws {
            let screens = ScreenManager(startMonitoring: false)
            let screen = try #require(screens.allScreens().first)
            screenID = screens.identifier(for: screen)
            layout = WindowLayoutManager(screenManager: screens, useAppPreferences: false)
            service = AutoTilingService(accessibilityService: access, screenManager: screens,
                                        windowManager: Windows(), layoutManager: layout, observeSystemEvents: false)
            let quarters = PredefinedTemplates.quarters
            // A and D share an app. B and C share another, but occupy different slots.
            let order: [CGWindowID] = [1, 3, 2, 4]
            let slots = quarters.zones.enumerated().map { index, zone in
                let area = screens.calculateAbsoluteFrame(relativeFrame: zone.relativeFrame, in: screen.visibleFrame)
                let frame = screens.convertToCGCoordinates(frame: area, for: screen)
                let id = order[index]
                let pid: pid_t = !singleApp && (id == 1 || id == 4) ? 910001 : 910002
                let window = WindowInfo(windowID: id, ownerPID: pid, title: "Test", ownerName: "Editor",
                                        bundleIdentifier: "test.editor.\(pid)", frame: frame)
                return Slot(id: zone.id, index: index, frame: frame, windows: [window])
            }
            windows = slots.flatMap(\.windows)
            layout.existingWindowIDs = { Set(order) }
            service.windowMoveInProgress = { false }
            service.enumerateWindowsProvider = { [windows] in windows }
            service.isWindowEligibleOverride = { _ in true }
            service.frontmostAppPID = { 910002 }
            service.allTemplates = [quarters, PredefinedTemplates.onePlusTwoRight]
            service.preferences.templateFor3Windows = PredefinedTemplates.onePlusTwoRight.id
            service.startDynamic(forScreenID: screenID, skipInitialRedistribute: true)
            layout.setLayoutWithSlots(template: quarters, slots: slots, forScreenID: screenID)
        }

        func apply(limit: Int, front: CGWindowID) {
            let ordered = windows.filter { $0.windowID == front } + windows.filter { $0.windowID != front }
            service.enumerateWindowsProvider = { ordered }
            service.preferences.maxWindows = limit
            layout.setMode(.idle)
            service.redistributeNow(forScreenID: screenID)
        }

        func cacheWindows() {
            for window in windows {
                access.cache[window.windowID] = AXUIElementCreateApplication(pid_t(91_000 + window.windowID))
            }
        }
    }

    @Test("Keep the front window when the same app's two slots change order")
    func limitChanges() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.apply(limit: 3, front: 2)
        #expect(scene.access.raised == [2])
        scene.apply(limit: 4, front: 3)
        #expect(scene.access.raised == [2, 3])
        #expect(scene.access.activated.isEmpty)
    }

    @Test("Prefer keyboard focus over window order and read it only once")
    func keyboardFocus() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.cacheWindows()
        var queries: [pid_t] = []
        scene.service.keyboardFocusID = { pid in
            queries.append(pid)
            return 2
        }
        scene.apply(limit: 3, front: 3)
        #expect(queries == [910002])
        // Restore the background group's primary first, then the keyboard window.
        #expect(scene.access.raised == [1, 2])
    }

    @Test("Place a focused group member last without changing the order for cycling")
    func focusedGroupMember() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.cacheWindows()
        scene.service.frontmostAppPID = { 910001 }
        scene.service.keyboardFocusID = { _ in 4 }
        scene.apply(limit: 3, front: 1)
        let slots = scene.layout.state(forScreenID: scene.screenID).slots
        let group = try #require(slots.first { $0.windowCount == 2 })
        #expect(group.windows.map(\.windowID) == [1, 4])
        #expect(scene.access.moved.filter { $0 == 1 || $0 == 4 } == [1, 4])
        #expect(scene.access.raised == [4])
    }

    @Test("Leave focus outside the layout alone")
    func outsideLayout() throws {
        let scene = try Scene(singleApp: true)
        defer { scene.service.stop() }
        scene.cacheWindows()
        scene.service.keyboardFocusID = { _ in 5 }
        scene.apply(limit: 3, front: 2)
        #expect(scene.access.raised.isEmpty)
    }

    @Test("Leave a dialog in front even when its app only has one listed document")
    func unlistedDialog() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        let visible = scene.windows.filter { $0.windowID != 3 }
        scene.service.enumerateWindowsProvider = { visible }
        scene.service.keyboardFocusID = { _ in 5 }
        scene.layout.setMode(.idle)
        scene.service.redistributeNow(forScreenID: scene.screenID)
        #expect(scene.access.moved.contains(2))
        #expect(scene.access.raised.isEmpty)
    }

    @Test("Window order includes floating windows when keyboard focus is unavailable")
    func floatingFallback() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.isWindowEligibleOverride = { $0.windowID != 3 }
        scene.apply(limit: 3, front: 3)
        #expect(scene.access.moved.contains(2))
        #expect(scene.access.raised.isEmpty)
    }

    @Test("Keep a group's keyboard window on top when another window disappears")
    func removal() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.cacheWindows()
        scene.service.frontmostAppPID = { 910001 }
        scene.service.keyboardFocusID = { _ in 4 }
        scene.apply(limit: 3, front: 1)
        scene.access.raised = []
        scene.access.moved = []
        let visible = scene.windows.filter { $0.windowID != 2 }
        scene.service.enumerateWindowsProvider = { visible }
        scene.service.preferences.maxWindows = 2
        scene.layout.setMode(.idle)
        scene.service.syncLayoutAfterWindowRemovalForScreen(screenID: scene.screenID, visibleWindowIDs: [1, 3, 4])
        let slots = scene.layout.state(forScreenID: scene.screenID).slots
        #expect(slots.count == 2)
        #expect(slots.contains { $0.windows.map(\.windowID) == [1, 4] })
        #expect(scene.access.moved.filter { $0 == 1 || $0 == 4 } == [1, 4])
        #expect(scene.access.raised == [4])
    }

    @Test("Keep another group's primary visible in the same app")
    func sameAppGroup() throws {
        let scene = try Scene(singleApp: true)
        defer { scene.service.stop() }
        scene.cacheWindows()
        scene.service.keyboardFocusID = { _ in 2 }
        scene.apply(limit: 3, front: 2)
        #expect(scene.access.raised == [1, 2])
    }

    @Test("Avoid raising siblings if the keyboard window has no cached accessibility element")
    func missingKeyboardElement() throws {
        let scene = try Scene(singleApp: true)
        defer { scene.service.stop() }
        scene.cacheWindows()
        scene.access.cache.removeValue(forKey: 2)
        scene.service.keyboardFocusID = { _ in 2 }
        scene.apply(limit: 3, front: 2)
        #expect(scene.access.raised == [2])
        #expect(scene.access.activated.isEmpty)
    }

    @Test("Leave the new app in front when the user switches during a move")
    func appChanged() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.cacheWindows()
        scene.access.afterMove = { [weak service = scene.service] in service?.frontmostAppPID = { 910001 } }
        scene.apply(limit: 3, front: 2)
        #expect(scene.access.raised.isEmpty)
    }

    @Test("Focus Mode still takes priority when returning to a desktop")
    func focusMode() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.isWindowFocused = { $0 == 1 }
        scene.apply(limit: 3, front: 2)
        #expect(!scene.access.moved.contains(1))
        #expect(scene.access.raised == [1])
    }

    @Test("A switch to another app takes precedence over Focus Mode during a move")
    func appChangedInFocusMode() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.isWindowFocused = { $0 == 1 }
        scene.access.afterMove = { [weak service = scene.service] in service?.frontmostAppPID = { 910003 } }
        scene.apply(limit: 3, front: 2)
        #expect(!scene.access.moved.contains(1))
        #expect(scene.access.raised.isEmpty)
    }
}
