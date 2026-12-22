//
//  AppState.swift
//  Rapto
//
//  Central state management for the Rapto application.
//

import SwiftUI
import Combine
import Carbon
import os.log
import UserNotifications

private let logger = Logger(subsystem: "app.rapto.mac", category: "AppState")

@MainActor
class AppState: ObservableObject {
    // MARK: - Published Properties
    
    /// Capture the physical display before showing the panel. Focus may change
    /// while assigning windows, including windows from another display.
    var overlayScreenID: String?
    var overlayScreen: NSScreen? {
        overlayScreenID.flatMap { screenManager.screen(for: $0) }
    }

    @Published var isOverlayVisible: Bool = false {
        didSet {
            if !isOverlayVisible { overlayScreenID = nil }
            // Suppress mouse events in services when overlay or Window Flow is visible
            // This prevents accidental window dragging while drawing custom zones or browsing
            let suppress = isOverlayVisible || isWindowFlowOpen
            dragSnapService?.suppressMouseEvents = suppress
            windowSwapService?.suppressMouseEvents = suppress
            windowHighlightService?.suppressMouseEvents = suppress
            if isOverlayVisible, hasFinishedLaunchSetup {
                oneTimeHints.hideIfShowing(.manualNeedsLayout)
            }
        }
    }

    private(set) var isWindowFlowOpen: Bool = false
    var activeWindowFlowBinding: HotkeyBinding?
    
    @Published var selectedTemplate: GridTemplate?
    
    @Published var windows: [WindowInfo] = []
    /// Windows the overlay lists apart: they are on the current desktop of another display
    @Published var windowsOnOtherDisplays: [WindowInfo] = []
    
    /// Windows that have been assigned to zones (in order)
    @Published var assignedWindows: [WindowInfo] = []
    
    /// Index of the next zone to be filled
    @Published var currentZoneIndex: Int = 0
    
    var windowAccessReader: () -> WindowAccessScope = { WindowAccess.currentScope }
    @Published var windowAccessScope: WindowAccessScope = .denied {
        didSet { spaceBarController.hasAccessibilityPermission = hasAccessibilityPermission }
    }
    var hasAccessibilityPermission: Bool { windowAccessScope != .denied }
    var restrictedWindowPIDs: Set<pid_t> = []
    @Published var restrictedOnboardingApps: [String: String] = [:]
    var accessNoticePolicy = AutoTilingAccessNoticePolicy()
    let accessNotice = MacOSSpacesNotice()

    // MARK: - Space Management
    
    let spaceManager: SpaceManager
    
    /// Per-Space configurations (mode + template) - LEGACY, kept for backward compatibility
    @Published var spaceConfigurations: [String: SpaceConfiguration] = [:]
    
    // MARK: - Multi-Monitor Support
    
    /// Per-Space-Screen configurations (key: "space:{spaceID}|screen:{screenID}")
    @Published var screenConfigurations: [String: ScreenConfiguration] = [:]
    
    /// Each display can have independent Spaces, so we need the correct spaceID per screen
    func spaceID(for screen: NSScreen) -> String {
        let displayID = screenManager.displayIdentifier(for: screen)
        return spaceManager.currentSpaceID(forDisplayID: displayID) ?? spaceManager.currentSpaceID
    }
    
    /// The current tiling mode for the active Space AND Screen
    var currentMode: TilingMode {
        get {
            return mode(for: screenManager.activeScreen())
        }
        set {
            setMode(newValue, for: screenManager.activeScreen())
        }
    }
    
    /// Get tiling mode for a specific screen (on its current Space)
    func mode(for screen: NSScreen) -> TilingMode {
        let screenID = screenManager.identifier(for: screen)
        let screenSpaceID = spaceID(for: screen)
        return configuration(forSpaceID: screenSpaceID, screenID: screenID).mode
    }

    /// Auto Tiling keeps its own slots in sync, so Manual mode handlers must leave these screens alone
    func isAutoTilingScreen(_ screenID: String) -> Bool {
        guard let screen = screenManager.screen(for: screenID) else { return false }
        return mode(for: screen) == .autoTiling
    }
    
    /// Set tiling mode for a specific screen (on its current Space).
    /// Coming back to Manual brings back the Manual layout the desktop had, unless `restoreManualLayout` is false.
    func setMode(_ mode: TilingMode, for screen: NSScreen, restoreManualLayout: Bool = true) {
        let screenID = screenManager.identifier(for: screen)
        let screenSpaceID = spaceID(for: screen)
        var config = configuration(forSpaceID: screenSpaceID, screenID: screenID)
        let previousMode = config.mode
        let hadChosenManualTemplate = config.templateID != nil
            || spaceConfigurations[screenSpaceID]?.templateID != nil
            || (restoreManualLayout && layoutManager.loadManualLayout(forSpaceID: screenSpaceID, screenID: screenID) != nil)
        if config.mode == .manualAssignment && mode != .manualAssignment {
            layoutManager.saveManualLayout(forSpaceID: screenSpaceID, screenID: screenID)
        }
        if !restoreManualLayout {
            layoutManager.removeManualLayout(forSpaceID: screenSpaceID, screenID: screenID)
        }
        config.mode = mode
        setConfiguration(config, forSpaceID: screenSpaceID, screenID: screenID)
        if !isApplyingWorkspaceOpenMode,
           let pending = pendingWorkspaceOpen,
           WorkspaceOpenGuard.shouldCancel(pending: pending, onModeChangeForScreenID: screenID, newMode: mode) {
            cancelPendingWorkspaceOpen(reason: "mode changed on \(screenID) to \(mode.rawValue)")
        }
        debugLog("AppState", " setMode: screen=\(screenID), spaceID=\(screenSpaceID), mode=\(mode)")
        handleModeChange(to: mode, for: screen)
        if hasFinishedLaunchSetup && !isPaused {
            if previousMode != mode, windowAccessScope.needsAutoTilingWarning(for: mode),
               !isOnboardingVisible, !isInteractiveTourActive {
                accessNoticePolicy.requestModeHint()
            }
            if mode == .manualAssignment, previousMode != .manualAssignment, !hadChosenManualTemplate {
                didEnterManualWithoutSavedTemplate(on: screen)
            } else if mode != .manualAssignment {
                oneTimeHints.hideIfShowing(.manualNeedsLayout)
            }
        }
    }

    /// Pure rule deciding whether `setMode(targetMode, for: screen)` must run to activate a mode.
    /// Checking `effectiveMode != targetMode` alone fails on a fresh install: setting
    /// `defaultModeForNewSpaces = targetMode` makes `effectiveMode` return `targetMode` via
    /// `ScreenConfiguration.userDefault` even though no service was ever started on the desktop.
    nonisolated static func needsModeActivation(
        targetMode: TilingMode,
        effectiveMode: TilingMode,
        hasExplicitConfig: Bool,
        isServiceRunning: Bool
    ) -> Bool {
        if effectiveMode != targetMode { return true }
        guard targetMode != .none else { return false }
        return !hasExplicitConfig || !isServiceRunning
    }

    /// Ensures `mode` is explicitly stored for `screen`'s current desktop and its service is running,
    /// without clearing an existing layout when the mode is already explicitly active.
    func ensureModeActive(_ mode: TilingMode, on screen: NSScreen) {
        let screenID = screenManager.identifier(for: screen)
        let screenSpaceID = spaceID(for: screen)
        let key = ConfigurationKey.make(spaceID: screenSpaceID, screenID: screenID)
        let hasExplicitConfig = screenConfigurations[key] != nil
        let effectiveMode = self.mode(for: screen)
        let serviceRunning: Bool
        switch mode {
        case .dragSnap:
            serviceRunning = dragSnapService?.isActive(forScreenID: screenID) == true
        case .autoTiling:
            serviceRunning = autoTilingService?.isActive(forScreenID: screenID) == true
        case .manualAssignment:
            serviceRunning = hasExplicitConfig
                && effectiveMode == .manualAssignment
                && (windowSwapService?.isActive == true)
        case .none:
            serviceRunning = true
        }

        if Self.needsModeActivation(
            targetMode: mode,
            effectiveMode: effectiveMode,
            hasExplicitConfig: hasExplicitConfig,
            isServiceRunning: serviceRunning
        ) {
            setMode(mode, for: screen)
        }
    }

    /// Switch a screen to Manual around the layout just placed on it, without tiling its windows again
    func enterManualKeepingLayout(on screen: NSScreen) {
        guard !isPaused else { return }
        let screenID = screenManager.identifier(for: screen)
        let screenSpaceID = spaceID(for: screen)
        let previous = mode(for: screen)
        let layout = layoutManager.state(forScreenID: screenID)
        guard layout.belongsTo(spaceID: screenSpaceID), let template = layout.template else { return }
        recordLayoutChoice(template, spaceID: screenSpaceID, screenID: screenID, enterManual: true)
        guard previous != .manualAssignment else { return }
        dragSnapService?.stop(forScreenID: screenID)
        if !(windowSwapService?.isActive ?? false) {
            windowSwapService?.start()
        }
        if !(windowResizeService?.isActive ?? false) {
            windowResizeService?.start()
        }
        if snapBackEnabled {
            snapBackService?.start(forScreenID: screenID)
        }
        updateHighlightForCurrentMode()
        debugLog("AppState", " A layout from the overlay switched screen \(screenID) from \(previous) to Manual")
    }
    
    func configuration(forSpaceID spaceID: String, screenID: String) -> ScreenConfiguration {
        let key = ConfigurationKey.make(spaceID: spaceID, screenID: screenID)
        return screenConfigurations[key] ?? ScreenConfiguration.userDefault(from: layoutManager.storageDefaults)
    }

    func setConfiguration(_ config: ScreenConfiguration, forSpaceID spaceID: String, screenID: String) {
        let key = ConfigurationKey.make(spaceID: spaceID, screenID: screenID)
        screenConfigurations[key] = config
        ScreenConfigurationStorage.save(screenConfigurations, to: layoutManager.storageDefaults)
    }
    
    // MARK: - Per-Screen Auto Tiling Depth
    
