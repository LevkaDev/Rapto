//
//  WorkspaceSessionTests.swift
//  RaptoTests
//
//  Which open windows count as the ones a workspace placed, fallback selection,
//  and session ID retention after close attempts.
//

import Testing
import Foundation
import CoreGraphics
@testable import Rapto

@Suite("Workspace Session")
@MainActor
struct WorkspaceSessionTests {

    private func entry(
        _ id: CGWindowID,
        app: String,
        title: String = "",
        spaceID: UInt64 = 1,
        desktopNumber: Int = 1,
        isOnCurrentDesktop: Bool = true
    ) -> WindowSwitcherEntry {
        WindowSwitcherEntry(
            window: SpaceBarWindowRef(windowID: id, pid: pid_t(id), title: title, ownerName: app),
            appName: app,
            spaceID: spaceID,
            displayID: "display",
            desktopNumber: desktopNumber,
            isFullScreen: false,
            isOnCurrentDesktop: isOnCurrentDesktop,
            displayName: nil
        )
    }

    private func workspace(apps: [String]) -> Workspace {
        let slots = apps.map { name in
            Workspace.Slot(
                frame: CGRect(x: 0, y: 0, width: 0.5, height: 1),
                apps: [Workspace.App(bundleID: nil, name: name)]
            )
        }
        let screen = Workspace.Screen(
            screenID: "display",
            displayUUID: nil,
            displayName: "Display",
            templateID: nil,
            slots: slots
        )
        return Workspace(name: "Work", screens: [screen])
    }

    @Test("A recorded id now used by another app's window is not closed")
    func recordedIDOfAnotherApp() {
        let entries = [entry(10, app: "Safari"), entry(11, app: "Telegram"), entry(12, app: "Notes")]
        let windows = WorkspaceSession.recordedWindows(
            in: entries, recorded: [10, 11, 99], appKeys: ["Safari", "Xcode"], appKey: \.appName
        )
        #expect(windows.map(\.id) == [10])
    }

    @Test("Windows of the workspace's apps that it did not place are not closed")
    func unrecordedWindowOfTheSameApp() {
        let entries = [entry(10, app: "Safari"), entry(20, app: "Safari")]
        let windows = WorkspaceSession.recordedWindows(
            in: entries, recorded: [10], appKeys: ["Safari"], appKey: \.appName
        )
        #expect(windows.map(\.id) == [10])
    }

    @Test("Close Workspace never substitutes another window of the same app when recorded window is minimized or closed")
    func recordedWorkspaceNeverFallsBackToUnrelatedSameAppWindow() {
        let ws = workspace(apps: ["Safari"])
        // Recorded Safari #11 is minimized/closed; unrelated Safari #22 is visible
        let visible = [entry(22, app: "Safari", title: "Personal Tab")]

        let selection = WorkspaceSession.closeSelection(
            for: ws,
            in: visible,
            recorded: [11],
            appKey: \.appName
        )
        #expect(selection.entries.isEmpty)
        #expect(!selection.requiresWindowSelection)

        // After closing the last recorded window (empty recorded Set, not nil), still never falls back
        let afterClosingAll = WorkspaceSession.closeSelection(
            for: ws,
            in: visible,
            recorded: [],
            appKey: \.appName
        )
        #expect(afterClosingAll.entries.isEmpty)
        #expect(!afterClosingAll.requiresWindowSelection)
    }

    @Test("Legacy workspace without recorded IDs requires explicit window choice and leaves ambiguous apps unchecked")
    func unrecordedWorkspaceRequiresSelectionAndFlagsAmbiguity() {
        let ws = workspace(apps: ["Safari", "Notes"])
        let visible = [
            entry(10, app: "Safari", title: "Work Docs", spaceID: 1, desktopNumber: 1, isOnCurrentDesktop: true),
            entry(11, app: "Safari", title: "Personal News", spaceID: 1, desktopNumber: 1, isOnCurrentDesktop: true),
            entry(12, app: "Notes", title: "Meeting", spaceID: 1, desktopNumber: 1, isOnCurrentDesktop: true),
            entry(20, app: "Safari", title: "Other Desktop", spaceID: 2, desktopNumber: 2, isOnCurrentDesktop: false)
        ]

        let selection = WorkspaceSession.closeSelection(
            for: ws,
            in: visible,
            recorded: nil,
            appKey: \.appName
        )
        #expect(selection.requiresWindowSelection)
        #expect(selection.entries.map(\.id) == [10, 11, 12])

        // Notes (1 of 1) is unambiguous -> pre-checked; Safari (2 visible vs 1 wanted) -> unchecked so user picks
        let checked = WorkspaceSession.defaultCheckedWindowIDs(
            for: ws,
            candidates: selection.entries,
            appKey: \.appName
        )
        #expect(checked == [12])
    }

    @Test("Failed closes and windows kept open by a save dialog remain recorded")
    func remainingAfterCloseKeepsUnclosedWindows() {
        // 10 closed, 11 stayed open (e.g. Cancel on Save dialog), 12 failed closeWindow()
        let remaining = WorkspaceSession.remainingAfterClose(
            recorded: [10, 11, 12],
            attempted: [10, 11],
            stillOpen: [11]
        )
        #expect(remaining == [11, 12])

        // Closing the final remaining windows leaves an empty Set (still recorded, not nil)
        let afterAllClosed = WorkspaceSession.remainingAfterClose(
            recorded: [11, 12],
            attempted: [11, 12],
            stillOpen: []
        )
        #expect(afterAllClosed.isEmpty)
    }

    @Test("Workspace session persistence distinguishes empty recorded sets from absent entries")
    func sessionPersistencePreservesEmptyRecordedSet() {
        let store = TestDefaults(prefix: "rapto.workspace.session")
        defer { store.remove() }

        let closedWS = UUID()
        let activeWS = UUID()
        let unrecordedWS = UUID()

        WorkspaceSession.save([closedWS: [], activeWS: [42]], to: store.defaults, currentBootTime: 12345)

        let loaded = WorkspaceSession.load(from: store.defaults, currentBootTime: 12345)
        #expect(loaded[closedWS] == Set())
        #expect(loaded[activeWS] == [42])
        #expect(loaded[unrecordedWS] == nil)

        // Different boot time drops session IDs cleanly
        let afterReboot = WorkspaceSession.load(from: store.defaults, currentBootTime: 99999)
        #expect(afterReboot.isEmpty)
    }

    @Test("Window display labels include distinct titles and off-desktop locations")
    func windowDisplayLabels() {
        let sameDesktop = entry(1, app: "Safari", title: "GitHub", isOnCurrentDesktop: true)
        #expect(WorkspaceSession.windowDisplayLabel(for: sameDesktop) == "Safari — GitHub")

        let otherDesktop = entry(2, app: "Notes", title: "Notes", spaceID: 2, desktopNumber: 3, isOnCurrentDesktop: false)
        #expect(WorkspaceSession.windowDisplayLabel(for: otherDesktop, resolvedTitle: "Plan") == "Notes — Plan (Desktop 3)")
        #expect(WorkspaceSession.windowDisplayLabel(for: otherDesktop) == "Notes (Desktop 3)")
    }
}
