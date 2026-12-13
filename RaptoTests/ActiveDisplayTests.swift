import AppKit
import Testing
@testable import Rapto

@MainActor
struct ActiveDisplayTests {
    private final class Screens: ScreenManager {
        var visibleArea = CGRect.zero
        var requestedWindow: CGWindowID?

        override func screen(for window: WindowInfo) -> NSScreen {
            requestedWindow = window.windowID
            return activeScreen()
        }

        override func visibleCGFrame(for screen: NSScreen) -> CGRect { visibleArea }
    }

    private final class PositionRecorder: AccessibilityService {
        var positions: [CGPoint] = []
        override func setWindowPosition(_ window: WindowInfo, position: CGPoint,
                                        file: String, line: Int, function: String) -> Bool {
            positions.append(position)
            return true
        }
    }

    private func window(_ id: CGWindowID, _ frame: CGRect) -> WindowInfo {
        WindowInfo(windowID: id, ownerPID: 91_001, title: "", ownerName: "Example",
                   bundleIdentifier: "com.example.display", frame: frame)
    }

    @Test(arguments: [
        CGRect(x: 3840, y: 118, width: 3440, height: 1440),
        CGRect(x: -2560, y: -490, width: 2560, height: 1400)
    ])
    func floatCentersOnWindowDisplayAndKeepsReturnSlot(area: CGRect) {
        let screens = Screens(startMonitoring: false)
        screens.visibleArea = area
        let ax = PositionRecorder(configureSystemTimeout: false, allowsWindowControl: false)
        let service = FloatingWindowService(
            accessibilityService: ax, windowManager: WindowManager(), screenManager: screens,
            observeAppActivation: false, observeMouseEvents: false
        )
        service.raiseWindowHandler = { _, _ in true }
        var returned: FloatingWindowOrigin?
        service.onRestoreWindow = { _, origin in returned = origin; return true }
        let source = window(12, CGRect(x: area.minX + 80, y: area.minY + 40, width: 1840, height: 1000))
        service.float(window: source, slotIndex: 2, wasGrouped: true, screenID: "previous", spaceID: "A")
        #expect(screens.requestedWindow == source.windowID)
        #expect(ax.positions == [CGPoint(x: area.midX - 920, y: area.midY - 500)])
        service.unfloat(window: source)
        #expect(returned?.frame == source.frame)
        #expect(returned?.slotIndex == 2)
        #expect(returned?.screenID == "previous")
        #expect(returned?.spaceID == "A")
        #expect(returned?.wasGrouped == true)
    }

    @Test
    func commandsUseTheFocusedWindowEvenWhenItsAppHasAnotherWindowInFront() throws {
        let app = AppState(startServices: false)
        let primary = app.screenManager.activeScreen()
        guard !NSScreen.screensHaveSeparateSpaces,
              let secondary = NSScreen.screens.first(where: { $0 != primary }) else { return }
        let front = window(11, app.screenManager.visibleCGFrame(for: primary))
        let focused = window(12, app.screenManager.visibleCGFrame(for: secondary))
        app.activeWindowsProvider = { [front, focused] }
        app.frontmostAppPIDProvider = { focused.ownerPID }
        app.spaceBarController.frontmostPIDProvider = { focused.ownerPID }
        var focusID = focused.windowID
        app.spaceBarController.focusedWindowIDProvider = { _ in focusID }
        app.spaceBarController.snapshotProvider = { [] }
        let id = app.screenManager.identifier(for: secondary)
        let key = ConfigurationKey.make(spaceID: app.spaceID(for: secondary), screenID: id)
        app.screenConfigurations[key] = ScreenConfiguration(mode: .manualAssignment, templateID: PredefinedTemplates.halvesVertical.id)

        func response(_ command: RaptoCommand) throws -> [String: Any] {
            let result = RaptoCommandExecutor.execute(command, appState: app)
            return try #require(JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any])
        }
        let status = try response(.status(json: true))
        let slots = try response(.listSlots(json: true))
        let layouts = try response(.listLayouts(json: true))
        #expect(status["activeDisplay"] as? String == secondary.localizedName)
        #expect(slots["display"] as? String == secondary.localizedName)
        #expect(layouts["display"] as? String == secondary.localizedName)
        #expect(layouts["currentLayoutID"] as? String == PredefinedTemplates.halvesVertical.id.uuidString)
        #expect(app.screenForAction() == secondary)
        #expect(app.resolveFocusedWindowForAction(in: [front, focused])?.windowID == focused.windowID)
        #expect(app.toggleOverlay().isPerformed)
        focusID = front.windowID
        #expect(app.screenForAction() == primary)
        #expect(app.overlayScreen == secondary)
        app.loadOverlayWindows()
        #expect(app.windows.map(\.windowID) == [focused.windowID])
        #expect(app.windowsOnOtherDisplays.map(\.windowID) == [front.windowID])
        app.dismissOverlay()
        #expect(app.overlayScreenID == nil)
        #expect(app.toggleOverlay(on: secondary).isPerformed)
        #expect(app.overlayScreen == secondary)
        app.dismissOverlay()
    }

