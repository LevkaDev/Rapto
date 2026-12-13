//
//  SpaceBarAndDragSnapTests.swift
//  RaptoTests
//
//  Regression tests for audit items #20 (fresh frontmost window on Desktops Bar glyph drag
//  without breaking bar stability or explicit --window moves), #21 (cross-display SnapZone
//  equality & coordinate updates), and #22 (persisted pendingRescale across Rapto restarts).
//

import Testing
import Foundation
import CoreGraphics
import AppKit
@testable import Rapto

@Suite("Desktops Bar & Drag to Snap")
@MainActor
struct SpaceBarAndDragSnapTests {

    private func makeDisplays(
        displayID: String = "display-1",
        space1Windows: [SpaceBarWindowRef],
        space2Windows: [SpaceBarWindowRef] = [],
        currentSpaceNumber: Int = 1
    ) -> [SpaceBarDisplay] {
        let icon = NSImage(size: NSSize(width: 16, height: 16))
        let space1Glyphs = space1Windows.isEmpty ? [] : [
            SpaceBarGlyph(
                pid: space1Windows[0].pid,
                bundleIdentifier: "com.apple.Safari",
                appName: space1Windows[0].ownerName,
                icon: icon,
                windows: space1Windows
            )
        ]
        let space2Glyphs = space2Windows.isEmpty ? [] : [
            SpaceBarGlyph(
                pid: space2Windows[0].pid,
                bundleIdentifier: "com.apple.Safari",
                appName: space2Windows[0].ownerName,
                icon: icon,
                windows: space2Windows
            )
        ]
        return [
            SpaceBarDisplay(
                id: displayID,
                spaces: [
                    SpaceBarSpace(
                        id: 101,
                        key: "space-1",
                        number: 1,
                        isCurrent: currentSpaceNumber == 1,
                        isFullScreen: false,
                        glyphs: space1Glyphs
                    ),
                    SpaceBarSpace(
                        id: 102,
                        key: "space-2",
                        number: 2,
                        isCurrent: currentSpaceNumber == 2,
                        isFullScreen: false,
                        glyphs: space2Glyphs
                    )
                ]
            )
        ]
    }

    // MARK: - #20: Desktops Bar glyph drag picks live frontmost window

