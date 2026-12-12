//
//  WindowFlowTests.swift
//  RaptoTests
//
//  Unit tests for Window Flow's pure layout, spring, scroll coasting,
//  title formatting, mini-player filtering, and hotkey presets.
//

import Carbon
import CoreGraphics
import Foundation
import Testing
@testable import Rapto

struct WindowFlowTests {

    @Test func springSettlesSmoothlyToTarget() {
        var spring = WindowFlowSpring(0, stiffness: 200, damping: 26)
        spring.target = 1.0
        for _ in 0..<240 {
            spring.step(1.0 / 120.0)
        }
        #expect(spring.isSettled)
        #expect(spring.value == 1.0)
        #expect(spring.velocity == 0)
    }

    @Test func springCanRedirectMidFlight() {
        var spring = WindowFlowSpring(0, stiffness: 220, damping: 24)
        spring.target = 3.0
        for _ in 0..<20 {
            spring.step(1.0 / 120.0)
        }
        #expect(spring.value > 0.2)
        spring.target = 1.0
        for _ in 0..<240 {
            spring.step(1.0 / 120.0)
        }
        #expect(spring.isSettled)
        #expect(spring.value == 1.0)
    }

    @Test func coastTargetClampsToBoundsAndRounds() {
        // Gentle forward flick from 1.2 -> coasts to 2
        let mid = WindowFlowLayout.coastTarget(position: 1.2, velocity: 2.0, coastSeconds: 0.42, count: 6)
        #expect(mid == 2.0)

        // Strong forward flick clamps at last card (5)
        let maxEnd = WindowFlowLayout.coastTarget(position: 3.0, velocity: 25.0, coastSeconds: 0.42, count: 6)
        #expect(maxEnd == 5.0)

        // Strong backward flick clamps at 0
        let minEnd = WindowFlowLayout.coastTarget(position: 1.0, velocity: -20.0, coastSeconds: 0.42, count: 6)
        #expect(minEnd == 0.0)

        // Single card always stays at 0
        let single = WindowFlowLayout.coastTarget(position: 0, velocity: 5.0, coastSeconds: 0.42, count: 1)
        #expect(single == 0.0)
    }

    @Test func cardSizeShrinksSmoothlyAwayFromCenterAndPreservesAspect() {
        let centerBox = CGSize(width: 800, height: 500)
        let sideBox = CGSize(width: 320, height: 220)
        let aspect: CGFloat = 1.6

        let center = WindowFlowLayout.cardSize(index: 2, at: 2.0, centerBox: centerBox, sideBox: sideBox, aspect: aspect)
        let neighbor = WindowFlowLayout.cardSize(index: 3, at: 2.0, centerBox: centerBox, sideBox: sideBox, aspect: aspect)
        let outer = WindowFlowLayout.cardSize(index: 5, at: 2.0, centerBox: centerBox, sideBox: sideBox, aspect: aspect)

        #expect(abs(center.width / center.height - aspect) < 0.01)
        #expect(center.width > neighbor.width)
        #expect(neighbor.width > outer.width)
    }

    @Test func miniPlayerFilterExcludesPictureInPictureAndTinyPanels() {
        #expect(WindowFlowLayout.isExcludedMiniPlayer(title: "Picture in Picture", size: CGSize(width: 480, height: 270)))
        #expect(WindowFlowLayout.isExcludedMiniPlayer(title: "Picture-in-Picture", size: CGSize(width: 480, height: 270)))
        #expect(WindowFlowLayout.isExcludedMiniPlayer(title: "Palette", size: CGSize(width: 90, height: 60)))
        #expect(!WindowFlowLayout.isExcludedMiniPlayer(title: "Project Notes", size: CGSize(width: 900, height: 640)))
    }

