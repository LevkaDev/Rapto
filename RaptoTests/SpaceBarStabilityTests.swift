//
//  SpaceBarStabilityTests.swift
//  RaptoTests
//
//  Tests for Desktops Bar stability: preserving per-desktop app icon order
//  across focus changes, exact integral panel framing without +1 pt inflation
//  on odd menu bars, and protecting hover fade-out animations from refresh ticks.
//

import AppKit
import SwiftUI
import Testing
import Foundation
import CoreGraphics
@testable import Rapto

@Suite("Desktops Bar Stability Tests")
struct SpaceBarStabilityTests {

    // MARK: - Stable app icon order

    @Test("stableAppOrder keeps existing icons in place when focus changes")
    func stableOrderIgnoresZOrderShuffle() {
        let initial = SpaceBarController.stableAppOrder(previous: [], current: [101, 202, 303])
        #expect(initial == [101, 202, 303])

        // App 303 becomes frontmost, then app 202 — slot positions stay unchanged
        let afterFocus303 = SpaceBarController.stableAppOrder(previous: initial, current: [303, 101, 202])
        #expect(afterFocus303 == [101, 202, 303])

        let afterFocus202 = SpaceBarController.stableAppOrder(previous: afterFocus303, current: [202, 303, 101])
        #expect(afterFocus202 == [101, 202, 303])
    }

    @Test("stableAppOrder appends new apps at the end and removes closed ones")
    func stableOrderAppendsNewAndRemovesClosed() {
        // New frontmost app 404 is appended rather than jumping to index 0
        let withNew = SpaceBarController.stableAppOrder(previous: [101, 202, 303], current: [404, 303, 101, 202])
        #expect(withNew == [101, 202, 303, 404])

        // Closing app 202 preserves relative order of remaining apps
        let afterClose = SpaceBarController.stableAppOrder(previous: withNew, current: [404, 101, 303])
        #expect(afterClose == [101, 303, 404])

        // Duplicate PIDs in either input are deduplicated cleanly
        let deduped = SpaceBarController.stableAppOrder(previous: [101, 101, 303], current: [505, 505, 303, 101])
        #expect(deduped == [101, 303, 505])

        // Empty desktop yields empty order
        #expect(SpaceBarController.stableAppOrder(previous: [101, 202], current: []).isEmpty)
    }

    // MARK: - Panel framing without .integral inflation

    @Test("panelFrame does not inflate height on an odd 25 pt menu bar")
    func panelFrameOddMenuBarHeight() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let visible = CGRect(x: 0, y: 0, width: 1920, height: 1055) // 25 pt menu bar

        let frame = SpaceBarController.panelFrame(
            size: CGSize(width: 160, height: 24),
            screenFrame: screen,
            visibleFrame: visible,
            safeAreaTop: 0
        )