    /// Returns nil if using global setting, or the per-screen override
    func autoTilingMaxWindows(forScreenID screenID: String) -> Int? {
        guard let screen = screenManager.screen(for: screenID) else {
            let config = configuration(forSpaceID: spaceManager.currentSpaceID, screenID: screenID)
            return config.autoTilingMaxWindows
        }
        let screenSpaceID = spaceID(for: screen)
        let config = configuration(forSpaceID: screenSpaceID, screenID: screenID)
        return config.autoTilingMaxWindows
    }
    
    /// Get effective auto-tiling max windows for a screen (per-screen or global fallback)
    func effectiveAutoTilingMaxWindows(forScreenID screenID: String) -> Int {
        return autoTilingMaxWindows(forScreenID: screenID) ?? autoTilingPreferences.maxWindows
    }
    
    /// Pass nil to use global setting
    func setAutoTilingMaxWindows(_ maxWindows: Int?, forScreenID screenID: String) {
        guard let screen = screenManager.screen(for: screenID) else {
            logger.warning("setAutoTilingMaxWindows: screen not found for \(screenID)")
            return
        }
        let screenSpaceID = spaceID(for: screen)
        var config = configuration(forSpaceID: screenSpaceID, screenID: screenID)
        config.autoTilingMaxWindows = maxWindows
        setConfiguration(config, forSpaceID: screenSpaceID, screenID: screenID)

        if !isPaused && config.mode == .autoTiling {
            autoTilingService?.redistributeNow(forScreenID: screenID)
        }
        
        logger.info("Set auto-tiling maxWindows for screen \(screenID): \(maxWindows.map { String($0) } ?? "global")")
    }
    
    /// Whether to minimize non-assigned windows after applying layout (Manual mode)
    @Published var minimizeOthersOnApply: Bool = false {
        didSet {
            if startsServices {
                UserDefaults.standard.set(minimizeOthersOnApply, forKey: "minimizeOthersOnApply")
            }
        }
    }
    
    // MARK: - Auto-Tiling Preferences
    
    @Published var autoTilingPreferences: AutoTilingPreferences = .default {
        didSet {
            if startsServices || isApplyingProfile {
                AutoTilingPreferencesStorage.save(autoTilingPreferences, to: layoutManager.storageDefaults)
            }
            autoTilingService?.preferences = autoTilingPreferences
            if !isApplyingProfile && !isPaused && (currentMode == .autoTiling || autoTilingService?.isActive == true) {
                autoTilingService?.redistributeNow()
            }
        }
    }
    
    static let snapBackPreferenceKey = "snapBackEnabled"

    /// The user's single-display Snap Back preference, stored separately from the multi-monitor lock.
    var snapBackUserPreference: Bool = true
    private var isApplyingMultiMonitorSnapBackSync: Bool = false