    @Test func bindingMatcherMatchesExactKeyAndModifiers() {
        let ctrlOptS = HotkeyBinding(keyCode: 0x01, modifiers: UInt32(controlKey | optionKey))
        #expect(WindowFlowLayout.matchesBinding(keyCode: 1, flags: [.maskControl, .maskAlternate], binding: ctrlOptS))
        #expect(!WindowFlowLayout.matchesBinding(keyCode: 1, flags: [.maskControl, .maskAlternate, .maskShift], binding: ctrlOptS))
        #expect(!WindowFlowLayout.matchesBinding(keyCode: 2, flags: [.maskControl, .maskAlternate], binding: ctrlOptS))
        #expect(!WindowFlowLayout.matchesBinding(keyCode: 1, flags: [.maskControl, .maskAlternate], binding: .cleared))
    }

    @Test func nameFormatStripsDuplicateAppAffixes() {
        let label = WindowFlowNameFormat.makeLabel(
            appName: "Safari",
            title: "Settings — Safari",
            desktopNumber: 2,
            isFullScreen: false,
            isOnCurrentDesktop: true
        )
        #expect(label.headline == "Settings")
        #expect(label.subtitle == "Safari  ·  Desktop 2 · Current")
        #expect(label.isCurrentDesktop)

        let sameLabel = WindowFlowNameFormat.makeLabel(
            appName: "Notes",
            title: "Notes",
            desktopNumber: 3,
            isFullScreen: false,
            isOnCurrentDesktop: false
        )
        #expect(sameLabel.headline == "Notes")
        #expect(sameLabel.subtitle == "Desktop 3")
    }

    @Test func themesCycleThroughAllFourInOrder() {
        #expect(WindowFlowTheme.azure.next == .dusk)
        #expect(WindowFlowTheme.dusk.next == .night)
        #expect(WindowFlowTheme.night.next == .glass)
        #expect(WindowFlowTheme.glass.next == .azure)
    }

    @Test func windowFlowHotkeyHasNoConflictsInDefaultPresets() {
        for preset in [HotkeyPreset.rapto, HotkeyPreset.vimStyle] {
            let flowBinding = preset.bindings[.openWindowFlow]
            #expect(flowBinding != nil)
            let duplicates = preset.bindings.filter { $0.key != .openWindowFlow && $0.value == flowBinding }
            #expect(duplicates.isEmpty)
        }
    }
}

@MainActor
struct WindowFlowShortcutMergeTests {

    private let flowDefault = HotkeyBinding(keyCode: 0x01, modifiers: UInt32(controlKey | optionKey))
    private var base: [HotkeyAction: HotkeyBinding] { HotkeyPreset.rapto.bindings }

    @Test("A user who changed other shortcuts still gets the Window Flow default")
    func defaultIsKeptWhenFree() {
        let custom: [HotkeyAction: HotkeyBinding] = [.restoreLayout: HotkeyBinding(keyCode: 0x0F, modifiers: UInt32(optionKey))]
        let merged = HotkeyPresetStorage.customBindings(base: base, custom: custom)
        #expect(merged[.openWindowFlow] == flowDefault)
    }

    @Test("The default gives way to a shortcut the user already put on another action")
    func defaultYieldsToTheUsersShortcut() {
        let merged = HotkeyPresetStorage.customBindings(base: base, custom: [.restoreLayout: flowDefault])
        #expect(merged[.openWindowFlow] == nil)
        #expect(merged[.restoreLayout] == flowDefault)
    }

    @Test("The user's own Window Flow shortcut is kept, whatever else it matches")
    func ownChoiceIsKept() {
        let own = HotkeyBinding(keyCode: 0x03, modifiers: UInt32(controlKey | optionKey))
        let merged = HotkeyPresetStorage.customBindings(base: base, custom: [.openWindowFlow: own, .restoreLayout: flowDefault])
        #expect(merged[.openWindowFlow] == own)
    }

    @Test("A cleared shortcut does not count as taken")
    func clearedShortcutIsNotTaken() {
        let merged = HotkeyPresetStorage.customBindings(base: base, custom: [.restoreLayout: .cleared])
        #expect(merged[.openWindowFlow] == flowDefault)
        #expect(merged[.restoreLayout] == nil)
    }
}

struct WindowFlowCacheSizeTests {

