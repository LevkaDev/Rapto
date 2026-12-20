//
//  SettingsAndHotkeysLifecycleTests.swift
//  RaptoTests
//
//  Verifies live settings and hotkey lifecycle fixes:
//  - #25: Focus Mode hotkey unregistration/re-registration and cold-start initialization
//  - #26: Multi-monitor hotkey updates on 1 -> 2 -> 1 display changes and Resume
//  - #27: Window grouping hotkey and Manual auto-grouping observers toggled live
//  - #28: Snap Back single-display persistence separate from multi-monitor auto-lock
//

import Testing
import Foundation
import AppKit
import Carbon.HIToolbox
@testable import Rapto

@MainActor
@Suite("Settings and Hotkeys Lifecycle Tests", .serialized)
struct SettingsAndHotkeysLifecycleTests {

    private static let allModifiers = UInt32(cmdKey | optionKey | controlKey | shiftKey)

    /// Harmless unused F-keys (F13, F14, F15, F20) distinct from HotkeySuspendTests (F16-F19)
    /// and never colliding with real shortcuts in a running Rapto instance.
    private static func makeSafeTestPreset(
        includeFullscreen: Bool = true,
        includeGroupCycle: Bool = true,
        includeMoveLeft: Bool = true,
        includeMoveRight: Bool = true
    ) -> HotkeyPreset {
        var bindings: [HotkeyAction: HotkeyBinding] = [
            .openOverlay: HotkeyBinding(keyCode: UInt32(kVK_F20), modifiers: allModifiers)
        ]
        if includeFullscreen {
            bindings[.toggleFullscreen] = HotkeyBinding(keyCode: UInt32(kVK_F13), modifiers: allModifiers)
        }
        if includeGroupCycle {
            bindings[.cycleGroupForward] = HotkeyBinding(keyCode: UInt32(kVK_F14), modifiers: allModifiers)
        }
        if includeMoveLeft {
            bindings[.moveToScreenLeft] = HotkeyBinding(keyCode: UInt32(kVK_F15), modifiers: allModifiers)
        }
        if includeMoveRight {
            bindings[.moveToScreenRight] = HotkeyBinding(keyCode: UInt32(kVK_F15), modifiers: UInt32(cmdKey | optionKey | controlKey))
        }
        return HotkeyPreset(type: .custom, bindings: bindings)
    }

    private func makeTestWindow(id: CGWindowID, pid: pid_t = 4242, owner: String = "TestApp", frame: CGRect) -> WindowInfo {
        WindowInfo(
            windowID: id,
            ownerPID: pid,
            title: "\(owner) \(id)",
            ownerName: owner,
            bundleIdentifier: "com.example.\(owner.lowercased())",
            frame: frame
        )
    }

    // MARK: - #25: Focus Mode Hotkey & Cold-Start Lifecycle

    @Test("Disabling Focus Mode unregisters its hotkey and re-enabling restores it without restart")
    func focusModeToggleUnregistersAndReregistersHotkey() {
        let appState = AppState(startServices: false)
        defer { appState.hotkeyManager.unregisterAllHotkeys() }

        let focusService = FocusModeService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            observeMouseEvents: false
        )
        appState.focusModeService = focusService
        appState.hotkeyPresetOverride = Self.makeSafeTestPreset()
        appState.focusModeEnabled = true
        appState.setupFocusMode()
        appState.applyHotkeyPreset(.custom)

        #expect(focusService.isActive)
        #expect(appState.hotkeyManager.hasFullscreenHotkey)
        #expect(appState.hotkeyManager.hasStoredFullscreenHotkey)

        // Turning Focus Mode off stops the service AND releases the global shortcut
        appState.focusModeEnabled = false
        #expect(!focusService.isActive)
        #expect(!appState.hotkeyManager.hasFullscreenHotkey)
        #expect(!appState.hotkeyManager.hasStoredFullscreenHotkey)
        #expect(!appState.toggleFullscreen().isPerformed)

        // Passthrough suspend/resume must not resurrect the disabled Focus Mode hotkey
        appState.hotkeyManager.suspendHotkeys()
        appState.hotkeyManager.resumeHotkeys()
        #expect(!appState.hotkeyManager.hasFullscreenHotkey)

