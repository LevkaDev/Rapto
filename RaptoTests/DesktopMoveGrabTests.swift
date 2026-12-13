//
//  DesktopMoveGrabTests.swift
//  RaptoTests
//
//  Where the Desktops Bar takes hold of a window to move it to another desktop.
//

import ApplicationServices
import CoreGraphics
import Testing
@testable import Rapto

struct DesktopMoveGrabTests {

    @Test func guessedSpotsKeepTheOldOrderFirst() {
        let xs = SpaceBarController.guessedGrabXs(buttonsMaxX: 73, frameMinX: 0, frameMaxX: 1400)
        #expect(Array(xs.prefix(5)) == [700, 193, 273, 1250, 1340])
    }

    @Test func guessedSpotsStayBetweenTheButtonsAndTheRightEdge() {
        let xs = SpaceBarController.guessedGrabXs(buttonsMaxX: 1293, frameMinX: 1220, frameMaxX: 2620)
        #expect(!xs.isEmpty)
        #expect(xs.allSatisfy { $0 > 1293 + 4 && $0 < 2620 - 4 })
    }

    @Test func guessedSpotsAreSpreadApart() {
        let xs = SpaceBarController.guessedGrabXs(buttonsMaxX: 73, frameMinX: 0, frameMaxX: 1400)
        for (index, x) in xs.enumerated() {
            for other in xs[(index + 1)...] {
                #expect(abs(x - other) >= 24)
            }
        }
    }

    @Test func narrowWindowGivesFewerSpotsButNoneOutside() {
        // 300 pt wide: most spots fall on each other or outside
        let xs = SpaceBarController.guessedGrabXs(buttonsMaxX: 173, frameMinX: 100, frameMaxX: 400)
        #expect(xs.allSatisfy { $0 > 177 && $0 < 396 })
        #expect(Set(xs).count == xs.count)
    }

    @Test func windowThatCameAlongCountsAsFollowed() {
        let start = CGPoint(x: 100, y: 200)
        #expect(SpaceBarController.windowFollowed(from: start, to: CGPoint(x: 105, y: 205), dragOffset: 5))
        // Some windows move along one axis only at first
        #expect(SpaceBarController.windowFollowed(from: start, to: CGPoint(x: 100, y: 204), dragOffset: 5))
    }

    @Test func windowThatStayedDoesNotCountAsFollowed() {
        let start = CGPoint(x: 100, y: 200)
        #expect(!SpaceBarController.windowFollowed(from: start, to: start, dragOffset: 5))
        // Rounding of a frame that did not move
        #expect(!SpaceBarController.windowFollowed(from: start, to: CGPoint(x: 101, y: 200), dragOffset: 5))
    }

    @Test func smallShiftAfterAMoveIsUndone() {
        let origin = CGPoint(x: 1374, y: 34)
        #expect(SpaceBarController.isProbeShift(from: origin, to: CGPoint(x: 1379, y: 39)))
        #expect(SpaceBarController.isProbeShift(from: origin, to: CGPoint(x: 1374, y: 30)))
    }

