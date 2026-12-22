//
//  GroupCyclingAndCLIResultsTests.swift
//  RaptoTests
//
//  Regression tests for audit items #18 (bidirectional group cycling across 3+ windows,
//  same-app z-order raising, Drag to Snap cycling) and #19 (honest CLI/URL execution results).
//

import Testing
import Foundation
import CoreGraphics
import AppKit
@testable import Rapto

@Suite("Group Cycling & CLI Results")
@MainActor
struct GroupCyclingAndCLIResultsTests {

    private func makeWindow(
        id: CGWindowID,
        pid: pid_t = 500,
        title: String? = nil,
        owner: String = "Safari",
        bundleID: String = "com.apple.Safari",
        frame: CGRect = CGRect(x: 100, y: 100, width: 700, height: 600)
    ) -> WindowInfo {
        WindowInfo(
            windowID: id,
            ownerPID: pid,
            title: title ?? "Window \(id)",
            ownerName: owner,
            bundleIdentifier: bundleID,
            frame: frame
        )
    }

    private func activeScreenFrame(for appState: AppState) -> (screen: NSScreen, screenID: String, spaceID: String, cgVisibleFrame: CGRect) {
        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let spaceID = appState.spaceID(for: screen)
        let visible = appState.screenManager.visibleFrame(for: screen)
        let cgVisible = appState.screenManager.convertToCGCoordinates(frame: visible, for: screen)
        return (screen, screenID, spaceID, cgVisible)
    }

    private func makeSpaceBarSnapshot(
        displayID: String,
        window: SpaceBarWindowRef,
        bundleID: String = "com.apple.Notes",
        currentDesktopNumber: Int = 1,
        desktopCount: Int = 2,
        stickyAcrossDesktops: Bool = false
    ) -> [SpaceBarDisplay] {
        let glyph = SpaceBarGlyph(
            pid: window.pid,
            bundleIdentifier: bundleID,
            appName: window.ownerName,
            icon: NSImage(),
            windows: [window]
        )
        let spaces: [SpaceBarSpace] = (1...desktopCount).map { number in
            let isCurrent = number == currentDesktopNumber
            let glyphs = (isCurrent || stickyAcrossDesktops) ? [glyph] : []
            return SpaceBarSpace(
                id: UInt64(100 + number),
                key: "space-\(number)",
                number: number,
                isCurrent: isCurrent,
                isFullScreen: false,
                glyphs: glyphs
            )
        }
        return [SpaceBarDisplay(id: displayID, spaces: spaces)]
    }

    // MARK: - #18: WindowLayoutManager group rotation

    @Test("Cycling 3+ windows forward visits every window and backward reverses it")
    func layoutManagerCyclesThreeWindowsBidirectionally() {
        let screenManager = ScreenManager()
        let layoutManager = WindowLayoutManager(screenManager: screenManager)
        let screenID = "display-test-cycle"
        let template = PredefinedTemplates.halvesVertical

        let w1 = makeWindow(id: 101, pid: 500, title: "One")
        let w2 = makeWindow(id: 102, pid: 501, title: "Two", owner: "Notes", bundleID: "com.apple.Notes")
        let w3 = makeWindow(id: 103, pid: 502, title: "Three", owner: "Terminal", bundleID: "com.apple.Terminal")

        layoutManager.setLayout(template: template, windows: [w1], forScreenID: screenID, spaceID: "space-1")
        layoutManager.addWindowToSlot(w2, slotIndex: 0, forScreenID: screenID)
        layoutManager.addWindowToSlot(w3, slotIndex: 0, forScreenID: screenID)

        let visible: Set<CGWindowID> = [101, 102, 103]
        #expect(layoutManager.state(forScreenID: screenID).slots[0].windows.map(\.windowID) == [101, 102, 103])

        // Forward must rotate through all 3 windows: 101 -> 102 -> 103 -> 101
        let f1 = layoutManager.cycleWindowsSkippingMinimized(in: 0, direction: .forward, visibleWindowIDs: visible, forScreenID: screenID)
        #expect(f1?.windowID == 102)
        #expect(layoutManager.state(forScreenID: screenID).slots[0].primaryWindow?.windowID == 102)

        let f2 = layoutManager.cycleWindowsSkippingMinimized(in: 0, direction: .forward, visibleWindowIDs: visible, forScreenID: screenID)
        #expect(f2?.windowID == 103)
        #expect(layoutManager.state(forScreenID: screenID).slots[0].primaryWindow?.windowID == 103)

        let f3 = layoutManager.cycleWindowsSkippingMinimized(in: 0, direction: .forward, visibleWindowIDs: visible, forScreenID: screenID)
        #expect(f3?.windowID == 101)
        #expect(layoutManager.state(forScreenID: screenID).slots[0].primaryWindow?.windowID == 101)

        // Opposite pair (forward then backward) returns to original window and order
        layoutManager.cycleWindowsSkippingMinimized(in: 0, direction: .forward, visibleWindowIDs: visible, forScreenID: screenID)
        #expect(layoutManager.state(forScreenID: screenID).slots[0].primaryWindow?.windowID == 102)
        layoutManager.cycleWindowsSkippingMinimized(in: 0, direction: .backward, visibleWindowIDs: visible, forScreenID: screenID)
        #expect(layoutManager.state(forScreenID: screenID).slots[0].windows.map(\.windowID) == [101, 102, 103])

        // Opposite pair (backward then forward) returns to original window and order
        layoutManager.cycleWindowsSkippingMinimized(in: 0, direction: .backward, visibleWindowIDs: visible, forScreenID: screenID)
        #expect(layoutManager.state(forScreenID: screenID).slots[0].primaryWindow?.windowID == 103)
        layoutManager.cycleWindowsSkippingMinimized(in: 0, direction: .forward, visibleWindowIDs: visible, forScreenID: screenID)
        #expect(layoutManager.state(forScreenID: screenID).slots[0].windows.map(\.windowID) == [101, 102, 103])
    }

