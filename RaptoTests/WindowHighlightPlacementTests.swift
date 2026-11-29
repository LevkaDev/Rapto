//
//  WindowHighlightPlacementTests.swift
//  RaptoTests
//
//  Tests that the active-window border stays hidden until newly opened windows
//  settle into a slot in Manual / Auto-tiling modes and catches frame drift.
//

import CoreGraphics
import Testing
@testable import Rapto

@Suite("Window highlight slot placement gate")
struct WindowHighlightPlacementTests {

    @Test("Hides highlight for newly opened unslotted windows in Manual and Auto-tiling until placed")
    func hidesUntilPlacedInGridModes() {
        // Manual with active/configured grid and auto-placement on: unslotted new window stays hidden
        #expect(
            !WindowHighlightService.shouldAllowHighlight(
                mode: .manualAssignment,
                isFloating: false,
                isInFocusMode: false,
                isAutoPlacementActive: true,
                hasActiveOrConfiguredGrid: true,
                isAssignedToSlot: false,
                isPendingSlotPlacement: false
            )
        )

        // Manual once assigned to a slot, but still mid-placement / awaiting retry: stays hidden
        #expect(
            !WindowHighlightService.shouldAllowHighlight(
                mode: .manualAssignment,
                isFloating: false,
                isInFocusMode: false,
                isAutoPlacementActive: true,
                hasActiveOrConfiguredGrid: true,
                isAssignedToSlot: true,
                isPendingSlotPlacement: true
            )
        )

        // Manual once assigned and settled in slot: border is allowed
        #expect(
            WindowHighlightService.shouldAllowHighlight(
                mode: .manualAssignment,
                isFloating: false,
                isInFocusMode: false,
                isAutoPlacementActive: true,
                hasActiveOrConfiguredGrid: true,
                isAssignedToSlot: true,
                isPendingSlotPlacement: false
            )
        )

        // Auto-tiling with active grid: hidden until assigned, then allowed
        #expect(
            !WindowHighlightService.shouldAllowHighlight(
                mode: .autoTiling,
                isFloating: false,
                isInFocusMode: false,
                isAutoPlacementActive: false,
                hasActiveOrConfiguredGrid: true,
                isAssignedToSlot: false,
                isPendingSlotPlacement: false
            )
        )
        #expect(
            WindowHighlightService.shouldAllowHighlight(
                mode: .autoTiling,
                isFloating: false,
                isInFocusMode: false,
                isAutoPlacementActive: false,
                hasActiveOrConfiguredGrid: true,
                isAssignedToSlot: true,
                isPendingSlotPlacement: false
            )
        )
    }

    @Test("Allows highlight for floating, focus-mode, Drag to Snap, and intentionally ungrouped windows")
    func allowsFloatingFocusDragSnapAndUngrouped() {
        // Floating window stays highlighted even when unassigned in Manual / Auto-tiling
        #expect(
            WindowHighlightService.shouldAllowHighlight(
                mode: .manualAssignment,
                isFloating: true,
                isInFocusMode: false,
                isAutoPlacementActive: true,
                hasActiveOrConfiguredGrid: true,
                isAssignedToSlot: false,
                isPendingSlotPlacement: false
            )
        )

        // Focus-mode window stays highlighted
        #expect(
            WindowHighlightService.shouldAllowHighlight(
                mode: .autoTiling,
                isFloating: false,
                isInFocusMode: true,
                isAutoPlacementActive: true,
                hasActiveOrConfiguredGrid: true,
                isAssignedToSlot: false,
                isPendingSlotPlacement: false
            )
        )

        // Drag to Snap has no slots: highlight is allowed immediately
        #expect(
            WindowHighlightService.shouldAllowHighlight(
                mode: .dragSnap,
                isFloating: false,
                isInFocusMode: false,
                isAutoPlacementActive: true,
                hasActiveOrConfiguredGrid: false,
                isAssignedToSlot: false,
                isPendingSlotPlacement: false
            )
        )

        // Manual with auto-placement disabled or no template selected: allowed
        #expect(
            WindowHighlightService.shouldAllowHighlight(
                mode: .manualAssignment,
                isFloating: false,
                isInFocusMode: false,
                isAutoPlacementActive: false,
                hasActiveOrConfiguredGrid: true,
                isAssignedToSlot: false,
                isPendingSlotPlacement: false
            )
        )
        #expect(
            WindowHighlightService.shouldAllowHighlight(
                mode: .manualAssignment,
                isFloating: false,
                isInFocusMode: false,
                isAutoPlacementActive: true,
                hasActiveOrConfiguredGrid: false,
                isAssignedToSlot: false,
                isPendingSlotPlacement: false
            )
        )

        // Pre-existing window intentionally left out when layout was applied: allowed
        #expect(
            WindowHighlightService.shouldAllowHighlight(
                mode: .manualAssignment,
                isFloating: false,
                isInFocusMode: false,
                isAutoPlacementActive: true,
                hasActiveOrConfiguredGrid: true,
                isAssignedToSlot: false,
                isPendingSlotPlacement: false,
                isExcludedFromAutoPlacement: true
            )
        )
    }

    @Test("frameMovedSignificantly catches programmatic slot moves while ignoring sub-point jitter")
    func frameMovedSignificantlyThreshold() {
        let initial = CGRect(x: 400, y: 200, width: 900, height: 600)
        #expect(!WindowHighlightService.frameMovedSignificantly(from: initial, to: initial))
        #expect(!WindowHighlightService.frameMovedSignificantly(
            from: initial,
            to: CGRect(x: 401, y: 200.5, width: 901, height: 600)
        ))
        // Moved into a left slot
        #expect(WindowHighlightService.frameMovedSignificantly(
            from: initial,
            to: CGRect(x: 12, y: 40, width: 700, height: 900)
        ))
        // Resized in place
        #expect(WindowHighlightService.frameMovedSignificantly(
            from: initial,
            to: CGRect(x: 400, y: 200, width: 920, height: 600)
        ))
    }
}