    @Test func edgeDriftOnPrimaryDisplayIsUndone() {
        let start = CGRect(x: 6, y: 790, width: 1343, height: 786)
        let landed = start.offsetBy(dx: 2, dy: -20)
        let screen = CGRect(x: 0, y: 0, width: 3840, height: 1620)
        #expect(SpaceBarController.shouldRestoreMovePosition(
            original: start, dropped: landed, current: landed, screen: screen, mode: .dragSnap
        ))
    }

    @Test func smallDriftPastTheOutsideEdgeIsUndone() {
        let screen = CGRect(x: 0, y: 0, width: 3840, height: 1620)
        let start = CGRect(x: 6, y: 790, width: 1343, height: 786)
        let landed = start.offsetBy(dx: -12, dy: 4)
        #expect(SpaceBarController.shouldRestoreMovePosition(
            original: start, dropped: landed, current: landed, screen: screen, mode: .dragSnap
        ))
    }

    @Test func outsideDriftRequiresAnUnchangedDropOnTheOriginalScreen() {
        let screen = CGRect(x: 0, y: 0, width: 3840, height: 1620)
        let start = CGRect(x: 6, y: 790, width: 1343, height: 786)
        let landed = start.offsetBy(dx: -12, dy: 4)
        for earlier: CGRect? in [nil, start, landed.offsetBy(dx: 2, dy: 0)] {
            #expect(!SpaceBarController.shouldRestoreMovePosition(
                original: start, dropped: earlier, current: landed, screen: screen, mode: .dragSnap
            ))
        }
        for mode: TilingMode? in [.manualAssignment, .autoTiling, nil] {
            #expect(!SpaceBarController.shouldRestoreMovePosition(
                original: start, dropped: landed, current: landed, screen: screen, mode: mode
            ))
        }
        for moved in [landed.insetBy(dx: 0, dy: 1), start.offsetBy(dx: -19, dy: 0)] {
            #expect(!SpaceBarController.shouldRestoreMovePosition(
                original: start, dropped: moved, current: moved, screen: screen, mode: .dragSnap
            ))
        }
        #expect(!SpaceBarController.shouldRestoreMovePosition(
            original: landed, dropped: start, current: start, screen: screen, mode: .dragSnap
        ))
    }

    @Test func outsideDriftRespectsAdjacentDisplaysAndOffsetEdges() {
        let screen = CGRect(x: -1920, y: -1080, width: 1920, height: 1080)
        let right = CGRect(x: -508, y: -800, width: 500, height: 400)
        let above = CGRect(x: -1300, y: -1078, width: 500, height: 400)
        let bottom = CGRect(x: -1300, y: -402, width: 500, height: 400)
        for (start, landed, neighbor) in [
            (right, right.offsetBy(dx: 12, dy: 2), screen.offsetBy(dx: screen.width, dy: 0)),
            (above, above.offsetBy(dx: 0, dy: -5), screen.offsetBy(dx: 0, dy: -screen.height)),
            (bottom, bottom.offsetBy(dx: 1, dy: 8), screen.offsetBy(dx: 0, dy: screen.height))
        ] {
            #expect(SpaceBarController.shouldRestoreMovePosition(
                original: start, dropped: landed, current: landed, screen: screen, mode: TilingMode.none,
                otherScreens: [screen.offsetBy(dx: -screen.width, dy: 0)]
            ))
            #expect(!SpaceBarController.shouldRestoreMovePosition(
                original: start, dropped: landed, current: landed, screen: screen, mode: TilingMode.none,
                otherScreens: [neighbor]
            ))
        }
    }

    @Test func windowCenterMustStayOnTheOriginalDisplay() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let narrow = CGRect(x: 1, y: 200, width: 28, height: 500)
        let landed = narrow.offsetBy(dx: -16, dy: 0)
        #expect(!SpaceBarController.shouldRestoreMovePosition(
            original: narrow, dropped: landed, current: landed, screen: screen, mode: .dragSnap
        ))
    }

    @Test func edgeDriftOnOffsetDisplayIsUndone() {
        let start = CGRect(x: 3844, y: 122, width: 3364, height: 1432)
        let landed = start.offsetBy(dx: 25, dy: 4)
        let screen = CGRect(x: 3840, y: 118, width: 3440, height: 1440)
        #expect(SpaceBarController.shouldRestoreMovePosition(
            original: start, dropped: landed, current: landed, screen: screen, mode: .dragSnap
        ))
    }

    @Test func edgeDriftUsesRightAndBottomEdgesOnNegativeDisplays() {
        let screen = CGRect(x: -1920, y: -1080, width: 1920, height: 1080)
        let right = CGRect(x: -508, y: -800, width: 500, height: 400)
        let bottom = CGRect(x: -1400, y: -406, width: 500, height: 400)
        for (start, landed) in [(right, right.offsetBy(dx: -2, dy: 24)), (bottom, bottom.offsetBy(dx: -23, dy: -2))] {
            #expect(SpaceBarController.shouldRestoreMovePosition(
                original: start, dropped: landed, current: landed, screen: screen, mode: TilingMode.none
            ))
        }
    }

    @Test func edgeCorrectionDoesNotOverrideLayoutOrUnconfirmedDrop() {
        let start = CGRect(x: 6, y: 790, width: 1343, height: 786)
        let landed = start.offsetBy(dx: 2, dy: -20)
        let screen = CGRect(x: 0, y: 0, width: 3840, height: 1620)
        for mode: TilingMode? in [.manualAssignment, .autoTiling, nil] {
            #expect(!SpaceBarController.shouldRestoreMovePosition(
                original: start, dropped: landed, current: landed, screen: screen, mode: mode
            ))
        }
        for earlier: CGRect? in [nil, start, landed.offsetBy(dx: 0, dy: 5)] {
            #expect(!SpaceBarController.shouldRestoreMovePosition(
                original: start, dropped: earlier, current: landed, screen: screen, mode: .dragSnap
            ))
        }
    }

    @Test func changedSizeOrUnrelatedPositionIsLeftAlone() {
        let screen = CGRect(x: 0, y: 0, width: 3840, height: 1620)
        let start = CGRect(x: 6, y: 790, width: 1343, height: 786)
        for landed in [start, start.offsetBy(dx: 0, dy: -100), start.offsetBy(dx: 24, dy: -2),
                       start.offsetBy(dx: -9, dy: -20), start.insetBy(dx: 3, dy: 0)] {
            #expect(!SpaceBarController.shouldRestoreMovePosition(
                original: start, dropped: landed, current: landed, screen: screen, mode: .dragSnap
            ))
        }
        let middle = CGRect(x: 1374, y: 34, width: 640, height: 720)
        let placed = middle.offsetBy(dx: 20, dy: 0)
        #expect(!SpaceBarController.shouldRestoreMovePosition(
            original: middle, dropped: placed, current: placed, screen: screen, mode: .dragSnap
        ))
    }

    @Test func smallIntentionalMoveAfterDropIsPreserved() {
        let start = CGRect(x: 6, y: 790, width: 1343, height: 786)
        let placed = start.offsetBy(dx: 8, dy: 0)
        let screen = CGRect(x: 0, y: 0, width: 3840, height: 1620)
        #expect(!SpaceBarController.shouldRestoreMovePosition(
            original: start, dropped: start, current: placed, screen: screen, mode: .dragSnap
        ))
        for mode: TilingMode? in [.manualAssignment, .autoTiling, nil] {
            #expect(!SpaceBarController.shouldRestoreMovePosition(
                original: start, dropped: placed, current: placed, screen: screen, mode: mode
            ))
        }
    }

    @Test func smallProbeShiftStillWorksWithoutAnEarlySample() {
        let start = CGRect(x: 1374, y: 34, width: 640, height: 720)
        #expect(SpaceBarController.shouldRestoreMovePosition(
            original: start, dropped: nil, current: start.offsetBy(dx: 5, dy: 5),
            screen: CGRect(x: 0, y: 0, width: 3840, height: 1620), mode: .dragSnap
        ))
    }

    @Test func windowInItsPlaceOrPlacedElsewhereIsLeftAlone() {
        let origin = CGPoint(x: 1374, y: 34)
        #expect(!SpaceBarController.isProbeShift(from: origin, to: origin))
        // Put into a slot on the new desktop
        #expect(!SpaceBarController.isProbeShift(from: origin, to: CGPoint(x: 8, y: 34)))
        #expect(!SpaceBarController.isProbeShift(from: origin, to: CGPoint(x: 1374, y: 800)))
        #expect(!SpaceBarController.isProbeShift(from: origin, to: CGPoint(x: 1394, y: 34)))
    }

    @Test func spotUnderAnotherWindowIsNotUsed() {
        let app: pid_t = 100
        let indicator: pid_t = 200
        let windows: [(pid: pid_t, frame: CGRect)] = [
            (indicator, CGRect(x: 3700, y: 60, width: 120, height: 30)),
            (app, CGRect(x: 1374, y: 34, width: 2461, height: 1544))
        ]
        #expect(!SpaceBarController.windowIsOnTop(pid: app, at: CGPoint(x: 3775, y: 72), among: windows))
        #expect(SpaceBarController.windowIsOnTop(pid: app, at: CGPoint(x: 1571, y: 72), among: windows))
        #expect(!SpaceBarController.windowIsOnTop(pid: app, at: CGPoint(x: 10, y: 10), among: windows))
    }

    @Test func failedSpotIsReleasedJustAboveTheWindow() {
        let frame = CGRect(x: 1374, y: 34, width: 2461, height: 1544)
        #expect(SpaceBarController.releasePoint(for: CGPoint(x: 1571, y: 72), windowFrame: frame) == CGPoint(x: 1571, y: 30))
    }

    @Test func failedSpotIsNotReleasedAtAScreenEdge() {
        // A window at the very top of a display without a menu bar
        let top = CGRect(x: 400, y: 0, width: 800, height: 600)
        #expect(SpaceBarController.releasePoint(for: CGPoint(x: 600, y: 14), windowFrame: top) == CGPoint(x: 396, y: 14))
        let corner = CGRect(x: 0, y: 0, width: 800, height: 600)
        #expect(SpaceBarController.releasePoint(for: CGPoint(x: 600, y: 14), windowFrame: corner) == CGPoint(x: 600, y: 14))
    }

    @Test func controlsAreNeverGuessedAsTitleBar() {
        for role in ["AXButton", "AXTextField", "AXLink", "AXCheckBox", "AXPopUpButton", "AXTab"] {
            #expect(SpaceBarController.guessKind(forRole: role) == .control)
        }
    }

    @Test func pageComesBeforeContainers() {
        #expect(SpaceBarController.guessKind(forRole: "AXWebArea") == .page)
        // Hark answers "group" and Simplenote "split group" all along the title bar
        #expect(SpaceBarController.guessKind(forRole: "AXGroup") == .other)
        #expect(SpaceBarController.guessKind(forRole: "AXSplitGroup") == .other)
        #expect(SpaceBarController.guessKind(forRole: "AXStaticText") == .other)
    }

    @Test("A guessed first spot stays first and near duplicates of it are dropped")
    func probeOrderKeepsTheFirstSpotAndDropsItsNeighbours() {
        let first = CGPoint(x: 87, y: 51)
        let guesses = [CGPoint(x: 700, y: 51), CGPoint(x: 95, y: 51), CGPoint(x: 193, y: 51), CGPoint(x: 710, y: 51)]
        let order = SpaceBarController.probeOrder(first: first, then: guesses)
        #expect(order == [first, CGPoint(x: 700, y: 51), CGPoint(x: 193, y: 51)])
    }

    @Test("With nothing else to try the first spot is probed alone")
    func probeOrderWithoutGuesses() {
        #expect(SpaceBarController.probeOrder(first: CGPoint(x: 87, y: 51), then: []) == [CGPoint(x: 87, y: 51)])
    }

    @Test("After a spot failed, spots close to it are not tried again and the list is cut short")
    func fallbackOrderSkipsTheFailedSpotAndIsLimited() {
        let failed = CGPoint(x: 1920, y: 44)
        let candidates = [
            CGPoint(x: 88, y: 60), CGPoint(x: 1925, y: 50), CGPoint(x: 198, y: 60), CGPoint(x: 94, y: 44),
            CGPoint(x: 3776, y: 44), CGPoint(x: 278, y: 60), CGPoint(x: 3686, y: 44)
        ]
        let order = SpaceBarController.fallbackOrder(after: failed, candidates: candidates, limit: 3)
        #expect(order == [CGPoint(x: 88, y: 60), CGPoint(x: 198, y: 60), CGPoint(x: 3776, y: 44)])
    }

    @Test("With no other spot there is nothing to fall back on")
    func fallbackOrderWithoutCandidates() {
        #expect(SpaceBarController.fallbackOrder(after: CGPoint(x: 10, y: 10), candidates: [], limit: 5).isEmpty)
    }

    // MARK: - Structural empty-gap finder

    @Test("Empty gap finder picks the widest gap between tabs and right-side buttons first")
    func emptyGapMidpointsFindsWidestOpenStretch() {
        let frame = CGRect(x: 0, y: 34, width: 1400, height: 900)
        let rowY: CGFloat = 50
        let obstacles: [CGRect] = [
            CGRect(x: 12, y: 44, width: 60, height: 14),     // traffic lights
            CGRect(x: 80, y: 40, width: 620, height: 26),    // tabs
            CGRect(x: 706, y: 42, width: 26, height: 22),    // "+" new tab button
            CGRect(x: 1260, y: 42, width: 124, height: 24),  // profile / toolbar icons
            // Obstacle on another row far below should be ignored
            CGRect(x: 740, y: 90, width: 500, height: 30)
        ]

        let gaps = DesktopMoveGrabPlanner.emptyGapMidpoints(in: frame, rowY: rowY, obstacles: obstacles)
        #expect(!gaps.isEmpty)
        // Widest gap lies between x = 738 (732+6) and x = 1254 (1260-6), midpoint ~996
        let best = gaps[0]
        #expect(best.y == rowY)
        #expect(best.x > 950 && best.x < 1040)
    }

    @Test("Empty gap finder sorts multiple gaps widest first and skips tight gaps")
    func emptyGapMidpointsSortsWidestFirst() {
        let frame = CGRect(x: 100, y: 34, width: 1000, height: 700)
        let obstacles: [CGRect] = [
            CGRect(x: 100, y: 44, width: 200, height: 20),   // 100..300
            CGRect(x: 400, y: 44, width: 100, height: 20),   // 400..500 (gap ~88pt at 350)
            CGRect(x: 520, y: 44, width: 100, height: 20),   // 520..620 (tight 8pt gap -> skipped)
            CGRect(x: 1000, y: 44, width: 100, height: 20),  // 1000..1100 (wide ~368pt gap at 810)
        ]

        let gaps = DesktopMoveGrabPlanner.emptyGapMidpoints(in: frame, rowY: 54, obstacles: obstacles)
        #expect(gaps.count == 2)
        #expect(abs(gaps[0].x - 810) < 2)
        #expect(abs(gaps[1].x - 350) < 2)
    }

    @Test("Empty gap finder returns empty when controls fill the entire row")
    func emptyGapMidpointsWhenRowIsFull() {
        let frame = CGRect(x: 0, y: 34, width: 400, height: 600)
        let obstacles = [CGRect(x: 0, y: 40, width: 400, height: 24)]
        #expect(DesktopMoveGrabPlanner.emptyGapMidpoints(in: frame, rowY: 50, obstacles: obstacles).isEmpty)
    }

    // MARK: - Multi-row title bar & width-adaptive sweep

    @Test("Buttonless windows still produce multi-row title-bar scan bands")
    func titleBarRowsWorkWithoutTrafficLights() {
        let frame = CGRect(x: 0, y: 34, width: 1200, height: 800)
        let rows = DesktopMoveGrabPlanner.titleBarRows(for: frame, buttonFrame: nil)
        #expect(rows.count == 3)
        #expect(rows[0] == 50) // minY + 16
        #expect(rows[1] == 39) // minY + 5 hairline strip
        #expect(rows[2] == 68) // minY + 34 lower toolbar row
    }

    @Test("Compact windows skip the lower toolbar row and keep rows distinct")
    func titleBarRowsRespectWindowHeight() {
        let short = CGRect(x: 0, y: 34, width: 400, height: 120)
        let button = CGRect(x: 54, y: 42, width: 14, height: 14) // midY = 49
        let rows = DesktopMoveGrabPlanner.titleBarRows(for: short, buttonFrame: button)
        #expect(rows == [49, 39])
    }

    @Test("Adaptive X sweep covers an ultrawide window across its full width")
    func adaptiveXsCoversUltrawideEvenly() {
        let ultrawide = CGRect(x: 0, y: 34, width: 3840, height: 1580)
        let xs = DesktopMoveGrabPlanner.adaptiveXs(in: ultrawide, buttonsMaxX: 74)
        // Must have candidates in all four horizontal quarters
        #expect(xs.contains { $0 < 960 })
        #expect(xs.contains { $0 >= 960 && $0 < 1920 })
        #expect(xs.contains { $0 >= 1920 && $0 < 2880 })
        #expect(xs.contains { $0 >= 2880 })
        // Spread at least 24 pt apart
        for (i, x) in xs.enumerated() {
            for other in xs[(i + 1)...] {
                #expect(abs(x - other) >= 24)
            }
        }
    }

    @Test("Adaptive X sweep works for buttonless windows too")
    func adaptiveXsWorksWithoutButtons() {
        let frame = CGRect(x: 200, y: 34, width: 1000, height: 700)
        let xs = DesktopMoveGrabPlanner.adaptiveXs(in: frame, buttonsMaxX: nil)
        #expect(!xs.isEmpty)
        #expect(xs.allSatisfy { $0 > frame.minX + 12 && $0 < frame.maxX - 4 })
    }

    // MARK: - Ancestor-aware hit classification & tier ordering

    @Test("Group or text nested inside a button or tab is rejected as a control")
    func nestedControlAncestorsAreRejected() {
        // Real Phi pattern: AXGroup < AXButton < AXSplitGroup < AXWindow
        let phiButtonChild: [(String, String?)] = [
            ("AXGroup", nil), ("AXButton", nil), ("AXSplitGroup", nil), ("AXWindow", nil)
        ]
        #expect(DesktopMoveGrabPlanner.classifyHitChain(phiButtonChild) == .control)

        let tabLabel: [(String, String?)] = [
            ("AXStaticText", nil), ("AXRadioButton", "AXTabButton"), ("AXTabGroup", nil), ("AXWindow", nil)
        ]
        #expect(DesktopMoveGrabPlanner.classifyHitChain(tabLabel) == .control)

        let genericTabButton: [(String, String?)] = [
            ("AXGroup", "AXTabButton"), ("AXWindow", nil)
        ]
        #expect(DesktopMoveGrabPlanner.classifyHitChain(genericTabButton) == .control)
    }

    @Test("Native chrome, non-web containers, web content and scroll areas map to distinct tiers")
    func hitChainsClassifyIntoPriorityTiers() {
        #expect(GrabHitTier.chrome < .container)
        #expect(GrabHitTier.container < .webContent)
        #expect(GrabHitTier.webContent < .fallback)
        #expect(GrabHitTier.fallback < .control)

        #expect(DesktopMoveGrabPlanner.classifyHitChain([("AXWindow", nil)]) == .chrome)
        #expect(DesktopMoveGrabPlanner.classifyHitChain([("AXToolbar", nil), ("AXWindow", nil)]) == .chrome)
        #expect(DesktopMoveGrabPlanner.classifyHitChain([("AXGroup", nil), ("AXToolbar", nil), ("AXWindow", nil)]) == .chrome)
        #expect(DesktopMoveGrabPlanner.classifyHitChain([("AXStaticText", nil), ("AXWindow", nil)]) == .chrome)

        // Native container outside AXWebArea (Electron -webkit-app-region: drag, Yab / Hark / Simplenote)
        #expect(DesktopMoveGrabPlanner.classifyHitChain([("AXGroup", nil), ("AXWindow", nil)]) == .container)
        #expect(DesktopMoveGrabPlanner.classifyHitChain([("AXSplitGroup", nil), ("AXWindow", nil)]) == .container)

        // Inside AXWebArea (Electron -webkit-app-region: no-drag or full-DOM title bar like Vivaldi)
        #expect(DesktopMoveGrabPlanner.classifyHitChain([("AXGroup", nil), ("AXWebArea", nil), ("AXWindow", nil)]) == .webContent)
        #expect(DesktopMoveGrabPlanner.classifyHitChain([("AXWebArea", nil), ("AXWindow", nil)]) == .webContent)

        // Scroll area is fallback-only
        #expect(DesktopMoveGrabPlanner.classifyHitChain([("AXScrollArea", nil), ("AXSplitGroup", nil), ("AXWindow", nil)]) == .fallback)
    }

    @Test("Web-drawn tabs inside AXWebArea are rejected as controls while tab-bar headers stay eligible")
    func webTabDOMClassesAreRejectedAsControls() {
        // Real TradingView pattern: tab rendered as AXGroup/AXApplicationGroup with DOM class "tab"
        let tradingViewTab: [DesktopMoveAXNode] = [
            DesktopMoveAXNode(role: "AXGroup", subrole: nil, domClasses: ["tab-title"]),
            DesktopMoveAXNode(role: "AXGroup", subrole: "AXApplicationGroup", domClasses: ["tab", "active"]),
            DesktopMoveAXNode(role: "AXGroup", subrole: "AXLandmarkBanner", domClasses: ["header"]),
            DesktopMoveAXNode(role: "AXWebArea", subrole: nil, domClasses: []),
            DesktopMoveAXNode(role: "AXWindow", subrole: "AXStandardWindow", domClasses: [])
        ]
        #expect(DesktopMoveGrabPlanner.classifyHitNodes(tradingViewTab) == .control)

        // Direct hit on the tab container itself
        let tabDirect = Array(tradingViewTab.dropFirst())
        #expect(DesktopMoveGrabPlanner.classifyHitNodes(tabDirect) == .control)

        // Empty web header or tab-bar wrapper (NOT an individual tab) remains webContent
        let webHeader: [DesktopMoveAXNode] = [
            DesktopMoveAXNode(role: "AXGroup", subrole: "AXLandmarkBanner", domClasses: ["header", "tab-bar", "tabs"]),
            DesktopMoveAXNode(role: "AXWebArea", subrole: nil, domClasses: []),
            DesktopMoveAXNode(role: "AXWindow", subrole: "AXStandardWindow", domClasses: [])
        ]
        #expect(DesktopMoveGrabPlanner.classifyHitNodes(webHeader) == .webContent)

        // Electron -webkit-app-region: drag hit bypasses AXWebArea completely -> native container tier
        let electronDragZone: [DesktopMoveAXNode] = [
            DesktopMoveAXNode(role: "AXGroup", subrole: nil, domClasses: ["View"]),
            DesktopMoveAXNode(role: "AXGroup", subrole: nil, domClasses: ["View"]),
            DesktopMoveAXNode(role: "AXWindow", subrole: "AXStandardWindow", domClasses: [])
        ]
        #expect(DesktopMoveGrabPlanner.classifyHitNodes(electronDragZone) == .container)
    }

    @Test("Full-window AXTextArea canvas (e.g. Warp) falls back to probing only inside the traffic-light title-bar band")
    func fullWindowTextCanvasFallsBackSafelyWithinTitleBarBand() {
        let windowFrame = CGRect(x: 10, y: 807, width: 1341, height: 782)
        let buttonFrame = CGRect(x: 61, y: 822.2, width: 16, height: 16) // midY = 830.2, maxY = 838.2
        let warpCanvas: [DesktopMoveAXNode] = [
            DesktopMoveAXNode(role: "AXTextArea", frame: windowFrame),
            DesktopMoveAXNode(role: "AXWindow", subrole: "AXStandardWindow", frame: windowFrame)
        ]

        // Level with traffic lights and top hairline strip -> eligible as lowest-priority .fallback
        #expect(
            DesktopMoveGrabPlanner.classifyHitNodes(
                warpCanvas, windowFrame: windowFrame, buttonFrame: buttonFrame,
                hitPoint: CGPoint(x: 711, y: 830.2)
            ) == .fallback
        )
        #expect(
            DesktopMoveGrabPlanner.classifyHitNodes(
                warpCanvas, windowFrame: windowFrame, buttonFrame: buttonFrame,
                hitPoint: CGPoint(x: 711, y: 812)
            ) == .fallback
        )

        // Below the traffic-light band (terminal body) -> stays .control
        #expect(
            DesktopMoveGrabPlanner.classifyHitNodes(
                warpCanvas, windowFrame: windowFrame, buttonFrame: buttonFrame,
                hitPoint: CGPoint(x: 711, y: 841)
            ) == .control
        )

        // Frameless text window without traffic lights -> stays .control
        #expect(
            DesktopMoveGrabPlanner.classifyHitNodes(
                warpCanvas, windowFrame: windowFrame, buttonFrame: nil,
                hitPoint: CGPoint(x: 711, y: 830.2)
            ) == .control
        )

        // Normal editor AXTextArea starting below a native title bar -> stays .control
        let normalEditor: [DesktopMoveAXNode] = [
            DesktopMoveAXNode(role: "AXTextArea", frame: CGRect(x: 10, y: 835, width: 1341, height: 754)),
            DesktopMoveAXNode(role: "AXWindow", subrole: "AXStandardWindow", frame: windowFrame)
        ]
        #expect(
            DesktopMoveGrabPlanner.classifyHitNodes(
                normalEditor, windowFrame: windowFrame, buttonFrame: buttonFrame,
                hitPoint: CGPoint(x: 711, y: 830.2)
            ) == .control
        )

        // Full-window AXTextArea inside AXWebArea -> stays .control
        let webTextArea: [DesktopMoveAXNode] = [
            DesktopMoveAXNode(role: "AXTextArea", frame: windowFrame),
            DesktopMoveAXNode(role: "AXWebArea"),
            DesktopMoveAXNode(role: "AXWindow", subrole: "AXStandardWindow", frame: windowFrame)
        ]
        #expect(
            DesktopMoveGrabPlanner.classifyHitNodes(
                webTextArea, windowFrame: windowFrame, buttonFrame: buttonFrame,
                hitPoint: CGPoint(x: 711, y: 830.2)
            ) == .control
        )

        // Real control nested inside full-window canvas -> stays .control
        let buttonInCanvas: [DesktopMoveAXNode] = [
            DesktopMoveAXNode(role: "AXButton", subrole: "AXCloseButton"),
            DesktopMoveAXNode(role: "AXTextArea", frame: windowFrame),
            DesktopMoveAXNode(role: "AXWindow", subrole: "AXStandardWindow", frame: windowFrame)
        ]
        #expect(
            DesktopMoveGrabPlanner.classifyHitNodes(
                buttonInCanvas, windowFrame: windowFrame, buttonFrame: buttonFrame,
                hitPoint: CGPoint(x: 29, y: 830.2)
            ) == .control
        )

        // Direct helper check: non-AXTextArea or partial-width/height text areas never qualify
        #expect(DesktopMoveGrabPlanner.isFullWindowTextCanvas(role: "AXTextArea", nodeFrame: windowFrame, windowFrame: windowFrame))
        #expect(!DesktopMoveGrabPlanner.isFullWindowTextCanvas(role: "AXTextField", nodeFrame: windowFrame, windowFrame: windowFrame))
        #expect(!DesktopMoveGrabPlanner.isFullWindowTextCanvas(
            role: "AXTextArea",
            nodeFrame: CGRect(x: 10, y: 807, width: 600, height: 782),
            windowFrame: windowFrame
        ))
        #expect(!DesktopMoveGrabPlanner.isFullWindowTextCanvas(
            role: "AXTextArea",
            nodeFrame: CGRect(x: 10, y: 807, width: 1341, height: 40),
            windowFrame: windowFrame
        ))
    }

    @Test("Candidate prioritization orders chrome, non-web containers, web content, then fallback and skips controls")
    func prioritizeCandidatesOrdersByTierAndDropsDuplicates() {
        // Simulates TradingView / Orca: btn+10 (.webContent) appears before empty drag header (.container)
        let candidates: [(CGPoint, GrabHitTier)] = [
            (CGPoint(x: 91, y: 50), .webContent),
            (CGPoint(x: 150, y: 50), .fallback),
            (CGPoint(x: 200, y: 50), .control),
            (CGPoint(x: 713, y: 50), .container),
            (CGPoint(x: 400, y: 50), .chrome),
            (CGPoint(x: 408, y: 52), .chrome), // duplicate of 400
            (CGPoint(x: 500, y: 50), .container),
        ]

        let ordered = DesktopMoveGrabPlanner.prioritizeCandidates(
            candidates,
            excluding: [CGPoint(x: 505, y: 50)],
            limit: 5
        )
        #expect(ordered == [
            CGPoint(x: 400, y: 50),  // .chrome
            CGPoint(x: 713, y: 50),  // .container (beats earlier .webContent!)
            CGPoint(x: 91, y: 50),   // .webContent
            CGPoint(x: 150, y: 50),  // .fallback
        ])
    }

    // MARK: - Per-app relative grab anchor memory

    @Test("Anchor near traffic lights resolves accurately after window moves and resizes")
    func anchorFromButtonsSurvivesMoveAndResize() {
        var memory = DesktopMoveGrabMemory()
        let initialFrame = CGRect(x: 100, y: 34, width: 1000, height: 700)
        let initialButtons = CGRect(x: 158, y: 44, width: 14, height: 14) // maxX = 172, midY = 51
        memory.remember(point: CGPoint(x: 220, y: 51), in: initialFrame, buttonFrame: initialButtons, for: "app.example.orca")

        #expect(memory.anchor(for: "app.example.orca") == .fromButtons(dx: 48, dy: 0))

        let movedFrame = CGRect(x: 1800, y: 80, width: 1600, height: 1100)
        let movedButtons = CGRect(x: 1858, y: 90, width: 14, height: 14) // maxX = 1872, midY = 97
        let resolved = memory.resolve(for: "app.example.orca", in: movedFrame, buttonFrame: movedButtons)
        #expect(resolved == CGPoint(x: 1920, y: 97))
    }

    @Test("Anchor near the right edge stays anchored to the right side when window widens")
    func anchorFromRightStaysAnchoredToRightEdge() {
        var memory = DesktopMoveGrabMemory()
        let narrow = CGRect(x: 0, y: 34, width: 1000, height: 700)
        memory.remember(point: CGPoint(x: 940, y: 48), in: narrow, buttonFrame: nil, for: "app.example.browser")

        #expect(memory.anchor(for: "app.example.browser") == .fromRight(dx: -60, dy: 14))

        let wide = CGRect(x: 0, y: 34, width: 3840, height: 1500)
        #expect(memory.resolve(for: "app.example.browser", in: wide, buttonFrame: nil) == CGPoint(x: 3780, y: 48))
    }

    @Test("Proportional anchor scales with window width and invalidation clears memory")
    func proportionalAnchorAndInvalidation() {
        var memory = DesktopMoveGrabMemory()
        let frame = CGRect(x: 0, y: 34, width: 1000, height: 700)
        memory.remember(point: CGPoint(x: 500, y: 46), in: frame, buttonFrame: nil, for: "app.example.web")

        let doubled = CGRect(x: 200, y: 34, width: 2000, height: 700)
        #expect(memory.resolve(for: "app.example.web", in: doubled, buttonFrame: nil) == CGPoint(x: 1200, y: 46))

        memory.invalidate(for: "app.example.web")
        #expect(memory.resolve(for: "app.example.web", in: doubled, buttonFrame: nil) == nil)
    }

    @Test("Cached anchor is rejected when a tiny window would land it on the traffic lights")
    func cachedAnchorRejectsOverlapWithTrafficLights() {
        var memory = DesktopMoveGrabMemory()
        let wide = CGRect(x: 0, y: 34, width: 1200, height: 700)
        memory.remember(point: CGPoint(x: 1120, y: 50), in: wide, buttonFrame: CGRect(x: 58, y: 43, width: 14, height: 14), for: "app.example.tight")

        // On a 120pt-wide window, maxX - 80 = 40 lands right on the traffic lights (maxX = 72)
        let tiny = CGRect(x: 0, y: 34, width: 120, height: 300)
        let buttons = CGRect(x: 58, y: 43, width: 14, height: 14)
        #expect(memory.resolve(for: "app.example.tight", in: tiny, buttonFrame: buttons) == nil)
    }

    @Test("Failed carry anchors are remembered, track window moves, invalidate cache and clear on success")
    func failedCarryMemoryExcludesBadSpotsAndClearsOnSuccess() {
        var memory = DesktopMoveGrabMemory()
        let appKey = "com.tradingview.tradingviewapp.desktop"
        let frame = CGRect(x: 9, y: 803, width: 1343, height: 786)
        let buttons = CGRect(x: 65, y: 812, width: 16, height: 16) // maxX = 81, midY = 820
        let tabSpot = CGPoint(x: 91, y: 820)
        let headerSpot = CGPoint(x: 713.5, y: 820)

        memory.remember(point: tabSpot, in: frame, buttonFrame: buttons, for: appKey)
        #expect(memory.resolve(for: appKey, in: frame, buttonFrame: buttons) == tabSpot)

        // Carry failed at tabSpot -> positive cache is invalidated and tabSpot is marked rejected
        memory.rememberFailedCarry(point: tabSpot, in: frame, buttonFrame: buttons, for: appKey)
        #expect(memory.resolve(for: appKey, in: frame, buttonFrame: buttons) == nil)
        #expect(memory.isRejected(tabSpot, for: appKey, in: frame, buttonFrame: buttons))
        #expect(memory.isRejected(CGPoint(x: 100, y: 820), for: appKey, in: frame, buttonFrame: buttons))
        #expect(!memory.isRejected(headerSpot, for: appKey, in: frame, buttonFrame: buttons))

        // Rejection follows the window when it moves to another position
        let movedFrame = CGRect(x: 509, y: 103, width: 1343, height: 786)
        let movedButtons = CGRect(x: 565, y: 112, width: 16, height: 16)
        let movedRejected = memory.rejectedPoints(for: appKey, in: movedFrame, buttonFrame: movedButtons)
        #expect(movedRejected == [CGPoint(x: 591, y: 120)])

        // Clearing rejections after a successful carry resets the list
        memory.clearRejections(for: appKey)
        #expect(memory.rejectedPoints(for: appKey, in: frame, buttonFrame: buttons).isEmpty)
    }

    // MARK: - Inward drag, dual CG+AX detection, raise check & safer release

    @Test("Probe drag moves inward horizontally so right-edge spots are never clipped")
    func probeDragTargetMovesInward() {
        let frame = CGRect(x: 0, y: 34, width: 1000, height: 700)
        let leftSpot = CGPoint(x: 120, y: 50)
        let rightSpot = CGPoint(x: 960, y: 50)

        #expect(DesktopMoveGrabPlanner.probeDragTarget(from: leftSpot, windowFrame: frame, offset: 14) == CGPoint(x: 134, y: 64))
        #expect(DesktopMoveGrabPlanner.probeDragTarget(from: rightSpot, windowFrame: frame, offset: 14) == CGPoint(x: 946, y: 64))
    }

    @Test("Dual follow check succeeds when Core Graphics moves even if AX stays stale")
    func didWindowFollowUsesEitherAXOrCG() {
        let start = CGPoint(x: 100, y: 34)
        // Stale AX, moved CG (e.g. Wine / Java / lagging Electron)
        #expect(DesktopMoveGrabPlanner.didWindowFollow(
            beforeAX: start, nowAX: start,
            beforeCG: start, nowCG: CGPoint(x: 105, y: 39),
            dragOffset: 14
        ))
        // 14 pt drag with 9 pt app threshold -> 5 pt movement still passes (threshold capped at 4)
        #expect(DesktopMoveGrabPlanner.didWindowFollow(
            beforeAX: start, nowAX: CGPoint(x: 105, y: 34),
            beforeCG: nil, nowCG: nil,
            dragOffset: 14
        ))
        // 1-2 pt rounding jitter on both still fails
        #expect(!DesktopMoveGrabPlanner.didWindowFollow(
            beforeAX: start, nowAX: CGPoint(x: 101, y: 35),
            beforeCG: start, nowCG: CGPoint(x: 102, y: 34),
            dragOffset: 14
        ))
    }

    @Test("Multi-point raise check spans left, center and right of the top strip")
    func raiseCheckPointsCoverThreeHorizontalZones() {
        let frame = CGRect(x: 100, y: 34, width: 1000, height: 700)
        let points = DesktopMoveGrabPlanner.raiseCheckPoints(for: frame)
        #expect(points.count == 3)
        #expect(points == [CGPoint(x: 600, y: 44), CGPoint(x: 140, y: 44), CGPoint(x: 1060, y: 44)])
    }

    @Test("Release point escapes right when a window sits at top-left (0, 0) on a display")
    func releasePointEscapesRightWhenParkedAtTopLeftCorner() {
        let cornerWindow = CGRect(x: 0, y: 0, width: 800, height: 600)
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let release = DesktopMoveGrabPlanner.releasePoint(
            for: CGPoint(x: 300, y: 14),
            windowFrame: cornerWindow,
            screenBounds: display
        )
        #expect(release == CGPoint(x: 804, y: 14))
    }

    @Test("A 14 pt stage-1 probe shift is still restored cleanly")
    func stageOneProbeShiftIsUndone() {
        let origin = CGPoint(x: 1374, y: 34)
        #expect(SpaceBarController.isProbeShift(from: origin, to: CGPoint(x: 1388, y: 48)))
    }

    @Test("Dock layer-20 and system overlays do not count as covering app title bars")
    func blockingWindowFiltersSystemOverlaysAndKeepsAppAndFloatingWindows() {
        let own: pid_t = 999
        // Real bug observed on macOS 26: Dock owns a full-screen layer-20 window
        #expect(!DesktopMoveGrabPlanner.isBlockingWindow(layer: 20, owner: "Dock", alpha: 1, pid: 100, ownPID: own))
        #expect(!DesktopMoveGrabPlanner.isBlockingWindow(layer: 24, owner: "Window Server", alpha: 1, pid: 101, ownPID: own))
        #expect(!DesktopMoveGrabPlanner.isBlockingWindow(layer: 25, owner: "Control Center", alpha: 1, pid: 102, ownPID: own))
        #expect(!DesktopMoveGrabPlanner.isBlockingWindow(layer: -2147483623, owner: "Wallpaper", alpha: 1, pid: 103, ownPID: own))
        #expect(!DesktopMoveGrabPlanner.isBlockingWindow(layer: 0, owner: "Dock", alpha: 1, pid: 100, ownPID: own))
        #expect(!DesktopMoveGrabPlanner.isBlockingWindow(layer: 0, owner: "Rapto", alpha: 1, pid: own, ownPID: own))
        #expect(!DesktopMoveGrabPlanner.isBlockingWindow(layer: 0, owner: "Spotify", alpha: 0, pid: 200, ownPID: own))

        // Normal app windows (layer 0) and floating PiP/palettes (layer 3..8) still count
        #expect(DesktopMoveGrabPlanner.isBlockingWindow(layer: 0, owner: "Spotify", alpha: 1, pid: 200, ownPID: own))
        #expect(DesktopMoveGrabPlanner.isBlockingWindow(layer: 3, owner: "Phi", alpha: 1, pid: 201, ownPID: own))
    }

    // MARK: - App Nap wake & Core Graphics fallback

    @Test("Cached button-relative anchor falls back to frame-relative coordinates when AX buttons are unavailable")
    func cachedAnchorResolvesWithoutAXButtonsDuringAppNapWake() {
        var memory = DesktopMoveGrabMemory()
        let frame = CGRect(x: 8, y: 34, width: 1342, height: 753)
        let buttons = CGRect(x: 64, y: 43, width: 14, height: 14) // maxX = 78, midY = 50
        memory.remember(point: CGPoint(x: 88, y: 50), in: frame, buttonFrame: buttons, for: "net.whatsapp.WhatsApp")

        #expect(memory.anchor(for: "net.whatsapp.WhatsApp") == .fromButtons(dx: 10, dy: 0))
        // Even with buttonFrame == nil (App Nap CG fallback), the cached grab point still resolves!
        #expect(memory.resolve(for: "net.whatsapp.WhatsApp", in: frame, buttonFrame: nil) == CGPoint(x: 88, y: 50))

        memory.invalidate(for: "net.whatsapp.WhatsApp")
        #expect(memory.resolve(for: "net.whatsapp.WhatsApp", in: frame, buttonFrame: nil) == nil)
    }

    @Test("Core Graphics fallback spots keep clear of macOS traffic lights and honor cached spot first")
    func cgFallbackSpotsStayClearOfTrafficLightsAndPrioritizeCache() {
        let frame = CGRect(x: 8, y: 34, width: 1342, height: 753)
        let cached = CGPoint(x: 88, y: 50)
        let spots = DesktopMoveGrabPlanner.cgFallbackSpots(in: frame, cachedPoint: cached, limit: 6)

        #expect(!spots.isEmpty)
        #expect(spots[0] == cached)
        #expect(spots.count <= 6)
        // All spots stay inside the title bar and clear of the traffic-light zone (8...90)
        for spot in spots {
            #expect(frame.contains(spot))
            #expect(spot.x >= frame.minX + 80)
            #expect(spot.y <= frame.minY + DesktopMoveGrabPlanner.maxTitleBarHeight)
        }
        // Excluded spots are omitted
        let filtered = DesktopMoveGrabPlanner.cgFallbackSpots(in: frame, excluding: [spots[1]], limit: 6)
        #expect(!filtered.contains(where: { abs($0.x - spots[1].x) < 24 && abs($0.y - spots[1].y) < 24 }))
    }

    @Test("Core Graphics fallback still produces draggable spots on narrow windows")
    func cgFallbackSpotsWorkOnNarrowWindows() {
        let narrow = CGRect(x: 200, y: 34, width: 160, height: 400)
        let spots = DesktopMoveGrabPlanner.cgFallbackSpots(in: narrow, limit: 4)
        #expect(!spots.isEmpty)
        #expect(spots.allSatisfy { narrow.contains($0) })
    }

    @Test("Quick AX probe distinguishes waking App-Napped apps from awake non-AX apps")
    func classifyQuickAXProbeSeparatesWakingFromUnavailable() {
        #expect(
            DesktopMoveGrabPlanner.classifyQuickAXProbe(
                error: .success, waited: 0.004, timeout: 0.15, foundWindow: true
            ) == .ready
        )
        // Catalyst / App-Napped app stalls for the full short timeout -> waking
        #expect(
            DesktopMoveGrabPlanner.classifyQuickAXProbe(
                error: .cannotComplete, waited: 0.15, timeout: 0.15, foundWindow: false
            ) == .waking
        )
        #expect(
            DesktopMoveGrabPlanner.classifyQuickAXProbe(
                error: .cannotComplete, waited: 0.13, timeout: 0.15, foundWindow: false
            ) == .waking
        )
        // Awake non-AX app answers right away with empty windows or unsupported -> unavailable (no wait)
        #expect(
            DesktopMoveGrabPlanner.classifyQuickAXProbe(
                error: .success, waited: 0.003, timeout: 0.15, foundWindow: false
            ) == .unavailable
        )
        #expect(
            DesktopMoveGrabPlanner.classifyQuickAXProbe(
                error: .cannotComplete, waited: 0.002, timeout: 0.15, foundWindow: false
            ) == .unavailable
        )
        #expect(
            DesktopMoveGrabPlanner.classifyQuickAXProbe(
                error: .attributeUnsupported, waited: 0.002, timeout: 0.15, foundWindow: false
            ) == .unavailable
        )
    }

    @Test("Waking apps get an extended raise budget and periodic nudges while awake apps add zero delay")
    func wakeDeadlineNudgesAndWaitDecisions() {
        #expect(DesktopMoveGrabPlanner.raiseDeadlineDuration(axOutcome: .ready) == DesktopMoveGrabPlanner.normalRaiseDeadline)
        #expect(DesktopMoveGrabPlanner.raiseDeadlineDuration(axOutcome: .unavailable) == DesktopMoveGrabPlanner.normalRaiseDeadline)
        #expect(DesktopMoveGrabPlanner.raiseDeadlineDuration(axOutcome: .waking) == DesktopMoveGrabPlanner.wakingRaiseDeadline)
        #expect(DesktopMoveGrabPlanner.wakingRaiseDeadline >= 2.5)

        // Awake app already on top proceeds immediately
        #expect(!DesktopMoveGrabPlanner.shouldWaitBeforeGrab(isOnTop: true, waitingForWake: false, beforeDeadline: true))
        // Buried window waits until raised
        #expect(DesktopMoveGrabPlanner.shouldWaitBeforeGrab(isOnTop: false, waitingForWake: false, beforeDeadline: true))
        // Waking Catalyst app already on top still waits for its main thread to answer AX
        #expect(DesktopMoveGrabPlanner.shouldWaitBeforeGrab(isOnTop: true, waitingForWake: true, beforeDeadline: true))
        // Expired deadline always stops waiting so fallback or clean abort runs
        #expect(!DesktopMoveGrabPlanner.shouldWaitBeforeGrab(isOnTop: false, waitingForWake: true, beforeDeadline: false))
        #expect(!DesktopMoveGrabPlanner.shouldWaitBeforeGrab(isOnTop: true, waitingForWake: true, beforeDeadline: false))

        // Periodic raise nudges fire along the wake window without repeating an already-sent nudge
        #expect(DesktopMoveGrabPlanner.nextRaiseNudgeIndex(elapsed: 0.10, completedNudges: 0) == nil)
        #expect(DesktopMoveGrabPlanner.nextRaiseNudgeIndex(elapsed: 0.25, completedNudges: 0) == 0)
        #expect(DesktopMoveGrabPlanner.nextRaiseNudgeIndex(elapsed: 0.40, completedNudges: 1) == nil)
        #expect(DesktopMoveGrabPlanner.nextRaiseNudgeIndex(elapsed: 0.85, completedNudges: 1) == 1)
        #expect(DesktopMoveGrabPlanner.nextRaiseNudgeIndex(elapsed: 2.30, completedNudges: 3) == 3)
        #expect(DesktopMoveGrabPlanner.nextRaiseNudgeIndex(elapsed: 2.80, completedNudges: 4) == nil)
    }

    // MARK: - Persistent grab-spot memory & post-sleep retry

    @Test("DesktopMoveGrabMemory persists proven anchors and frame fallbacks across restarts without saving rejections")
    func persistedGrabMemoryRoundTripsProvenAnchorsAndSkipsRejections() {
        let suiteName = "app.rapto.tests.grabmemory.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var memory = DesktopMoveGrabMemory()
        let frame = CGRect(x: 100, y: 34, width: 1200, height: 700)
        let buttons = CGRect(x: 158, y: 43, width: 14, height: 14) // maxX = 172, midY = 50

        // Cover all four anchor encodings: fromButtons, fromLeft, fromRight, proportional
        memory.remember(point: CGPoint(x: 190, y: 50), in: frame, buttonFrame: buttons, for: "com.spotify.client")
        memory.remember(point: CGPoint(x: 200, y: 50), in: frame, buttonFrame: nil, for: "app.example.left")
        memory.remember(point: CGPoint(x: 1240, y: 50), in: frame, buttonFrame: buttons, for: "app.example.right")
        memory.remember(point: CGPoint(x: 700, y: 50), in: frame, buttonFrame: buttons, for: "app.example.center")

        // Transient rejection for a failed carry must not survive a restart
        memory.rememberFailedCarry(point: CGPoint(x: 190, y: 50), in: frame, buttonFrame: buttons, for: "app.example.rejected")

        memory.save(to: defaults)

        let reloaded = DesktopMoveGrabMemory.load(from: defaults)
        #expect(reloaded.resolve(for: "com.spotify.client", in: frame, buttonFrame: buttons) == CGPoint(x: 190, y: 50))
        // Frame fallback also persisted so App-Napped CG fallback resolves without AX buttons
        #expect(reloaded.resolve(for: "com.spotify.client", in: frame, buttonFrame: nil) == CGPoint(x: 190, y: 50))
        #expect(reloaded.resolve(for: "app.example.left", in: frame, buttonFrame: nil) == CGPoint(x: 200, y: 50))
        #expect(reloaded.resolve(for: "app.example.right", in: frame, buttonFrame: buttons) == CGPoint(x: 1240, y: 50))
        #expect(reloaded.resolve(for: "app.example.center", in: frame, buttonFrame: buttons) == CGPoint(x: 700, y: 50))
        #expect(reloaded.resolve(for: "app.example.rejected", in: frame, buttonFrame: buttons) == nil)
        #expect(reloaded.rejectedPoints(for: "app.example.rejected", in: frame, buttonFrame: buttons).isEmpty)

        // Invalidating and saving removes the app from persisted storage
        var updated = reloaded
        updated.invalidate(for: "com.spotify.client")
        updated.save(to: defaults)
        let afterInvalidate = DesktopMoveGrabMemory.load(from: defaults)
        #expect(afterInvalidate.resolve(for: "com.spotify.client", in: frame, buttonFrame: buttons) == nil)
        #expect(afterInvalidate.resolve(for: "app.example.center", in: frame, buttonFrame: buttons) == CGPoint(x: 700, y: 50))

        // Corrupted data degrades safely to an empty memory
        defaults.set(Data("not-json".utf8), forKey: DesktopMoveGrabMemory.storageKey)
        let corrupted = DesktopMoveGrabMemory.load(from: defaults)
        #expect(corrupted.persistedSnapshot().isEmpty)
    }

    @Test("DesktopMoveGrabMemory caps persisted entries to prevent unbounded storage growth")
    func persistedGrabMemoryCapsEntryCount() {
        var memory = DesktopMoveGrabMemory()
        let frame = CGRect(x: 0, y: 34, width: 1000, height: 600)
        for index in 0..<(DesktopMoveGrabMemory.maxPersistedApps + 25) {
            memory.remember(point: CGPoint(x: 500, y: 50), in: frame, buttonFrame: nil, for: "app.example.\(index)")
        }
        #expect(memory.persistedSnapshot().count <= DesktopMoveGrabMemory.maxPersistedApps)
    }

    @Test("actionAfterGrabMiss retries a cached spot once after wake, then carries directly instead of probing fallbacks")
    func actionAfterGrabMissRetriesCachedSpotOnce() {
        #expect(
            DesktopMoveGrabPlanner.actionAfterGrabMiss(usedCache: true, alreadyRetriedCache: false)
                == .retryCachedSpot
        )
        #expect(
            DesktopMoveGrabPlanner.actionAfterGrabMiss(usedCache: true, alreadyRetriedCache: true)
                == .carryCachedSpot
        )
        #expect(
            DesktopMoveGrabPlanner.actionAfterGrabMiss(usedCache: false, alreadyRetriedCache: false)
                == .probeFallbacks
        )
        #expect(
            DesktopMoveGrabPlanner.actionAfterGrabMiss(usedCache: false, alreadyRetriedCache: true)
                == .probeFallbacks
        )
    }

    @Test("follow-stage schedule adds a late wake nudge at 0.24 s within the probe-shift restore cap")
    func followStagesIncludeLateWakeNudgeWithinProbeShiftBudget() {
        let offsets = DesktopMoveGrabPlanner.followStageOffsets
        let delays = DesktopMoveGrabPlanner.followStageDelays
        #expect(offsets.count == 3)
        #expect(delays.count == 3)
        #expect(offsets[0] == 5)
        #expect(offsets[1] == 14)
        #expect(offsets[2] == 8)

        #expect(DesktopMoveGrabPlanner.nextFollowStage(elapsed: 0.06, currentStage: 0) == nil)
        #expect(DesktopMoveGrabPlanner.nextFollowStage(elapsed: 0.12, currentStage: 0) == 1)
        #expect(DesktopMoveGrabPlanner.nextFollowStage(elapsed: 0.18, currentStage: 1) == nil)
        #expect(DesktopMoveGrabPlanner.nextFollowStage(elapsed: 0.24, currentStage: 1) == 2)
        #expect(DesktopMoveGrabPlanner.nextFollowStage(elapsed: 0.30, currentStage: 2) == nil)

        // Stage 2 must move >= 4 pt from both the grab origin and stage 1 so late-waking apps
        // pass didWindowFollow regardless of whether they anchored at mouseDown or at wake time.
        let origin = CGPoint(x: 100, y: 34)
        let fromOriginDelta = abs(offsets[2])
        let fromStageOneDelta = abs(offsets[2] - offsets[1])
        #expect(fromOriginDelta >= 4)
        #expect(fromStageOneDelta >= 4)
        #expect(DesktopMoveGrabPlanner.didWindowFollow(
            beforeAX: origin, nowAX: CGPoint(x: origin.x + fromOriginDelta, y: origin.y + fromOriginDelta),
            beforeCG: nil, nowCG: nil,
            dragOffset: offsets[2]
        ))
        #expect(DesktopMoveGrabPlanner.didWindowFollow(
            beforeAX: origin, nowAX: CGPoint(x: origin.x - fromStageOneDelta, y: origin.y - fromStageOneDelta),
            beforeCG: nil, nowCG: nil,
            dragOffset: offsets[2]
        ))
        // Every stage offset stays safely inside the undoProbeShift cap
        for offset in offsets {
            #expect(SpaceBarController.isProbeShift(from: origin, to: CGPoint(x: origin.x + offset, y: origin.y + offset)))
        }
    }

    @Test("isEligibleUserDragStart accepts interior title-bar clicks and excludes resize borders and content")
    func eligibleUserDragStartExcludesResizeEdgesAndContent() {
        let frame = CGRect(x: 100, y: 40, width: 1000, height: 700)
        // Valid spots across the interior title-bar band
        #expect(DesktopMoveGrabPlanner.isEligibleUserDragStart(point: CGPoint(x: 200, y: 58), windowFrame: frame))
        #expect(DesktopMoveGrabPlanner.isEligibleUserDragStart(point: CGPoint(x: 600, y: 72), windowFrame: frame))
        #expect(DesktopMoveGrabPlanner.isEligibleUserDragStart(point: CGPoint(x: 1050, y: 50), windowFrame: frame))

        // Top / side resize borders must be excluded
        #expect(!DesktopMoveGrabPlanner.isEligibleUserDragStart(point: CGPoint(x: 500, y: 42), windowFrame: frame))
        #expect(!DesktopMoveGrabPlanner.isEligibleUserDragStart(point: CGPoint(x: 103, y: 60), windowFrame: frame))
        #expect(!DesktopMoveGrabPlanner.isEligibleUserDragStart(point: CGPoint(x: 1097, y: 60), windowFrame: frame))

        // Content below the title-bar strip and tiny windows must be excluded
        #expect(!DesktopMoveGrabPlanner.isEligibleUserDragStart(point: CGPoint(x: 500, y: 120), windowFrame: frame))
        #expect(!DesktopMoveGrabPlanner.isEligibleUserDragStart(
            point: CGPoint(x: 20, y: 12),
            windowFrame: CGRect(x: 0, y: 0, width: 30, height: 20)
        ))
    }

    @Test("classifyUserDragProgress confirms matching window moves and rejects resizes, tab/text drags, and jumps")
    func classifyUserDragProgressDetectsMoveAndRejectsResizesAndNonDrags() {
        let initial = CGRect(x: 100, y: 40, width: 1000, height: 700)
        let click = CGPoint(x: 250, y: 60)

        // Small jitter stays pending
        #expect(
            DesktopMoveGrabPlanner.classifyUserDragProgress(
                clickPoint: click,
                currentPoint: CGPoint(x: 254, y: 61),
                initialFrame: initial,
                currentFrame: CGRect(x: 104, y: 41, width: 1000, height: 700)
            ) == .pending
        )

        // Real window move confirms
        #expect(
            DesktopMoveGrabPlanner.classifyUserDragProgress(
                clickPoint: click,
                currentPoint: CGPoint(x: 275, y: 72),
                initialFrame: initial,
                currentFrame: CGRect(x: 125, y: 52, width: 1000, height: 700)
            ) == .confirmedWindowDrag
        )

        // Horizontal drag clamped vertically against the menu bar still confirms
        #expect(
            DesktopMoveGrabPlanner.classifyUserDragProgress(
                clickPoint: click,
                currentPoint: CGPoint(x: 280, y: 50),
                initialFrame: initial,
                currentFrame: CGRect(x: 130, y: 40, width: 1000, height: 700)
            ) == .confirmedWindowDrag
        )

        // Size change (resize or snap-restore) cancels immediately
        #expect(
            DesktopMoveGrabPlanner.classifyUserDragProgress(
                clickPoint: click,
                currentPoint: CGPoint(x: 275, y: 72),
                initialFrame: initial,
                currentFrame: CGRect(x: 125, y: 52, width: 1000, height: 720)
            ) == .cancelled
        )

        // Far pointer drag with stationary window (text select / tab drag) cancels immediately
        #expect(
            DesktopMoveGrabPlanner.classifyUserDragProgress(
                clickPoint: click,
                currentPoint: CGPoint(x: 295, y: 60),
                initialFrame: initial,
                currentFrame: initial
            ) == .cancelled
        )

        // Unrelated window teleport cancels
        #expect(
            DesktopMoveGrabPlanner.classifyUserDragProgress(
                clickPoint: click,
                currentPoint: CGPoint(x: 265, y: 60),
                initialFrame: initial,
                currentFrame: CGRect(x: 500, y: 40, width: 1000, height: 700)
            ) == .cancelled
        )
    }

    @Test("rememberIfMissing passively learns uncached apps without overwriting proven or rejected spots")
    func rememberIfMissingLearnsWithoutOverwritingOrRelearningRejectedSpots() {
        var memory = DesktopMoveGrabMemory()
        let frame = CGRect(x: 100, y: 40, width: 1000, height: 700)
        let buttons = CGRect(x: 112, y: 52, width: 52, height: 14)

        // Uncached valid spot is learned
        let learned = memory.rememberIfMissing(
            point: CGPoint(x: 184, y: 59), in: frame, buttonFrame: buttons, for: "com.spotify.client"
        )
        #expect(learned)
        #expect(memory.resolve(for: "com.spotify.client", in: frame, buttonFrame: buttons) == CGPoint(x: 184, y: 59))

        // Existing saved anchor is never overwritten by a passive user drag
        let overwritten = memory.rememberIfMissing(
            point: CGPoint(x: 500, y: 59), in: frame, buttonFrame: buttons, for: "com.spotify.client"
        )
        #expect(!overwritten)
        #expect(memory.resolve(for: "com.spotify.client", in: frame, buttonFrame: buttons) == CGPoint(x: 184, y: 59))

        // Spot rejected after a failed carry is not re-learned passively
        memory.rememberFailedCarry(
            point: CGPoint(x: 400, y: 59), in: frame, buttonFrame: buttons, for: "com.electron.app"
        )
        let relearned = memory.rememberIfMissing(
            point: CGPoint(x: 405, y: 59), in: frame, buttonFrame: buttons, for: "com.electron.app"
        )
        #expect(!relearned)
        #expect(memory.anchor(for: "com.electron.app") == nil)

        // Click directly on traffic lights does not resolve and is not stored
        let onTrafficLights = memory.rememberIfMissing(
            point: CGPoint(x: 130, y: 59), in: frame, buttonFrame: buttons, for: "com.example.buttons"
        )
        #expect(!onTrafficLights)
        #expect(memory.anchor(for: "com.example.buttons") == nil)
    }

    @Test("projectGrabPoint maps a user drag spot across normal moves and Drag-to-Snap resizes")
    func projectGrabPointMapsAcrossMovesAndSnapResizes() {
        let initial = CGRect(x: 100, y: 40, width: 1200, height: 800)

        // Near-left title-bar spot stays pinned to left edge after move + half-screen snap
        let snappedLeft = CGRect(x: 0, y: 25, width: 720, height: 875)
        let projectedLeft = DesktopMoveGrabPlanner.projectGrabPoint(
            CGPoint(x: 191, y: 72), from: initial, to: snappedLeft
        )
        #expect(projectedLeft == CGPoint(x: 91, y: 57))

        // Near-right title-bar spot stays pinned to right edge after resize
        let projectedRight = DesktopMoveGrabPlanner.projectGrabPoint(
            CGPoint(x: 1220, y: 60), from: initial, to: snappedLeft
        )
        #expect(projectedRight == CGPoint(x: 640, y: 45))

        // Unusable tiny target frame returns nil
        let tiny = CGRect(x: 0, y: 25, width: 30, height: 20)
        #expect(DesktopMoveGrabPlanner.projectGrabPoint(CGPoint(x: 191, y: 72), from: initial, to: tiny) == nil)
    }

    @Test("Teach prompt policy, copy, and guided rejection override behave as expected")
    func teachPromptPolicyAndGuidedOverride() {
        #expect(DesktopMoveGrabPlanner.shouldPromptUserToTeachGrabSpot(appIsResponding: true, hasCachedAnchor: false))
        #expect(!DesktopMoveGrabPlanner.shouldPromptUserToTeachGrabSpot(appIsResponding: false, hasCachedAnchor: false))
        #expect(!DesktopMoveGrabPlanner.shouldPromptUserToTeachGrabSpot(appIsResponding: true, hasCachedAnchor: true))

        #expect(DesktopMoveGrabPlanner.teachPromptTitle(appName: "Spotify") == "Couldn't move Spotify")
        #expect(DesktopMoveGrabPlanner.teachPromptTitle(appName: "  ") == "Couldn't move this app")
        #expect(DesktopMoveGrabPlanner.learnedConfirmationTitle(appName: "Spotify") == "Spotify is ready")
        #expect(DesktopMoveGrabPlanner.learnedConfirmationTitle(appName: "") == "App is ready")

        // When answering an explicit teach prompt, a confirmed user drag can override a nearby
        // failed-carry rejection and clear stale rejections for that app.
        var memory = DesktopMoveGrabMemory()
        let frame = CGRect(x: 100, y: 40, width: 1000, height: 700)
        let buttons = CGRect(x: 112, y: 52, width: 52, height: 14)
        memory.rememberFailedCarry(
            point: CGPoint(x: 400, y: 59), in: frame, buttonFrame: buttons, for: "com.custom.app"
        )
        let blocked = memory.rememberIfMissing(
            point: CGPoint(x: 405, y: 59), in: frame, buttonFrame: buttons, for: "com.custom.app"
        )
        #expect(!blocked)

        let overridden = memory.rememberIfMissing(
            point: CGPoint(x: 405, y: 59),
            in: frame,
            buttonFrame: buttons,
            for: "com.custom.app",
            allowOverridingRejections: true
        )
        #expect(overridden)
        #expect(memory.resolve(for: "com.custom.app", in: frame, buttonFrame: buttons) == CGPoint(x: 405, y: 59))
        #expect(memory.rejectedPoints(for: "com.custom.app", in: frame, buttonFrame: buttons).isEmpty)
    }

    // MARK: - Drag-start app pre-wake

    @Test("shouldPreWakeDraggedApp fires once per drag and skips invalid, own, and unresponsive PIDs")
    func preWakeDraggedAppFiresOncePerDragAndSkipsInvalidTargets() {
        let ownPID: pid_t = 4242

        // First drag frame wakes the target app
        #expect(DesktopMoveGrabPlanner.shouldPreWakeDraggedApp(
            previousDraggedPID: nil, draggedPID: 501, ownPID: ownPID, isNotResponding: false
        ))

        // Subsequent drag frames for the same app do not spam Accessibility pings
        #expect(!DesktopMoveGrabPlanner.shouldPreWakeDraggedApp(
            previousDraggedPID: 501, draggedPID: 501, ownPID: ownPID, isNotResponding: false
        ))

        // Dragging a different app (or starting a fresh drag after previousDraggedPID resets to nil) wakes again
        #expect(DesktopMoveGrabPlanner.shouldPreWakeDraggedApp(
            previousDraggedPID: 501, draggedPID: 502, ownPID: ownPID, isNotResponding: false
        ))
        #expect(DesktopMoveGrabPlanner.shouldPreWakeDraggedApp(
            previousDraggedPID: nil, draggedPID: 501, ownPID: ownPID, isNotResponding: false
        ))

        // Invalid PIDs, Rapto's own PID, and confirmed unresponsive apps are always skipped
        #expect(!DesktopMoveGrabPlanner.shouldPreWakeDraggedApp(
            previousDraggedPID: nil, draggedPID: 0, ownPID: ownPID, isNotResponding: false
        ))
        #expect(!DesktopMoveGrabPlanner.shouldPreWakeDraggedApp(
            previousDraggedPID: nil, draggedPID: -1, ownPID: ownPID, isNotResponding: false
        ))
        #expect(!DesktopMoveGrabPlanner.shouldPreWakeDraggedApp(
            previousDraggedPID: nil, draggedPID: ownPID, ownPID: ownPID, isNotResponding: false
        ))
        #expect(!DesktopMoveGrabPlanner.shouldPreWakeDraggedApp(
            previousDraggedPID: nil, draggedPID: 501, ownPID: ownPID, isNotResponding: true
        ))
    }

    // MARK: - Frozen decoy cursor masking during desktop moves

    @Test("decoyCursorPanelFrame aligns top-left cursor hotSpot with AppKit mouse location across pointer scales")
    func decoyCursorPanelFrameAlignsHotSpotWithAppKitLocation() {
        let mouse = CGPoint(x: 1000, y: 1600)
        let size = CGSize(width: 28, height: 40)
        let hotSpot = CGPoint(x: 5, y: 5)

        // 1x standard pointer: left = 1000 - 5 = 995, top = 1600 + 5 = 1605 -> bottom = 1565
        let normal = DesktopMoveGrabPlanner.decoyCursorPanelFrame(
            appKitMouseLocation: mouse, imageSize: size, hotSpot: hotSpot, scale: 1.0
        )
        #expect(normal == CGRect(x: 995, y: 1565, width: 28, height: 40))

        // 2x Accessibility pointer scale: scaled size 56x80, scaled hotSpot (10, 10)
        let scaled = DesktopMoveGrabPlanner.decoyCursorPanelFrame(
            appKitMouseLocation: mouse, imageSize: size, hotSpot: hotSpot, scale: 2.0
        )
        #expect(scaled == CGRect(x: 990, y: 1530, width: 56, height: 80))

        // Out-of-range scales clamp to 1.0...4.0
        let clampedLow = DesktopMoveGrabPlanner.decoyCursorPanelFrame(
            appKitMouseLocation: mouse, imageSize: size, hotSpot: hotSpot, scale: 0.25
        )
        #expect(clampedLow == normal)

        let clampedHigh = DesktopMoveGrabPlanner.decoyCursorPanelFrame(
            appKitMouseLocation: mouse, imageSize: size, hotSpot: hotSpot, scale: 8.0
        )
        #expect(clampedHigh == CGRect(x: 980, y: 1460, width: 112, height: 160))

        // Empty cursor image safely returns nil
        #expect(DesktopMoveGrabPlanner.decoyCursorPanelFrame(
            appKitMouseLocation: mouse, imageSize: .zero, hotSpot: hotSpot, scale: 1.0
        ) == nil)
    }

    @Test("DesktopMoveCursorMaskState guarantees balanced 1-to-1 hide/show transitions and graceful fallback")
    func cursorMaskStateMaintainsStrictHideShowBalance() {
        var state = DesktopMoveCursorMaskState()
        #expect(!state.isSystemCursorHidden)

        // When background cursor control is unavailable, never hide or show
        let unavailableHide = state.beginFreeze(canHideInBackground: false)
        #expect(!unavailableHide)
        #expect(!state.isSystemCursorHidden)
        let unavailableShow = state.endFreeze()
        #expect(!unavailableShow)

        // Normal balanced freeze / unfreeze cycle (idempotent on duplicate calls)
        let firstHide = state.beginFreeze(canHideInBackground: true)
        #expect(firstHide)
        #expect(state.isSystemCursorHidden)

        let duplicateHide = state.beginFreeze(canHideInBackground: true)
        #expect(!duplicateHide)
        #expect(state.isSystemCursorHidden)
        #expect(!state.shouldReassertHidden(systemCursorVisible: false))
        #expect(state.shouldReassertHidden(systemCursorVisible: true))

        let firstShow = state.endFreeze()
        #expect(firstShow)
        #expect(!state.isSystemCursorHidden)
        #expect(!state.shouldReassertHidden(systemCursorVisible: true))

        let duplicateShow = state.endFreeze()
        #expect(!duplicateShow)
        #expect(!state.isSystemCursorHidden)
    }
}