    @Test("Cycling 3+ visible windows skips minimized windows without losing them and honors explicit anchor")
    func layoutManagerCyclesSkippingMinimizedPreservesOrder() {
        let screenManager = ScreenManager()
        let layoutManager = WindowLayoutManager(screenManager: screenManager)
        let screenID = "display-test-min"

        let w1 = makeWindow(id: 201, pid: 600, title: "A")
        let m1 = makeWindow(id: 202, pid: 601, title: "Minimized")
        let w2 = makeWindow(id: 203, pid: 602, title: "B")
        let w3 = makeWindow(id: 204, pid: 603, title: "C")

        layoutManager.setLayout(template: PredefinedTemplates.halvesVertical, windows: [w1], forScreenID: screenID, spaceID: "space-1")
        layoutManager.addWindowToSlot(m1, slotIndex: 0, forScreenID: screenID)
        layoutManager.addWindowToSlot(w2, slotIndex: 0, forScreenID: screenID)
        layoutManager.addWindowToSlot(w3, slotIndex: 0, forScreenID: screenID)

        let visible: Set<CGWindowID> = [201, 203, 204]

        layoutManager.cycleWindowsSkippingMinimized(in: 0, direction: .forward, visibleWindowIDs: visible, forScreenID: screenID)
        #expect(layoutManager.state(forScreenID: screenID).slots[0].primaryWindow?.windowID == 203)
        #expect(layoutManager.state(forScreenID: screenID).slots[0].contains(windowID: 202))

        layoutManager.cycleWindowsSkippingMinimized(in: 0, direction: .forward, visibleWindowIDs: visible, forScreenID: screenID)
        #expect(layoutManager.state(forScreenID: screenID).slots[0].primaryWindow?.windowID == 204)
        #expect(layoutManager.state(forScreenID: screenID).slots[0].contains(windowID: 202))

        layoutManager.cycleWindowsSkippingMinimized(in: 0, direction: .backward, visibleWindowIDs: visible, forScreenID: screenID)
        #expect(layoutManager.state(forScreenID: screenID).slots[0].primaryWindow?.windowID == 203)

        // When user focused 204 directly while slot primary is still 203, cycling forward advances from 204 -> 201
        let fromExplicit = layoutManager.cycleWindowsSkippingMinimized(
            in: 0,
            direction: .forward,
            visibleWindowIDs: visible,
            forScreenID: screenID,
            currentWindowID: 204
        )
        #expect(fromExplicit?.windowID == 201)
    }

    // MARK: - #18: AppState + CLI group cycling with 3 same-app windows

