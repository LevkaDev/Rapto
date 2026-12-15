import CoreGraphics
import Foundation
import Testing
@testable import Rapto

@Suite("Manual group closure")
@MainActor
struct ManualGroupClosureTests {
    private func window(_ id: CGWindowID, title: String? = nil, frame: CGRect = .zero) -> WindowInfo {
        WindowInfo(windowID: id, ownerPID: 410, title: title ?? "Document \(id)",
                   ownerName: "Editor", bundleIdentifier: "example.editor", frame: frame)
    }

    private func withGroup(_ test: (AppState, String, String) throws -> Void) rethrows {
        let suite = "app.rapto.tests.manual-close.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppState(startServices: false)
        let display = app.screenForAction()
        let screen = app.screenManager.identifier(for: display)
        let displayID = app.screenManager.displayIdentifier(for: display)
        let space = "space-1"
        let info = DisplaySpaceInfo(displayID: displayID, spaceIDs: [space], currentSpaceID: space, currentSpaceIndex: 0)
        let snapshot = SpaceSnapshot(displayOrder: [displayID], displaySpaces: [displayID: info])
        app.spaceManager.snapshotProvider = { snapshot }
        _ = app.spaceManager.applySnapshot(snapshot, notify: false)
        let manager: WindowLayoutManager = app.layoutManager
        manager.storageDefaults = defaults
        manager.setActiveScreen(screen)
        app.setConfiguration(ScreenConfiguration(mode: .manualAssignment, templateID: PredefinedTemplates.halvesVertical.id),
                             forSpaceID: space, screenID: screen)
        manager.existingWindowIDs = { [1, 2, 3, 4] }
        manager.setLayout(template: PredefinedTemplates.halvesVertical, windows: [window(1), window(2)],
                          forScreenID: screen, spaceID: space)
        manager.addWindowToSlot(window(3), slotIndex: 1, forScreenID: screen)
        manager.addWindowToSlot(window(4), slotIndex: 1, forScreenID: screen)
        manager.saveLayoutInfo(forSpaceID: space, screenID: screen)
        app.lastKnownWindowIDs = [1, 2, 3, 4]
        app.windowIDsAtLayoutApply = [1, 2, 3, 4]
        app.activeWindowsProvider = { [window(1), window(3)] }
        manager.existingWindowIDs = { [1, 3, 4] }
        try test(app, screen, space)
    }

    @Test("Immediate slot focus skips the closed front window and keeps hidden group members")
    func focusBeforeNotification() {
        withGroup { app, screen, space in
            var raised: [CGWindowID] = []
            app.actionRaiseWindowHandler = { window, _ in
                raised.append(window.windowID)
                return window.windowID == 3
            }
            #expect(app.focusWindowInSlot(1).isPerformed)
            #expect(raised == [3])
            #expect(app.layoutManager.state.slots[0].windows.map(\.windowID) == [1])
            #expect(app.layoutManager.state.slots[1].windows.map(\.windowID) == [3, 4])
            let saved = app.layoutManager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen)
            #expect(saved?.slots[1].groupWindowIDs == [3, 4])
        }
    }

    @Test("A group check catches missing close notifications after the visible list has refreshed")
    func groupCheckAfterVisibilityChange() {
        withGroup { app, screen, space in
            app.lastKnownWindowIDs = [1, 3]
            app.layoutManager.existingWindowIDs = { [1, 3] }
            app.checkForNewWindows(currentWindowsOverride: [window(1), window(3)])
            #expect(app.layoutManager.state.slots[1].windows.map(\.windowID) == [3])
            #expect(app.windowIDsAtLayoutApply == [1, 3])
            let saved = app.layoutManager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen)
            #expect(saved?.slots[1].groupWindowIDs == [3])
        }
    }

    @Test("The last survivor stays in its own slot without waiting for another window to open")
    func closeInPair() {
        withGroup { app, screen, space in
            _ = app.layoutManager.removeWindow(4, forScreenID: screen)
            app.checkGroupsForClosedWindows()
            app.checkGroupsForClosedWindows()
            #expect(app.layoutManager.state.slots[1].windows.map(\.windowID) == [3])
            #expect(!app.layoutManager.state.slots[1].hasGroup)
            #expect(app.lastKnownWindowIDs == [1, 3, 4])
            let saved = app.layoutManager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen)
            #expect(saved?.slots[1].groupWindowIDs == [3])
        }
    }

    @Test("An empty snapshot or a minimized or hidden window does not prove closure")
    func missingOrHidden() {
        withGroup { app, _, _ in
            for ids: Set<CGWindowID> in [[], [1, 2, 3, 4]] {
                app.layoutManager.existingWindowIDs = { ids }
                app.checkGroupsForClosedWindows()
                #expect(app.layoutManager.state.slots[1].windows.map(\.windowID) == [2, 3, 4])
            }
        }
    }

    @Test("Pending resume and Auto Tiling leave the group alone")
    func inactiveManualLayout() {
        withGroup { app, screen, space in
            app.pendingResumeScreenIDs = [screen]
            app.removeClosedManualGroupMembers()
            app.pendingResumeScreenIDs = []
            app.setConfiguration(ScreenConfiguration(mode: .autoTiling), forSpaceID: space, screenID: screen)
            app.removeClosedManualGroupMembers()
            #expect(app.layoutManager.state.slots[1].windows.map(\.windowID) == [2, 3, 4])
        }
    }

    @Test("A new window ID after full screen can still inherit the previous group position")
    func renewalPending() throws {
        try withGroup { app, screenID, _ in
            let screen = app.screenForAction()
            let replacement = window(22, title: "Document 2", frame: app.screenManager.visibleCGFrame(for: screen))
            let ids = try #require(app.windowIDsForCloseSync([window(1), window(3), window(4), replacement]))
            app.syncManualScreenSlots(forScreenID: screenID, visibleWindowIDs: ids)
            #expect(!app.lastKnownWindowIDs.contains(22))
            #expect(app.layoutManager.state.slots[1].windows.map(\.windowID) == [2, 3, 4])
        }
    }

    @Test("A delayed close removes a stale member even if a known window has the same title")
    func delayedDestruction() {
        withGroup { app, screen, space in
            let frame = app.screenManager.visibleCGFrame(for: app.screenForAction())
            let other = window(22, title: "Document 2", frame: frame)
            app.lastKnownWindowIDs = [1, 3, 22]
            app.layoutManager.existingWindowIDs = { [1, 3, 4, 22] }
            #expect(app.windowIDsForCloseSync([window(1), window(3), other]) == nil)
            #expect(app.layoutManager.state.slots[1].windows.map(\.windowID) == [3, 4])
            let saved = app.layoutManager.loadSavedLayoutInfo(forSpaceID: space, screenID: screen)
            #expect(saved?.slots[1].groupWindowIDs == [3, 4])
        }
    }
}
