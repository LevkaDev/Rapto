//
//  MacOSSpacesSettings.swift
//  Rapto
//
//  Read-only checks and detectors for macOS Mission Control / Spaces settings that affect Rapto:
//  1. "Automatically rearrange Spaces based on most recent use" (`com.apple.dock` `mru-spaces`)
//  2. "Displays have separate Spaces" (`NSScreen.screensHaveSeparateSpaces`, on 2+ displays)
//

import AppKit
import Foundation

// MARK: - Auto-Rearrange Spaces (MRU)

enum MacOSAutoRearrangeSpaces {
    private static let dockDomain = "com.apple.dock" as CFString
    private static let mruSpacesKey = "mru-spaces" as CFString

    nonisolated static let dismissedDefaultsKey = "dismissedAutoRearrangeSpacesWarning"
    nonisolated static let popupCountDefaultsKey = "autoRearrangeSpacesPopupCount"
    nonisolated static let maxPopupDisplays = 3
    nonisolated static let didChangeNotification = Notification.Name("RaptoAutoRearrangeSpacesWarningDidChange")

    /// True while macOS's "Automatically rearrange Spaces based on most recent use" is on.
    /// When the preference has never been touched, macOS enables it by default.
    static func isEnabled() -> Bool {
        CFPreferencesAppSynchronize(dockDomain)
        return CFPreferencesCopyAppValue(mruSpacesKey, dockDomain) as? Bool ?? true
    }