    @Test("group next and group prev honor direction and raise same-app siblings via z-order")
    func cycleActiveWindowGroupSameAppThreeWindows() {
        let appState = AppState(startServices: false)
        let ctx = activeScreenFrame(for: appState)
        let slotFrame = CGRect(x: ctx.cgVisibleFrame.minX + 10, y: ctx.cgVisibleFrame.minY + 10, width: 600, height: 500)

        let w1 = makeWindow(id: 301, pid: 700, title: "Safari 1", owner: "Safari", frame: slotFrame)
        let w2 = makeWindow(id: 302, pid: 700, title: "Safari 2", owner: "Safari", frame: slotFrame)
        let w3 = makeWindow(id: 303, pid: 700, title: "Safari 3", owner: "Safari", frame: slotFrame)

        appState.layoutManager.setLayout(template: PredefinedTemplates.halvesVertical, windows: [w1], forScreenID: ctx.screenID, spaceID: ctx.spaceID)
        appState.layoutManager.addWindowToSlot(w2, slotIndex: 0, forScreenID: ctx.screenID)
        appState.layoutManager.addWindowToSlot(w3, slotIndex: 0, forScreenID: ctx.screenID)

        var currentFrontID: CGWindowID = 301
        var raisedLog: [(id: CGWindowID, usedZOrder: Bool)] = []

        appState.activeWindowsProvider = { [w1, w2, w3] }
        appState.frontmostAppPIDProvider = { 700 }
        appState.spaceBarController.frontmostPIDProvider = { 700 }
        appState.spaceBarController.focusedWindowIDProvider = { _ in currentFrontID }
        appState.actionRaiseWindowHandler = { window, useZOrder in
            raisedLog.append((window.windowID, useZOrder))
            currentFrontID = window.windowID
            return true
        }

        // Next x3 visits 302 -> 303 -> 301, every raise using z-order for same-app siblings
        let r1 = RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState)
        let r2 = RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState)
        let r3 = RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState)
        #expect(r1.ok && r2.ok && r3.ok)
        #expect(raisedLog.map(\.id) == [302, 303, 301])
        #expect(raisedLog.allSatisfy { $0.usedZOrder })

        // Prev then Next returns to 301 (301 -> 303 -> 301)
        raisedLog.removeAll()
        let p1 = RaptoCommandExecutor.execute(.cycleGroup(next: false), appState: appState)
        let n1 = RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState)
        #expect(p1.ok && n1.ok)
        #expect(raisedLog.map(\.id) == [303, 301])

        // Next then Prev returns to 301 (301 -> 302 -> 301)
        raisedLog.removeAll()
        let n2 = RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState)
        let p2 = RaptoCommandExecutor.execute(.cycleGroup(next: false), appState: appState)
        #expect(n2.ok && p2.ok)
        #expect(raisedLog.map(\.id) == [302, 301])

        // Rapid consecutive presses while macOS still reports 301 as frontmost advance cleanly 302 -> 303 -> 302 -> 301
        raisedLog.removeAll()
        currentFrontID = 301
        appState.actionRaiseWindowHandler = { window, useZOrder in
            raisedLog.append((window.windowID, useZOrder))
            return true
        }
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState).ok)
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState).ok)
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: false), appState: appState).ok)
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: false), appState: appState).ok)
        #expect(raisedLog.map(\.id) == [302, 303, 302, 301])
    }

    private final class RecordingIndicators: FloatingGroupIndicatorManager {
        var frontID: CGWindowID = 301
        var updates: [CGWindowID] = []

        override func updateIndicators() {
            updates.append(frontID)
        }
    }

    @Test("A same-app cycle refreshes the highlight once the window order catches up")
    func sameAppCycleRefreshesIndicator() throws {
        let state = AppState(startServices: false)
        let ctx = activeScreenFrame(for: state)
        let first = makeWindow(id: 301, title: "Document", frame: ctx.cgVisibleFrame)
        let second = makeWindow(id: 302, title: "Document", frame: ctx.cgVisibleFrame)
        state.layoutManager.setLayout(template: PredefinedTemplates.halvesVertical, windows: [first],
                                      forScreenID: ctx.screenID, spaceID: ctx.spaceID)
        state.layoutManager.addWindowToSlot(second, slotIndex: 0, forScreenID: ctx.screenID)
        let indicators = RecordingIndicators(appState: state)
        state.groupIndicatorManager = indicators
        state.activeWindowsProvider = { [first, second] }
        state.frontmostAppPIDProvider = { first.ownerPID }
        state.spaceBarController.frontmostPIDProvider = { first.ownerPID }
        state.spaceBarController.focusedWindowIDProvider = { _ in indicators.frontID }
        var raises: [CGWindowID] = []
        state.actionRaiseWindowHandler = { window, _ in
            raises.append(window.windowID)
            return true
        }

        #expect(state.cycleActiveWindowGroup(direction: .forward).isPerformed)
        #expect(indicators.updates == [301])
        let refresh = try #require(state.indicatorUpdateWorkItem)
        // Simulate WindowServer publishing the new order after the raise returns.
        indicators.frontID = 302
        refresh.perform()
        refresh.cancel()
        #expect(indicators.updates == [301, 302])
        #expect(raises == [302])

        #expect(state.cycleActiveWindowGroup(direction: .backward).isPerformed)
        let previous = try #require(state.indicatorUpdateWorkItem)
        indicators.frontID = 301
        #expect(state.cycleActiveWindowGroup(direction: .forward).isPerformed)
        let latest = try #require(state.indicatorUpdateWorkItem)
        #expect(previous.isCancelled)
        #expect(!latest.isCancelled)
        state.isPaused = true
        #expect(latest.isCancelled)
        #expect(state.indicatorUpdateWorkItem == nil)
    }

    @Test("Accessibility z-order selector matches exact window ID or colocated z-index across 3 same-app windows")
    func accessibilityZOrderSelectorMatchesThirdSameAppWindow() {
        let slotOrigin = CGPoint(x: 20, y: 40)
        let otherOrigin = CGPoint(x: 900, y: 40)

        // Exact window ID match wins even if z-order differs
        let exactIdx = AccessibilityService.selectAXWindowIndexForZOrder(
            targetWindowID: 303,
            axWindowIDs: [301, 302, 303],
            cgWindows: [(301, slotOrigin), (302, slotOrigin), (303, slotOrigin)],
            targetOrigin: slotOrigin,
            tolerance: 50,
            colocatedAXIndices: [0, 1, 2]
        )
        #expect(exactIdx == 2)

        // Without window IDs, maps CG z-index (0, 1, 2) onto non-minimized colocated AX indices (skipping index 1 which is elsewhere/minimized)
        let cgOrder: [(id: CGWindowID, origin: CGPoint)] = [
            (301, slotOrigin),
            (999, otherOrigin),
            (302, slotOrigin),
            (303, slotOrigin)
        ]
        let thirdIdx = AccessibilityService.selectAXWindowIndexForZOrder(
            targetWindowID: 303,
            axWindowIDs: [nil, nil, nil, nil],
            cgWindows: cgOrder,
            targetOrigin: slotOrigin,
            tolerance: 50,
            colocatedAXIndices: [0, 2, 3]
        )
        #expect(thirdIdx == 3)

        let secondIdx = AccessibilityService.selectAXWindowIndexForZOrder(
            targetWindowID: 302,
            axWindowIDs: [nil, nil, nil, nil],
            cgWindows: cgOrder,
            targetOrigin: slotOrigin,
            tolerance: 50,
            colocatedAXIndices: [0, 2, 3]
        )
        #expect(secondIdx == 2)
    }

    // MARK: - #18: Drag to Snap bidirectional group cycling

    @Test("Drag to Snap group cycles bidirectionally through 3 windows even as macOS only moves the raised window to front")
    func dragSnapGroupCyclesBidirectionallyThroughThreeWindows() {
        let appState = AppState(startServices: false)
        let ctx = activeScreenFrame(for: appState)
        let zoneFrame = CGRect(x: ctx.cgVisibleFrame.minX + 10, y: ctx.cgVisibleFrame.minY + 10, width: 700, height: 600)
        let relFrame = CGRect(x: 0, y: 0, width: 0.5, height: 1.0)

        let dragSnap = DragSnapService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            observeMouseEvents: false
        )
        appState.dragSnapService = dragSnap
        appState.setConfiguration(ScreenConfiguration(mode: .dragSnap), forSpaceID: ctx.spaceID, screenID: ctx.screenID)
        dragSnap.start(forScreenID: ctx.screenID)

        let w1 = makeWindow(id: 401, pid: 800, title: "Doc 1", owner: "TextEdit", frame: zoneFrame)
        let w2 = makeWindow(id: 402, pid: 800, title: "Doc 2", owner: "TextEdit", frame: zoneFrame)
        let w3 = makeWindow(id: 403, pid: 800, title: "Doc 3", owner: "TextEdit", frame: zoneFrame)

        appState.dragSnapService?.seedSnappedWindowForTesting(window: w1, relativeFrame: relFrame, zoneFrame: zoneFrame, screenID: ctx.screenID)
        appState.dragSnapService?.seedSnappedWindowForTesting(window: w2, relativeFrame: relFrame, zoneFrame: zoneFrame, screenID: ctx.screenID)
        appState.dragSnapService?.seedSnappedWindowForTesting(window: w3, relativeFrame: relFrame, zoneFrame: zoneFrame, screenID: ctx.screenID)

        // Simulate realistic CGWindowList z-order: raising a window moves ONLY that window to index 0.
        var zOrderWindows = [w1, w2, w3]
        var raisedLog: [(id: CGWindowID, usedZOrder: Bool)] = []

        appState.activeWindowsProvider = { zOrderWindows }
        appState.frontmostAppPIDProvider = { zOrderWindows[0].ownerPID }
        appState.spaceBarController.frontmostPIDProvider = { zOrderWindows[0].ownerPID }
        appState.spaceBarController.focusedWindowIDProvider = { _ in zOrderWindows[0].windowID }
        appState.actionRaiseWindowHandler = { window, useZOrder in
            raisedLog.append((window.windowID, useZOrder))
            if let idx = zOrderWindows.firstIndex(where: { $0.windowID == window.windowID }) {
                let raised = zOrderWindows.remove(at: idx)
                zOrderWindows.insert(raised, at: 0)
            }
            return true
        }

        // Forward x3 must visit 402 -> 403 -> 401 (NOT bounce 402 <-> 401!)
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState).ok)
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState).ok)
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState).ok)
        #expect(raisedLog.map(\.id) == [402, 403, 401])
        #expect(raisedLog.allSatisfy { $0.usedZOrder })

        // Backward x3 must visit 403 -> 402 -> 401
        raisedLog.removeAll()
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: false), appState: appState).ok)
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: false), appState: appState).ok)
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: false), appState: appState).ok)
        #expect(raisedLog.map(\.id) == [403, 402, 401])

        // Opposite pair: forward then backward returns to 401
        raisedLog.removeAll()
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState).ok)
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: false), appState: appState).ok)
        #expect(raisedLog.map(\.id) == [402, 401])

        // Opposite pair: backward then forward returns to 401
        raisedLog.removeAll()
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: false), appState: appState).ok)
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState).ok)
        #expect(raisedLog.map(\.id) == [403, 401])

        // Rapid consecutive presses while CGWindowList still reports 401 at front advance cleanly
        raisedLog.removeAll()
        appState.actionRaiseWindowHandler = { window, useZOrder in
            raisedLog.append((window.windowID, useZOrder))
            return true
        }
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState).ok)
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState).ok)
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: false), appState: appState).ok)
        #expect(RaptoCommandExecutor.execute(.cycleGroup(next: false), appState: appState).ok)
        #expect(raisedLog.map(\.id) == [402, 403, 402, 401])
    }

    // MARK: - #19: Honest CLI & URL execution results

    @Test("focus slot fails with non-zero exit code when no layout, out of range, empty, or raise fails")
    func focusSlotOutOfRangeAndEmptyFailHonestly() throws {
        let appState = AppState(startServices: false)
        let ctx = activeScreenFrame(for: appState)

        // No active layout
        let noLayout = RaptoCommandExecutor.execute(.focusSlot(1), appState: appState)
        #expect(!noLayout.ok)
        #expect(noLayout.exitCode != 0)
        #expect(!noLayout.stderr.isEmpty)

        // Active 2-slot layout with empty slots
        appState.layoutManager.setLayout(
            template: PredefinedTemplates.halvesVertical,
            windows: [],
            forScreenID: ctx.screenID,
            spaceID: ctx.spaceID
        )

        let outOfRange = RaptoCommandExecutor.execute(.focusSlot(9), appState: appState)
        #expect(!outOfRange.ok)
        #expect(outOfRange.exitCode != 0)
        #expect(outOfRange.stderr.contains("9"))

        // URL scheme must also report false for impossible slot
        let badURL = try #require(URL(string: "rapto://focus/slot/9"))
        #expect(!RaptoCommandExecutor.handleURL(badURL, appState: appState))

        let emptySlot = RaptoCommandExecutor.execute(.focusSlot(1), appState: appState)
        #expect(!emptySlot.ok)
        #expect(emptySlot.exitCode != 0)
        #expect(emptySlot.stderr.lowercased().contains("empty"))

        // Populated slot: failure if AX raise fails, success when raise succeeds
        let w1 = makeWindow(id: 501, pid: 900, owner: "Safari")
        appState.layoutManager.addWindowToSlot(w1, slotIndex: 0, forScreenID: ctx.screenID)
        appState.activeWindowsProvider = { [w1] }
        appState.actionRaiseWindowHandler = { _, _ in false }
        let raiseFailed = RaptoCommandExecutor.execute(.focusSlot(1), appState: appState)
        #expect(!raiseFailed.ok)
        #expect(raiseFailed.exitCode != 0)

        var raisedID: CGWindowID?
        appState.actionRaiseWindowHandler = { window, _ in
            raisedID = window.windowID
            return true
        }
        let ok = RaptoCommandExecutor.execute(.focusSlot(1), appState: appState)
        #expect(ok.ok)
        #expect(ok.exitCode == 0)
        #expect(raisedID == 501)
    }

    @Test("focus direction fails honestly when no adjacent occupied slot exists and succeeds when it does")
    func focusDirectionHonestResults() {
        let appState = AppState(startServices: false)
        let ctx = activeScreenFrame(for: appState)
        let leftFrame = CGRect(x: ctx.cgVisibleFrame.minX, y: ctx.cgVisibleFrame.minY, width: ctx.cgVisibleFrame.width / 2, height: ctx.cgVisibleFrame.height)
        let rightFrame = CGRect(x: ctx.cgVisibleFrame.midX, y: ctx.cgVisibleFrame.minY, width: ctx.cgVisibleFrame.width / 2, height: ctx.cgVisibleFrame.height)

        let w1 = makeWindow(id: 511, pid: 910, owner: "Safari", frame: leftFrame)
        let w2 = makeWindow(id: 512, pid: 911, owner: "Terminal", bundleID: "com.apple.Terminal", frame: rightFrame)

        appState.activeWindowsProvider = { [w1, w2] }
        appState.frontmostAppPIDProvider = { 910 }
        appState.spaceBarController.frontmostPIDProvider = { 910 }
        appState.spaceBarController.focusedWindowIDProvider = { _ in 511 }

        // No layout active -> failure
        let noLayout = RaptoCommandExecutor.execute(.focusDirection(.right), appState: appState)
        #expect(!noLayout.ok && noLayout.exitCode != 0)

        // 2 vertical halves, only Slot 1 occupied
        appState.layoutManager.setLayout(template: PredefinedTemplates.halvesVertical, windows: [w1], forScreenID: ctx.screenID, spaceID: ctx.spaceID)
        appState.layoutManager.updateSlotFrame(0, frame: leftFrame, forScreenID: ctx.screenID)
        appState.layoutManager.updateSlotFrame(1, frame: rightFrame, forScreenID: ctx.screenID)

        // No slot to the left, and right slot is empty
        let noLeft = RaptoCommandExecutor.execute(.focusDirection(.left), appState: appState)
        #expect(!noLeft.ok && noLeft.exitCode != 0)

        let emptyRight = RaptoCommandExecutor.execute(.focusDirection(.right), appState: appState)
        #expect(!emptyRight.ok && emptyRight.exitCode != 0)

        // Populate Slot 2 -> right succeeds
        appState.layoutManager.addWindowToSlot(w2, slotIndex: 1, forScreenID: ctx.screenID)
        var focusedID: CGWindowID?
        appState.actionRaiseWindowHandler = { window, _ in
            focusedID = window.windowID
            return true
        }
        let okRight = RaptoCommandExecutor.execute(.focusDirection(.right), appState: appState)
        #expect(okRight.ok && okRight.exitCode == 0)
        #expect(focusedID == 512)
    }

    @Test("Right targets the next column even when the slot below is slightly farther right")
    func rightSkipsOffsetRow() {
        let app = AppState(startServices: false)
        let ctx = activeScreenFrame(for: app)
        let area = ctx.cgVisibleFrame
        let frames = [
            CGRect(x: area.minX, y: area.minY, width: area.width / 3, height: area.height / 2),
            CGRect(x: area.minX + 0.4, y: area.midY, width: area.width / 3, height: area.height / 2),
            CGRect(x: area.width / 3 + area.minX + 4, y: area.minY,
                   width: area.width * 2 / 3 - 4, height: area.height)
        ]
        let windows = frames.indices.map { makeWindow(id: UInt32(601 + $0), pid: pid_t(950 + $0), frame: frames[$0]) }
        let slots = frames.indices.map { Slot(id: UUID(), index: $0, frame: frames[$0], windows: [windows[$0]]) }
        app.setConfiguration(ScreenConfiguration(mode: .manualAssignment), forSpaceID: ctx.spaceID, screenID: ctx.screenID)
        func reset() {
            app.layoutManager.setLayoutWithSlots(template: PredefinedTemplates.thirdsVertical, slots: slots,
                                                 forScreenID: ctx.screenID, spaceID: ctx.spaceID)
        }
        app.activeWindowsProvider = { windows }
        app.frontmostAppPIDProvider = { windows[0].ownerPID }
        app.focusedWindowPositionProvider = { _ in frames[0].origin }
        app.spaceBarController.frontmostPIDProvider = { windows[0].ownerPID }
        app.spaceBarController.focusedWindowIDProvider = { _ in windows[0].windowID }
        var focused: CGWindowID?
        app.actionRaiseWindowHandler = { window, _ in focused = window.windowID; return true }
        reset()
        #expect(RaptoCommandExecutor.execute(.focusDirection(.right), appState: app).ok)
        #expect(focused == windows[2].windowID)
        #expect(RaptoCommandExecutor.execute(.focusDirection(.down), appState: app).ok)
        #expect(focused == windows[1].windowID)

        var swapped: [CGWindowID: CGRect] = [:]
        app.actionSetWindowFramesHandler = { targets in
            swapped = Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, $0.frame) })
            return swapped.mapValues { _ in true }
        }
        #expect(RaptoCommandExecutor.execute(.swap(.right), appState: app).ok)
        #expect(swapped == [windows[0].windowID: frames[2], windows[2].windowID: frames[0]])

        reset()
        var movedTo: Int?
        app.actionPositionWindowHandler = { _, index, _ in movedTo = index; return true }
        #expect(RaptoCommandExecutor.execute(.move(.right), appState: app).ok)
        #expect(movedTo == 2)
    }

    @Test("Returning to a group focuses the window moved there by direction and keeps its siblings in order",
          arguments: [TilingMode.manualAssignment, .autoTiling])
    func focusReturnsToMovedWindow(mode: TilingMode) {
        let app = AppState(startServices: false)
        let ctx = activeScreenFrame(for: app)
        let area = ctx.cgVisibleFrame
        let (left, right) = area.divided(atDistance: area.width / 2, from: .minXEdge)
        let moved = makeWindow(id: 611, pid: 961, frame: left)
        let remaining = makeWindow(id: 612, pid: 962, frame: left)
        let first = makeWindow(id: 613, pid: 963, frame: right)
        let second = makeWindow(id: 614, pid: 964, frame: right)
        let slots = [
            Slot(id: UUID(), index: 0, frame: left, windows: [moved, remaining]),
            Slot(id: UUID(), index: 1, frame: right, windows: [first, second])
        ]
        app.setConfiguration(ScreenConfiguration(mode: mode), forSpaceID: ctx.spaceID, screenID: ctx.screenID)
        app.layoutManager.setLayoutWithSlots(template: PredefinedTemplates.halvesVertical, slots: slots,
                                             forScreenID: ctx.screenID, spaceID: ctx.spaceID)
        func groups() -> [[CGWindowID]] {
            app.layoutManager.state(forScreenID: ctx.screenID).slots.map { $0.windows.map(\.windowID) }
        }
        app.frontmostAppPIDProvider = { moved.ownerPID }
        app.focusedWindowPositionProvider = { _ in left.origin }
        app.actionPositionWindowHandler = { _, _, _ in false }
        #expect(!RaptoCommandExecutor.execute(.move(.right), appState: app).ok)
        #expect(groups() == [[611, 612], [613, 614]])

        app.actionPositionWindowHandler = { _, _, _ in true }
        #expect(RaptoCommandExecutor.execute(.move(.right), appState: app).ok)
        #expect(groups() == [[612], [611, 613, 614]])

        app.frontmostAppPIDProvider = { remaining.ownerPID }
        app.activeWindowsProvider = { [remaining, moved.with(frame: right), first, second] }
        var raised: CGWindowID?
        app.actionRaiseWindowHandler = { window, _ in raised = window.windowID; return true }
        #expect(RaptoCommandExecutor.execute(.focusDirection(.right), appState: app).ok)
        #expect(raised == moved.windowID)
    }

    @Test("Move and swap take the active window of a group, not the first one of the same app",
          arguments: [TilingMode.manualAssignment, .autoTiling])
    func moveAndSwapTakeTheActiveGroupMember(mode: TilingMode) {
        let app = AppState(startServices: false)
        let ctx = activeScreenFrame(for: app)
        let (left, right) = ctx.cgVisibleFrame.divided(atDistance: ctx.cgVisibleFrame.width / 2, from: .minXEdge)
        let first = makeWindow(id: 641, pid: 991, frame: left)
        let active = makeWindow(id: 642, pid: 991, frame: left)
        let other = makeWindow(id: 643, pid: 992, frame: right)
        let slots = [
            Slot(id: UUID(), index: 0, frame: left, windows: [first, active]),
            Slot(id: UUID(), index: 1, frame: right, windows: [other])
        ]
        app.setConfiguration(ScreenConfiguration(mode: mode), forSpaceID: ctx.spaceID, screenID: ctx.screenID)
        func reset() {
            app.layoutManager.setLayoutWithSlots(template: PredefinedTemplates.halvesVertical, slots: slots,
                                                 forScreenID: ctx.screenID, spaceID: ctx.spaceID)
        }
        func groups() -> [[CGWindowID]] {
            app.layoutManager.state(forScreenID: ctx.screenID).slots.map { $0.windows.map(\.windowID) }
        }
        app.frontmostAppPIDProvider = { active.ownerPID }
        app.focusedWindowPositionProvider = { _ in left.origin }
        var focusedID: CGWindowID? = active.windowID
        app.spaceBarController.focusedWindowIDProvider = { _ in focusedID }
        app.actionPositionWindowHandler = { _, _, _ in true }
        var framed: Set<CGWindowID> = []
        app.actionSetWindowFramesHandler = { targets in
            framed = Set(targets.map(\.window.windowID))
            return Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, true) })
        }

        reset()
        #expect(RaptoCommandExecutor.execute(.move(.right), appState: app).ok)
        #expect(groups() == [[641], [642, 643]])

        for swap in [RaptoCommand.swap(.right), .swapSlot(slot: 2, otherSlot: nil, app: nil, windowID: nil)] {
            reset()
            framed = []
            #expect(RaptoCommandExecutor.execute(swap, appState: app).ok)
            #expect(framed == [642, 643])
            #expect(groups()[0].contains(641) && groups()[0].contains(643))
            #expect(groups()[1] == [642])
        }

        // An app that doesn't report its active window keeps the previous choice.
        focusedID = nil
        reset()
        #expect(RaptoCommandExecutor.execute(.move(.right), appState: app).ok)
        #expect(groups() == [[642], [641, 643]])
    }

    @Test("Focus follows the exposed window after a move without changing the order for cycling",
          arguments: [TilingMode.manualAssignment, .autoTiling])
    func focusExposedGroupMember(mode: TilingMode) {
        let app = AppState(startServices: false)
        let ctx = activeScreenFrame(for: app)
        let (left, right) = ctx.cgVisibleFrame.divided(atDistance: ctx.cgVisibleFrame.width / 2, from: .minXEdge)
        let (upper, lower) = left.divided(atDistance: left.height / 2, from: .minYEdge)
        let moved = makeWindow(id: 621, pid: 971, frame: upper)
        let first = makeWindow(id: 622, pid: 972, frame: upper)
        let middle = makeWindow(id: 623, pid: 973, frame: upper)
        let exposed = makeWindow(id: 624, pid: 974, frame: upper)
        let below = makeWindow(id: 625, pid: 975, frame: lower)
        let slots = [
            Slot(id: UUID(), index: 0, frame: upper, windows: [moved, first, middle, exposed]),
            Slot(id: UUID(), index: 1, frame: lower, windows: [below]),
            Slot(id: UUID(), index: 2, frame: right)
        ]
        app.setConfiguration(ScreenConfiguration(mode: mode), forSpaceID: ctx.spaceID, screenID: ctx.screenID)
        app.layoutManager.setLayoutWithSlots(template: PredefinedTemplates.thirdsVertical, slots: slots,
                                             forScreenID: ctx.screenID, spaceID: ctx.spaceID)
        app.frontmostAppPIDProvider = { moved.ownerPID }
        app.focusedWindowPositionProvider = { _ in upper.origin }
        app.actionPositionWindowHandler = { _, _, _ in true }
        #expect(app.moveToAdjacentSlot(direction: .right).isPerformed)

        var front = below
        app.frontmostAppPIDProvider = { front.ownerPID }
        app.activeWindowsProvider = { [below, moved.with(frame: right), exposed, middle, first] }
        app.actionRaiseWindowHandler = { window, _ in front = window; return true }
        #expect(app.focusWindowInDirection(.up).isPerformed)
        #expect(front.windowID == exposed.windowID)
        let source = app.layoutManager.state(forScreenID: ctx.screenID).slots[0]
        #expect(source.windows.map(\.windowID) == [622, 623, 624])
        #expect(app.cycleActiveWindowGroup(direction: .forward).isPerformed)
        #expect(front.windowID == first.windowID)
        #expect(app.cycleActiveWindowGroup(direction: .backward).isPerformed)
        #expect(front.windowID == exposed.windowID)
    }

    @Test("Slot focus and entry from outside the layout use the visible group member or fall back to the primary")
    func focusVisibleMemberBySlot() {
        let app = AppState(startServices: false)
        let ctx = activeScreenFrame(for: app)
        let first = makeWindow(id: 631, pid: 981, frame: ctx.cgVisibleFrame)
        let top = makeWindow(id: 632, pid: 981, frame: ctx.cgVisibleFrame)
        let unrelated = makeWindow(id: 633, pid: 981, frame: ctx.cgVisibleFrame)
        let outside = makeWindow(id: 634, pid: 982, frame: ctx.cgVisibleFrame)
        app.setConfiguration(ScreenConfiguration(mode: .manualAssignment), forSpaceID: ctx.spaceID, screenID: ctx.screenID)
        app.layoutManager.setLayout(template: PredefinedTemplates.halvesVertical, windows: [first],
                                    forScreenID: ctx.screenID, spaceID: ctx.spaceID)
        app.layoutManager.addWindowToSlot(top, slotIndex: 0, forScreenID: ctx.screenID)
        app.layoutManager.existingWindowIDs = { [631, 632, 633, 634] }
        app.frontmostAppPIDProvider = { outside.ownerPID }
        app.activeWindowsProvider = { [outside, unrelated, top, first] }
        var raised: [CGWindowID] = []
        app.actionRaiseWindowHandler = { window, useZOrder in
            #expect(useZOrder)
            raised.append(window.windowID)
            return true
        }
        #expect(app.focusWindowInDirection(.right).isPerformed)
        #expect(app.focusWindowInSlot(0).isPerformed)
        app.activeWindowsProvider = { [outside, unrelated, top] }
        #expect(app.focusWindowInSlot(0).isPerformed)
        app.activeWindowsProvider = { [outside, unrelated] }
        #expect(app.focusWindowInSlot(0).isPerformed)
        #expect(raised == [632, 632, 632, 631])
    }

    @Test("layout restore fails honestly when no layout, empty layout, or AX restore fails, and succeeds otherwise")
    func restoreLayoutHonestResults() {
        let appState = AppState(startServices: false)
        let ctx = activeScreenFrame(for: appState)

        // No active layout
        let noLayout = RaptoCommandExecutor.execute(.restoreLayout, appState: appState)
        #expect(!noLayout.ok)
        #expect(noLayout.exitCode != 0)
        #expect(!noLayout.stderr.isEmpty)

        // Active layout with zero windows
        appState.layoutManager.setLayout(
            template: PredefinedTemplates.halvesVertical,
            windows: [],
            forScreenID: ctx.screenID,
            spaceID: ctx.spaceID
        )
        appState.activeWindowsProvider = { [] }
        appState.frontmostAppPIDProvider = { nil }
        let noWindows = RaptoCommandExecutor.execute(.restoreLayout, appState: appState)
        #expect(!noWindows.ok && noWindows.exitCode != 0)

        // Populated layout: fails when AX move fails, succeeds when AX move succeeds
        let w1 = makeWindow(id: 521, pid: 920, owner: "Safari", frame: ctx.cgVisibleFrame)
        appState.layoutManager.addWindowToSlot(w1, slotIndex: 0, forScreenID: ctx.screenID)
        appState.activeWindowsProvider = { [w1] }
        appState.frontmostAppPIDProvider = { 920 }

        appState.actionSetWindowFramesHandler = { targets in
            Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, false) })
        }
        let axFailed = RaptoCommandExecutor.execute(.restoreLayout, appState: appState)
        #expect(!axFailed.ok && axFailed.exitCode != 0)

        appState.actionSetWindowFramesHandler = { targets in
            Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, true) })
        }
        let restored = RaptoCommandExecutor.execute(.restoreLayout, appState: appState)
        #expect(restored.ok && restored.exitCode == 0)
    }

    @Test("A partially applied swap restores both original slot frames without reordering a group",
          arguments: [false, true])
    func partialSwap(chooseBackgroundWindow: Bool) throws {
        let appState = AppState(startServices: false)
        let ctx = activeScreenFrame(for: appState)
        let manager = try #require(appState.layoutManager)
        let left = CGRect(x: 8, y: 34, width: 1342, height: 753)
        let right = CGRect(x: 1374, y: 34, width: 2461, height: 1544)
        appState.setConfiguration(ScreenConfiguration(mode: .manualAssignment), forSpaceID: ctx.spaceID, screenID: ctx.screenID)
        manager.setLayout(template: PredefinedTemplates.halvesVertical, windows: [],
                          forScreenID: ctx.screenID, spaceID: ctx.spaceID)
        manager.updateSlotFrame(0, frame: left, forScreenID: ctx.screenID)
        manager.updateSlotFrame(1, frame: right, forScreenID: ctx.screenID)
        for id: CGWindowID in [531, 532, 533, 534] {
            manager.addWindowToSlot(makeWindow(id: id), slotIndex: id == 534 ? 1 : 0, forScreenID: ctx.screenID)
        }
        func groups() -> [[CGWindowID]] {
            manager.state(forScreenID: ctx.screenID).slots.map { $0.windows.map(\.windowID) }
        }
        let original = groups()
        let source = chooseBackgroundWindow ? original[0].last! : original[0][0]
        var batches: [[CGWindowID: CGRect]] = []
        appState.actionSetWindowFramesHandler = { targets in
            #expect(groups() == original)
            batches.append(Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, $0.frame) }))
            return [source: batches.count > 1, 534: true]
        }
        let command: RaptoCommand = chooseBackgroundWindow
            ? .swapSlot(slot: 2, otherSlot: nil, app: nil, windowID: source)
            : .swapSlot(slot: 1, otherSlot: 2, app: nil, windowID: nil)
        let result = RaptoCommandExecutor.execute(command, appState: appState)
        #expect(!result.ok)
        #expect(groups() == original)
        #expect(batches == [[source: right, 534: left], [source: left, 534: right]])
    }

    @Test("swap and move commands fail honestly when impossible or when AX fails, preserving layout integrity")
    func swapAndMoveHonestResults() {
        let appState = AppState(startServices: false)
        let ctx = activeScreenFrame(for: appState)
        let leftFrame = CGRect(x: ctx.cgVisibleFrame.minX, y: ctx.cgVisibleFrame.minY, width: ctx.cgVisibleFrame.width / 2, height: ctx.cgVisibleFrame.height)
        let rightFrame = CGRect(x: ctx.cgVisibleFrame.midX, y: ctx.cgVisibleFrame.minY, width: ctx.cgVisibleFrame.width / 2, height: ctx.cgVisibleFrame.height)

        appState.setConfiguration(ScreenConfiguration(mode: .manualAssignment), forSpaceID: ctx.spaceID, screenID: ctx.screenID)
        appState.layoutManager.setLayout(template: PredefinedTemplates.halvesVertical, windows: [], forScreenID: ctx.screenID, spaceID: ctx.spaceID)
        appState.layoutManager.updateSlotFrame(0, frame: leftFrame, forScreenID: ctx.screenID)
        appState.layoutManager.updateSlotFrame(1, frame: rightFrame, forScreenID: ctx.screenID)

        // Swapping two empty slots fails honestly
        let bothEmpty = RaptoCommandExecutor.execute(.swapSlot(slot: 1, otherSlot: 2, app: nil, windowID: nil), appState: appState)
        #expect(!bothEmpty.ok && bothEmpty.exitCode != 0)

        let w1 = makeWindow(id: 531, pid: 930, owner: "Safari", frame: leftFrame)
        let w2 = makeWindow(id: 532, pid: 931, owner: "Notes", bundleID: "com.apple.Notes", frame: rightFrame)
        appState.layoutManager.addWindowToSlot(w1, slotIndex: 0, forScreenID: ctx.screenID)
        appState.layoutManager.addWindowToSlot(w2, slotIndex: 1, forScreenID: ctx.screenID)

        appState.activeWindowsProvider = { [w1, w2] }
        appState.frontmostAppPIDProvider = { 930 }
        appState.focusedWindowPositionProvider = { _ in leftFrame.origin }

        // No slot to the left of Slot 1
        let swapLeft = RaptoCommandExecutor.execute(.swap(.left), appState: appState)
        #expect(!swapLeft.ok && swapLeft.exitCode != 0)

        let moveLeft = RaptoCommandExecutor.execute(.move(.left), appState: appState)
        #expect(!moveLeft.ok && moveLeft.exitCode != 0)

        // Total AX failure during swap returns failure and reverts internal slot state
        appState.actionSetWindowFramesHandler = { targets in
            Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, false) })
        }
        let failedSwap = RaptoCommandExecutor.execute(.swap(.right), appState: appState)
        #expect(!failedSwap.ok && failedSwap.exitCode != 0)
        #expect(appState.layoutManager.state(forScreenID: ctx.screenID).slots[0].primaryWindow?.windowID == 531)
        #expect(appState.layoutManager.state(forScreenID: ctx.screenID).slots[1].primaryWindow?.windowID == 532)

        // Successful swap updates slots and returns ok
        appState.actionSetWindowFramesHandler = { targets in
            Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, true) })
        }
        let okSwap = RaptoCommandExecutor.execute(.swap(.right), appState: appState)
        #expect(okSwap.ok && okSwap.exitCode == 0)
        #expect(appState.layoutManager.state(forScreenID: ctx.screenID).slots[0].primaryWindow?.windowID == 532)
        #expect(appState.layoutManager.state(forScreenID: ctx.screenID).slots[1].primaryWindow?.windowID == 531)

        // Move right from Slot 1 fails cleanly if positioning fails without mutating layout
        appState.frontmostAppPIDProvider = { 931 }
        appState.actionPositionWindowHandler = { _, _, _ in false }
        let failedMove = RaptoCommandExecutor.execute(.move(.right), appState: appState)
        #expect(!failedMove.ok && failedMove.exitCode != 0)
        #expect(appState.layoutManager.state(forScreenID: ctx.screenID).slots[0].primaryWindow?.windowID == 532)

        appState.actionPositionWindowHandler = { _, _, _ in true }
        let okMove = RaptoCommandExecutor.execute(.move(.right), appState: appState)
        #expect(okMove.ok && okMove.exitCode == 0)
        #expect(appState.layoutManager.state(forScreenID: ctx.screenID).slots[1].contains(windowID: 532))
    }

    @Test("group cycle fails honestly when active window is not in a group or only one window is visible")
    func cycleGroupFailsHonestlyWhenNotGrouped() {
        let appState = AppState(startServices: false)
        let ctx = activeScreenFrame(for: appState)
        let w1 = makeWindow(id: 541, pid: 940, owner: "Safari", frame: ctx.cgVisibleFrame)
        let w2Minimized = makeWindow(id: 542, pid: 941, owner: "Notes", bundleID: "com.apple.Notes", frame: ctx.cgVisibleFrame)

        appState.activeWindowsProvider = { [w1] }
        appState.frontmostAppPIDProvider = { 940 }
        appState.spaceBarController.frontmostPIDProvider = { 940 }
        appState.spaceBarController.focusedWindowIDProvider = { _ in 541 }

        // Not in any layout or snap group
        let ungrouped = RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState)
        #expect(!ungrouped.ok && ungrouped.exitCode != 0)

        // Solo window in a slot
        appState.layoutManager.setLayout(template: PredefinedTemplates.halvesVertical, windows: [w1], forScreenID: ctx.screenID, spaceID: ctx.spaceID)
        let solo = RaptoCommandExecutor.execute(.cycleGroup(next: true), appState: appState)
        #expect(!solo.ok && solo.exitCode != 0)

        // Second window is minimized (not in visible activeWindowsProvider)
        appState.layoutManager.addWindowToSlot(w2Minimized, slotIndex: 0, forScreenID: ctx.screenID)
        let onlyOneVisible = RaptoCommandExecutor.execute(.cycleGroup(next: false), appState: appState)
        #expect(!onlyOneVisible.ok && onlyOneVisible.exitCode != 0)
    }

    @Test("overlay, focus-mode, float, and flow fail honestly when blocked or unavailable")
    func overlayFocusModeFloatAndFlowHonestResults() {
        let appState = AppState(startServices: false)
        let ctx = activeScreenFrame(for: appState)

        // Overlay blocked on Auto Tiling desktop
        appState.setConfiguration(ScreenConfiguration(mode: .autoTiling), forSpaceID: ctx.spaceID, screenID: ctx.screenID)
        let overlayBlocked = RaptoCommandExecutor.execute(.toggleOverlay, appState: appState)
        #expect(!overlayBlocked.ok)
        #expect(overlayBlocked.exitCode != 0)
        #expect(!appState.isOverlayVisible)
        #expect(overlayBlocked.stderr.contains("Auto-tiling"))

        // Overlay succeeds on Manual desktop
        appState.setConfiguration(ScreenConfiguration(mode: .manualAssignment), forSpaceID: ctx.spaceID, screenID: ctx.screenID)
        let overlayOpened = RaptoCommandExecutor.execute(.toggleOverlay, appState: appState)
        #expect(overlayOpened.ok && overlayOpened.exitCode == 0 && appState.isOverlayVisible)
        let overlayClosed = RaptoCommandExecutor.execute(.toggleOverlay, appState: appState)
        #expect(overlayClosed.ok && overlayClosed.exitCode == 0 && !appState.isOverlayVisible)

        // Focus Mode disabled in Settings
        appState.focusModeEnabled = false
        let focusDisabled = RaptoCommandExecutor.execute(.toggleFocusMode, appState: appState)
        #expect(!focusDisabled.ok && focusDisabled.exitCode != 0)

        // Focus Mode enabled, but active window is floating or AX expand fails
        let focusService = FocusModeService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            observeMouseEvents: false
        )
        appState.focusModeService = focusService
        appState.focusModeEnabled = true
        let w1 = makeWindow(id: 551, pid: 950, owner: "Safari", frame: ctx.cgVisibleFrame)
        focusService.start()
        focusService.frontmostAppPIDProvider = { 950 }
        focusService.enumerateWindowsProvider = { [w1] }
        focusService.isWindowFloating = { $0 == 551 }
        let focusFloating = RaptoCommandExecutor.execute(.toggleFocusMode, appState: appState)
        #expect(!focusFloating.ok && focusFloating.exitCode != 0)
        #expect(focusFloating.stderr.lowercased().contains("floating"))

        focusService.isWindowFloating = { _ in false }
        focusService.setFrameHandler = { _, _ in false }
        let focusAXFailed = RaptoCommandExecutor.execute(.toggleFocusMode, appState: appState)
        #expect(!focusAXFailed.ok && focusAXFailed.exitCode != 0)

        focusService.setFrameHandler = { _, _ in true }
        let focusExpanded = RaptoCommandExecutor.execute(.toggleFocusMode, appState: appState)
        #expect(focusExpanded.ok && focusExpanded.exitCode == 0)

        // Float with no active window fails honestly
        appState.activeWindowsProvider = { [] }
        appState.frontmostAppPIDProvider = { nil }
        let floatMissing = RaptoCommandExecutor.execute(.toggleFloat, appState: appState)
        #expect(!floatMissing.ok && floatMissing.exitCode != 0)

        // Window Flow with no open windows fails honestly
        appState.spaceBarController.switcherWindowsProvider = { [] }
        let flowEmpty = RaptoCommandExecutor.execute(.openWindowFlow, appState: appState)
        #expect(!flowEmpty.ok && flowEmpty.exitCode != 0)
    }

    @Test("move-to-space refuses sticky All-Desktops windows and missing Accessibility with non-zero exit codes")
    func moveToSpaceAndSwitchSpaceHonestResults() throws {
        let appState = AppState(startServices: false)
        let screen = appState.screenManager.activeScreen()
        let displayID = appState.screenManager.displayIdentifier(for: screen)
        let stickyRef = SpaceBarWindowRef(windowID: 601, pid: 960, title: "Sticky Note", ownerName: "Notes")

        var initiatedMoves: [CGWindowID] = []
        var initiatedSwitches: [UInt64] = []

        appState.spaceBarController.snapshotProvider = {
            self.makeSpaceBarSnapshot(
                displayID: displayID,
                window: stickyRef,
                currentDesktopNumber: 1,
                desktopCount: 2,
                stickyAcrossDesktops: true
            )
        }
        appState.spaceBarController.frontmostPIDProvider = { 960 }
        appState.spaceBarController.focusedWindowIDProvider = { _ in 601 }
        appState.spaceBarController.liveWindowResolver = { preferred, _, _, _ in preferred }
        appState.spaceBarController.accessibilityTrustedProvider = { true }
        appState.spaceBarController.isOnAllDesktopsProvider = { $0 == 601 }
        appState.spaceBarController.moveInitiator = { window, _, _, _, _ in
            initiatedMoves.append(window.windowID)
        }
        appState.spaceBarController.switchInitiator = { spaceID, _ in
            initiatedSwitches.append(spaceID)
        }

        // Sticky (All Desktops) window must fail for frontmost move, --app move, --window move, and same-desktop move
        let frontSticky = RaptoCommandExecutor.execute(
            .moveWindowToSpace(target: .number(2), app: nil, windowID: nil, follow: nil),
            appState: appState
        )
        #expect(!frontSticky.ok)
        #expect(frontSticky.exitCode != 0)
        #expect(frontSticky.stderr.contains("All Desktops"))

        let appSticky = RaptoCommandExecutor.execute(
            .moveWindowToSpace(target: .number(2), app: "Notes", windowID: nil, follow: false),
            appState: appState
        )
        #expect(!appSticky.ok)
        #expect(appSticky.exitCode != 0)
        #expect(appSticky.stderr.contains("All Desktops"))

        let sameDesktopSticky = RaptoCommandExecutor.execute(
            .moveWindowToSpace(target: .number(1), app: nil, windowID: 601, follow: nil),
            appState: appState
        )
        #expect(!sameDesktopSticky.ok)
        #expect(sameDesktopSticky.exitCode != 0)
        #expect(initiatedMoves.isEmpty)

        let stickyURL = try #require(URL(string: "rapto://move-to-space/2"))
        #expect(!RaptoCommandExecutor.handleURL(stickyURL, appState: appState))

        // Non-sticky window with Accessibility permission OFF fails honestly for move-to-space, space switch, and off-desktop focus
        appState.spaceBarController.isOnAllDesktopsProvider = { _ in false }
        appState.spaceBarController.accessibilityTrustedProvider = { false }

        let moveNoAX = RaptoCommandExecutor.execute(
            .moveWindowToSpace(target: .number(2), app: nil, windowID: nil, follow: nil),
            appState: appState
        )
        #expect(!moveNoAX.ok && moveNoAX.exitCode != 0)
        #expect(moveNoAX.stderr.contains("Accessibility"))

        let switchNoAX = RaptoCommandExecutor.execute(.switchSpace(.number(2)), appState: appState)
        #expect(!switchNoAX.ok && switchNoAX.exitCode != 0)
        #expect(switchNoAX.stderr.contains("Accessibility"))

        appState.spaceBarController.switcherWindowsProvider = {
            [
                WindowSwitcherEntry(
                    window: stickyRef,
                    appName: "Notes",
                    spaceID: 102,
                    displayID: displayID,
                    desktopNumber: 2,
                    isFullScreen: false,
                    isOnCurrentDesktop: false,
                    displayName: screen.localizedName,
                    resolvedTitle: nil
                )
            ]
        }
        let focusOffDesktopNoAX = RaptoCommandExecutor.execute(.focusWindow(601), appState: appState)
        #expect(!focusOffDesktopNoAX.ok && focusOffDesktopNoAX.exitCode != 0)
        #expect(focusOffDesktopNoAX.stderr.contains("Accessibility"))
        #expect(initiatedMoves.isEmpty)
        #expect(initiatedSwitches.isEmpty)

        // With Accessibility ON and non-sticky window, move-to-space and switch-space succeed cleanly
        appState.spaceBarController.accessibilityTrustedProvider = { true }

        let moveOK = RaptoCommandExecutor.execute(
            .moveWindowToSpace(target: .number(2), app: nil, windowID: nil, follow: false),
            appState: appState
        )
        #expect(moveOK.ok && moveOK.exitCode == 0)
        #expect(initiatedMoves == [601])

        let switchOK = RaptoCommandExecutor.execute(.switchSpace(.number(2)), appState: appState)
        #expect(switchOK.ok && switchOK.exitCode == 0)
        #expect(initiatedSwitches == [102])
    }
}
