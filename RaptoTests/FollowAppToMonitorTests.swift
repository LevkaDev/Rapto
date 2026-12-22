import AppKit
import Testing
@testable import Rapto

@MainActor
@Suite("Follow App to Monitor")
struct FollowAppToMonitorTests {
    private final class Display: NSScreen {
        private let area: CGRect
        init(_ area: CGRect) {
            self.area = area
            super.init()
        }
        override var frame: CGRect { area }
        override var visibleFrame: CGRect { area }
        override var backingScaleFactor: CGFloat { 2 }
    }

    /// Three displays side by side, so the tests also run on a Mac with one or none.
    /// Only the first two use Auto Tiling.
    private final class Displays: ScreenManager {
        static let size = CGSize(width: 2000, height: 1440)
        static let names = ["left", "right", "third"]
        private let displays = names.indices.map { index in
            Display(CGRect(origin: CGPoint(x: CGFloat(index) * size.width, y: 0), size: size))
        }
        override func allScreens() -> [NSScreen] { displays }
        override var screenCount: Int { displays.count }
        override func identifier(for screen: NSScreen) -> String {
            Self.names[displays.firstIndex { $0 === screen }!]
        }
        override func screen(for identifier: String) -> NSScreen? {
            Self.names.firstIndex(of: identifier).map { displays[$0] }
        }
    }

    private final class Windows: WindowManager {
        var visible: [WindowInfo] = []
        override func enumerateWindows(includeIgnored: Bool = false) -> [WindowInfo] { visible }
    }

    private final class Access: AccessibilityService {
        var redirected: [CGWindowID] = []
        override func setWindowPosition(
            _ window: WindowInfo, position: CGPoint,
            file: String = #file, line: Int = #line, function: String = #function
        ) -> Bool {
            redirected.append(window.windowID)
            return true
        }
    }

    @MainActor
    private final class Scene {
        let screens = Displays(startMonitoring: false)
        let windows = Windows()
        let access = Access(configureSystemTimeout: false, allowsWindowControl: false)
        let layout: WindowLayoutManager
        let service: AutoTilingService
        /// Runs when Auto Tiling lays out a display.
        var onLayout: () -> Void = {}

        init(_ placed: [(id: CGWindowID, app: String, display: String)]) {
            layout = WindowLayoutManager(screenManager: screens, useAppPreferences: false)
            service = AutoTilingService(accessibilityService: access, screenManager: screens, windowManager: windows,
                                        layoutManager: layout, observeSystemEvents: false)
            layout.existingWindowIDs = { [windows] in Set(windows.visible.map(\.windowID)) }
            service.windowMoveInProgress = { false }
            service.isWindowEligibleOverride = { _ in true }
            service.isFollowAppToMonitorEnabled = { true }
            service.batchSetFramesHandler = { [weak self] targets in
                self?.onLayout()
                return Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, true) })
            }
            for window in placed { show(window.id, app: window.app, on: window.display) }
            for display in ["left", "right"] {
                service.startDynamic(forScreenID: display)
                layout.setMode(.idle)
            }
        }

        /// Opens the window, or moves it when it is already there.
        func show(_ id: CGWindowID, app: String, on display: String) {
            hide(id)
            let area = screens.visibleCGFrame(for: screens.screen(for: display)!)
            windows.visible.append(WindowInfo(
                windowID: id, ownerPID: app == "Editor" ? 950001 : 950002, title: "Test", ownerName: app,
                bundleIdentifier: "test.\(app)", frame: area.insetBy(dx: 300, dy: 200)
            ))
        }

        func hide(_ id: CGWindowID) {
            windows.visible.removeAll { $0.windowID == id }
        }

        func check() async {
            await service.compareWindowsWithKnown(verifyDelay: 0)
            layout.setMode(.idle)
        }
    }

    @Test("A new window goes to the display of its app")
    func newWindow() async {
        let scene = Scene([(1, "Editor", "right"), (2, "Browser", "left")])
        defer { scene.service.stop() }
        await scene.check()
        scene.show(3, app: "Editor", on: "left")
        await scene.check()
        #expect(scene.access.redirected == [3])
        // The app ignored the move, so the window is still new.
        await scene.check()
        #expect(scene.access.redirected == [3, 3])
    }

    // The displays are checked in no fixed order, so move the window both ways.
    @Test("A window moved to another display stays there",
          arguments: [("left", "right"), ("right", "left")], [false, true])
    func movedWindow(route: (from: String, to: String), interrupted: Bool) async {
        let scene = Scene([(1, "Editor", route.from), (2, "Editor", route.from), (3, "Browser", route.to)])
        defer { scene.service.stop() }
        await scene.check()
        if interrupted {
            // The next drag starts once the display that lost the window is laid out again.
            var isDragging = false
            scene.service.windowMoveInProgress = { isDragging }
            scene.onLayout = { isDragging = true }
            scene.show(1, app: "Editor", on: route.to)
            await scene.check()
            scene.onLayout = {}
            isDragging = false
        } else {
            scene.show(1, app: "Editor", on: route.to)
        }
        await scene.check()
        #expect(scene.access.redirected.isEmpty)
    }

    @Test("A window moved from a display without Auto Tiling stays where it is dropped")
    func fromUntiledDisplay() async {
        let scene = Scene([(1, "Editor", "third"), (2, "Browser", "left"), (3, "Editor", "right")])
        defer { scene.service.stop() }
        await scene.check()
        scene.show(1, app: "Editor", on: "left")
        await scene.check()
        #expect(scene.access.redirected.isEmpty)
    }

    @Test("A new window stays next to its app when the app is on both displays")
    func appOnBothDisplays() async {
        let scene = Scene([(1, "Editor", "left"), (2, "Editor", "right")])
        defer { scene.service.stop() }
        await scene.check()
        scene.show(3, app: "Editor", on: "left")
        await scene.check()
        #expect(scene.access.redirected.isEmpty)
    }

    @Test("Switching to another tab of a window keeps it on its display")
    func windowTab() async {
        let scene = Scene([(1, "Editor", "left"), (2, "Editor", "right")])
        defer { scene.service.stop() }
        await scene.check()
        // Each tab is a window, and only the selected one is on screen.
        scene.hide(1)
        scene.show(3, app: "Editor", on: "left")
        await scene.check()
        #expect(scene.access.redirected.isEmpty)
    }

    @Test("A window restored from the Dock returns to its display")
    func restoredWindow() async {
        let scene = Scene([(1, "Editor", "left"), (2, "Browser", "left"), (3, "Editor", "right")])
        defer { scene.service.stop() }
        await scene.check()
        scene.hide(1)
        await scene.check()
        scene.service.windowMinimized(1)
        scene.show(1, app: "Editor", on: "left")
        await scene.check()
        #expect(scene.access.redirected.isEmpty)
    }
}
