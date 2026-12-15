import AppKit
import Testing
@testable import Rapto

@MainActor
struct SpaceBarAccessTests {
    @Test
    func fullAccessCanVerifyADragWhenEventPreflightDisagrees() {
        let access = DesktopDragAccess(scope: .full, targetAllowed: true)
        #expect(access.denialReason == nil)
        #expect(!access.canCarry(observedMovement: false, eventPreflight: false))
        #expect(access.canCarry(observedMovement: true, eventPreflight: false))
        #expect(access.canCarry(observedMovement: false, eventPreflight: true))
        #expect(access.canCarry(observedMovement: true, eventPreflight: true))
    }

    @Test
    func desktopDragRequiresCurrentAccessToBothTheAppAndDesktopSwitching() {
        for preflight in [true, false] {
            for scope in [WindowAccessScope.denied, .limited, .full] {
                for target in [false, true] where scope != .full || !target {
                    let access = DesktopDragAccess(scope: scope, targetAllowed: target)
                    #expect(access.denialReason != nil)
                    #expect(!access.canCarry(observedMovement: true, eventPreflight: preflight))
                    #expect(!access.canCarry(observedMovement: false, eventPreflight: preflight))
                }
            }
        }
    }

    @Test
    func moveChecksTheRequestedAppBeforeStartingEitherMoveMethod() {
        let bar = SpaceBarController()
        let window = SpaceBarWindowRef(windowID: 601, pid: 960, title: "", ownerName: "Example")
        let glyph = SpaceBarGlyph(pid: window.pid, appName: window.ownerName, icon: NSImage(), windows: [window])
        bar.snapshotProvider = {
            [SpaceBarDisplay(id: "Display", spaces: [
                SpaceBarSpace(id: 101, key: "one", number: 1, isCurrent: true, isFullScreen: false, glyphs: [glyph]),
                SpaceBarSpace(id: 102, key: "two", number: 2, isCurrent: false, isFullScreen: false, glyphs: [])
            ])]
        }
        bar.accessibilityTrustedProvider = { true }
        bar.frontmostPIDProvider = { 999 }
        bar.liveWindowResolver = { window, _, _, _ in window }
        bar.isOnAllDesktopsProvider = { _ in false }
        var checked: [pid_t] = []
        bar.windowAccessErrorProvider = { pid in
            checked.append(pid)
            return "Access required"
        }
        bar.directMoveInitiator = { _, _ in
            Issue.record("Unexpected direct move")
            return false
        }
        bar.moveInitiator = { _, _, _, _, _ in Issue.record("Unexpected drag") }
        bar.switchInitiator = { _, _ in Issue.record("Unexpected desktop switch") }

        let result = bar.moveWindow(matchingApp: nil, windowID: window.windowID, to: .next, followOverride: true)
        #expect(result == .failure(RaptoCommandError("Access required", exitCode: 1)))
        #expect(checked == [window.pid])
    }

    @Test
    func focusAsksOnlyForTheSelectedAppAndChecksAgainOnTheNextCommand() {
        let bar = SpaceBarController()
        let window = SpaceBarWindowRef(windowID: 601, pid: 960, title: "", ownerName: "Example")
        bar.accessibilityTrustedProvider = { true }
        var checked: [pid_t] = []
        var focused: [CGWindowID] = []
        bar.windowAccessErrorProvider = { pid in
            checked.append(pid)
            return checked.count == 1 ? "Access required" : nil
        }
        bar.focusInitiator = { target, _, _ in focused.append(target.windowID) }

        let first = bar.focusWindowResult(window, on: 101, displayID: "Display", isOnCurrentDesktop: true)
        guard case .failure(let error) = first else {
            Issue.record("Focus reported success without permission")
            return
        }
        #expect(error.message == "Access required")
        #expect(focused.isEmpty)
        #expect(checked == [window.pid])
        let second = bar.focusWindowResult(window, on: 101, displayID: "Display", isOnCurrentDesktop: true)
        guard case .success = second else {
            Issue.record("The second command did not use the new permission")
            return
        }
        #expect(focused == [window.windowID])
        #expect(checked == [window.pid, window.pid])
    }
}