        // Turning Focus Mode back on starts the service AND re-registers the shortcut
        appState.focusModeEnabled = true
        #expect(focusService.isActive)
        #expect(appState.hotkeyManager.hasFullscreenHotkey)
        #expect(appState.hotkeyManager.hasStoredFullscreenHotkey)
    }

    @Test("Applying a hotkey preset with Focus Mode disabled does not register the Focus Mode shortcut")
    func applyPresetRespectsDisabledFocusMode() {
        let appState = AppState(startServices: false)
        defer { appState.hotkeyManager.unregisterAllHotkeys() }

        appState.hotkeyPresetOverride = Self.makeSafeTestPreset()
        appState.focusModeEnabled = false
        appState.applyHotkeyPreset(.custom)

        #expect(!appState.hotkeyManager.hasFullscreenHotkey)
        #expect(!appState.hotkeyManager.hasStoredFullscreenHotkey)
    }

    @Test("Enabling Focus Mode after a cold start with Focus Mode disabled wires modifier, custom zone, and callback")
    func coldStartDisabledFocusModeInitializesFullyWhenEnabledLater() {
        let appState = AppState(startServices: false)
        defer { appState.hotkeyManager.unregisterAllHotkeys() }

        let customZone = CGRect(x: 0.1, y: 0.15, width: 0.8, height: 0.7)
        // Simulate saved preferences loaded BEFORE FocusModeService was started/configured
        appState.focusModeEnabled = false
        appState.focusModeDoubleTapEnabled = true
        appState.focusModeDoubleTapModifier = .command
        appState.focusModeZone = customZone

        let focusService = FocusModeService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            observeMouseEvents: false
        )
        appState.focusModeService = focusService
        appState.hotkeyPresetOverride = Self.makeSafeTestPreset()

        // Cold start with Focus Mode off
        appState.setupFocusMode()
        appState.applyHotkeyPreset(.custom)
        #expect(!focusService.isActive)
        #expect(!appState.hotkeyManager.hasFullscreenHotkey)

        // User turns Focus Mode on later without restarting Rapto
        appState.focusModeEnabled = true

        #expect(focusService.isActive)
        #expect(focusService.doubleTapEnabled == true)
        #expect(focusService.doubleTapModifier == .command)
        #expect(focusService.customZone == customZone)
        #expect(focusService.onWindowExpanded != nil)
        #expect(appState.hotkeyManager.hasFullscreenHotkey)
    }

    @Test("Toggling Focus Mode while paused defers activation and hotkey update until Resume")
    func focusModeToggledWhilePausedReconcilesOnResume() {
        let appState = AppState(startServices: false)
        defer { appState.hotkeyManager.unregisterAllHotkeys() }

        let customZone = CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        let focusService = FocusModeService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            observeMouseEvents: false
        )
        appState.focusModeService = focusService
        appState.hotkeyPresetOverride = Self.makeSafeTestPreset()
        appState.focusModeEnabled = false
        appState.focusModeDoubleTapModifier = .shift
        appState.focusModeZone = customZone
        appState.setupFocusMode()
        appState.applyHotkeyPreset(.custom)

        appState.isPaused = true
        appState.focusModeEnabled = true

        // While paused, Focus Mode remains stopped and shortcut is not live
        #expect(!focusService.isActive)
        #expect(!appState.hotkeyManager.hasFullscreenHotkey)

        // Resuming starts Focus Mode with all settings and registers its hotkey
        appState.isPaused = false
        #expect(focusService.isActive)
        #expect(focusService.doubleTapModifier == .shift)
        #expect(focusService.customZone == customZone)
        #expect(appState.hotkeyManager.hasFullscreenHotkey)

        // Turning Focus Mode off while paused removes its hotkey on Resume
        appState.isPaused = true
        appState.focusModeEnabled = false
        appState.isPaused = false
        #expect(!focusService.isActive)
        #expect(!appState.hotkeyManager.hasFullscreenHotkey)
        #expect(!appState.hotkeyManager.hasStoredFullscreenHotkey)
    }

    // MARK: - #26: Multi-Monitor Hotkeys on Screen Changes & Resume

#if DEBUG
    @Test("Switching styles can reuse a screen move shortcut for directional focus")
    func screenShortcutBecomesFocus() throws {
        let app = AppState(startServices: false)
        defer { app.hotkeyManager.unregisterAllHotkeys() }
        app.screenManager.isMultiMonitorOverride = true
        var first = Self.makeSafeTestPreset()
        first.bindings[.toggleFloat] = first.bindings.removeValue(forKey: .toggleFullscreen)
        app.hotkeyPresetOverride = first
        app.applyHotkeyPreset(.custom)
        try #require(app.hotkeyManager.windowMoveHotkeyCount == 2)
        var next = first
        next.bindings[.focusLeft] = next.bindings.removeValue(forKey: .moveToScreenLeft)
        next.bindings[.focusRight] = next.bindings.removeValue(forKey: .openOverlay)
        next.bindings[.focusUp] = next.bindings.removeValue(forKey: .cycleGroupForward)
        next.bindings[.focusDown] = next.bindings.removeValue(forKey: .toggleFloat)
        app.hotkeyPresetOverride = next
        app.applyHotkeyPreset(.custom)
        #expect(app.hotkeyManager.windowMoveHotkeyCount == 1)
        #expect(app.hotkeyManager.directional.matches(next))
    }