    @Test("preferredGlyphDragWindow prefers focused window on space, then live z-order front, then fallback")
    func preferredGlyphDragWindowPriority() {
        let winA = SpaceBarWindowRef(windowID: 1001, pid: 777, title: "A", ownerName: "Safari")
        let winB = SpaceBarWindowRef(windowID: 1002, pid: 777, title: "B", ownerName: "Safari")

        #expect(SpaceBarController.preferredGlyphDragWindow(
            liveWindowsOnSpace: [winA, winB],
            focusedWindowID: 1002,
            fallback: winA
        )?.windowID == 1002)

        #expect(SpaceBarController.preferredGlyphDragWindow(
            liveWindowsOnSpace: [winB, winA],
            focusedWindowID: nil,
            fallback: winA
        )?.windowID == 1002)

        #expect(SpaceBarController.preferredGlyphDragWindow(
            liveWindowsOnSpace: [winB, winA],
            focusedWindowID: 9999,
            fallback: winA
        )?.windowID == 1002)

        #expect(SpaceBarController.preferredGlyphDragWindow(
            liveWindowsOnSpace: [],
            focusedWindowID: nil,
            fallback: winA
        )?.windowID == 1001)
    }

    @Test("UI glyph drag moves the live frontmost window across both orders and inactive desktops without breaking bar stability or explicit --window")
    func uiGlyphDragMovesFreshFrontmostWindow() {
        let controller = SpaceBarController()
        let winA = SpaceBarWindowRef(windowID: 1001, pid: 777, title: "Window A", ownerName: "Safari")
        let winB = SpaceBarWindowRef(windowID: 1002, pid: 777, title: "Window B", ownerName: "Safari")

        // Bar fingerprint remains identical across focus order flips [A, B] <-> [B, A] (no redraw flicker).
        let fpAB = SpaceBarController.snapshotFingerprint(of: makeDisplays(space1Windows: [winA, winB]), iconRevision: 0)
        let fpBA = SpaceBarController.snapshotFingerprint(of: makeDisplays(space1Windows: [winB, winA]), iconRevision: 0)
        #expect(fpAB == fpBA)

        // Cached bar glyph still holds [A, B].
        let staleGlyph = SpaceBarGlyph(
            pid: 777,
            bundleIdentifier: "com.apple.Safari",
            appName: "Safari",
            icon: NSImage(size: NSSize(width: 16, height: 16)),
            windows: [winA, winB]
        )

        var liveSpace1Order = [winB, winA]
        var liveSpace2Order: [SpaceBarWindowRef] = []
        var currentSpaceNumber = 1
        var focusedID: CGWindowID? = nil
        var movedWindowIDs: [CGWindowID] = []

        controller.snapshotProvider = {
            self.makeDisplays(
                space1Windows: liveSpace1Order,
                space2Windows: liveSpace2Order,
                currentSpaceNumber: currentSpaceNumber
            )
        }
        controller.focusedWindowIDProvider = { _ in focusedID }
        controller.accessibilityTrustedProvider = { true }
        controller.isOnAllDesktopsProvider = { _ in false }
        controller.liveWindowResolver = { preferred, _, _, _ in preferred }
        controller.moveInitiator = { window, _, _, _, _ in
            movedWindowIDs.append(window.windowID)
        }

        // Current desktop: live z-order [B, A] -> dragging glyph moves B (1002).
        controller.move(staleGlyph, from: 101, to: 102, displayID: "display-1", follow: false)
        #expect(movedWindowIDs == [1002])

        // Current desktop: raising A back in front [A, B] -> dragging same glyph moves A (1001).
        liveSpace1Order = [winA, winB]
        movedWindowIDs.removeAll()
        controller.move(staleGlyph, from: 101, to: 102, displayID: "display-1", follow: false)
        #expect(movedWindowIDs == [1001])

        // Current desktop: keyboard-focused window B wins even if z-order hasn't caught up yet.
        focusedID = 1002
        movedWindowIDs.removeAll()
        controller.move(staleGlyph, from: 101, to: 102, displayID: "display-1", follow: false)
        #expect(movedWindowIDs == [1002])

        // Inactive desktop: dragging from Desktop 2 (while on Desktop 1) uses Desktop 2's live z-order [B, A].
        currentSpaceNumber = 1
        focusedID = 1001 // focused on Desktop 1 must not override Desktop 2's z-order
        liveSpace1Order = []
        liveSpace2Order = [winB, winA]
        movedWindowIDs.removeAll()
        controller.move(staleGlyph, from: 102, to: 101, displayID: "display-1", follow: false)
        #expect(movedWindowIDs == [1002])

        // Explicit CLI --window must STILL move the requested window even if another window is frontmost.
        liveSpace1Order = [winB, winA]
        liveSpace2Order = []
        focusedID = 1002
        movedWindowIDs.removeAll()
        let explicitResult = controller.moveWindow(
            matchingApp: nil,
            windowID: 1001,
            to: .number(2),
            followOverride: false
        )
        if case .failure(let error) = explicitResult {
            Issue.record("Expected explicit --window move to succeed, got: \(error.message)")
        }
        #expect(movedWindowIDs == [1001])
    }

    // MARK: - #21: Cross-display SnapZone equality & coordinate updates

    @Test("Dragging directly from Zone 1 on Display 1 to a differently sized Zone 1 on Display 2 updates currentSnapZone")
    func crossDisplaySnapZoneUpdatesWithoutIntermediateGap() {
        let screenManager = ScreenManager()
        let service = DragSnapService(
            accessibilityService: AccessibilityService(),
            screenManager: screenManager,
            windowManager: WindowManager(),
            observeMouseEvents: false
        )

        let fullZone1 = SnapZone(edge: .layoutZone(0), resultFrame: CGRect(x: 0, y: 0, width: 1.0, height: 1.0))
        let halfZone1 = SnapZone(edge: .layoutZone(0), resultFrame: CGRect(x: 0, y: 0, width: 0.5, height: 1.0))

        // Enter Zone 1 (Full) on Display 1
        service.applyDetectedSnapZone(fullZone1, onScreenID: "display-1")
        #expect(service.currentDragScreenID == "display-1")
        #expect(service.currentSnapZone == fullZone1)

        // Move directly into Zone 1 (Left Half) on Display 2 without leaving a zone first
        #expect(DragSnapService.shouldUpdateCurrentSnapZone(
            previousZone: fullZone1,
            previousScreenID: "display-1",
            newZone: halfZone1,
            newScreenID: "display-2"
        ))
        service.applyDetectedSnapZone(halfZone1, onScreenID: "display-2")
        #expect(service.currentDragScreenID == "display-2")
        #expect(service.currentSnapZone == halfZone1)
        #expect(service.currentSnapZone?.resultFrame == CGRect(x: 0, y: 0, width: 0.5, height: 1.0))

        // Same zone & same display -> no redundant update
        #expect(!DragSnapService.shouldUpdateCurrentSnapZone(
            previousZone: halfZone1,
            previousScreenID: "display-2",
            newZone: halfZone1,
            newScreenID: "display-2"
        ))

        // Same edge & same relative frame on a different display -> still updates
        let leftEdge = SnapZone(edge: .left, resultFrame: CGRect(x: 0, y: 0, width: 0.5, height: 1.0))
        #expect(DragSnapService.shouldUpdateCurrentSnapZone(
            previousZone: leftEdge,
            previousScreenID: "display-1",
            newZone: leftEdge,
            newScreenID: "display-2"
        ))

        // Same screen & same edge index with updated coordinates -> updates
        let thirdZone1 = SnapZone(edge: .layoutZone(0), resultFrame: CGRect(x: 0, y: 0, width: 1.0 / 3.0, height: 1.0))
        service.applyDetectedSnapZone(thirdZone1, onScreenID: "display-2")
        #expect(service.currentSnapZone == thirdZone1)
    }

    // MARK: - #22: Persisted pendingRescale across Rapto restarts

    @Test("Deferred Drag to Snap resolution rescale survives a Rapto restart before returning to that desktop")
    func pendingRescaleSurvivesRestartAndAppliesOnDesktopReturn() throws {
        let screenManager = ScreenManager()
        let oldVisible = CGRect(x: 0, y: 30, width: 3840, height: 2130)
        let newVisible = CGRect(x: 0, y: 30, width: 2560, height: 1410)
        let oldLeftHalf = CGRect(x: 0, y: 30, width: 1920, height: 2130)

        let window = WindowInfo(
            windowID: 2001,
            ownerPID: 888,
            title: "Editor",
            ownerName: "Cursor",
            bundleIdentifier: "com.todesktop.230313mzl4w4u92",
            frame: oldLeftHalf
        )

        // Session 1: window snapped on Desktop A, user switches to Desktop B, display resolution changes.
        let service1 = DragSnapService(
            accessibilityService: AccessibilityService(),
            screenManager: screenManager,
            windowManager: WindowManager(),
            observeMouseEvents: false
        )
        service1.start(forScreenID: "display-1")
        service1.seedSnappedWindowForTesting(
            window: window,
            relativeFrame: CGRect(x: 0, y: 0, width: 0.5, height: 1.0),
            zoneFrame: oldLeftHalf,
            screenID: "display-1"
        )
        // Window is hidden on Desktop A while user is on Desktop B.
        service1.enumerateWindowsProvider = { [] }
        service1.rescaleSnappedWindows(forScreenID: "display-1", from: oldVisible, to: newVisible)
        #expect(service1.hasPendingRescales(forScreenID: "display-1"))

        // Persist snapped windows at the new resolution (simulating UserDefaults JSON on disk).
        let persistedRecords = service1.serializedSnappedWindows(visibleByScreen: ["display-1": newVisible])
        #expect(persistedRecords.count == 1)
        #expect(persistedRecords[0].pendingRescale == true)
        #expect(persistedRecords[0].visibleFrame == newVisible)
        let encoded = try JSONEncoder().encode(persistedRecords)
        let decoded = try JSONDecoder().decode([DragSnapService.SavedSnappedWindow].self, from: encoded)

        // Session 2: Rapto restarts at the SAME newVisible resolution before user visits Desktop A.
        let service2 = DragSnapService(
            accessibilityService: AccessibilityService(),
            screenManager: screenManager,
            windowManager: WindowManager(),
            observeMouseEvents: false
        )
        service2.start(forScreenID: "display-1")
        service2.restorePersistedSnappedWindows(
            decoded,
            liveWindowPIDs: [2001: 888],
            visibleByScreen: ["display-1": newVisible]
        )
        #expect(service2.hasPendingRescales(forScreenID: "display-1"))

        // User finally switches back to Desktop A -> window is moved to the rescaled target frame.
        var appliedFrames: [(CGWindowID, CGRect)] = []
        service2.enumerateWindowsProvider = { [window] }
        service2.setFrameHandler = { wid, frame in
            appliedFrames.append((wid, frame))
        }
        service2.applyPendingRescales(forScreenID: "display-1", allowDelayedRetry: false)

        #expect(appliedFrames.count == 1)
        #expect(appliedFrames[0].0 == 2001)
        #expect(appliedFrames[0].1 == persistedRecords[0].zoneFrame)
        #expect(!service2.hasPendingRescales(forScreenID: "display-1"))

        // Once applied, subsequent serialization clears pendingRescale.
        let afterApply = service2.serializedSnappedWindows(visibleByScreen: ["display-1": newVisible])
        #expect(afterApply.count == 1)
        #expect(afterApply[0].pendingRescale == nil)
    }

    @Test("Legacy persisted SavedSnappedWindow JSON without pendingRescale decodes cleanly")
    func legacyPersistedSnappedWindowDecodesCleanly() throws {
        let visible = CGRect(x: 0, y: 30, width: 2560, height: 1410)
        let changedVisible = CGRect(x: 0, y: 30, width: 1920, height: 1050)
        let zone = CGRect(x: 0, y: 30, width: 1280, height: 1410)

        // Legacy 6.9 payload omits "pendingRescale"
        let legacyJSON = """
        [
          {
            "windowID": 3001,
            "pid": 999,
            "screenID": "display-1",
            "zoneFrame": [[0, 30], [1280, 1410]],
            "snappedFrame": [[0, 30], [1280, 1410]],
            "sizeBefore": [800, 600],
            "visibleFrame": [[0, 30], [2560, 1410]]
          }
        ]
        """
        let decoded = try JSONDecoder().decode(
            [DragSnapService.SavedSnappedWindow].self,
            from: Data(legacyJSON.utf8)
        )
        #expect(decoded.count == 1)
        #expect(decoded[0].pendingRescale == nil)
        #expect(decoded[0].zoneFrame == zone)

        // Same resolution -> not pending
        let sameResService = DragSnapService(
            accessibilityService: AccessibilityService(),
            screenManager: ScreenManager(),
            windowManager: WindowManager(),
            observeMouseEvents: false
        )
        let resaveSame = sameResService.restorePersistedSnappedWindows(
            decoded,
            liveWindowPIDs: [3001: 999],
            visibleByScreen: ["display-1": visible]
        )
        #expect(!resaveSame)
        #expect(!sameResService.hasPendingRescales(forScreenID: "display-1"))

        // Resolution changed while Rapto was quit -> marked pending and requests resave
        let changedResService = DragSnapService(
            accessibilityService: AccessibilityService(),
            screenManager: ScreenManager(),
            windowManager: WindowManager(),
            observeMouseEvents: false
        )
        let resaveChanged = changedResService.restorePersistedSnappedWindows(
            decoded,
            liveWindowPIDs: [3001: 999],
            visibleByScreen: ["display-1": changedVisible]
        )
        #expect(resaveChanged)
        #expect(changedResService.hasPendingRescales(forScreenID: "display-1"))
    }
}