    nonisolated static func isDismissed(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: dismissedDefaultsKey)
    }

    nonisolated static func setDismissed(_ dismissed: Bool, defaults: UserDefaults = .standard) {
        defaults.set(dismissed, forKey: dismissedDefaultsKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func shouldShowSettingsBanner(defaults: UserDefaults = .standard) -> Bool {
        !isDismissed(defaults: defaults) && isEnabled()
    }

    static var paneName: String {
        MacOSTiling.paneName
    }

    static var sectionName: String {
        MacOSTiling.localizedDesktopSetting("Mission Control")
    }

    static var optionTitle: String {
        MacOSTiling.localizedDesktopSetting("Automatically rearrange Spaces based on most recent use")
    }

    static var popupTitle: String {
        "macOS rearranged your desktops"
    }

    static var popupDetail: String {
        "This is a macOS setting, not Rapto. In \(paneName) → \(sectionName), turn off “\(optionTitle)” to keep desktop numbers in order."
    }

    static var bannerHeadline: String {
        "macOS automatically rearranges your desktops"
    }

    static var bannerDetail: String {
        "macOS changes desktop order based on recent use, which shifts numbers in Rapto. In \(paneName) → \(sectionName), turn off “\(optionTitle)”."
    }

    static func openSettings() {
        MacOSTiling.openSettings()
    }
}

/// Pure, testable detector for silent macOS MRU desktop reordering.
/// Ignores space additions/removals, full-screen changes, and manual reordering in Mission Control.
nonisolated final class MacOSAutoRearrangeSpacesDetector {
    static let defaultSuppressionGraceSeconds: TimeInterval = 3.0
    static let defaultPopupCooldownSeconds: TimeInterval = 20.0

    private let defaults: UserDefaults
    private let maxPopupDisplays: Int
    private let suppressionGraceSeconds: TimeInterval
    private let popupCooldownSeconds: TimeInterval

    private var knownOrderByDisplay: [String: [String]] = [:]
    private var lastSuppressedAt: Date?
    private var lastPopupAt: Date?

    init(
        defaults: UserDefaults = .standard,
        maxPopupDisplays: Int = MacOSAutoRearrangeSpaces.maxPopupDisplays,
        suppressionGraceSeconds: TimeInterval = MacOSAutoRearrangeSpacesDetector.defaultSuppressionGraceSeconds,
        popupCooldownSeconds: TimeInterval = MacOSAutoRearrangeSpacesDetector.defaultPopupCooldownSeconds
    ) {
        self.defaults = defaults
        self.maxPopupDisplays = maxPopupDisplays
        self.suppressionGraceSeconds = suppressionGraceSeconds
        self.popupCooldownSeconds = popupCooldownSeconds
    }

    /// Records the initial desktop order for a display without treating it as a reorder.
    func seedBaseline(displayID: String, regularSpaceIDs: [String]) {
        guard !regularSpaceIDs.isEmpty else { return }
        knownOrderByDisplay[displayID] = regularSpaceIDs
    }

    /// Starts a brief grace window during which order changes are treated as expected
    /// (e.g. closing Mission Control, waking from sleep, or reconnecting displays).
    func noteSuppressionEvent(at now: Date = Date()) {
        lastSuppressedAt = now
    }

    /// Observes the latest regular (non-fullscreen) desktop IDs for `displayID` and returns `true`
    /// only when macOS silently permuted the same set of desktops while auto-rearrange is enabled.
    func observeReorder(
        displayID: String,
        regularSpaceIDs: [String],
        isAutoRearrangeEnabled: Bool,
        isMissionControlOpen: Bool,
        lastMissionControlClosedAt: Date?,
        isUserSessionActive: Bool,
        now: Date = Date()
    ) -> Bool {
        let previous = knownOrderByDisplay[displayID]
        if !regularSpaceIDs.isEmpty {
            knownOrderByDisplay[displayID] = regularSpaceIDs
        }

        guard isUserSessionActive else { return false }

        if isMissionControlOpen {
            lastSuppressedAt = now
            return false
        }

        if let suppressedAt = lastSuppressedAt, now.timeIntervalSince(suppressedAt) < suppressionGraceSeconds {
            return false
        }

        if let closedAt = lastMissionControlClosedAt, now.timeIntervalSince(closedAt) < suppressionGraceSeconds {
            return false
        }

        guard isAutoRearrangeEnabled else { return false }

        guard let previous,
              previous.count >= 2,
              previous.count == regularSpaceIDs.count,
              previous != regularSpaceIDs,
              Set(previous) == Set(regularSpaceIDs) else {
            return false
        }

        return true
    }

    var popupCount: Int {
        max(0, defaults.integer(forKey: MacOSAutoRearrangeSpaces.popupCountDefaultsKey))
    }

    func canPresentPopup(now: Date = Date()) -> Bool {
        guard !MacOSAutoRearrangeSpaces.isDismissed(defaults: defaults) else { return false }
        guard popupCount < maxPopupDisplays else { return false }
        if let lastPopupAt, now.timeIntervalSince(lastPopupAt) < popupCooldownSeconds {
            return false
        }
        return true
    }

    func recordPopupShown(now: Date = Date()) {
        defaults.set(popupCount + 1, forKey: MacOSAutoRearrangeSpaces.popupCountDefaultsKey)
        lastPopupAt = now
    }

    func resetPopupCount() {
        defaults.removeObject(forKey: MacOSAutoRearrangeSpaces.popupCountDefaultsKey)
        lastPopupAt = nil
    }
}

// MARK: - Displays Have Separate Spaces (Multi-Monitor)

enum MacOSSeparateSpaces {
    private static let spacesDomain = "com.apple.spaces" as CFString
    private static let spansDisplaysKey = "spans-displays" as CFString

    nonisolated static let dismissedDefaultsKey = "dismissedSeparateSpacesWarning"
    nonisolated static let popupCountDefaultsKey = "separateSpacesPopupCount"
    nonisolated static let maxPopupDisplays = 2
    nonisolated static let didChangeNotification = Notification.Name("RaptoSeparateSpacesWarningDidChange")

    /// True strictly when 2+ displays are connected and macOS is running with separate Spaces disabled.
    nonisolated static func hasConflict(
        displayCount: Int,
        screensHaveSeparateSpaces: Bool
    ) -> Bool {
        displayCount >= 2 && !screensHaveSeparateSpaces
    }

    /// Live check using AppKit's public `NSScreen.screens` and `NSScreen.screensHaveSeparateSpaces`.
    @MainActor
    static func hasActiveConflict() -> Bool {
        hasConflict(
            displayCount: NSScreen.screens.count,
            screensHaveSeparateSpaces: NSScreen.screensHaveSeparateSpaces
        )
    }

    /// True when the user already flipped "Displays have separate Spaces" ON in System Settings,
    /// while the active macOS login session still requires logging out and back in to apply it.
    @MainActor
    static func needsReloginToApply() -> Bool {
        guard !NSScreen.screensHaveSeparateSpaces else { return false }
        CFPreferencesAppSynchronize(spacesDomain)
        let spansDisplays = CFPreferencesCopyAppValue(spansDisplaysKey, spacesDomain) as? Bool ?? false
        return !spansDisplays
    }

    nonisolated static func isDismissed(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: dismissedDefaultsKey)
    }

    nonisolated static func setDismissed(_ dismissed: Bool, defaults: UserDefaults = .standard) {
        defaults.set(dismissed, forKey: dismissedDefaultsKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    @MainActor
    static func shouldShowSettingsBanner(
        displayCount: Int = NSScreen.screens.count,
        screensHaveSeparateSpaces: Bool = NSScreen.screensHaveSeparateSpaces,
        defaults: UserDefaults = .standard
    ) -> Bool {
        !isDismissed(defaults: defaults) && hasConflict(
            displayCount: displayCount,
            screensHaveSeparateSpaces: screensHaveSeparateSpaces
        )
    }

    static var paneName: String {
        MacOSTiling.paneName
    }

    static var sectionName: String {
        MacOSTiling.localizedDesktopSetting("Mission Control")
    }

    static var optionTitle: String {
        MacOSTiling.localizedDesktopSetting("Displays have separate Spaces")
    }

    static var headline: String {
        "Displays don't have separate Spaces"
    }

    static func detail(needsRelogin: Bool) -> String {
        if needsRelogin {
            return "“\(optionTitle)” is enabled, but macOS needs you to log out and back in before separate desktops per display take effect."
        }
        return "Rapto needs separate desktops per display to manage layouts and the Desktops Bar on multiple monitors. In \(paneName) → \(sectionName), turn on “\(optionTitle)”, then log out and back in."
    }

    static func openSettings() {
        MacOSTiling.openSettings()
    }
}

/// Pure, testable popup throttling policy for the multi-display Separate Spaces warning.
nonisolated final class MacOSSeparateSpacesNoticePolicy {
    private let defaults: UserDefaults
    private let maxPopupDisplays: Int
    private var hasShownInCurrentSession = false

    init(
        defaults: UserDefaults = .standard,
        maxPopupDisplays: Int = MacOSSeparateSpaces.maxPopupDisplays
    ) {
        self.defaults = defaults
        self.maxPopupDisplays = maxPopupDisplays
    }

    var popupCount: Int {
        max(0, defaults.integer(forKey: MacOSSeparateSpaces.popupCountDefaultsKey))
    }

    func canPresentPopup(
        displayCount: Int,
        screensHaveSeparateSpaces: Bool,
        isUserSessionActive: Bool
    ) -> Bool {
        guard isUserSessionActive else { return false }
        guard !hasShownInCurrentSession else { return false }
        guard MacOSSeparateSpaces.hasConflict(
            displayCount: displayCount,
            screensHaveSeparateSpaces: screensHaveSeparateSpaces
        ) else {
            return false
        }
        guard !MacOSSeparateSpaces.isDismissed(defaults: defaults) else { return false }
        return popupCount < maxPopupDisplays
    }

    func recordPopupShown() {
        hasShownInCurrentSession = true
        defaults.set(popupCount + 1, forKey: MacOSSeparateSpaces.popupCountDefaultsKey)
    }

    func resetPopupCount() {
        hasShownInCurrentSession = false
        defaults.removeObject(forKey: MacOSSeparateSpaces.popupCountDefaultsKey)
    }
}