    @Test("A cached picture is scaled to fit and keeps its proportions")
    func fitsInsideTheLimit() {
        let size = WindowFlowLayout.fittedSize(CGSize(width: 4000, height: 1880), in: CGSize(width: 1536, height: 875))
        #expect(size == CGSize(width: 1536, height: 722))
    }

    @Test("A picture that already fits is not enlarged")
    func smallPictureStaysAsItIs() {
        let size = WindowFlowLayout.fittedSize(CGSize(width: 800, height: 600), in: CGSize(width: 1536, height: 875))
        #expect(size == CGSize(width: 800, height: 600))
    }
}

struct WindowFlowTitleResolutionTests {

    @Test("Fresh ScreenCaptureKit title takes priority over stale cached title after a tab change")
    func freshSCWindowTitleBeatsCachedTitle() {
        let fresh = WindowFlowTitleResolution.initialTitle(
            lacksListedTitle: true,
            appName: "Safari",
            scWindowTitle: "New Tab — Safari",
            cachedTitle: "Old Tab — Safari"
        )
        #expect(fresh.title == "New Tab — Safari")
        #expect(fresh.fromFreshSCWindow)

        // When ScreenCaptureKit is unavailable (no Screen Recording) or returns only the app name,
        // fall back to cachedTitle immediately while background Accessibility refreshes it.
        let noSC = WindowFlowTitleResolution.initialTitle(
            lacksListedTitle: true,
            appName: "Safari",
            scWindowTitle: nil,
            cachedTitle: "Old Tab — Safari"
        )
        #expect(noSC.title == "Old Tab — Safari")
        #expect(!noSC.fromFreshSCWindow)

        let genericSC = WindowFlowTitleResolution.initialTitle(
            lacksListedTitle: true,
            appName: "Safari",
            scWindowTitle: "Safari",
            cachedTitle: "Old Tab — Safari"
        )
        #expect(genericSC.title == "Old Tab — Safari")
        #expect(!genericSC.fromFreshSCWindow)

        // Entries that already carry a real CGWindowList title do not override it.
        let alreadyListed = WindowFlowTitleResolution.initialTitle(
            lacksListedTitle: false,
            appName: "Safari",
            scWindowTitle: "Other",
            cachedTitle: "Cached"
        )
        #expect(alreadyListed.title == nil)
        #expect(!alreadyListed.fromFreshSCWindow)
    }

    @Test("Accessibility title refresh includes all lacksListedTitle entries even when prefilled from titleCache")
    @MainActor
    func accessibilityRefreshIncludesCachedUntitledEntries() {
        let cachedBrowser = WindowSwitcherEntry(
            window: SpaceBarWindowRef(windowID: 501, pid: 100, title: "", ownerName: "Safari"),
            appName: "Safari",
            spaceID: 1,
            displayID: "display-1",
            desktopNumber: 1,
            isFullScreen: false,
            isOnCurrentDesktop: true,
            displayName: nil,
            resolvedTitle: "Old Tab"
        )
        let uncachedBrowser = WindowSwitcherEntry(
            window: SpaceBarWindowRef(windowID: 502, pid: 100, title: "Safari", ownerName: "Safari"),
            appName: "Safari",
            spaceID: 1,
            displayID: "display-1",
            desktopNumber: 1,
            isFullScreen: false,
            isOnCurrentDesktop: true,
            displayName: nil,
            resolvedTitle: nil
        )
        let listedEditor = WindowSwitcherEntry(
            window: SpaceBarWindowRef(windowID: 503, pid: 101, title: "README.md", ownerName: "TextEdit"),
            appName: "TextEdit",
            spaceID: 1,
            displayID: "display-1",
            desktopNumber: 1,
            isFullScreen: false,
            isOnCurrentDesktop: true,
            displayName: nil,
            resolvedTitle: nil
        )

        let toRefresh = WindowFlowTitleResolution.entriesNeedingAccessibilityRefresh(
            from: [cachedBrowser, uncachedBrowser, listedEditor]
        )
        #expect(toRefresh.map(\.id) == [501, 502])
    }
}
