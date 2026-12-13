import AppKit
import Testing
@testable import Rapto

@MainActor
struct FocusSizeRecoveryTests {
    private let display = CGRect(x: 3840, y: 118, width: 3440, height: 1440)
    private let focus = CGRect(x: 4939, y: 118, width: 1497, height: 1440)

    @Test(arguments: [
        CGRect(x: 4411, y: 182, width: 2300, height: 1440),
        CGRect(x: 3844, y: 122, width: 3432, height: 1432),
        CGRect(x: 3844, y: 122, width: 1200, height: 1432)
    ])
    func restoreAndFillDisplay(target: CGRect) {
        let service = AccessibilityService(configureSystemTimeout: false, allowsWindowControl: false)
        var frame = focus
        var attempts = 0
        func write(_ bounds: CGRect? = nil) {
            attempts += 1
            WindowFrameWriter.apply(from: frame, to: target, retryBounds: bounds,
                                    position: { frame.origin = $0 }, size: { requested in
                // A window at full height can shrink horizontally but AppKit refuses growth
                // until the requested bottom edge clears the display or fits exactly.
                if frame.height == display.height && frame.minY + requested.height > display.maxY - 24
                    && frame.minY + requested.height != display.maxY {
                    frame.size.width = min(frame.width, requested.width)
                } else {
                    frame.size = requested
                }
            })
        }
        write()
        let success = service.verifyFrameAfterWrite(target, windowID: 22, writesSucceeded: true, initial: focus,
                                                    displayBounds: { display }, measure: { frame }, retry: { write($0) })
        #expect(success)
        #expect(frame == target)
        #expect(attempts == 2)
    }

    @Test
    func refusedInsetRetriesOnceWithoutLearningTheDisplayHeightAsAMinimum() {
        let service = AccessibilityService(configureSystemTimeout: false, allowsWindowControl: false)
        let target = focus.insetBy(dx: 0, dy: 4)
        let stuck = CGRect(origin: target.origin, size: focus.size)
        var retries: [CGRect?] = []
        let placed = service.verifyFrameAfterWrite(
            target, windowID: 22, writesSucceeded: true, initial: focus,
            displayBounds: { display }, measure: { stuck }, retry: { retries.append($0) }
        )
        #expect(!placed)
        #expect(retries == [display, nil])
        #expect(service.expectedFrame(target, windowID: 22) == target)
    }

    @Test(arguments: [4100, 6680])
    func stableMinimumAndAnExactSizeAfterTheMinimumChanges(x: CGFloat) {
        let service = AccessibilityService(configureSystemTimeout: false, allowsWindowControl: false)
        let target = CGRect(x: x, y: 200, width: 600, height: 500)
        let clamped = CGRect(x: x, y: 200, width: 800, height: 500)
        let placed = service.verifyFrameAfterWrite(
            target, windowID: 22, writesSucceeded: true, initial: clamped.offsetBy(dx: 40, dy: 0),
            displayBounds: { display }, measure: { clamped }, retry: { bounds in #expect(bounds == nil) }
        )
        #expect(placed)
        #expect(service.expectedFrame(target, windowID: 22) == clamped)

        let exact = service.verifyFrameAfterWrite(
            target, windowID: 22, writesSucceeded: true, initial: target.offsetBy(dx: 40, dy: 0),
            displayBounds: { display }, measure: { target }, retry: { _ in Issue.record("Already placed") }
        )
        #expect(exact)
        #expect(service.expectedFrame(target, windowID: 22) == target)
    }

    @Test
    func positionOnlyAndRoundingDoNotTriggerAnExtraResize() {
        let service = AccessibilityService(configureSystemTimeout: false, allowsWindowControl: false)
        let target = focus.offsetBy(dx: 120, dy: 0)
        var actual = focus
        actual.size.width += 0.4
        let placed = service.verifyFrameAfterWrite(
            target, windowID: 22, writesSucceeded: true, initial: focus,
            displayBounds: { Issue.record("No size mismatch"); return nil }, measure: { actual },
            retry: { bounds in
                #expect(bounds == nil)
                WindowFrameWriter.apply(from: actual, to: target, retryBounds: bounds,
                                        position: { actual.origin = $0 }, size: { _ in Issue.record("Unexpected resize") })
            }
        )
        #expect(placed)
    }

    private final class SnapAccess: AccessibilityService {
        var acceptsFrame = false
        override func getAXWindow(
            for window: WindowInfo, overrideFrame: CGRect?, excludeElements: Set<ObjectIdentifier>?
        ) -> AXUIElement? {
            AXUIElementCreateApplication(getpid())
        }
        override func setWindowFrame(
            axWindow: AXUIElement, frame: CGRect, windowTitle: String, windowID: CGWindowID
        ) -> Bool { acceptsFrame }
    }

    @Test
    func onlyASuccessfulSnapSupersedesAPendingFocusRestore() throws {
        let state = AppState(startServices: false)
        let access = SnapAccess(configureSystemTimeout: false, allowsWindowControl: false)
        let screen = state.screenManager.activeScreen()
        let window = WindowInfo(windowID: 22, ownerPID: getpid(), title: "", ownerName: "Test",
                                bundleIdentifier: "com.example.test", frame: focus)
        let focusService = FocusModeService(accessibilityService: access, screenManager: state.screenManager,
                                            windowManager: state.windowManager, observeMouseEvents: false)
        focusService.spaceIDForScreen = { _ in "test" }
        focusService.enumerateWindowsProvider = { [window] }
        focusService.windowExistsChecker = { _ in true }
        focusService.isWindowFullScreenChecker = { _ in false }
        focusService.raiseWindowHandler = { _ in }
        focusService.restoreDelaySeconds = 0
        focusService.setFrameHandler = { _, _ in true }
        focusService.start()
        defer { focusService.stop() }
        #expect(focusService.expand(window, on: screen))
        let focused = try #require(focusService.focusedWindows[window.windowID])
        let original = CGRect(x: 4411, y: 182, width: 2300, height: 1440)
        focusService.setFrameHandler = { _, _ in false }
        focusService.restoreWindow(focused)
        focusService.updateSlotFrame(original, for: window.windowID)
        #expect(focusService.hasPendingReturn(windowID: window.windowID))

        let snap = DragSnapService(accessibilityService: access, screenManager: state.screenManager,
                                   windowManager: state.windowManager, observeMouseEvents: false)
        snap.onDidSnapWindow = { focusService.endFocusForSnap($0) }
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        #expect(!snap.snapWindow(window, toRelativeFrame: full, on: screen))
        #expect(focusService.hasPendingReturn(windowID: window.windowID))
        access.acceptsFrame = true
        #expect(snap.snapWindow(window, toRelativeFrame: full, on: screen))
        #expect(!focusService.hasPendingReturn(windowID: window.windowID))
        let currentID = state.screenManager.identifier(for: screen)
        let saved = snap.serializedSnappedWindows(visibleByScreen: [currentID: display])
        #expect(saved.first?.sizeBefore == original.size)
        focusService.setFrameHandler = { _, _ in
            Issue.record("An earlier Focus Mode restore overwrote the new snap")
            return true
        }
        focusService.returnPendingWindows()
    }
}