#endif

    @Test("Multi-monitor hotkeys register on 1 -> 2 and unregister on 2 -> 1 without re-applying preset")
    func multiMonitorHotkeysTrackDisplayTransitions() {
        let appState = AppState(startServices: false)
        defer { appState.hotkeyManager.unregisterAllHotkeys() }

        appState.hotkeyPresetOverride = Self.makeSafeTestPreset()
        appState.screenManager.isMultiMonitorOverride = false
        appState.applyHotkeyPreset(.custom)

        // Single display: no move-to-screen hotkeys, other hotkeys stay registered
        #expect(appState.hotkeyManager.windowMoveHotkeyCount == 0)
        #expect(appState.hotkeyManager.storedWindowMoveHotkeyCount == 0)
        #expect(appState.hotkeyManager.hasFullscreenHotkey)

        // Connect second display (1 -> 2)
        appState.screenManager.isMultiMonitorOverride = true
        appState.handleScreensChanged(confirmScreenLoss: true)

        #expect(appState.hotkeyManager.windowMoveHotkeyCount == 2)
        #expect(appState.hotkeyManager.storedWindowMoveHotkeyCount == 2)
        #expect(appState.hotkeyManager.hasFullscreenHotkey)

        // Disconnect second display (2 -> 1)
        appState.screenManager.isMultiMonitorOverride = false
        appState.handleScreensChanged(confirmScreenLoss: true)

        #expect(appState.hotkeyManager.windowMoveHotkeyCount == 0)
        #expect(appState.hotkeyManager.storedWindowMoveHotkeyCount == 0)
        #expect(appState.hotkeyManager.hasFullscreenHotkey)

        // Suspend/resume after disconnect must not bring back multi-monitor hotkeys
        appState.hotkeyManager.suspendHotkeys()
        appState.hotkeyManager.resumeHotkeys()
        #expect(appState.hotkeyManager.windowMoveHotkeyCount == 0)
    }

    @Test("Display connection changes during Pause update multi-monitor hotkeys on Resume")
    func multiMonitorHotkeysUpdateOnResumeAfterPausedDisplayChange() {
        let appState = AppState(startServices: false)
        defer { appState.hotkeyManager.unregisterAllHotkeys() }

        appState.hotkeyPresetOverride = Self.makeSafeTestPreset(includeMoveLeft: true, includeMoveRight: false)
        appState.screenManager.isMultiMonitorOverride = false
        appState.applyHotkeyPreset(.custom)
        #expect(appState.hotkeyManager.windowMoveHotkeyCount == 0)

        appState.isPaused = true
        appState.screenManager.isMultiMonitorOverride = true
        appState.handleScreensChanged(confirmScreenLoss: true)
        #expect(appState.hotkeyManager.windowMoveHotkeyCount == 0)

        appState.isPaused = false
        #expect(appState.hotkeyManager.windowMoveHotkeyCount == 1)

        // Unplug while paused -> removed on Resume
        appState.isPaused = true
        appState.screenManager.isMultiMonitorOverride = false
        appState.isPaused = false
        #expect(appState.hotkeyManager.windowMoveHotkeyCount == 0)
        #expect(appState.hotkeyManager.storedWindowMoveHotkeyCount == 0)
    }

    // MARK: - #27: Window Grouping & Auto-Group Live Lifecycle

    @Test("Enabling Auto-group Same App on an active Manual layout starts grouping observers live")
    func enablingAutoGroupSameAppStartsManualObserversImmediately() {
        let appState = AppState(startServices: false)
        defer { appState.hotkeyManager.unregisterAllHotkeys() }

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let spaceID = appState.spaceID(for: screen)
        let win = makeTestWindow(id: 50_001, frame: CGRect(x: 0, y: 0, width: 600, height: 800))

        // Start in Manual with Auto-group Same App OFF
        appState.isGroupingEnabled = true
        appState.autoGroupSameApp = false
        appState.layoutManager.setLayout(
            template: PredefinedTemplates.halvesVertical,
            windows: [win],
            forScreenID: screenID,
            spaceID: spaceID
        )
        #expect(!appState.isManualGroupingObserversActive)
        #expect(!appState.isGlobalWindowMonitoringActive)

        // Turning Auto-group Same App ON attaches observers immediately without reapplying layout
        appState.autoGroupSameApp = true
        #expect(appState.isManualGroupingObserversActive)
        #expect(appState.isGlobalWindowMonitoringActive)
        #expect(appState.lastKnownWindowIDs.contains(win.windowID))

        // Turning it back OFF tears down observers cleanly
        appState.autoGroupSameApp = false
        #expect(!appState.isManualGroupingObserversActive)
        #expect(!appState.isGlobalWindowMonitoringActive)
    }

    @Test("Toggling Enable Grouping updates the group-cycling hotkey and observers live")
    func togglingGroupingUpdatesHotkeyAndObservers() {
        let appState = AppState(startServices: false)
        defer { appState.hotkeyManager.unregisterAllHotkeys() }

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let spaceID = appState.spaceID(for: screen)
        let win = makeTestWindow(id: 50_010, frame: CGRect(x: 0, y: 0, width: 600, height: 800))

        appState.hotkeyPresetOverride = Self.makeSafeTestPreset()
        appState.isGroupingEnabled = false
        appState.autoGroupSameApp = true
        appState.layoutManager.setLayout(
            template: PredefinedTemplates.halvesVertical,
            windows: [win],
            forScreenID: screenID,
            spaceID: spaceID
        )
        appState.applyHotkeyPreset(.custom)

        #expect(!appState.hotkeyManager.hasGroupCyclingHotkey)
        #expect(!appState.hotkeyManager.hasStoredGroupCyclingHotkey)
        #expect(!appState.isManualGroupingObserversActive)

        // Turning Enable Grouping ON registers the shortcut and starts observers
        appState.isGroupingEnabled = true
        #expect(appState.hotkeyManager.hasGroupCyclingHotkey)
        #expect(appState.hotkeyManager.hasStoredGroupCyclingHotkey)
        #expect(appState.isManualGroupingObserversActive)

        // Turning Enable Grouping OFF unregisters the shortcut and removes observers
        appState.isGroupingEnabled = false
        #expect(!appState.hotkeyManager.hasGroupCyclingHotkey)
        #expect(!appState.hotkeyManager.hasStoredGroupCyclingHotkey)
        #expect(!appState.isManualGroupingObserversActive)
        #expect(!appState.isGlobalWindowMonitoringActive)

        // Passthrough suspend/resume must not resurrect the disabled group cycling hotkey
        appState.hotkeyManager.suspendHotkeys()
        appState.hotkeyManager.resumeHotkeys()
        #expect(!appState.hotkeyManager.hasGroupCyclingHotkey)
    }

    // MARK: - #28: Snap Back Single-Display Persistence & Multi-Monitor Auto-Lock

    @Test("Single-display Snap Back preference persists across restarts and survives multi-monitor lock/unplug")
    func snapBackPreferencePersistsAndRestoresAfterMultiMonitor() {
        let store = TestDefaults(prefix: "rapto.snapback.lifecycle")
        defer { store.remove() }

        let appState = AppState(startServices: false)
        let snapBackService = SnapBackService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            layoutManager: appState.layoutManager,
            observeMouseEvents: false
        )
        appState.snapBackService = snapBackService
        appState.snapBackPreferenceDefaults = store.defaults
        appState.screenManager.isMultiMonitorOverride = false

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let spaceID = appState.spaceID(for: screen)
        appState.screenConfigurations[ConfigurationKey.make(spaceID: spaceID, screenID: screenID)] = ScreenConfiguration(
            mode: .manualAssignment,
            templateID: PredefinedTemplates.halvesVertical.id
        )

        // Turn Snap Back OFF on a single display -> saved to defaults and service stopped
        appState.snapBackEnabled = false
        #expect(store.defaults.object(forKey: "snapBackEnabled") as? Bool == false)
        #expect(!snapBackService.isActive)

        // Plug in a second monitor -> effective Snap Back auto-locks ON, saved choice remains false
        appState.screenManager.isMultiMonitorOverride = true
        appState.handleScreensChanged(confirmScreenLoss: true)
        #expect(appState.snapBackEnabled == true)
        #expect(snapBackService.isActive)
        #expect(store.defaults.object(forKey: "snapBackEnabled") as? Bool == false)

        // Unplug the second monitor -> restores saved single-display choice (false)
        appState.screenManager.isMultiMonitorOverride = false
        appState.handleScreensChanged(confirmScreenLoss: true)
        #expect(appState.snapBackEnabled == false)
        #expect(!snapBackService.isActive)
        #expect(store.defaults.object(forKey: "snapBackEnabled") as? Bool == false)

        // Restart on a single monitor -> reloads false from defaults
        let restartedSingle = AppState(startServices: false)
        restartedSingle.snapBackPreferenceDefaults = store.defaults
        restartedSingle.screenManager.isMultiMonitorOverride = false
        restartedSingle.loadSnapBackPreference(from: store.defaults)
        #expect(restartedSingle.snapBackUserPreference == false)
        #expect(restartedSingle.snapBackEnabled == false)

        // Restart with two monitors connected -> auto-locks ON without overwriting saved false, then restores false on unplug
        let restartedMulti = AppState(startServices: false)
        restartedMulti.snapBackPreferenceDefaults = store.defaults
        restartedMulti.screenManager.isMultiMonitorOverride = true
        restartedMulti.loadSnapBackPreference(from: store.defaults)
        #expect(restartedMulti.snapBackUserPreference == false)
        #expect(restartedMulti.snapBackEnabled == true)
        #expect(store.defaults.object(forKey: "snapBackEnabled") as? Bool == false)

        restartedMulti.screenManager.isMultiMonitorOverride = false
        restartedMulti.handleScreensChanged(confirmScreenLoss: true)
        #expect(restartedMulti.snapBackEnabled == false)
    }

    @Test("Grouping and Snap Back changes made during Pause reconcile cleanly on Resume")
    func groupingAndSnapBackChangesDuringPauseReconcileOnResume() {
        let store = TestDefaults(prefix: "rapto.pause.lifecycle")
        defer { store.remove() }

        let appState = AppState(startServices: false)
        defer { appState.hotkeyManager.unregisterAllHotkeys() }

        let snapBackService = SnapBackService(
            accessibilityService: appState.accessibilityService,
            screenManager: appState.screenManager,
            windowManager: appState.windowManager,
            layoutManager: appState.layoutManager,
            observeMouseEvents: false
        )
        appState.snapBackService = snapBackService
        appState.snapBackPreferenceDefaults = store.defaults
        appState.hotkeyPresetOverride = Self.makeSafeTestPreset()
        appState.screenManager.isMultiMonitorOverride = false

        let screen = appState.screenManager.activeScreen()
        let screenID = appState.screenManager.identifier(for: screen)
        let spaceID = appState.spaceID(for: screen)
        let win = makeTestWindow(id: 50_020, frame: CGRect(x: 0, y: 0, width: 600, height: 800))
        appState.screenConfigurations[ConfigurationKey.make(spaceID: spaceID, screenID: screenID)] = ScreenConfiguration(
            mode: .manualAssignment,
            templateID: PredefinedTemplates.halvesVertical.id
        )
        appState.layoutManager.setLayout(
            template: PredefinedTemplates.halvesVertical,
            windows: [win],
            forScreenID: screenID,
            spaceID: spaceID
        )

        appState.isGroupingEnabled = true
        appState.autoGroupSameApp = true
        appState.snapBackEnabled = true
        appState.applyHotkeyPreset(.custom)

        #expect(appState.hotkeyManager.hasGroupCyclingHotkey)
        #expect(appState.isManualGroupingObserversActive)
        #expect(snapBackService.isActive)

        // Pause -> disable grouping and Snap Back while paused
        appState.isPaused = true
        #expect(!snapBackService.isActive)
        #expect(!appState.isManualGroupingObserversActive)
        #expect(appState.hotkeyManager.isSuspended)

        appState.isGroupingEnabled = false
        appState.snapBackEnabled = false
        #expect(store.defaults.object(forKey: "snapBackEnabled") as? Bool == false)

        // Resume -> neither grouping hotkey/observers nor Snap Back re-activate
        appState.isPaused = false
        #expect(!appState.hotkeyManager.isSuspended)
        #expect(!appState.hotkeyManager.hasGroupCyclingHotkey)
        #expect(!appState.hotkeyManager.hasStoredGroupCyclingHotkey)
        #expect(!appState.isManualGroupingObserversActive)
        #expect(!snapBackService.isActive)
        #expect(!appState.cycleActiveWindowGroup(direction: .forward).isPerformed)

        // Pause again, plug in second display while paused -> Resume auto-locks Snap Back ON
        appState.isPaused = true
        appState.screenManager.isMultiMonitorOverride = true
        appState.isPaused = false
        #expect(appState.snapBackEnabled == true)
        #expect(snapBackService.isActive)
        #expect(store.defaults.object(forKey: "snapBackEnabled") as? Bool == false)
    }
}
