//
//  ManualOverlayGroupingTests.swift
//  RaptoTests
//
//  Regression tests for PR 9 (#14):
//  - Unified per-zone selection for primary and auto-grouped windows in the Manual overlay
//  - Protecting grouped windows from Minimize Others and positioning all zone windows
//  - Badge index lookup and click-to-unselect for grouped windows (no duplicates)
//  - Preserving group-to-zone mapping when unselecting earlier zones or primaries
//  - Clearing pendingGroups when switching templates mid-selection
//

import CoreGraphics
import Foundation
import Testing
@testable import Rapto

@Suite("Manual Overlay Grouping")
@MainActor
struct ManualOverlayGroupingTests {

    private func window(_ id: CGWindowID, pid: pid_t, app: String, title: String) -> WindowInfo {
        WindowInfo(
            windowID: id,
            ownerPID: pid,
            title: title,
            ownerName: app,
            bundleIdentifier: "com.test.\(app.lowercased())",
            frame: CGRect(x: 100, y: 100, width: 600, height: 400)
        )
    }

    @Test("Selecting A1, A2 (same app) and B builds a unified plan that positions all three and protects A2 from Minimize Others")
    func groupedSelectionPositionsAllAndProtectsFromMinimizeOthers() {
        let template = PredefinedTemplates.halvesVertical // 2 zones
        let a1 = window(1, pid: 10, app: "Safari", title: "Tab 1")
        let a2 = window(2, pid: 10, app: "Safari", title: "Tab 2")
        let b = window(3, pid: 20, app: "Notes", title: "Notes")
        let unselected = window(4, pid: 30, app: "Mail", title: "Inbox")

        var selection = OverlayZoneSelection()
        #expect(selection.toggle(a1, zoneCount: template.zones.count, autoGroupSameApp: true) == .assigned(zoneIndex: 0, filledZoneCount: 1, isComplete: false))
        #expect(selection.toggle(a2, zoneCount: template.zones.count, autoGroupSameApp: true) == .grouped(zoneIndex: 0, groupSize: 2))
        #expect(selection.zoneIndex(for: a1.windowID) == 0)
        #expect(selection.zoneIndex(for: a2.windowID) == 0)
        #expect(selection.toggle(b, zoneCount: template.zones.count, autoGroupSameApp: true) == .assigned(zoneIndex: 1, filledZoneCount: 2, isComplete: true))
        #expect(selection.zoneIndex(for: b.windowID) == 1)

        // With Minimize Others ON: A1, A2, and B are all positioned and kept; ONLY unselected is minimized.
        let planWithMinimize = OverlayApplyPlan.build(
            selection: selection,
            template: template,
            screenWindows: [a1, a2, b, unselected],
            minimizeOthers: true
        )
        #expect(planWithMinimize.slots.count == 2)
        #expect(planWithMinimize.slots[0].windows.map(\.windowID) == [1, 2])
        #expect(planWithMinimize.slots[1].windows.map(\.windowID) == [3])
        #expect(planWithMinimize.primaryWindows.map(\.windowID) == [1, 3])
        #expect(planWithMinimize.allWindowIDs == [1, 2, 3])
        #expect(planWithMinimize.windowsToMinimize.map(\.windowID) == [4])

        // With Minimize Others OFF: nothing minimized, and A2 is still included in slot 0 for positioning.
        let planWithoutMinimize = OverlayApplyPlan.build(
            selection: selection,
            template: template,
            screenWindows: [a1, a2, b, unselected],
            minimizeOthers: false
        )
        #expect(planWithoutMinimize.slots[0].windows.map(\.windowID) == [1, 2])
        #expect(planWithoutMinimize.windowsToMinimize.isEmpty)
    }