    /// Automatically enabled and locked in multi-monitor setups (required for cross-screen move detection)
    @Published var snapBackEnabled: Bool = true {
        didSet {
            if isMultiMonitor && !snapBackEnabled {
                // Re-enable on the next run loop pass, outside this didSet,
                // without overwriting the user's single-display choice.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isMultiMonitor else { return }
                    self.syncSnapBackForMonitorCount()
                }
                return
            }

            if !isApplyingMultiMonitorSnapBackSync && !isMultiMonitor {
                snapBackUserPreference = snapBackEnabled
                if let defaults = effectiveSnapBackDefaults {
                    defaults.set(snapBackUserPreference, forKey: Self.snapBackPreferenceKey)
                }
            }

            guard isReadyForLivePreferenceSideEffects else { return }
            syncSnapBackServiceState()
        }
    }

    private var effectiveSnapBackDefaults: UserDefaults? {
        snapBackPreferenceDefaults ?? (startsServices ? .standard : nil)
    }

    func loadSnapBackPreference(from defaults: UserDefaults = .standard) {
        if let saved = defaults.object(forKey: Self.snapBackPreferenceKey) as? Bool {
            snapBackUserPreference = saved
        } else {
            snapBackUserPreference = true
        }
        syncSnapBackForMonitorCount()
    }

    /// Enforces Snap Back on 2+ displays and restores the user's saved single-display choice on 1 display.
    func syncSnapBackForMonitorCount() {
        let effective = isMultiMonitor ? true : snapBackUserPreference
        if snapBackEnabled != effective {
            isApplyingMultiMonitorSnapBackSync = true
            snapBackEnabled = effective
            isApplyingMultiMonitorSnapBackSync = false
            if isMultiMonitor {
                logger.info("Multi-monitor detected: auto-enabled Snap Back for cross-screen move detection")
            } else {
                logger.info("Single monitor detected: restored saved Snap Back preference (\(effective))")
            }
        } else if isReadyForLivePreferenceSideEffects {
            syncSnapBackServiceState()
        }
    }

    func syncSnapBackServiceState() {
        guard !isPaused else { return }
        guard snapBackEnabled else {
            // Only stop the service, don't clear the layout
            // Layout should persist for grouping and other features
            snapBackService?.stop()
            return
        }
        for screen in screenManager.allScreens() {
            let screenID = screenManager.identifier(for: screen)
            guard !isScreenPendingResume(screenID),
                  mode(for: screen) == .manualAssignment else { continue }
            snapBackService?.start(forScreenID: screenID)
        }
    }
    
    var isMultiMonitor: Bool {
        screenManager.isMultiMonitor
    }
    
    /// Whether window swap requires holding Control key (default: true)
    /// If disabled and moveRequiresShift is also disabled, moveRequiresShift will be auto-enabled
    @Published var swapRequiresOption: Bool = true {
        didSet {
            if startsServices {
                UserDefaults.standard.set(swapRequiresOption, forKey: "swapRequiresOption")
            }
            windowSwapService?.requiresModifierKey = swapRequiresOption
            
            // Swap and move can't both work without a modifier, so re-enable the other one
            if !swapRequiresOption && !moveRequiresShift {
                debugLog("AppState", " ⚠️ Both swap and move modifiers disabled - enabling Shift for move")
                moveRequiresShift = true
            }
        }
    }
    
    /// Whether window move-to-slot requires holding Shift key (default: false - drag works without modifier)
    /// If disabled and swapRequiresOption is also disabled, swapRequiresOption will be auto-enabled
    @Published var moveRequiresShift: Bool = false {
        didSet {
            if startsServices {
                UserDefaults.standard.set(moveRequiresShift, forKey: "moveRequiresShift")
            }
            windowSwapService?.moveRequiresShift = moveRequiresShift
            
            // Swap and move can't both work without a modifier, so re-enable the other one
            if !moveRequiresShift && !swapRequiresOption {
                debugLog("AppState", " ⚠️ Both swap and move modifiers disabled - enabling Control for swap")
                swapRequiresOption = true
            }
        }
    }
    
    // MARK: - Window Gaps Settings
    
    /// Default window and screen-edge gap in pixels when no value has been saved yet
    nonisolated static let defaultGap: CGFloat = 4

    /// Stored gap in pixels, or `defaultGap` when unset or invalid; keeps an explicit `0`.
    nonisolated static func loadedGap(forKey key: String, from defaults: UserDefaults) -> CGFloat {
        guard let number = defaults.object(forKey: key) as? NSNumber else { return defaultGap }
        let value = CGFloat(number.doubleValue)
        return value.isFinite && value >= 0 ? value : defaultGap
    }

    /// The gap for an install that has none saved: 0 for one set up before the 4 px default
    /// existed (its windows sat edge to edge and must not move after an update), 4 px for a new one.
    nonisolated static func gapForInstallWithoutSavedGap(hasCompletedOnboarding: Bool) -> CGFloat {
        hasCompletedOnboarding ? 0 : defaultGap
    }

    /// Saves the gap of an install that has none saved, so the answer no longer depends on
    /// whether onboarding is finished: a new install finishes it after its first launch.
    nonisolated static func settleUnsavedGap(forKey key: String, in defaults: UserDefaults) {
        guard defaults.object(forKey: key) == nil else { return }
        let gap = gapForInstallWithoutSavedGap(hasCompletedOnboarding: defaults.bool(forKey: "hasCompletedOnboarding"))
        defaults.set(Double(gap), forKey: key)
    }
    
    /// Gap between windows (in pixels)
    @Published var windowGap: CGFloat = AppState.defaultGap {
        didSet {
            logger.info("AppState windowGap changed to \(self.windowGap)px, updating ScreenManager")
            screenManager.windowGap = windowGap
            if startsServices || isApplyingProfile {
                layoutManager.storageDefaults.set(windowGap, forKey: "windowGap")
            }
        }
    }
    
    /// Gap from screen edges (in pixels)
    @Published var screenEdgeGap: CGFloat = AppState.defaultGap {
        didSet {
            logger.info("AppState screenEdgeGap changed to \(self.screenEdgeGap)px, updating ScreenManager")
            screenManager.screenEdgeGap = screenEdgeGap
            if startsServices || isApplyingProfile {
                layoutManager.storageDefaults.set(screenEdgeGap, forKey: "screenEdgeGap")
            }
        }
    }
    
    // MARK: - Active Window Highlight Settings
    
    @Published var highlightActiveWindow: Bool = true {
        didSet {
            if startsServices || isApplyingProfile {
                layoutManager.storageDefaults.set(highlightActiveWindow, forKey: "highlightActiveWindow")
            }
            if !isApplyingProfile { updateHighlightForCurrentMode() }
        }
    }
    
    @Published var highlightColor: NSColor = .systemBlue {
        didSet {
            let newColor = highlightColor
            // Defer to avoid "Publishing changes from within view updates"
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.windowHighlightService?.setColor(newColor)
                self.spaceBarController.currentDesktopColor = newColor
                if self.startsServices,
                   let data = try? NSKeyedArchiver.archivedData(withRootObject: newColor, requiringSecureCoding: false) {
                    UserDefaults.standard.set(data, forKey: "highlightColor")
                }
            }
        }
    }
    
    @Published var highlightBorderWidth: CGFloat = 2 {
        didSet {
            let newWidth = highlightBorderWidth
            // Defer to avoid "Publishing changes from within view updates"
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.windowHighlightService?.setBorderWidth(newWidth)
                if self.startsServices {
                    UserDefaults.standard.set(newWidth, forKey: "highlightBorderWidth")
                }
            }
        }
    }
    
    @Published var disableHighlightInDragSnapMode: Bool = true {
        didSet {
            if startsServices || isApplyingProfile {
                layoutManager.storageDefaults.set(disableHighlightInDragSnapMode, forKey: "disableHighlightInDragSnapMode")
            }
            if !isApplyingProfile { updateHighlightForCurrentMode() }
        }
    }
    
    // MARK: - Focus Mode Settings
    
    @Published var focusModeEnabled: Bool = true {
        didSet {
            if startsServices {
                UserDefaults.standard.set(focusModeEnabled, forKey: "focusModeEnabled")
            }
            guard !isPaused, isReadyForLivePreferenceSideEffects else { return }
            syncFocusModeServiceState()
        }
    }
    
    /// Whether modifier+double-click on window activates focus mode
    @Published var focusModeDoubleTapEnabled: Bool = true {
        didSet {
            if startsServices {
                UserDefaults.standard.set(focusModeDoubleTapEnabled, forKey: "focusModeDoubleTapEnabled")
            }
            focusModeService?.doubleTapEnabled = focusModeDoubleTapEnabled
        }
    }
    
    @Published var focusModeDoubleTapModifier: FocusModeModifierKey = .option {
        didSet {
            focusModeService?.doubleTapModifier = focusModeDoubleTapModifier
            if startsServices {
                UserDefaults.standard.set(focusModeDoubleTapModifier.rawValue, forKey: "focusModeDoubleTapModifier")
            }
        }
    }
    
    // MARK: - Floating Window Double-tap Settings
    
    /// Whether modifier+double-click on window toggles floating
    @Published var floatingDoubleTapEnabled: Bool = false {
        didSet {
            floatingWindowService?.doubleTapEnabled = floatingDoubleTapEnabled
            floatingWindowService?.updateDoubleTapMonitoring()
            if startsServices {
                UserDefaults.standard.set(floatingDoubleTapEnabled, forKey: "floatingDoubleTapEnabled")
            }
        }
    }
    
    @Published var floatingDoubleTapModifier: FloatingModifierKey = .optionCommand {
        didSet {
            floatingWindowService?.doubleTapModifier = floatingDoubleTapModifier
            if startsServices {
                UserDefaults.standard.set(floatingDoubleTapModifier.rawValue, forKey: "floatingDoubleTapModifier")
            }
        }
    }
    
    /// Custom zone for focus mode (normalized 0-1 rect, relative to visible screen area)
    /// nil means full screen
    @Published var focusModeZone: CGRect? = nil {
        didSet {
            if startsServices {
                saveFocusModeZone()
            }
            focusModeService?.customZone = focusModeZone
        }
    }
    
    @Published var isSelectingFocusZone: Bool = false
    
    /// Whether the user is creating a custom focus zone (drawing mode)
    @Published var isCreatingFocusZone: Bool = false
    
    // MARK: - New Space Defaults
    
    @Published var defaultModeForNewSpaces: TilingMode = .none {
        didSet {
            layoutManager.storageDefaults.set(defaultModeForNewSpaces.rawValue, forKey: "defaultModeForNewSpaces")
        }
    }
    
    /// Default template ID for new Spaces in Manual mode
    @Published var defaultTemplateForNewSpaces: UUID? = nil {
        didSet {
            if let uuid = defaultTemplateForNewSpaces {
                layoutManager.storageDefaults.set(uuid.uuidString, forKey: "defaultTemplateForNewSpaces")
            } else {
                layoutManager.storageDefaults.removeObject(forKey: "defaultTemplateForNewSpaces")
            }
        }
    }
    
    // MARK: - Debug Logging
    
    /// Logs are written to ~/Library/Logs/Rapto/debug.log
    @Published var enableFileLogging: Bool = false {
        didSet {
            if startsServices {
                UserDefaults.standard.set(enableFileLogging, forKey: "enableFileLogging")
            }
            FileLogger.shared.isEnabled = enableFileLogging
        }
    }
    
    // MARK: - Ignored Apps Settings
    
    static let defaultIgnoredApps: Set<String> = [
        "com.apple.systempreferences",  // System Settings
        "com.apple.Spotlight",           // Spotlight
        "pl.maketheweb.cleanshotx"       // CleanShot X (screenshot tool)
    ]
    
    /// Bundle identifiers of apps to ignore in window management
    @Published var ignoredApps: Set<String> = AppState.defaultIgnoredApps {
        didSet {
            windowManager.ignoredBundleIdentifiers = ignoredApps
            guard startsServices else { return }
            saveIgnoredApps()
            WindowClassifier.shared.userExcludedBundleIDs = ignoredApps
        }
    }
    
    /// Default passthrough apps (hotkeys disabled when these are focused)
    /// Only MacVim as example - user adds their own apps
    static let defaultPassthroughApps: Set<String> = [
        "org.vim.MacVim"
    ]
    
    /// Bundle identifiers of apps where hotkeys are disabled (passthrough)
    @Published var passthroughApps: Set<String> = [] {
        didSet {
            guard startsServices else { return }
            savePassthroughApps()
        }
    }
    
    // MARK: - Window Grouping Settings
    
    @Published var isGroupingEnabled: Bool = true {
        didSet {
            if startsServices {
                UserDefaults.standard.set(isGroupingEnabled, forKey: "isGroupingEnabled")
            }
            windowSwapService?.isGroupingEnabled = isGroupingEnabled
            guard !isPaused, isReadyForLivePreferenceSideEffects else { return }
            if shouldUpdateHotkeysOnPreferenceChange {
                updateGroupCyclingHotkey()
            }
            syncGroupingObservers()
            groupIndicatorManager?.updateIndicators()
            // Group membership itself lives in layoutManager.state.slots
        }
    }
    
    @Published var groupIndicatorSize: GroupIndicatorSize = .large {
        didSet {
            if startsServices {
                UserDefaults.standard.set(groupIndicatorSize.rawValue, forKey: "groupIndicatorSize")
            }
            groupIndicatorManager?.indicatorSize = groupIndicatorSize
            groupIndicatorManager?.updateIndicators()
        }
    }
    
    /// Whether to use scroll wheel to cycle through grouped windows
    @Published var enableScrollToSwitch: Bool = true {
        didSet {
            if startsServices {
                UserDefaults.standard.set(enableScrollToSwitch, forKey: "enableScrollToSwitch")
            }
        }
    }
    
    @Published var autoGroupSameApp: Bool = true {
        didSet {
            if startsServices {
                UserDefaults.standard.set(autoGroupSameApp, forKey: "autoGroupSameApp")
            }
            guard !isPaused, isReadyForLivePreferenceSideEffects else { return }
            syncGroupingObservers()
        }
    }
    
    /// Whether to redirect new windows to the monitor where existing app windows are located
    /// When enabled: if you move an app to monitor B and create a new window, it will be moved to monitor B
    /// When disabled: new windows stay where macOS creates them (default macOS behavior)
    @Published var redirectNewWindowsToAppMonitor: Bool = true {
        didSet {
            if startsServices {
                UserDefaults.standard.set(redirectNewWindowsToAppMonitor, forKey: "redirectNewWindowsToAppMonitor")
            }
        }
    }
    
    /// Whether group indicators are temporarily hidden (toggled via hotkey)
    @Published var groupIndicatorsHidden: Bool = false {
        didSet {
            if startsServices {
                UserDefaults.standard.set(groupIndicatorsHidden, forKey: "groupIndicatorsHidden")
            }
            groupIndicatorManager?.updateIndicators()
        }
    }
    
    @Published var groupIndicatorPosition: GroupIndicatorPosition = .right {
        didSet {
            if startsServices {
                UserDefaults.standard.set(groupIndicatorPosition.rawValue, forKey: "groupIndicatorPosition")
            }
            groupIndicatorManager?.hideAll()
            groupIndicatorManager?.updateIndicators()
        }
    }

    @Published var groupIndicatorOrientation: GroupIndicatorOrientation = .horizontal {
        didSet {
            if startsServices {
                UserDefaults.standard.set(groupIndicatorOrientation.rawValue, forKey: "groupIndicatorOrientation")
            }
            groupIndicatorManager?.hideAll()
            groupIndicatorManager?.updateIndicators()
        }
    }
    
    // MARK: - Onboarding
    
    /// Drives the window here: a scene `onChange` doesn't fire while the menu bar icon is hidden.
    @Published var isOnboardingVisible: Bool = false {
        didSet {
            guard isOnboardingVisible != oldValue else { return }
            clearAccessGuidance()
            if isOnboardingVisible {
                OnboardingWindowController.shared.show(appState: self)
            } else {
                OnboardingWindowController.shared.close()
            }
        }
    }

    /// True while the compact floating interactive tour HUD is open.
    @Published var isInteractiveTourActive: Bool = false

    /// Saved pre-arrange CG window frames and screen mode during onboarding/tour so "Put Back" restores cleanly.
    var preArrangeWindowFrames: [CGWindowID: CGRect] = [:]
    var preArrangeScreenID: String?
    var preArrangeScreenMode: TilingMode?
    var preArrangeHadActiveService: Bool = false
    @Published var hasUndoableFirstArrange: Bool = false
    
    var hasCompletedOnboarding: Bool {
        get { UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") }
        set { UserDefaults.standard.set(newValue, forKey: "hasCompletedOnboarding") }
    }

    /// Whether the user finished the Quick Setup checklist in Settings → Guide (local to this Mac)
    @Published var hasCompletedSetupGuide: Bool {
        didSet {
            guard hasCompletedSetupGuide != oldValue, startsServices else { return }
            UserDefaults.standard.set(hasCompletedSetupGuide, forKey: "hasCompletedSetupGuide")
        }
    }

    /// Set by Guide's Smart App Scanner when no terminals, modal editors or VMs are installed,
    /// so everyday users aren't left with an incomplete checklist badge for apps they don't use.
    @Published var detectedNoPassthroughApps: Bool = false

    /// App bundle identifiers hidden by the user in Guide's Smart App Scanner (local to this Mac)
    @Published var dismissedAppSuggestions: Set<String> {
        didSet {
            guard dismissedAppSuggestions != oldValue, startsServices else { return }
            UserDefaults.standard.set(Array(dismissedAppSuggestions).sorted(), forKey: "dismissedAppSuggestions")
        }
    }

    /// Whether in-action hints are shown during dragging and shortcuts (exported in SettingsBackup)
    @Published var showsHints: Bool {
        didSet {
            guard showsHints != oldValue else { return }
            if startsServices {
                UserDefaults.standard.set(showsHints, forKey: "showsHints")
            }
            windowSwapService?.showsHints = showsHints
            dragSnapService?.showsHints = showsHints
            spaceBarController.showsHints = showsHints
        }
    }
    
    // MARK: - Custom Grid Creation
    
    @Published var isCreatingCustomGrid: Bool = false
    
    @Published var tempZones: [Zone] = []
    
    @Published var customTemplateName: String = ""
    
    @Published var customTemplates: [GridTemplate] = [] {
        didSet {
            autoTilingService?.allTemplates = allTemplates
        }
    }
    
    /// Saved workspaces: the apps of one desktop and where they go
    /// The first stored setting read at launch, so saved settings are moved to stable display ids here
    @Published var workspaces: [Workspace] {
        didSet {
            guard startsServices else { return }
            WorkspaceStorage.save(workspaces)
            if !workspaces.isEmpty {
                oneTimeHints.markCompleted(.workspacesTip)
            }
        }
    }
    
    // MARK: - Template Hotkeys
    
    @Published var templateHotkeys: [TemplateHotkey] = []
    
    // MARK: - Services
    
    let accessibilityService: AccessibilityService
    
    let windowManager: WindowManager
    
    let screenManager: ScreenManager
    
    let hotkeyManager: HotkeyManager
    
    let customTemplateStorage: CustomTemplateStorage?
    
    let templateHotkeyStorage: TemplateHotkeyStorage
    
    var dragSnapService: DragSnapService?
    
    /// Visible area of each screen (CG coordinates) when the screens last changed
    var knownVisibleFrames: [String: CGRect] = [:]
    /// Monotonic counter incremented per screen whenever its visible area changes (e.g. display resolution change),
    /// so inactive desktops resync when visited even after a round-trip resolution change (3840 -> 2560 -> 3840).
    var screenVisibleAreaGeneration: [String: Int] = [:]
    /// Last `screenVisibleAreaGeneration` synced for each `"\(spaceID)_\(screenID)"` desktop.
    var syncedVisibleAreaGeneration: [String: Int] = [:]
    /// Unprocessed visible-area transitions per screen for Drag to Snap, preserved across Pause until
    /// `DragSnapService.rescaleSnappedWindows` actually executes.
    var pendingDragSnapVisibleAreaRescales: [String: (old: CGRect, new: CGRect)] = [:]
    
    /// Windows macOS refused to move into their slot, retried when the screen is unlocked
    var windowsToPlaceAfterUnlock: [CGWindowID: (zoneIndex: Int, screenID: String)] = [:]
    var screenUnlockObserver: NSObjectProtocol?
    var accessibilityObservers: [NSObjectProtocol] = []
    var accessibilityPollTask: Task<Void, Never>?
    
    var autoTilingService: AutoTilingService?
    
    var windowHighlightService: WindowHighlightService?
    
    var windowSwapService: WindowSwapService?
    
    var windowResizeService: WindowResizeService?
    
    var snapBackService: SnapBackService?
    
    var focusModeService: FocusModeService? {
        didSet {
            focusModeService?.excludedPendingReturnScreenIDs = { [weak self] in
                guard let self else { return [] }
                return self.pendingResumeScreenIDs.union(self.resumingScreenIDs)
            }
        }
    }
    
    var floatingWindowService: FloatingWindowService? {
        didSet {
            floatingWindowService?.excludedPendingReturnScreenIDs = { [weak self] in
                guard let self else { return [] }
                return self.pendingResumeScreenIDs.union(self.resumingScreenIDs)
            }
        }
    }
    
    /// Keeps apps from also acting on Rapto's modifier + double-clicks
    let doubleClickGuard = DoubleClickGuard()
    
    var groupIndicatorManager: FloatingGroupIndicatorManager?

    /// Menu-bar pill listing macOS desktops and the apps open on each one
    let spaceBarController: SpaceBarController
    var automationWindowTitles = AutomationWindowTitles()
    /// Detects when macOS itself reorders desktops while "Automatically rearrange Spaces" is enabled.
    let autoRearrangeSpacesDetector = MacOSAutoRearrangeSpacesDetector()
    /// Throttles the multi-display warning when "Displays have separate Spaces" is turned off.
    let separateSpacesNoticePolicy = MacOSSeparateSpacesNoticePolicy()
    /// Interactive floating notice for conflicting macOS Spaces settings.
    let spacesNotice = MacOSSpacesNotice()
    /// Tracks window focus frequency/recency so Window Flow puts frequent windows first
    let windowUsageTracker: WindowUsageTracker
    private(set) var didCreateWindowSwitcher = false
    private(set) var didCreateWindowFlow = false
    lazy var windowSwitcher: WindowSwitcherController = {
        didCreateWindowSwitcher = true
        return WindowSwitcherController(spaceBar: spaceBarController)
    }()
    lazy var windowFlow: WindowFlowController = {
        didCreateWindowFlow = true
        let flow = WindowFlowController(
            spaceBar: spaceBarController,
            screenManager: screenManager,
            usageTracker: windowUsageTracker
        )
        flow.toggleBinding = { [weak self] in
            self?.activeWindowFlowBinding
        }
        flow.onVisibilityChanged = { [weak self] visible in
            guard let self else { return }
            self.isWindowFlowOpen = visible
            self.spaceBarController.isWindowFlowOpen = visible
            if visible {
                self.oneTimeHints.markCompleted(.manyWindowsFlow)
                NotificationCenter.default.post(name: .raptoTourDidOpenWindowFlow, object: nil)
            }
            self.windowUsageTracker.isSuppressed = visible
            let suppress = visible || self.isOverlayVisible
            self.dragSnapService?.suppressMouseEvents = suppress
            self.windowSwapService?.suppressMouseEvents = suppress
            self.windowHighlightService?.suppressMouseEvents = suppress
        }
        flow.onDidFocusWindow = { [weak self] in
            self?.groupIndicatorManager?.updateIndicators()
        }
        return flow
    }()
    private(set) lazy var oneTimeHints = OneTimeHints(appState: self)
    var hasFinishedLaunchSetup = false

    @Published var showsSpaceBar: Bool = true {
        didSet {
            if startsServices {
                UserDefaults.standard.set(showsSpaceBar, forKey: "showsSpaceBar")
            }
            spaceBarController.setEnabled(showsSpaceBar)
        }
    }

    /// Temporarily suspends tiling, snapping, window watchers and global shortcuts without
    /// changing any desktop's saved mode or layout. Always starts active on launch.
    @Published var isPaused: Bool = false {
        didSet {
            guard isPaused != oldValue else { return }
            handlePauseStateChanged()
        }
    }

    /// Monotonic token incremented whenever Rapto enters Pause so in-flight delayed callbacks
    /// scheduled before Pause cannot resume executing after a fast Pause → Resume.
    var pauseGeneration: UInt64 = 0

    /// Screens currently being synced/restored by `performResumeFromPause`, so Space callbacks
    /// for ONLY those screens are deferred to the resume coordinator while other displays keep working.
    var resumingScreenIDs: Set<String> = []

    /// Prevents recursive re-entry into `completePendingResumeIfPossible()` while `performResumeFromPause`
    /// itself is executing `syncSpaces()`.
    var isSyncingSpacesForResume: Bool = false

    /// True when Resume could not obtain an authoritative Spaces snapshot (or a display lacked
    /// an authoritative Space ID) and must complete once Spaces become readable.
    var pendingResumeAfterSpaceSync: Bool = false

    /// Screens waiting for an authoritative Space ID before completing post-pause restoration.
    var pendingResumeScreenIDs: Set<String> = []

    /// Whether `screenID` is currently awaiting authoritative Space confirmation or actively
    /// being synced/restored by the Pause->Resume coordinator.
    func isScreenPendingResume(_ screenID: String) -> Bool {
        pendingResumeScreenIDs.contains(screenID) || resumingScreenIDs.contains(screenID)
    }

    /// Retry task polling `spaceManager.syncSpacesResult()` while `pendingResumeAfterSpaceSync` is true.
    var resumeSpaceSyncTask: Task<Void, Never>?

    /// Earliest gap settings captured before gap edits made while Rapto is paused,
    /// applied on resume when the final gap values differ.
    var pendingGapsBeforePause: ScreenManager.GapSettings? = nil

    /// Per-screen deferred pre-pause gap settings kept until each screen completes resume
    /// (preserving deferred gaps for screens awaiting an authoritative Space ID).
    var pendingGapsBeforePauseByScreen: [String: ScreenManager.GapSettings] = [:]

    /// Unconsumed per-desktop (`"\(spaceID)|\(screenID)"`) Auto Tiling pre-pause gaps recovered
    /// before `autoTilingService.stop()` on a subsequent Pause so switching desktops or pausing
    /// again before delayed restore never drops the original gap settings.
    var pendingAutoTilingGapsByDesktop: [String: ScreenManager.GapSettings] = [:]

    /// Per-desktop (`"\(spaceID)|\(screenID)"`) Manual pre-pause gaps kept when the user switches
    /// away from a Manual desktop during Pause, rescaled when that Manual desktop is next restored.
    var pendingManualGapsByDesktop: [String: ScreenManager.GapSettings] = [:]

    /// Per-desktop (`"\(spaceID)|\(screenID)"`) Drag to Snap pre-pause gaps kept when the user
    /// switches away during Pause so returning applies gap updates only if final gaps still differ.
    var pendingDragSnapGapsByDesktop: [String: ScreenManager.GapSettings] = [:]

    /// Displays connected when Rapto entered Pause, so a display unplugged during Pause (whose
    /// Auto Tiling / Drag to Snap state was already cleared) is marked lost on Resume and restored
    /// cleanly upon reconnection even on the same Space ID.
    var screenIDsConnectedAtPause: Set<String> = []

    /// Non-None desktops `(screenID, spaceID, mode)` active when Rapto entered Pause so gap changes
    /// made while paused are still applied to those desktops even if Resume occurs on a None desktop.
    var desktopsActiveAtPause: [(screenID: String, spaceID: String, mode: TilingMode)] = []

    /// Snapshot of `ignoredApps` taken on Pause so the net diff can be reconciled on Resume.
    var ignoredAppsBeforePause: Set<String>? = nil

    /// Bundle IDs newly added to Ignore while paused (or on another desktop) whose saved Manual
    /// layouts on other desktops should still promote a grouped window into any freed slot when
    /// those desktops are next restored.
    var deferredIgnoredBundleIDsForSavedDesktops: Set<String> = []

    /// Per-desktop (`"\(spaceID)|\(screenID)"`) record of deferred ignored bundle IDs already
    /// reconciled on that desktop, preventing empty slots that retain `originalBundleID` from
    /// re-promoting user-created groups on subsequent visits.
    var handledDeferredIgnoredByDesktop: [String: Set<String>] = [:]

    /// Prevents `setupWindowMonitoring()` from clobbering `lastKnownWindowIDs` or duplicating its
    /// workspace observer when a second display finishes resuming later in the same Resume cycle.
    var isGlobalWindowMonitoringActive: Bool = false

    /// Tracks whether Manual grouping observers are already installed so restoring Manual mode on
    /// an additional display attaches AX observers incrementally without cancelling pending checks
    /// or overwriting `lastKnownWindowIDs` for already-settled displays.
    var isManualGroupingObserversActive: Bool = false

    /// Ensures global Resume setup (`setupGlobalServices`, `reconcileFocusModeState`) runs once
    /// per Pause → Resume cycle instead of resetting global watchers when deferred displays confirm.
    var didRunGlobalResumeSetupForCurrentCycle: Bool = false

    /// Optional test override injecting deterministic resume actions into `performResumeFromPause`.
    var pauseResumeActionsOverride: PauseResumeActions? = nil

    /// Optional test hooks for deterministic live window snapshotting during Pause.
    var pauseSnapshotWindowsProvider: (() -> [WindowInfo])? = nil
    var pauseSnapshotShownAtRealFrame: ((WindowInfo) -> Bool)? = nil

    /// Tracks recent slot cycles so rapid consecutive presses step cleanly before macOS updates frontmost state.
    var pendingSlotCycles: [String: (fromWindowID: CGWindowID, toWindowID: CGWindowID, date: Date)] = [:]

    /// Optional test seams for deterministic window action / CLI command unit tests without live CG/AX calls.
    var activeWindowsProvider: (() -> [WindowInfo])? = nil
    var frontmostAppPIDProvider: (() -> pid_t?)? = nil
    var focusedWindowPositionProvider: ((pid_t) -> CGPoint?)? = nil
    var actionRaiseWindowHandler: ((WindowInfo, Bool) -> Bool)? = nil
    var actionSetWindowFramesHandler: (([AccessibilityService.BatchFrameTarget]) -> [CGWindowID: Bool])? = nil
    var actionPositionWindowHandler: ((WindowInfo, Int, String) -> Bool)? = nil

    /// New installs show the menu bar icon by default so Rapto stays reachable on notched MacBooks
    /// where the Desktops Bar hides under the notch. Existing installs set up before this default keep it off.
    nonisolated static func menuBarIconForInstallWithoutSavedPreference(hasCompletedOnboarding: Bool) -> Bool {
        !hasCompletedOnboarding
    }

    /// Persists the initial menu bar icon visibility when unset, so finishing onboarding does not flip it.
    nonisolated static func settleUnsavedMenuBarIcon(in defaults: UserDefaults) {
        guard defaults.object(forKey: "showsMenuBarIcon") == nil else { return }
        let show = menuBarIconForInstallWithoutSavedPreference(
            hasCompletedOnboarding: defaults.bool(forKey: "hasCompletedOnboarding")
        )
        defaults.set(show, forKey: "showsMenuBarIcon")
    }

    /// Whether the Rapto icon stays in the menu bar while the desktops pill is shown.
    /// The pill's right-click menu covers the same controls.
    @Published var showsMenuBarIcon: Bool = true {
        didSet {
            guard showsMenuBarIcon != oldValue else { return }
            if startsServices {
                UserDefaults.standard.set(showsMenuBarIcon, forKey: "showsMenuBarIcon")
            }
        }
    }

    /// When the desktops bar is on screen. Automatic shows it on hover on screens with a notch.
    @Published var spaceBarPresentation: SpaceBarPresentation = .automatic {
        didSet {
            guard spaceBarPresentation != oldValue else { return }
            if startsServices {
                UserDefaults.standard.set(spaceBarPresentation.rawValue, forKey: "spaceBarPresentation")
            }
            spaceBarController.presentation = spaceBarPresentation
        }
    }

    @Published var spaceBarStyle: SpaceBarStyle = .dark {
        didSet {
            guard spaceBarStyle != oldValue else { return }
            if startsServices {
                UserDefaults.standard.set(spaceBarStyle.rawValue, forKey: "spaceBarStyle")
            }
            spaceBarController.style = spaceBarStyle
        }
    }

    /// Whether moving a window from the desktops bar takes the user to its new desktop.
    /// Holding Option on drop does the opposite.
    @Published var spaceBarMoveFollowsWindow: Bool = false {
        didSet {
            guard spaceBarMoveFollowsWindow != oldValue else { return }
            if startsServices {
                UserDefaults.standard.set(spaceBarMoveFollowsWindow, forKey: "spaceBarMoveFollowsWindow")
            }
            spaceBarController.movesFollowWindow = spaceBarMoveFollowsWindow
        }
    }

    /// Without the pill, the icon is the only way into Rapto, so it is always shown then.
    var isMenuBarIconVisible: Bool {
        showsMenuBarIcon || !showsSpaceBar
    }

    // MARK: - Workaround:
    // Cause: SwiftUI writes MenuBarExtra's isInserted in the middle of a scene update.
    //        Publishing from there triggers another update, and the app hangs in a loop.
    // Context: Accept only the user removing the icon (Cmd-drag) while the bar is on,
    //          and apply it after the update.
    func menuBarIconInsertionChanged(_ inserted: Bool) {
        guard !inserted, showsMenuBarIcon, showsSpaceBar else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.showsMenuBarIcon, self.showsSpaceBar else { return }
            self.showsMenuBarIcon = false
        }
    }
    
    /// Unified window layout manager (single source of truth)
    private(set) var layoutManager: WindowLayoutManager!
    
    var cancellables = Set<AnyCancellable>()
    
    /// Workspace observers for auto-grouping in manual mode
    var manualModeObservers: [Any] = []
    var manualModeClickMonitor: Any?
    
    /// AX observers for window creation (keyed by PID)
    var axObservers: [pid_t: AXObserver] = [:]
    var dockOnlyObserverPIDs: Set<pid_t> = []
    
    /// Last known window IDs (to detect new windows)
    var lastKnownWindowIDs: Set<CGWindowID> = []
    /// Retry counts for newly seen windows deferred while their app was responding, so permanently
    /// non-AX helper windows never loop forever.
    var deferredNewWindowRetries: [CGWindowID: Int] = [:]
    /// Windows currently being positioned into a Manual slot (or awaiting a placement retry / unlock),
    /// kept unhighlighted until their frame settles in the slot.
    var pendingSlotPlacementWindowIDs: Set<CGWindowID> = []
    
    /// Window IDs that existed when layout was applied (should not be auto-grouped)
    var windowIDsAtLayoutApply: Set<CGWindowID> = []

    /// Manual slot each window last had, per desktop and screen. A desktop can span multiple screens.
    var spaceBarSlotMemory: [CGWindowID: [String: Int]] = [:]
    /// Moved windows still waiting for a Manual slot, keyed by the destination desktop and screen.
    var spaceBarPendingPlacements: [String: Set<CGWindowID>] = [:]
    
    /// Flag to prevent parallel execution of checkForNewWindows
    var isCheckingForNewWindows: Bool = false
    
    var newWindowCheckWorkItem: DispatchWorkItem?
    var manualGroupCloseTask: Task<Void, Never>?
    
    var indicatorUpdateWorkItem: DispatchWorkItem?
    var integrationCheckWorkItem: DispatchWorkItem?
    var screenLossCheck: Task<Void, Never>?
    /// Screens whose layout was cleared when they went away
    var lostScreenIDs: Set<String> = []
    
    // MARK: - State Used by the Extensions
    // Stored properties of the code in AppState+*.swift: extensions cannot hold them.

    var frontmostAppObserver: NSObjectProtocol?

    /// A shortcut field in Settings is recording: Rapto's hotkeys are off so the keys reach the field
    var isRecordingShortcut = false {
        didSet {
            guard isRecordingShortcut != oldValue else { return }
            checkPassthroughState()
        }
    }

    /// Track the previous Space ID for saving layout on switch
    var previousSpaceID: String = ""

    var previousDisplaySpaceIDs: [String: String] = [:]

    /// Monotonic generation token invalidating stale Workspace open polling and post-launch retries.
    var workspaceOpenGeneration: UInt64 = 0

    /// Active targets of the currently pending Workspace open, used to cancel when a target desktop or mode changes.
    var pendingWorkspaceOpen: PendingWorkspaceOpen?

    /// True while `openWorkspace` itself switches a target screen to Manual so `setMode` does not self-cancel.
    var isApplyingWorkspaceOpenMode: Bool = false

    /// Navigation handle owned by the active Workspace open while `SpaceBarController` switches or creates desktops.
    var workspaceOpenNavigationHandle: SpaceBarNavigationHandle?

    @Published var activeHotkeyPreset: HotkeyPresetType = .rapto
    // Keep the last active bindings available even if a failed edit also
    // prevented rollback. Only a fresh launch reads those settings again.
    @Published var shortcutRecoveryState: HotkeyPresetState?

    // Modal panels can process CLI requests. After a successful import the
    // outgoing process also keeps serving requests until it has sent its reply.
    enum SettingsImportState {
        case idle, importing, awaitingRestart
    }

    @Published var settingsImportState: SettingsImportState = .idle

    // A failed profile write can leave this process reading stale preferences.
    // Keep file operations off until a fresh launch reloads the stored values.
    @Published var profileRecoveryRequired = false
    // Recorded before publishing the warning. Shortcuts have their own
    // recovery state and can fail before any other setting is written.
    var unconfirmedProfileSettings = Set<PartialKeyPath<AppState>>()
    // Keep Settings responsive during the backup. Defer window updates only
    // during the synchronous write and verification, never across an await.
    var profileApplyInProgress = false
    var isApplyingProfile = false

    /// Optional test override for hotkey preset resolution using harmless unused keys.
    var hotkeyPresetOverride: HotkeyPreset?

    /// Optional isolated UserDefaults for Snap Back preference persistence in unit tests.
    var snapBackPreferenceDefaults: UserDefaults?

    /// Single Combine subscription for `focusModeService.$focusedWindows`, bound idempotently.
    var focusModeCancellable: AnyCancellable?
    var boundFocusModeServiceID: ObjectIdentifier?

    /// Live hotkey operations run in production and in tests that supply a safe unused-key preset.
    var shouldManageHotkeys: Bool {
        startsServices || hotkeyPresetOverride != nil
    }

    var shouldUpdateHotkeysOnPreferenceChange: Bool {
        (startsServices && hasFinishedLaunchSetup) || hotkeyPresetOverride != nil
    }

    var isReadyForLivePreferenceSideEffects: Bool {
        !startsServices || hasFinishedLaunchSetup
    }

    /// Unified per-zone window selection during Manual overlay assignment (primary + grouped windows).
    @Published var overlaySelection = OverlayZoneSelection()

    /// Pending window groups during overlay assignment (zoneID -> [WindowInfo]), kept in sync with `overlaySelection`.
    @Published var pendingGroups: [UUID: [WindowInfo]] = [:]

    /// Standard layouts the user removed from the lists.
    /// They are only left out of menus and pickers: a desktop that already uses one keeps working.
    @Published var hiddenStandardTemplateIDs: Set<UUID>

    /// Custom layouts pinned to the top Drag to Snap layout picker bar.
    @Published var dragSnapPickerTemplateIDs: Set<UUID>

    /// Whether this instance runs live system services and persists user preferences.
    let startsServices: Bool

    /// Local Unix socket server used by the bundled `rapto` CLI.
    var controlServer: RaptoControlServer?
    lazy var snapshotSession = RaptoSnapshotSession()

    /// The optional `config.toml` that mirrors the settings.
    lazy var configFile = ConfigFile(app: self)

    // MARK: - Initialization
    
    /// `startServices` defaults to `false` under `XCTest` so tests calling `AppState()` work
    /// against in-memory state without registering global hotkeys, attaching observers,
    /// touching real windows, or mutating the user's preferences.
    init(
        startServices: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
        customTemplateStorage: CustomTemplateStorage? = nil,
        accessibilityService access: AccessibilityService? = nil
    ) {
        self.startsServices = startServices
        if startServices {
            ScreenIDMigration.run()
            self._workspaces = Published(initialValue: WorkspaceStorage.load())
            self._hasCompletedSetupGuide = Published(initialValue: UserDefaults.standard.bool(forKey: "hasCompletedSetupGuide"))
            self._dismissedAppSuggestions = Published(initialValue: Set(UserDefaults.standard.stringArray(forKey: "dismissedAppSuggestions") ?? []))
            self._showsHints = Published(initialValue: (UserDefaults.standard.object(forKey: "showsHints") as? Bool) ?? true)
            self._hiddenStandardTemplateIDs = Published(initialValue: Set(
                (UserDefaults.standard.stringArray(forKey: AppState.hiddenStandardTemplatesKey) ?? [])
                    .compactMap(UUID.init(uuidString:))
                    .filter { $0 != PredefinedTemplates.retiredTwoOneTwoID }
            ))
            self._dragSnapPickerTemplateIDs = Published(initialValue: Set(
                (UserDefaults.standard.stringArray(forKey: AppState.dragSnapPickerTemplatesKey) ?? [])
                    .compactMap(UUID.init(uuidString:))
            ))
        } else {
            self._workspaces = Published(initialValue: [])
            self._hasCompletedSetupGuide = Published(initialValue: false)
            self._dismissedAppSuggestions = Published(initialValue: [])
            self._showsHints = Published(initialValue: true)
            self._hiddenStandardTemplateIDs = Published(initialValue: [])
            self._dragSnapPickerTemplateIDs = Published(initialValue: [])
        }

        self.accessibilityService = access ?? AccessibilityService(configureSystemTimeout: startServices)
        self.spaceBarController = SpaceBarController()
        self.spaceBarController.hasAccessibilityPermission = false
        self.windowUsageTracker = WindowUsageTracker(spaceBar: spaceBarController)
        self.windowManager = WindowManager()
        self.screenManager = ScreenManager(startMonitoring: startServices)
        self.screenManager.windowGap = Self.defaultGap
        self.screenManager.screenEdgeGap = Self.defaultGap
        self.hotkeyManager = HotkeyManager()
        self.customTemplateStorage = customTemplateStorage ?? (startServices ? CustomTemplateStorage() : nil)
        self.templateHotkeyStorage = TemplateHotkeyStorage()
        self.spaceManager = SpaceManager(startMonitoring: startServices)
        
        // Initialize unified layout manager (must be before services that depend on it)
        self.layoutManager = WindowLayoutManager(screenManager: screenManager, useAppPreferences: startServices)
        self.spaceManager.onAuthoritativeSpaceSync = { [weak self] in
            self?.completePendingResumeIfPossible()
        }

        guard startServices else {
            return
        }

        self.customTemplates = self.customTemplateStorage?.loadTemplates() ?? []
        
        self.dragSnapService = DragSnapService(
            accessibilityService: accessibilityService,
            screenManager: screenManager,
            windowManager: windowManager
        )
        self.dragSnapService?.spaceIDForScreen = { [weak self] screenID in
            guard let self, let screen = self.screenManager.screen(for: screenID) else { return nil }
            return self.spaceID(for: screen)
        }
        self.dragSnapService?.onDidSnapWindow = { [weak self] windowID in
            self?.focusModeService?.endFocusForSnap(windowID)
        }
        
        self.autoTilingService = AutoTilingService(
            accessibilityService: accessibilityService,
            screenManager: screenManager,
            windowManager: windowManager
        )
        self.autoTilingService?.currentSpaceIDForScreen = { [weak self] screenID in
            guard let self, let screen = self.screenManager.screen(for: screenID) else { return nil }
            return self.spaceManager.authoritativeSpaceID(forDisplayID: self.screenManager.displayIdentifier(for: screen))
        }
        self.autoTilingService?.windowsOnOtherDesktops = { [weak self] ids, screenID in
            guard let self, let screen = self.screenManager.screen(for: screenID) else { return [] }
            let displayID = self.screenManager.displayIdentifier(for: screen)
            return self.spaceManager.windowsNotOnCurrentDesktop(among: ids, displayID: displayID)
        }
        self.autoTilingService?.syncSpacesBeforeRedistribution = { [weak self] in
            guard let self, !self.isPaused else { return false }
            return self.spaceManager.syncSpacesResult() != .unavailable
        }
        
        // Auto-tiling templates and preferences are set after loadSavedSettings runs
        
        self.windowHighlightService = WindowHighlightService(
            windowManager: windowManager,
            accessibilityService: accessibilityService
        )
        self.windowHighlightService?.shouldHighlightWindow = { [weak self] window in
            guard let self else { return true }
            return self.shouldHighlightWindow(window)
        }
        
        self.windowSwapService = WindowSwapService(
            accessibilityService: accessibilityService,
            windowManager: windowManager
        )
        self.windowSwapService?.onLayoutTransition = { [weak self] inTransition in
            if inTransition {
                self?.windowHighlightService?.beginLayoutTransition()
            } else {
                self?.windowHighlightService?.endLayoutTransition()
            }
        }
        
        self.windowResizeService = WindowResizeService(
            accessibilityService: accessibilityService,
            windowManager: windowManager,
            screenManager: screenManager
        )
        
        self.snapBackService = SnapBackService(
            accessibilityService: accessibilityService,
            screenManager: screenManager,
            windowManager: windowManager,
            layoutManager: layoutManager
        )
        
        self.focusModeService = FocusModeService(
            accessibilityService: accessibilityService,
            screenManager: screenManager,
            windowManager: windowManager
        )
        self.focusModeService?.excludedPendingReturnScreenIDs = { [weak self] in
            guard let self else { return [] }
            return self.pendingResumeScreenIDs.union(self.resumingScreenIDs)
        }
        
        self.floatingWindowService = FloatingWindowService(
            accessibilityService: accessibilityService,
            windowManager: windowManager,
            screenManager: screenManager
        )
        self.floatingWindowService?.excludedPendingReturnScreenIDs = { [weak self] in
            guard let self else { return [] }
            return self.pendingResumeScreenIDs.union(self.resumingScreenIDs)
        }
        
        // Wire up floating service to snap-back (to skip floating windows)
        self.snapBackService?.floatingWindowService = self.floatingWindowService
        self.snapBackService?.focusModeService = self.focusModeService
        self.snapBackService?.onWindowSnappedBack = { [weak self] cgSlotFrame, screenID in
            self?.didSnapWindowBack(cgSlotFrame: cgSlotFrame, screenID: screenID)
        }
        self.autoTilingService?.onWindowSnappedBack = { [weak self] cgSlotFrame, screenID in
            self?.didSnapWindowBack(cgSlotFrame: cgSlotFrame, screenID: screenID)
        }
        self.focusModeService?.spaceIDForScreen = { [weak self] screen in self?.spaceID(for: screen) ?? "" }
        
        self.groupIndicatorManager = FloatingGroupIndicatorManager(appState: self)
        
        self.autoTilingService?.setLayoutManager(layoutManager)
        self.snapBackService?.setLayoutManager(layoutManager)
        self.windowSwapService?.setLayoutManager(layoutManager)
        
        self.autoTilingService?.isFollowAppToMonitorEnabled = { [weak self] in
            self?.redirectNewWindowsToAppMonitor ?? true
        }
        self.autoTilingService?.isWindowFloating = { [weak self] windowID in
            self?.floatingWindowService?.isFloating(windowID: windowID) == true
        }
        self.autoTilingService?.keyboardFocusID = { [weak self] pid in
            self?.spaceBarController.keyboardFocusID(for: pid)
        }
        self.autoTilingService?.isWindowFocused = { [weak self] windowID in
            self?.focusModeService?.isFocusedWindow(windowID) == true
        }
        self.autoTilingService?.onFocusedWindowReleased = { [weak self] window in
            self?.focusModeService?.putBackFocusedWindow(window)
        }
        self.autoTilingService?.onFocusedWindowSlotFrameUpdated = { [weak self] windowID, frame in
            self?.focusModeService?.updateSlotFrame(frame, for: windowID)
        }
        self.autoTilingService?.onFocusEnded = { [weak self] windowID in
            self?.focusModeService?.forgetWindow(windowID)
        }
        self.windowSwapService?.setScreenManager(screenManager)
        self.windowResizeService?.setLayoutManager(layoutManager)
        
        setupCrossScreenMoveCallback()
        
        setupSwapCallback()
        
        setupResizeCoordination()
        
        setupWindowRepositioningSubscription()
        
        // Hide border and group indicators while Mission Control is open
        observeMissionControl()
        
        // Setup floating window service (hotkey registered via preset in applyHotkeyPreset)
        setupFloatingWindowHotkey()
        
        checkAccessibilityPermission()
        startAccessibilityMonitoring()
        
        setupHotkey()
        
        setupPassthroughMonitoring()
        
        UserSession.startMonitoring { [weak self] in
            self?.resyncWindowsAfterSessionReturn()
        }
        observeScreenUnlock()
        
        // Setup mode change observation first
        setupModeObservation()
        
        // Load saved settings (this will trigger mode change handling)
        loadSavedSettings()

        // Configure Focus Mode after loading saved preferences so a disabled cold start stays idle
        setupFocusMode()
        
        // Give auto-tiling service access to all templates AFTER loading custom templates
        self.autoTilingService?.allTemplates = allTemplates
        self.autoTilingService?.preferences = autoTilingPreferences
        
        self.autoTilingService?.getMaxWindowsForScreen = { [weak self] screenID in
            self?.autoTilingMaxWindows(forScreenID: screenID)
        }
        self.autoTilingService?.onLayoutTransition = { [weak self] inTransition in
            if inTransition {
                self?.windowHighlightService?.beginLayoutTransition()
            } else {
                self?.windowHighlightService?.endLayoutTransition()
            }
        }
        self.autoTilingService?.onLayoutSettled = { [weak self] in
            self?.windowHighlightService?.refresh()
        }
        
        self.dragSnapService?.layoutZones = { [weak self] screen in
            self?.dragSnapTemplate(for: screen)?.zones.map(\.relativeFrame) ?? []
        }
        self.dragSnapService?.pickerCustomLayouts = { [weak self] in
            self?.dragSnapPickerCustomLayouts.map { $0.zones.map(\.relativeFrame) } ?? []
        }
        
        debugLog("AppState"," Configured AutoTilingService with \(allTemplates.count) templates")
        
        // Setup group cycling hotkeys AFTER loading settings (so isGroupingEnabled is set)
        setupGroupCyclingHotkeys()
        
        loadSavedHotkeyPreset()
        
        loadAndRegisterTemplateHotkeys()
        
        // Activate modes on every screen, not just the active one, so a mode picked
        // on an empty screen also applies to windows opened there later
        applyInitialModesToAllScreens()
        
        syncGroupingObservers()
        
        // Try to restore saved layouts on any Manual screen that does not yet have an active layout
        if !isPaused && isGroupingEnabled && NSScreen.screens.contains(where: { mode(for: $0) == .manualAssignment }) {
            restoreSavedLayout()
        }

        spaceBarController.hasAccessibilityPermission = hasAccessibilityPermission
        spaceBarController.onAccessibilityWarningClicked = { [weak self] in
            guard let self else { return }
            SettingsWindowController.shared.showSettings(appState: self)
        }
        spaceBarController.menuBuilder = { [weak self] space, glyph, displayID in
            self?.makeSpaceBarMenu(for: space, glyph: glyph, displayID: displayID)
        }
        spaceBarController.onWillMoveWindow = { [weak self] windowID, spaceKey, displayID in
            self?.spaceBarWillMoveWindow(windowID, fromSpaceKey: spaceKey, displayID: displayID)
        }
        spaceBarController.onDirectTransfer = { [weak self] window, source, target, displayID in
            self?.spaceBarDidTransferWindow(window, from: source, to: target, displayID: displayID)
        }
        spaceBarController.moveDestinationMode = { [weak self] spaceKey, displayID in
            guard let self, let screen = self.screenManager.screen(forDisplayID: displayID) else { return nil }
            let screenID = self.screenManager.identifier(for: screen)
            guard !self.isScreenPendingResume(screenID) else { return nil }
            return self.configuration(forSpaceID: spaceKey, screenID: screenID).mode
        }
        spaceBarController.onDidMoveWindow = { [weak self] windowID, spaceKey, displayID in
            self?.spaceBarDidMoveWindow(windowID, toSpaceKey: spaceKey, displayID: displayID)
            NotificationCenter.default.post(name: .raptoTourDidMoveWindowToDesktop, object: nil)
        }
        spaceBarController.onUserRevealedHoverBar = { [weak self] in
            self?.didRevealNotchDesktopsBar()
        }
        spaceBarController.onUserUsedDesktopsBar = { [weak self] in
            self?.oneTimeHints.markCompleted(.secondDesktopCreated)
        }
        spaceBarController.onWindowFlowClicked = { [weak self] displayID in
            self?.windowFlow.toggle(onDisplayID: displayID)
        }
        spaceBarController.onDesktopOrderChanged = { [weak self] _ in
            self?.spaceManager.refresh()
        }
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.autoRearrangeSpacesDetector.noteSuppressionEvent()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    self?.checkSeparateSpacesWarningIfNeeded()
                }
            }
            .store(in: &cancellables)
        // A process can exit without sending AX destruction events, even with grouping off.
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .compactMap { ($0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier }
            .receive(on: RunLoop.main)
            .sink { [weak self] pid in self?.handleApplicationTermination(pid) }
            .store(in: &cancellables)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.autoRearrangeSpacesDetector.noteSuppressionEvent()
            }
            .store(in: &cancellables)
        spaceBarController.windowFlowShortcut = activeWindowFlowBinding?.displayString
        NotificationCenter.default.publisher(for: .dragSnapDidSnap)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.maybeShowWindowFlowOrWorkspacesHint(on: self.screenManager.activeScreen())
            }
            .store(in: &cancellables)
        spaceBarController.start(enabled: showsSpaceBar)
        windowUsageTracker.start()

        AppResponsiveness.shared.onStoppedResponding = { [weak self] pid in
            self?.appStoppedResponding(pid)
        }
        AppResponsiveness.shared.onRespondingAgain = { [weak self] pid in
            self?.appIsRespondingAgain(pid)
        }

        // The menu bar icon may be hidden, so onboarding cannot wait for its menu to open.
        checkAndShowOnboardingIfNeeded()
        #if DEBUG
        // Replay the welcome screen once on launch without resetting the user's setup.
        if hasCompletedOnboarding && CommandLine.arguments.contains("--show-onboarding") {
            DispatchQueue.main.async { [weak self] in self?.showOnboarding() }
        }
        #endif
        if hasCompletedOnboarding {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.showNotchDesktopsBarHintIfNeeded()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.checkSeparateSpacesWarningIfNeeded()
            }
        }
        UpdaterManager.shared.appState = self
        Scripting.appState = self
        startControlServer()
        RaptoAppDelegate.shared?.attach(appState: self)
        ReleaseNotes.showIfUpdated(appState: self)
        _ = oneTimeHints
        hasFinishedLaunchSetup = true
        configFile.start()
    }

    private func startControlServer() {
        let server = RaptoControlServer { [weak self] request in
            guard let self else {
                return RaptoControlResponse.failure("Rapto is shutting down.")
            }
            return await RaptoCommandExecutor.handleCLI(arguments: request.argv, appState: self)
        }
        if server.start() {
            controlServer = server
            debugLog("ControlServer", "Listening at \(server.socketPath)")
        } else {
            debugLog("ControlServer", "Failed to start control server at \(server.socketPath)")
        }
    }

    deinit {
        controlServer?.stop()
        accessibilityPollTask?.cancel()
    }
    
    /// Selects only screens currently configured for Manual mode that do not already have an active layout.
    /// Prevents startup restoration from pulling `.none`, `.dragSnap`, or `.autoTiling` screens into `layoutManager`.
    nonisolated static func manualScreensEligibleForSavedRestore(
        screenModes: [(screenID: String, mode: TilingMode)],
        activeLayoutScreenIDs: Set<String>
    ) -> [String] {
        screenModes.compactMap { screenID, mode in
            guard mode == .manualAssignment, !activeLayoutScreenIDs.contains(screenID) else {
                return nil
            }
            return screenID
        }
    }

    /// Restore saved layout from previous session (for grouping)
    /// Restores layouts only for screens currently in Manual mode.
    private func restoreSavedLayout() {
        guard !isPaused else { return }
        debugLog("AppState"," Attempting to restore saved layout for Manual screens...")

        let screenModes = NSScreen.screens.map { screen in
            (screenID: screenManager.identifier(for: screen), mode: mode(for: screen))
        }
        let eligibleScreenIDs = Set(
            Self.manualScreensEligibleForSavedRestore(
                screenModes: screenModes,
                activeLayoutScreenIDs: Set(layoutManager.screensWithActiveLayouts)
            )
        )
        guard !eligibleScreenIDs.isEmpty else {
            debugLog("AppState", " No inactive Manual screens eligible for saved layout restore")
            return
        }
        
        let currentWindows = windowManager.enumerateWindows()
        debugLog("AppState"," Found \(currentWindows.count) current windows")
        
        var restoredAny = false
        
        for screen in NSScreen.screens {
            let screenID = screenManager.identifier(for: screen)
            guard eligibleScreenIDs.contains(screenID), mode(for: screen) == .manualAssignment else {
                continue
            }
            // Use per-screen spaceID (each display can have independent Spaces)
            let screenSpaceID = spaceID(for: screen)
            
            guard let loaded = layoutManager.loadSavedLayout(forSpaceID: screenSpaceID, screenID: screenID) else {
                debugLog("AppState"," No saved layout info for space '\(screenSpaceID)', screen '\(screenID)'")
                continue
            }
            let savedInfo = loaded.info
            let needsResync = needsVisibleAreaResync(
                spaceID: screenSpaceID,
                screenID: screenID,
                savedLayoutWasRescaled: loaded.wasRescaled
            )
            
            guard let template = template(withID: savedInfo.templateID) else {
                debugLog("AppState"," Template not found for screen '\(screenID)': \(savedInfo.templateID)")
                continue
            }
            
            let windowsOnScreen = excludingFloatingWindows(
                currentWindows.filter { window in
                    let windowScreen = screenManager.screen(for: window)
                    return screenManager.identifier(for: windowScreen) == screenID
                }
            )
            
            if layoutManager.restoreLayout(
                from: savedInfo,
                template: template,
                currentWindows: windowsOnScreen,
                forScreenID: screenID,
                spaceID: screenSpaceID,
                allowIdentityFallbackWithoutOverlap: needsResync
            ) {
                debugLog("AppState"," ✅ Layout restored for screen '\(screenID)' (resync=\(needsResync))")
                restoredAny = true
                
                if mode(for: screen) == .manualAssignment && snapBackEnabled {
                    snapBackService?.start(forScreenID: screenID)
                }
                
                let restoredWindows = layoutManager.state(forScreenID: screenID).allWindows
                processUnassignedWindowsAfterRestore(
                    allWindowsOnScreen: windowsOnScreen,
                    restoredWindows: restoredWindows,
                    forScreenID: screenID,
                    repositionMoved: !needsResync
                )
                if needsResync {
                    repositionRestoredSlots(forScreenID: screenID, isGapChange: loaded.gapsChanged)
                    layoutManager.saveLayoutInfo(forSpaceID: screenSpaceID, screenID: screenID)
                }
                markVisibleAreaSynced(spaceID: screenSpaceID, screenID: screenID)
            } else {
                debugLog("AppState"," Layout restoration failed for screen '\(screenID)' - no matching windows")
            }
        }
        
        if restoredAny {
            // Update resize service with restored windows for adjacent resize to work
            let restoredWindows = layoutManager.allWindows
            if !restoredWindows.isEmpty {
                windowResizeService?.setManagedLayout(windows: restoredWindows)
                debugLog("AppState"," Set managed layout for resize service with \(restoredWindows.count) windows")
            }
            
            if autoGroupSameApp {
                setupManualModeGroupingObservers()
            }
            
            setupSwapHotkeys()
            
            groupIndicatorManager?.updateIndicators()
        } else {
            debugLog("AppState"," No layouts were restored")
        }
    }
    
    private func loadSavedSettings() {
        let defaults = UserDefaults.standard
        
        if defaults.object(forKey: "showsSpaceBar") != nil {
            showsSpaceBar = defaults.bool(forKey: "showsSpaceBar")
        }
        Self.settleUnsavedMenuBarIcon(in: defaults)
        if defaults.object(forKey: "showsMenuBarIcon") != nil {
            showsMenuBarIcon = defaults.bool(forKey: "showsMenuBarIcon")
        }
        if defaults.object(forKey: "showsHints") != nil {
            showsHints = defaults.bool(forKey: "showsHints")
        }
        windowSwapService?.showsHints = showsHints
        dragSnapService?.showsHints = showsHints
        spaceBarController.showsHints = showsHints
        spaceBarMoveFollowsWindow = defaults.bool(forKey: "spaceBarMoveFollowsWindow")
        spaceBarController.movesFollowWindow = spaceBarMoveFollowsWindow
        if let raw = defaults.string(forKey: "spaceBarPresentation"),
           let presentation = SpaceBarPresentation(rawValue: raw) {
            spaceBarPresentation = presentation
        }
        spaceBarController.presentation = spaceBarPresentation
        if let raw = defaults.string(forKey: "spaceBarStyle"),
           let style = SpaceBarStyle(rawValue: raw) {
            spaceBarStyle = style
        }
        spaceBarController.style = spaceBarStyle

        spaceConfigurations = SpaceConfigurationStorage.load(from: layoutManager.storageDefaults)
        logger.info("Loaded \(self.spaceConfigurations.count) legacy space configurations")
        
        loadScreenConfigurations()
        logger.info("Loaded \(self.screenConfigurations.count) screen configurations")
        
        migrateSpaceToScreenConfigurations()
        
        setupSpaceChangeHandler()
        
        setupScreenChangeHandler()
        
        Self.settleUnsavedGap(forKey: "windowGap", in: defaults)
        Self.settleUnsavedGap(forKey: "screenEdgeGap", in: defaults)
        let savedWindowGap = Self.loadedGap(forKey: "windowGap", from: defaults)
        if savedWindowGap != windowGap {
            windowGap = savedWindowGap
        } else {
            screenManager.windowGap = savedWindowGap
        }
        
        let savedScreenEdgeGap = Self.loadedGap(forKey: "screenEdgeGap", from: defaults)
        if savedScreenEdgeGap != screenEdgeGap {
            screenEdgeGap = savedScreenEdgeGap
        } else {
            screenManager.screenEdgeGap = savedScreenEdgeGap
        }
        
        if defaults.object(forKey: "highlightActiveWindow") != nil {
            highlightActiveWindow = defaults.bool(forKey: "highlightActiveWindow")
        }
        
        if let colorData = defaults.data(forKey: "highlightColor"),
           let color = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: colorData) {
            highlightColor = color
        }
        
        let savedBorderWidth = defaults.double(forKey: "highlightBorderWidth")
        if savedBorderWidth > 0 {
            highlightBorderWidth = savedBorderWidth
        }
        
        if defaults.object(forKey: "disableHighlightInDragSnapMode") != nil {
            disableHighlightInDragSnapMode = defaults.bool(forKey: "disableHighlightInDragSnapMode")
        }
        
        if defaults.object(forKey: "isGroupingEnabled") != nil {
            isGroupingEnabled = defaults.bool(forKey: "isGroupingEnabled")
        }
        windowSwapService?.isGroupingEnabled = isGroupingEnabled
        
        if defaults.object(forKey: "enableScrollToSwitch") != nil {
            enableScrollToSwitch = defaults.bool(forKey: "enableScrollToSwitch")
        }
        
        if defaults.object(forKey: "autoGroupSameApp") != nil {
            autoGroupSameApp = defaults.bool(forKey: "autoGroupSameApp")
        }
        
        if defaults.object(forKey: "redirectNewWindowsToAppMonitor") != nil {
            redirectNewWindowsToAppMonitor = defaults.bool(forKey: "redirectNewWindowsToAppMonitor")
        }
        
        if let savedSizeRaw = defaults.string(forKey: "groupIndicatorSize"),
           let savedSize = GroupIndicatorSize(rawValue: savedSizeRaw) {
            groupIndicatorSize = savedSize
            groupIndicatorManager?.indicatorSize = savedSize
        }
        
        if let savedPositionRaw = defaults.string(forKey: "groupIndicatorPosition"),
           let savedPosition = GroupIndicatorPosition(rawValue: savedPositionRaw) {
            groupIndicatorPosition = savedPosition
        }

        if let savedOrientationRaw = defaults.string(forKey: "groupIndicatorOrientation"),
           let savedOrientation = GroupIndicatorOrientation(rawValue: savedOrientationRaw) {
            groupIndicatorOrientation = savedOrientation
        }
        
        if defaults.object(forKey: "groupIndicatorsHidden") != nil {
            groupIndicatorsHidden = defaults.bool(forKey: "groupIndicatorsHidden")
        }
        
        if defaults.object(forKey: "swapRequiresOption") != nil {
            swapRequiresOption = defaults.bool(forKey: "swapRequiresOption")
        }
        windowSwapService?.requiresModifierKey = swapRequiresOption
        
        if defaults.object(forKey: "moveRequiresShift") != nil {
            moveRequiresShift = defaults.bool(forKey: "moveRequiresShift")
        }
        windowSwapService?.moveRequiresShift = moveRequiresShift
        
        // Load template hotkeys (registration happens separately after all services are initialized)
        templateHotkeys = templateHotkeyStorage.loadHotkeys()
        
        loadIgnoredApps()
        
        loadPassthroughApps()
        
        loadFocusModeZone()
        loadFocusModeDoubleTapModifier()
        loadFloatingDoubleTapSettings()
        loadSnapBackPreference(from: defaults)
        
        let validTemplateIDs = Set(allTemplates.map(\.id))
        let dominantProfile = DisplayProfile.dominant(for: screenManager.allScreens())
        AutoTilingPreferencesStorage.settleUnsaved(in: defaults, for: dominantProfile)
        autoTilingPreferences = AutoTilingPreferencesStorage.load(from: defaults)
            .replacingMissingTemplates(validTemplateIDs: validTemplateIDs)
        autoTilingService?.preferences = autoTilingPreferences
        autoTilingService?.allTemplates = allTemplates
        logger.info("Loaded auto-tiling preferences: maxWindows=\(self.autoTilingPreferences.maxWindows)")
        
        if let savedModeRaw = defaults.string(forKey: "defaultModeForNewSpaces"),
           let savedMode = TilingMode(rawValue: savedModeRaw) {
            defaultModeForNewSpaces = savedMode
        }
        
        if let savedTemplateString = defaults.string(forKey: "defaultTemplateForNewSpaces"),
           let savedTemplateID = UUID(uuidString: savedTemplateString) {
            let canonical = PredefinedTemplates.canonicalID(for: savedTemplateID)
            defaultTemplateForNewSpaces = validTemplateIDs.contains(canonical) ? canonical : nil
        }
        
        if defaults.object(forKey: "enableFileLogging") != nil {
            enableFileLogging = defaults.bool(forKey: "enableFileLogging")
        }
    }
}