    @Test
    func windowIDWinsAndPositionDisambiguatesWhenIDIsUnavailable() {
        let app = AppState(startServices: false)
        let first = window(11, CGRect(x: 80, y: 120, width: 900, height: 600))
        let second = window(12, first.frame.offsetBy(dx: 3840, dy: 118))
        app.frontmostAppPIDProvider = { first.ownerPID }
        app.spaceBarController.frontmostPIDProvider = { first.ownerPID }
        app.spaceBarController.focusedWindowIDProvider = { _ in nil }
        app.focusedWindowPositionProvider = { _ in second.frame.origin }
        #expect(app.resolveFocusedWindowForAction(in: [first, second])?.windowID == second.windowID)
        app.spaceBarController.focusedWindowIDProvider = { _ in first.windowID }
        #expect(app.resolveFocusedWindowForAction(in: [first, second])?.windowID == first.windowID)
    }

    @Test
    func centeredWindowWinsOverPointerAndMissingWindowFallsBackToPointer() {
        let displays = [CGRect(x: 0, y: 0, width: 3840, height: 1620),
                        CGRect(x: 3840, y: 62, width: 3440, height: 1440)]
        let span = CGRect(x: 3740, y: 160, width: 960, height: 720)
        let left = CGPoint(x: 10, y: 10)
        let right = CGPoint(x: 4100, y: 400)
        #expect(ScreenManager.actionDisplayIndex(frames: displays, focusedFrame: span, pointer: left) == 1)
        #expect(ScreenManager.actionDisplayIndex(frames: displays, focusedFrame: displays[0], pointer: right) == 0)
        #expect(ScreenManager.actionDisplayIndex(frames: displays, focusedFrame: nil, pointer: right) == 1)
        #expect(ScreenManager.actionDisplayIndex(frames: displays, focusedFrame: .zero, pointer: right) == 1)
        let stale = span.offsetBy(dx: 8000, dy: 0)
        #expect(ScreenManager.actionDisplayIndex(frames: displays, focusedFrame: stale, pointer: left) == 0)
        #expect(ScreenManager.actionDisplayIndex(frames: displays, focusedFrame: nil, pointer: CGPoint(x: -20, y: 0)) == nil)
    }

    @Test
    func overlayDoesNotApplyToAnotherDisplayAfterDisconnect() {
        let app = AppState(startServices: false)
        let screen = app.screenManager.activeScreen()
        let key = ConfigurationKey.make(spaceID: app.spaceID(for: screen), screenID: app.screenManager.identifier(for: screen))
        app.screenConfigurations[key] = ScreenConfiguration(mode: .manualAssignment)
        #expect(app.toggleOverlay(on: screen).isPerformed)
        #expect(app.overlayScreen == screen)
        app.selectTemplate(PredefinedTemplates.halvesVertical)
        app.overlayScreenID = "disconnected"
        #expect(app.overlayScreen == nil)
        app.applyLayout()
        #expect(!app.isOverlayVisible)
        #expect(app.selectedTemplate == nil)
        #expect(app.overlayScreenID == nil)
    }
}