    @Test("Clicking a grouped window unselects it without duplicating, and unselecting a primary promotes its sibling")
    func clickingGroupedOrPrimaryWindowUnselectsCleanly() {
        let a1 = window(1, pid: 10, app: "Safari", title: "Window 1")
        let a2 = window(2, pid: 10, app: "Safari", title: "Window 2")

        var selection = OverlayZoneSelection()
        selection.toggle(a1, zoneCount: 3, autoGroupSameApp: true)
        selection.toggle(a2, zoneCount: 3, autoGroupSameApp: true)
        #expect(selection.zoneWindows == [[a1, a2]])

        // Second click on grouped A2 removes A2 (never adds a duplicate)
        #expect(selection.toggle(a2, zoneCount: 3, autoGroupSameApp: true) == .unselected(zoneIndex: 0))
        #expect(selection.zoneWindows == [[a1]])
        #expect(selection.zoneIndex(for: a2.windowID) == nil)
        #expect(selection.zoneIndex(for: a1.windowID) == 0)

        // Re-add A2, then unselect primary A1 -> A2 becomes the remaining window of zone 0
        selection.toggle(a2, zoneCount: 3, autoGroupSameApp: true)
        #expect(selection.toggle(a1, zoneCount: 3, autoGroupSameApp: true) == .unselected(zoneIndex: 0))
        #expect(selection.zoneWindows == [[a2]])
        #expect(selection.zoneIndex(for: a1.windowID) == nil)
        #expect(selection.zoneIndex(for: a2.windowID) == 0)

        // Unselect A2 -> zone 0 is removed completely
        #expect(selection.toggle(a2, zoneCount: 3, autoGroupSameApp: true) == .unselected(zoneIndex: 0))
        #expect(selection.zoneWindows.isEmpty)
    }

    @Test("Unselecting a zone before a grouped zone shifts the entire group together to the earlier zone ID")
    func unselectingEarlierZoneRebindsPendingGroupToShiftedZoneID() {
        let template = PredefinedTemplates.quarters // 4 zones
        let sortedZones = template.zones.sorted { $0.fillOrder < $1.fillOrder }
        let b = window(10, pid: 20, app: "Notes", title: "Notes")
        let a1 = window(11, pid: 10, app: "Safari", title: "S1")
        let a2 = window(12, pid: 10, app: "Safari", title: "S2")

        var selection = OverlayZoneSelection()
        selection.toggle(b, zoneCount: template.zones.count, autoGroupSameApp: true)
        selection.toggle(a1, zoneCount: template.zones.count, autoGroupSameApp: true)
        selection.toggle(a2, zoneCount: template.zones.count, autoGroupSameApp: true)
        #expect(selection.pendingGroupsByZoneID(for: template)[sortedZones[1].id]?.map(\.windowID) == [11, 12])

        // Unselect B from zone 0 -> [A1, A2] shift together to zone 0
        selection.toggle(b, zoneCount: template.zones.count, autoGroupSameApp: true)
        #expect(selection.zoneIndex(for: a1.windowID) == 0)
        #expect(selection.zoneIndex(for: a2.windowID) == 0)
        let groupsAfterShift = selection.pendingGroupsByZoneID(for: template)
        #expect(groupsAfterShift[sortedZones[1].id] == nil)
        #expect(groupsAfterShift[sortedZones[0].id]?.map(\.windowID) == [11, 12])
    }

    @Test("AppState.assignWindow syncs unified overlay selection and selectTemplate clears pendingGroups")
    func appStateOverlaySelectionAndTemplateSwitchClearPendingGroups() {
        let appState = AppState(startServices: false)
        appState.isGroupingEnabled = true
        appState.autoGroupSameApp = true

        let quarters = PredefinedTemplates.quarters
        let sortedZones = quarters.zones.sorted { $0.fillOrder < $1.fillOrder }
        let a1 = window(101, pid: 50, app: "Safari", title: "S1")
        let a2 = window(102, pid: 50, app: "Safari", title: "S2")
        let b = window(103, pid: 60, app: "Notes", title: "Notes")

        appState.selectTemplate(quarters)
        appState.assignWindow(a1)
        appState.assignWindow(a2)
        appState.assignWindow(b)

        #expect(appState.overlaySelection.zoneWindows == [[a1, a2], [b]])
        #expect(appState.assignedWindows.map(\.windowID) == [101, 103])
        #expect(appState.currentZoneIndex == 2)
        #expect(appState.pendingGroups[sortedZones[0].id]?.map(\.windowID) == [101, 102])

        // Clicking grouped A2 toggles it off cleanly
        appState.assignWindow(a2)
        #expect(appState.overlaySelection.zoneWindows == [[a1], [b]])
        #expect(appState.pendingGroups.isEmpty)

        // Re-group A2, then switch template -> pendingGroups and overlaySelection are cleared
        appState.assignWindow(a2)
        #expect(!appState.pendingGroups.isEmpty)
        appState.selectTemplate(PredefinedTemplates.halvesVertical)
        #expect(appState.overlaySelection.zoneWindows.isEmpty)
        #expect(appState.assignedWindows.isEmpty)
        #expect(appState.pendingGroups.isEmpty)
        #expect(appState.currentZoneIndex == 0)
    }
}
