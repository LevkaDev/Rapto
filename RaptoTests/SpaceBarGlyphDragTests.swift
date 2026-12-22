//
//  SpaceBarGlyphDragTests.swift
//  RaptoTests
//
//  Regression tests for Desktops Bar icon drag drop-target bounds and active-drag gating.
//

import Testing
import CoreGraphics
@testable import Rapto

@Suite("Desktops Bar Glyph Drag")
struct SpaceBarGlyphDragTests {

    private var sampleSegments: [UInt64: CGRect] {
        [
            1: CGRect(x: 30, y: 3, width: 64, height: 22),
            2: CGRect(x: 100, y: 3, width: 48, height: 22),
            3: CGRect(x: 154, y: 3, width: 48, height: 22),
            SpaceBarController.addDesktopSegmentID: CGRect(x: 208, y: 4, width: 20, height: 20),
        ]
    }

    @Test("Points inside the bar and in gaps between desktops resolve to the nearest segment")
    func dropsInsideBarAndGapsSelectNearestSegment() {
        #expect(SpaceBarController.dropTargetSpaceID(at: CGPoint(x: 60, y: 14), segmentFrames: sampleSegments) == 1)
        #expect(SpaceBarController.dropTargetSpaceID(at: CGPoint(x: 120, y: 14), segmentFrames: sampleSegments) == 2)
        // Gap between Desktop 1 (maxX = 94) and Desktop 2 (minX = 100): x = 98 is closer to Desktop 2.
        #expect(SpaceBarController.dropTargetSpaceID(at: CGPoint(x: 98, y: 14), segmentFrames: sampleSegments) == 2)
        // Gap midpoint (x = 97): deterministic tie-break prefers the left segment.
        #expect(SpaceBarController.dropTargetSpaceID(at: CGPoint(x: 97, y: 14), segmentFrames: sampleSegments) == 1)
        #expect(
            SpaceBarController.dropTargetSpaceID(at: CGPoint(x: 218, y: 14), segmentFrames: sampleSegments)
                == SpaceBarController.addDesktopSegmentID
        )
    }

    @Test("Small overshoot past the bar edges still hits the edge segment or add button")
    func dropsWithinSmallEdgeToleranceStillReachAddDesktopAndFirstSpace() {
        let justRightOfPlus = CGPoint(
            x: 228 + SpaceBarController.glyphDragHorizontalTolerance,
            y: 14
        )
        #expect(
            SpaceBarController.dropTargetSpaceID(at: justRightOfPlus, segmentFrames: sampleSegments)
                == SpaceBarController.addDesktopSegmentID
        )

        let justLeftOfFirst = CGPoint(
            x: 30 - SpaceBarController.glyphDragHorizontalTolerance,
            y: 14
        )
        #expect(SpaceBarController.dropTargetSpaceID(at: justLeftOfFirst, segmentFrames: sampleSegments) == 1)

        let slightlyBelowBar = CGPoint(
            x: 120,
            y: 25 + SpaceBarController.glyphDragVerticalTolerance
        )
        #expect(SpaceBarController.dropTargetSpaceID(at: slightlyBelowBar, segmentFrames: sampleSegments) == 2)
    }

    @Test("Dragging down into app windows or far past the add button cancels the move")
    func dropsBelowOrFarOutsideBarCancelMove() {
        // Dragging straight down off the bar cancels even if X stays over another desktop or "+".
        #expect(
            SpaceBarController.dropTargetSpaceID(
                at: CGPoint(x: 120, y: 25 + SpaceBarController.glyphDragVerticalTolerance + 1),
                segmentFrames: sampleSegments
            ) == nil
        )
        #expect(
            SpaceBarController.dropTargetSpaceID(
                at: CGPoint(x: 218, y: 136),
                segmentFrames: sampleSegments
            ) == nil
        )

        // Far right past "+" (e.g. pointer inside a right-hand app window) must never trigger "+".
        #expect(
            SpaceBarController.dropTargetSpaceID(
                at: CGPoint(x: 228 + SpaceBarController.glyphDragHorizontalTolerance + 1, y: 14),
                segmentFrames: sampleSegments
            ) == nil
        )
        #expect(
            SpaceBarController.dropTargetSpaceID(
                at: CGPoint(x: 1200, y: 14),
                segmentFrames: sampleSegments
            ) == nil
        )

        // Far left past Desktop 1 cancels as well.
        #expect(
            SpaceBarController.dropTargetSpaceID(
                at: CGPoint(x: 30 - SpaceBarController.glyphDragHorizontalTolerance - 1, y: 14),
                segmentFrames: sampleSegments
            ) == nil
        )

        // Empty or null frames never produce a target.
        #expect(SpaceBarController.dropTargetSpaceID(at: CGPoint(x: 120, y: 14), segmentFrames: [:]) == nil)
        #expect(
            SpaceBarController.dropTargetSpaceID(
                at: CGPoint(x: 120, y: 14),
                segmentFrames: [1: .zero, 2: .null]
            ) == nil
        )
    }

    @Test("Gesture ending without active drag movement never triggers a move or new desktop")
    func dropWithoutObservedDragMovementIsIgnored() {
        // Reproduces a stuck gesture jumping straight to onEnded without onChanged (drag == nil).
        let targetOnPlus = SpaceBarController.resolvedGlyphDropTarget(
            activeGlyphID: nil,
            activeSourceSpaceID: nil,
            glyphID: "42463",
            sourceSpaceID: 1,
            location: CGPoint(x: 218, y: 14),
            segmentFrames: sampleSegments,
            fullScreenSpaceIDs: [],
            isPaused: false
        )
        #expect(targetOnPlus == nil)

        let targetOnDesktop2 = SpaceBarController.resolvedGlyphDropTarget(
            activeGlyphID: nil,
            activeSourceSpaceID: nil,
            glyphID: "42463",
            sourceSpaceID: 1,
            location: CGPoint(x: 120, y: 14),
            segmentFrames: sampleSegments,
            fullScreenSpaceIDs: [],
            isPaused: false
        )
        #expect(targetOnDesktop2 == nil)
    }

    @Test("Resolved drop target enforces matching drag state, pause state, bounds, and valid destination")
    func dropChecksSourceMatchPauseAndFullScreen() {
        // Valid drag from Desktop 1 to Desktop 2.
        #expect(
            SpaceBarController.resolvedGlyphDropTarget(
                activeGlyphID: "42463",
                activeSourceSpaceID: 1,
                glyphID: "42463",
                sourceSpaceID: 1,
                location: CGPoint(x: 120, y: 14),
                segmentFrames: sampleSegments,
                fullScreenSpaceIDs: [],
                isPaused: false
            ) == 2
        )

        // Valid drag from Desktop 1 to "+".
        #expect(
            SpaceBarController.resolvedGlyphDropTarget(
                activeGlyphID: "42463",
                activeSourceSpaceID: 1,
                glyphID: "42463",
                sourceSpaceID: 1,
                location: CGPoint(x: 218, y: 14),
                segmentFrames: sampleSegments,
                fullScreenSpaceIDs: [],
                isPaused: false
            ) == SpaceBarController.addDesktopSegmentID
        )

        // Cancelled by dragging below the bar.
        #expect(
            SpaceBarController.resolvedGlyphDropTarget(
                activeGlyphID: "42463",
                activeSourceSpaceID: 1,
                glyphID: "42463",
                sourceSpaceID: 1,
                location: CGPoint(x: 218, y: 120),
                segmentFrames: sampleSegments,
                fullScreenSpaceIDs: [],
                isPaused: false
            ) == nil
        )

        // Mismatched glyph or source desktop (e.g. stale drag after state reset).
        #expect(
            SpaceBarController.resolvedGlyphDropTarget(
                activeGlyphID: "99999",
                activeSourceSpaceID: 1,
                glyphID: "42463",
                sourceSpaceID: 1,
                location: CGPoint(x: 120, y: 14),
                segmentFrames: sampleSegments,
                fullScreenSpaceIDs: [],
                isPaused: false
            ) == nil
        )
        #expect(
            SpaceBarController.resolvedGlyphDropTarget(
                activeGlyphID: "42463",
                activeSourceSpaceID: 3,
                glyphID: "42463",
                sourceSpaceID: 1,
                location: CGPoint(x: 120, y: 14),
                segmentFrames: sampleSegments,
                fullScreenSpaceIDs: [],
                isPaused: false
            ) == nil
        )

        // Dropping back on the source desktop, on a full-screen space, or while paused returns nil.
        #expect(
            SpaceBarController.resolvedGlyphDropTarget(
                activeGlyphID: "42463",
                activeSourceSpaceID: 1,
                glyphID: "42463",
                sourceSpaceID: 1,
                location: CGPoint(x: 60, y: 14),
                segmentFrames: sampleSegments,
                fullScreenSpaceIDs: [],
                isPaused: false
            ) == nil
        )
        #expect(
            SpaceBarController.resolvedGlyphDropTarget(
                activeGlyphID: "42463",
                activeSourceSpaceID: 1,
                glyphID: "42463",
                sourceSpaceID: 1,
                location: CGPoint(x: 120, y: 14),
                segmentFrames: sampleSegments,
                fullScreenSpaceIDs: [2],
                isPaused: false
            ) == nil
        )
        #expect(
            SpaceBarController.resolvedGlyphDropTarget(
                activeGlyphID: "42463",
                activeSourceSpaceID: 1,
                glyphID: "42463",
                sourceSpaceID: 1,
                location: CGPoint(x: 120, y: 14),
                segmentFrames: sampleSegments,
                fullScreenSpaceIDs: [],
                isPaused: true
            ) == nil
        )
    }

    @Test("Controller dropTargetSpaceID rejects out-of-bounds points while right-click spaceID(atX:) stays intact")
    @MainActor
    func controllerDropTargetRespectsBounds() {
        let controller = SpaceBarController()
        controller.updateSegmentFrames(sampleSegments, for: "display-1")

        #expect(controller.dropTargetSpaceID(at: CGPoint(x: 120, y: 14), displayID: "display-1") == 2)
        #expect(controller.dropTargetSpaceID(at: CGPoint(x: 900, y: 14), displayID: "display-1") == nil)
        #expect(controller.dropTargetSpaceID(at: CGPoint(x: 218, y: 136), displayID: "display-1") == nil)
        // Right-click menu lookup inside the panel still maps any X in the pill to the nearest segment.
        #expect(controller.spaceID(atX: 120, displayID: "display-1") == 2)
    }
}