        #expect(frame.width == 160)
        #expect(frame.height == 24)
        #expect(frame.minX == 880)
        #expect(frame.minY == 1056)
        #expect(frame.maxY <= screen.maxY)
        #expect(frame.minY >= visible.maxY)
    }

    @Test("panelFrame does not inflate odd widths and rounds fractional sizes up cleanly")
    func panelFrameOddAndFractionalWidths() {
        let screen = CGRect(x: 0, y: 0, width: 3840, height: 1620)
        let visible = CGRect(x: 0, y: 0, width: 3840, height: 1590) // 30 pt menu bar

        // Odd integer width on even screen width lands on .5 origin, but must stay 161 pt wide
        let odd = SpaceBarController.panelFrame(
            size: CGSize(width: 161, height: 26),
            screenFrame: screen,
            visibleFrame: visible,
            safeAreaTop: 0
        )
        #expect(odd.width == 161)
        #expect(odd.height == 26)
        #expect(odd.minX == odd.minX.rounded())
        #expect(odd.minY == 1592)

        // Fractional ideal width rounds up to fit content without clipping
        let fractional = SpaceBarController.panelFrame(
            size: CGSize(width: 412.4, height: 25.2),
            screenFrame: screen,
            visibleFrame: visible,
            safeAreaTop: 0
        )
        #expect(fractional.width == 413)
        #expect(fractional.height == 26)

        // Tiny floating-point noise above an integer does not jump to the next point
        let noisy = SpaceBarController.panelFrame(
            size: CGSize(width: 413.0001, height: 26.0001),
            screenFrame: screen,
            visibleFrame: visible,
            safeAreaTop: 0
        )
        #expect(noisy.width == 413)
        #expect(noisy.height == 26)
    }

    @Test("panelFrame places below the menu bar on notched displays and clamps tiny sizes")
    func panelFrameNotchedAndClamped() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 944)

        let notched = SpaceBarController.panelFrame(
            size: CGSize(width: 300, height: 26),
            screenFrame: screen,
            visibleFrame: visible,
            safeAreaTop: 37
        )
        #expect(notched == CGRect(x: 606, y: 916, width: 300, height: 26))

        let clamped = SpaceBarController.panelFrame(
            size: CGSize(width: 10, height: 10),
            screenFrame: screen,
            visibleFrame: visible,
            safeAreaTop: 37
        )
        #expect(clamped.width == 24)
        #expect(clamped.height == 22)
    }

    @Test("shouldUpdatePanelFrame detects 1 pt growth and ignores identical frames")
    func panelFrameUpdateComparison() {
        let current = CGRect(x: 100, y: 1056, width: 413, height: 24)
        #expect(!SpaceBarController.shouldUpdatePanelFrame(current: current, target: current))
        #expect(SpaceBarController.shouldUpdatePanelFrame(
            current: current,
            target: CGRect(x: 100, y: 1056, width: 414, height: 24)
        ))
        #expect(SpaceBarController.shouldUpdatePanelFrame(
            current: current,
            target: CGRect(x: 99, y: 1056, width: 413, height: 24)
        ))
        #expect(SpaceBarController.shouldUpdatePanelFrame(
            current: current,
            target: CGRect(x: 100, y: 1055, width: 413, height: 24)
        ))
    }

    // MARK: - Hover fade-out protection

    @Test("panelAlphaAction preserves in-flight fade-out and reveal animations")
    func panelAlphaActionStates() {
        // Always-visible displays always show immediately
        #expect(SpaceBarController.panelAlphaAction(isHoverOnly: false, isRevealed: false, isHiding: false) == .showImmediately)
        #expect(SpaceBarController.panelAlphaAction(isHoverOnly: false, isRevealed: true, isHiding: false) == .showImmediately)
        #expect(SpaceBarController.panelAlphaAction(isHoverOnly: false, isRevealed: false, isHiding: true) == .showImmediately)

        // Hover-only displays preserve alpha while revealed (or fading in) and while fading out
        #expect(SpaceBarController.panelAlphaAction(isHoverOnly: true, isRevealed: true, isHiding: false) == .preserve)
        #expect(SpaceBarController.panelAlphaAction(isHoverOnly: true, isRevealed: false, isHiding: true) == .preserve)

        // Hover-only display with no active reveal or fade-out snaps to hidden
        #expect(SpaceBarController.panelAlphaAction(isHoverOnly: true, isRevealed: false, isHiding: false) == .hideImmediately)
    }

    // MARK: - Stale splash-window ID refresh

    @MainActor
    @Test("snapshotFingerprint detects replaced splash windows while ignoring z-order focus changes")
    func snapshotFingerprintTracksWindowIDsWithoutFocusFlicker() {
        let icon = NSImage(size: NSSize(width: 16, height: 16))
        func makeDisplay(windowIDs: [CGWindowID]) -> [SpaceBarDisplay] {
            let windows = windowIDs.map { SpaceBarWindowRef(windowID: $0, pid: 30767, title: "App", ownerName: "App") }
            let glyph = SpaceBarGlyph(pid: 30767, appName: "App", icon: icon, windows: windows)
            let space = SpaceBarSpace(id: 7, key: "space-7", number: 2, isCurrent: true, isFullScreen: false, glyphs: [glyph])
            return [SpaceBarDisplay(id: "display-1", spaces: [space])]
        }

        // Splash window 15297 replaced by main window 15304 (same PID, same count 1) -> fingerprint MUST change
        let splash = SpaceBarController.snapshotFingerprint(of: makeDisplay(windowIDs: [15297]), iconRevision: 0)
        let main = SpaceBarController.snapshotFingerprint(of: makeDisplay(windowIDs: [15304]), iconRevision: 0)
        #expect(splash != main)

        // Focusing between two open windows [100, 200] -> [200, 100] -> fingerprint stays identical (no bar redraw)
        let orderA = SpaceBarController.snapshotFingerprint(of: makeDisplay(windowIDs: [100, 200]), iconRevision: 0)
        let orderB = SpaceBarController.snapshotFingerprint(of: makeDisplay(windowIDs: [200, 100]), iconRevision: 0)
        #expect(orderA == orderB)
    }

    @Test("resolvedLiveWindow keeps a live preferred window and falls back when a splash window closed")
    func resolvedLiveWindowFallsBackWhenStale() {
        let splash = SpaceBarWindowRef(windowID: 15297, pid: 30767, title: " ", ownerName: "GGPoker")
        let main = SpaceBarWindowRef(windowID: 15304, pid: 30767, title: "GGPoker", ownerName: "GGPoker")

        #expect(SpaceBarController.resolvedLiveWindow(
            preferred: splash, isPreferredLive: true, liveWindows: [main]
        )?.windowID == 15297)

        #expect(SpaceBarController.resolvedLiveWindow(
            preferred: splash, isPreferredLive: false, liveWindows: [main]
        )?.windowID == 15304)

        #expect(SpaceBarController.resolvedLiveWindow(
            preferred: splash, isPreferredLive: false, liveWindows: []
        ) == nil)
    }

    // MARK: - Menu bar overlap prevention & narrow hover zone

    @Test("hoverZoneRect stays narrow at the center of the menu bar so wide bars never block status icons")
    func hoverZoneStaysNarrowAndCentered() {
        let laptop = CGRect(x: 0, y: 0, width: 1440, height: 900)
        // Even if the bar itself is 800 pt wide, the trigger strip stays narrow in the center
        let zone = SpaceBarController.hoverZoneRect(
            screenFrame: laptop, menuBarHeight: 24, notchWidth: nil
        )
        #expect(zone.width <= 200)
        #expect(zone.midX == laptop.midX)
        #expect(zone.minY == laptop.maxY - 24)
        #expect(zone.maxY == laptop.maxY + 1)

        // Notched display uses the notch width (clamped to >= 120 pt)
        let notched = SpaceBarController.hoverZoneRect(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            menuBarHeight: 37,
            notchWidth: 184
        )
        #expect(notched.width == 184)
        #expect(notched.midX == 756)
    }

    @Test("isCrowdedInMenuBar uses real measured left menus and right status icons with hysteresis")
    func menuBarCrowdingWithMeasuredOccupancy() {
        // Real setup with many menu bar status icons (1366 pt on right, 395 pt app menus on left):
        let heavyStatusBar = SpaceBarController.MenuBarOccupancy(leftWidth: 395, rightWidth: 1366)

        // At 3840 pt ultrawide: max inline = (1920 - 1366 - 12) * 2 = 1084 pt -> 722 pt fits comfortably
        #expect(!SpaceBarController.isCrowdedInMenuBar(
            panelWidth: 722, screenWidth: 3840, wasCrowded: false, occupancy: heavyStatusBar
        ))
        // At 3200 pt scaled: max inline = (1600 - 1366 - 12) * 2 = 444 pt -> 722 pt overlaps icons
        #expect(SpaceBarController.isCrowdedInMenuBar(
            panelWidth: 722, screenWidth: 3200, wasCrowded: false, occupancy: heavyStatusBar
        ))
        // At 2560 pt scaled Retina: status icons already cross screen center -> any pill is crowded
        #expect(SpaceBarController.isCrowdedInMenuBar(
            panelWidth: 722, screenWidth: 2560, wasCrowded: false, occupancy: heavyStatusBar
        ))

        // Typical 1440 pt MacBook with light icons (200 pt right) and wide app menus (360 pt left):
        // max inline = (720 - 360 - 12) * 2 = 696 pt
        let laptop = SpaceBarController.MenuBarOccupancy(leftWidth: 360, rightWidth: 200)
        #expect(!SpaceBarController.isCrowdedInMenuBar(
            panelWidth: 680, screenWidth: 1440, wasCrowded: false, occupancy: laptop
        ))
        #expect(SpaceBarController.isCrowdedInMenuBar(
            panelWidth: 710, screenWidth: 1440, wasCrowded: false, occupancy: laptop
        ))
        // Hysteresis (32 pt): stays crowded at 680 pt until shrinking to <= 664 pt
        #expect(SpaceBarController.isCrowdedInMenuBar(
            panelWidth: 680, screenWidth: 1440, wasCrowded: true, occupancy: laptop
        ))
        #expect(!SpaceBarController.isCrowdedInMenuBar(
            panelWidth: 660, screenWidth: 1440, wasCrowded: true, occupancy: laptop
        ))
    }

    @Test("menuBarOccupancy filters out menu-bar manager spacers and off-screen hidden icons")
    func menuBarOccupancyFiltersSpacersAndHiddenItems() {
        let primary = CGRect(x: 0, y: 0, width: 2560, height: 1080)
        let secondary = CGRect(x: 2560, y: 0, width: 1920, height: 1080)

        let leftMenus = [
            CGRect(x: 0, y: 0, width: 36, height: 24),   // Apple menu
            CGRect(x: 36, y: 0, width: 90, height: 24),  // App menu
            CGRect(x: 126, y: 0, width: 296, height: 24) // Last menu ends at 422
        ]
        let rightExtras = [
            CGRect(x: -500, y: 3, width: 24, height: 24),    // Hidden off-screen by Ice/Hidden Bar
            CGRect(x: 10, y: 3, width: 24, height: 24),      // Inside Apple-menu region (artifact)
            CGRect(x: 600, y: 3, width: 1000, height: 24),   // Wide spacer used by Hidden Bar/Ice
            CGRect(x: 1800, y: 3, width: 0, height: 24),     // Zero-width appearance probe
            CGRect(x: 1194, y: 3, width: 24, height: 24),    // Real leftmost status icon (1366 pt from right)
            CGRect(x: 2480, y: 3, width: 60, height: 24),    // Clock
            CGRect(x: 1200, y: 400, width: 30, height: 30)   // Not in menu bar (Y = 400)
        ]

        let measured = SpaceBarController.menuBarOccupancy(
            leftMenuFrames: leftMenus,
            rightExtraFrames: rightExtras,
            screenCGFrames: [primary, secondary],
            ownRightWidth: 900
        )
        #expect(measured == SpaceBarController.MenuBarOccupancy(leftWidth: 422, rightWidth: 1366))

        // Multi-monitor: items on secondary display measure relative to secondary display bounds
        let secondaryMeasured = SpaceBarController.menuBarOccupancy(
            leftMenuFrames: [CGRect(x: 2560, y: 0, width: 320, height: 24)],
            rightExtraFrames: [CGRect(x: 4180, y: 3, width: 28, height: 24)], // 4480 - 4180 = 300 pt
            screenCGFrames: [primary, secondary]
        )
        #expect(secondaryMeasured == SpaceBarController.MenuBarOccupancy(leftWidth: 320, rightWidth: 300))

        // Empty Accessibility results return nil so the geometric fallback applies
        #expect(SpaceBarController.menuBarOccupancy(
            leftMenuFrames: [],
            rightExtraFrames: [],
            screenCGFrames: [primary]
        ) == nil)
    }

    @Test("isCrowdedInMenuBar detects overflow on laptop/Retina screens with hysteresis and leaves ultrawides inline")
    func menuBarCrowdingWithHysteresis() {
        // 1440 pt Retina MacBook: max inline width = min(1440 - 880, 720) = 560 pt
        #expect(!SpaceBarController.isCrowdedInMenuBar(panelWidth: 500, screenWidth: 1440, wasCrowded: false))
        #expect(SpaceBarController.isCrowdedInMenuBar(panelWidth: 580, screenWidth: 1440, wasCrowded: false))

        // Hysteresis (32 pt): 545 pt stays crowded until it shrinks to <= 528 pt
        #expect(SpaceBarController.isCrowdedInMenuBar(panelWidth: 545, screenWidth: 1440, wasCrowded: true))
        #expect(!SpaceBarController.isCrowdedInMenuBar(panelWidth: 520, screenWidth: 1440, wasCrowded: true))

        // 1920 pt scaled Retina: max inline width = min(1040, 960) = 960 pt
        #expect(!SpaceBarController.isCrowdedInMenuBar(panelWidth: 900, screenWidth: 1920, wasCrowded: false))
        #expect(SpaceBarController.isCrowdedInMenuBar(panelWidth: 980, screenWidth: 1920, wasCrowded: false))

        // 3840 pt ultrawide: stays inline even with a wide bar
        #expect(!SpaceBarController.isCrowdedInMenuBar(panelWidth: 1400, screenWidth: 3840, wasCrowded: false))
    }

    @Test("Auto-Hide and crowded Automatic bars hover below the menu bar while roomy Automatic bars stay inline")
    func presentationHoverAndPlacementRules() {
        // Auto-Hide (.onHover) on a non-notched screen hovers and sits below the menu bar
        #expect(SpaceBarController.shouldHoverOnly(presentation: .onHover, hasNotch: false, isFullscreen: false, isCrowded: false))
        #expect(SpaceBarController.shouldPlaceBelowMenuBar(presentation: .onHover, hasNotch: false, isFullscreen: false, isCrowded: false))

        // Automatic on a roomy non-notched screen stays inline and always visible
        #expect(!SpaceBarController.shouldHoverOnly(presentation: .automatic, hasNotch: false, isFullscreen: false, isCrowded: false))
        #expect(!SpaceBarController.shouldPlaceBelowMenuBar(presentation: .automatic, hasNotch: false, isFullscreen: false, isCrowded: false))

        // Automatic on a crowded non-notched screen auto-hides below the menu bar
        #expect(SpaceBarController.shouldHoverOnly(presentation: .automatic, hasNotch: false, isFullscreen: false, isCrowded: true))
        #expect(SpaceBarController.shouldPlaceBelowMenuBar(presentation: .automatic, hasNotch: false, isFullscreen: false, isCrowded: true))

        // Notched display always places below the menu bar
        #expect(SpaceBarController.shouldPlaceBelowMenuBar(presentation: .always, hasNotch: true, isFullscreen: false, isCrowded: false))
        #expect(!SpaceBarController.shouldHoverOnly(presentation: .always, hasNotch: true, isFullscreen: false, isCrowded: false))

        // Always On on a non-notched display honors the user's explicit inline choice
        #expect(!SpaceBarController.shouldHoverOnly(presentation: .always, hasNotch: false, isFullscreen: false, isCrowded: true))
        #expect(!SpaceBarController.shouldPlaceBelowMenuBar(presentation: .always, hasNotch: false, isFullscreen: false, isCrowded: true))

        // Fullscreen spaces hover without dropping below the hidden menu bar
        #expect(SpaceBarController.shouldHoverOnly(presentation: .always, hasNotch: false, isFullscreen: true, isCrowded: false))
        #expect(!SpaceBarController.shouldPlaceBelowMenuBar(presentation: .onHover, hasNotch: false, isFullscreen: true, isCrowded: false))
    }

    @Test("panelFrame places below the menu bar on non-notched displays when belowMenuBar is true")
    func panelFramePlacesBelowMenuBarWhenRequested() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 876) // 24 pt menu bar, no notch

        let below = SpaceBarController.panelFrame(
            size: CGSize(width: 680, height: 26),
            screenFrame: screen,
            visibleFrame: visible,
            safeAreaTop: 0,
            belowMenuBar: true
        )
        #expect(below == CGRect(x: 380, y: 848, width: 680, height: 26))
        #expect(below.maxY <= visible.maxY)

        // Anchoring below an off-center menu-bar indicator centers the bar under the indicator
        // and clamps inside the screen edges.
        let anchored = SpaceBarController.panelFrame(
            size: CGSize(width: 400, height: 26),
            screenFrame: CGRect(x: 0, y: 0, width: 2560, height: 1080),
            visibleFrame: CGRect(x: 0, y: 0, width: 2560, height: 1050),
            safeAreaTop: 0,
            belowMenuBar: true,
            anchorMidX: 1162
        )
        #expect(anchored == CGRect(x: 962, y: 1022, width: 400, height: 26))
    }

    @Test("indicatorPlacement embeds the badge in the menu bar and shifts into the free gap when status icons cross center")
    func indicatorPlacementFitsMenuBarAndAvoidsStatusIcons() {
        let size = CGSize(width: 40, height: 20)

        // 3200 pt screen with heavy right icons (1366 pt): center 1600 is free -> sits dead center in menu bar
        let centered = SpaceBarController.indicatorPlacement(
            size: size,
            screenFrame: CGRect(x: 0, y: 0, width: 3200, height: 1080),
            visibleFrame: CGRect(x: 0, y: 0, width: 3200, height: 1050),
            occupancy: SpaceBarController.MenuBarOccupancy(leftWidth: 395, rightWidth: 1366)
        )
        #expect(!centered.belowMenuBar)
        #expect(centered.frame == CGRect(x: 1580, y: 1055, width: 40, height: 20))

        // 2560 pt screen where right status icons reach 1194 (past center 1280):
        // badge clamps cleanly left of 1194 - 12 = 1182 -> x = 1142, still inside the menu bar
        let shifted = SpaceBarController.indicatorPlacement(
            size: size,
            screenFrame: CGRect(x: 0, y: 0, width: 2560, height: 1080),
            visibleFrame: CGRect(x: 0, y: 0, width: 2560, height: 1050),
            occupancy: SpaceBarController.MenuBarOccupancy(leftWidth: 395, rightWidth: 1366)
        )
        #expect(!shifted.belowMenuBar)
        #expect(shifted.frame == CGRect(x: 1142, y: 1055, width: 40, height: 20))

        // Hover zone spans the full measured empty menu-bar gap [395 + 12, 1194 - 12] = [407, 1182],
        // staying completely clear of both left app menus (<= 395) and right status icons (>= 1194).
        let occupancy = SpaceBarController.MenuBarOccupancy(leftWidth: 395, rightWidth: 1366)
        let hover = SpaceBarController.indicatorHoverZone(
            indicatorFrame: shifted.frame,
            screenFrame: CGRect(x: 0, y: 0, width: 2560, height: 1080),
            menuBarHeight: 30,
            belowMenuBar: shifted.belowMenuBar,
            occupancy: occupancy
        )
        #expect(hover.minX == 407)
        #expect(hover.maxX == 1182)
        #expect(hover.minX > 395)
        #expect(hover.maxX < 1194)

        // Packed edge-to-edge menu bar (no 40 pt gap left): falls back below the menu bar
        let fallback = SpaceBarController.indicatorPlacement(
            size: size,
            screenFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
            visibleFrame: CGRect(x: 0, y: 0, width: 1280, height: 776),
            occupancy: SpaceBarController.MenuBarOccupancy(leftWidth: 620, rightWidth: 650)
        )
        #expect(fallback.belowMenuBar)
        #expect(fallback.frame.maxY <= 776)

        // Below-menu-bar fallback keeps a tight hover zone around the badge so no menu-bar icons trigger it
        let fallbackHover = SpaceBarController.indicatorHoverZone(
            indicatorFrame: fallback.frame,
            screenFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
            menuBarHeight: 24,
            belowMenuBar: true,
            occupancy: SpaceBarController.MenuBarOccupancy(leftWidth: 620, rightWidth: 650)
        )
        #expect(fallbackHover.width == fallback.frame.width + 16)

        // Indicator shows only on non-notched, non-fullscreen hover-only displays
        #expect(SpaceBarController.shouldShowIndicator(isHoverOnly: true, hasNotch: false, isFullscreen: false))
        #expect(!SpaceBarController.shouldShowIndicator(isHoverOnly: true, hasNotch: true, isFullscreen: false))
        #expect(!SpaceBarController.shouldShowIndicator(isHoverOnly: true, hasNotch: false, isFullscreen: true))
        #expect(!SpaceBarController.shouldShowIndicator(isHoverOnly: false, hasNotch: false, isFullscreen: false))
    }

    // MARK: - Accessibility role for menu bar manager compatibility

    @MainActor
    @Test("Desktops Bar panel and hosting view report AXToolbar rather than AXGroup or AXWindow on padding and gaps")
    func spaceBarAccessibilityRoleAvoidsGenericGroupOrWindow() {
        let content = HStack(spacing: 12) {
            HStack(spacing: 6) {
                Text("1")
                Image(systemName: "plus")
                    .accessibilityAddTraits(.isButton)
            }
            .padding(.horizontal, 8)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Desktop 1")
        }
        .padding(.horizontal, 10)
        .frame(width: 200, height: 28)

        let panel = SpaceBarPanel(
            contentRect: NSRect(x: -5000, y: -5000, width: 200, height: 28),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let host = SpaceBarHostingView(rootView: content)
        host.frame = NSRect(x: 0, y: 0, width: 200, height: 28)
        panel.contentView = host
        panel.orderFrontRegardless()
        defer { panel.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        #expect(host.accessibilityRole() == .toolbar)

        // Probe across the bar's padding, edges, and gaps — no point may resolve to AXGroup or AXWindow.
        for dx in stride(from: 2.0, through: 198.0, by: 14.0) {
            let point = NSPoint(x: -5000 + dx, y: -5000 + 14)
            let hit = panel.accessibilityHitTest(point)
            let role = (hit as? any NSAccessibilityProtocol)?.accessibilityRole()
            #expect(role != nil)
            #expect(role != .group)
            #expect(role != .window)
        }
    }

    @MainActor
    @Test("SpaceBarAccessibility preserves leaf roles and falls back from generic AXGroup/AXWindow to toolbar")
    func spaceBarAccessibilityHitResolverPreservesLeafRoles() {
        let toolbar = NSAccessibilityElement()
        toolbar.setAccessibilityRole(.toolbar)

        let group = NSAccessibilityElement()
        group.setAccessibilityRole(.group)

        let window = NSAccessibilityElement()
        window.setAccessibilityRole(.window)

        let button = NSAccessibilityElement()
        button.setAccessibilityRole(.button)

        let image = NSAccessibilityElement()
        image.setAccessibilityRole(.image)

        let label = NSAccessibilityElement()
        label.setAccessibilityRole(.staticText)

        #expect((SpaceBarAccessibility.resolvedHit(nil, fallback: toolbar) as AnyObject) === toolbar)
        #expect((SpaceBarAccessibility.resolvedHit(group, fallback: toolbar) as AnyObject) === toolbar)
        #expect((SpaceBarAccessibility.resolvedHit(window, fallback: toolbar) as AnyObject) === toolbar)
        #expect((SpaceBarAccessibility.resolvedHit(button, fallback: toolbar) as AnyObject) === button)
        #expect((SpaceBarAccessibility.resolvedHit(image, fallback: toolbar) as AnyObject) === image)
        #expect((SpaceBarAccessibility.resolvedHit(label, fallback: toolbar) as AnyObject) === label)
    }
}
