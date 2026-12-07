import Foundation
import Testing
@testable import Rapto

@Suite("macOS Spaces Settings Warnings")
struct MacOSSpacesSettingsTests {

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "app.rapto.tests.spaces-settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    // MARK: - Auto-Rearrange Spaces

    @Test("Detects silent desktop reorder only when mru-spaces is enabled and set of desktops is unchanged")
    func detectsSilentReorderOnlyWhenEligible() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let detector = MacOSAutoRearrangeSpacesDetector(defaults: defaults)
        let t0 = Date(timeIntervalSince1970: 1_000)

        detector.seedBaseline(displayID: "display-1", regularSpaceIDs: ["s1", "s2", "s3"])

        #expect(!detector.observeReorder(
            displayID: "display-1",
            regularSpaceIDs: ["s1", "s2", "s3"],
            isAutoRearrangeEnabled: true,
            isMissionControlOpen: false,
            lastMissionControlClosedAt: nil,
            isUserSessionActive: true,
            now: t0
        ))

        #expect(!detector.observeReorder(
            displayID: "display-1",
            regularSpaceIDs: ["s2", "s1", "s3"],
            isAutoRearrangeEnabled: false,
            isMissionControlOpen: false,
            lastMissionControlClosedAt: nil,
            isUserSessionActive: true,
            now: t0.addingTimeInterval(1)
        ))

        #expect(detector.observeReorder(
            displayID: "display-1",
            regularSpaceIDs: ["s3", "s2", "s1"],
            isAutoRearrangeEnabled: true,
            isMissionControlOpen: false,
            lastMissionControlClosedAt: nil,
            isUserSessionActive: true,
            now: t0.addingTimeInterval(2)
        ))

        #expect(!detector.observeReorder(
            displayID: "display-1",
            regularSpaceIDs: ["s3", "s2", "s1", "s4"],
            isAutoRearrangeEnabled: true,
            isMissionControlOpen: false,
            lastMissionControlClosedAt: nil,
            isUserSessionActive: true,
            now: t0.addingTimeInterval(3)
        ))

        #expect(!detector.observeReorder(
            displayID: "display-1",
            regularSpaceIDs: ["s3", "s1", "s4"],
            isAutoRearrangeEnabled: true,
            isMissionControlOpen: false,
            lastMissionControlClosedAt: nil,
            isUserSessionActive: true,
            now: t0.addingTimeInterval(4)
        ))
    }

    @Test("Suppresses manual reordering during and right after Mission Control or screen changes")
    func suppressesMissionControlAndDisplayReconfigurations() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let detector = MacOSAutoRearrangeSpacesDetector(defaults: defaults, suppressionGraceSeconds: 3.0)
        let t0 = Date(timeIntervalSince1970: 2_000)
        detector.seedBaseline(displayID: "display-1", regularSpaceIDs: ["s1", "s2", "s3"])

        #expect(!detector.observeReorder(
            displayID: "display-1",
            regularSpaceIDs: ["s1", "s3", "s2"],
            isAutoRearrangeEnabled: true,
            isMissionControlOpen: true,
            lastMissionControlClosedAt: nil,
            isUserSessionActive: true,
            now: t0
        ))

        let closedAt = t0.addingTimeInterval(1.0)
        #expect(!detector.observeReorder(
            displayID: "display-1",
            regularSpaceIDs: ["s3", "s1", "s2"],
            isAutoRearrangeEnabled: true,
            isMissionControlOpen: false,
            lastMissionControlClosedAt: closedAt,
            isUserSessionActive: true,
            now: closedAt.addingTimeInterval(1.5)
        ))

        let wakeAt = closedAt.addingTimeInterval(10.0)
        detector.noteSuppressionEvent(at: wakeAt)
        #expect(!detector.observeReorder(
            displayID: "display-1",
            regularSpaceIDs: ["s2", "s3", "s1"],
            isAutoRearrangeEnabled: true,
            isMissionControlOpen: false,
            lastMissionControlClosedAt: closedAt,
            isUserSessionActive: true,
            now: wakeAt.addingTimeInterval(1.0)
        ))

        #expect(detector.observeReorder(
            displayID: "display-1",
            regularSpaceIDs: ["s1", "s2", "s3"],
            isAutoRearrangeEnabled: true,
            isMissionControlOpen: false,
            lastMissionControlClosedAt: closedAt,
            isUserSessionActive: true,
            now: wakeAt.addingTimeInterval(5.0)
        ))
    }

    @Test("Auto-rearrange popup honors cooldown, max display cap, reset, and permanent dismissal")
    func autoRearrangePopupThrottlingAndDismissal() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let detector = MacOSAutoRearrangeSpacesDetector(
            defaults: defaults,
            maxPopupDisplays: 2,
            popupCooldownSeconds: 20
        )
        let t0 = Date(timeIntervalSince1970: 3_000)

        #expect(detector.canPresentPopup(now: t0))
        detector.recordPopupShown(now: t0)
        #expect(detector.popupCount == 1)

        #expect(!detector.canPresentPopup(now: t0.addingTimeInterval(10)))
        #expect(detector.canPresentPopup(now: t0.addingTimeInterval(25)))

        detector.recordPopupShown(now: t0.addingTimeInterval(25))
        #expect(detector.popupCount == 2)
        #expect(!detector.canPresentPopup(now: t0.addingTimeInterval(100)))

        detector.resetPopupCount()
        #expect(detector.popupCount == 0)
        #expect(detector.canPresentPopup(now: t0.addingTimeInterval(100)))

        MacOSAutoRearrangeSpaces.setDismissed(true, defaults: defaults)
        #expect(MacOSAutoRearrangeSpaces.isDismissed(defaults: defaults))
        #expect(!detector.canPresentPopup(now: t0.addingTimeInterval(200)))
    }

    // MARK: - Displays Have Separate Spaces

    @Test("Separate Spaces conflict fires strictly on 2+ displays when disabled")
    @MainActor
    func separateSpacesConflictRequiresMultipleDisplaysAndDisabledSetting() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(!MacOSSeparateSpaces.hasConflict(displayCount: 1, screensHaveSeparateSpaces: false))
        #expect(!MacOSSeparateSpaces.hasConflict(displayCount: 1, screensHaveSeparateSpaces: true))
        #expect(!MacOSSeparateSpaces.hasConflict(displayCount: 2, screensHaveSeparateSpaces: true))
        #expect(MacOSSeparateSpaces.hasConflict(displayCount: 2, screensHaveSeparateSpaces: false))
        #expect(MacOSSeparateSpaces.hasConflict(displayCount: 3, screensHaveSeparateSpaces: false))

        #expect(!MacOSSeparateSpaces.shouldShowSettingsBanner(
            displayCount: 1,
            screensHaveSeparateSpaces: false,
            defaults: defaults
        ))
        #expect(MacOSSeparateSpaces.shouldShowSettingsBanner(
            displayCount: 2,
            screensHaveSeparateSpaces: false,
            defaults: defaults
        ))

        MacOSSeparateSpaces.setDismissed(true, defaults: defaults)
        #expect(!MacOSSeparateSpaces.shouldShowSettingsBanner(
            displayCount: 2,
            screensHaveSeparateSpaces: false,
            defaults: defaults
        ))
    }

    @Test("Separate Spaces popup policy limits to once per session, honors cap, and respects dismissal")
    func separateSpacesPopupPolicy() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let session1 = MacOSSeparateSpacesNoticePolicy(defaults: defaults, maxPopupDisplays: 2)
        #expect(!session1.canPresentPopup(displayCount: 1, screensHaveSeparateSpaces: false, isUserSessionActive: true))
        #expect(!session1.canPresentPopup(displayCount: 2, screensHaveSeparateSpaces: true, isUserSessionActive: true))
        #expect(session1.canPresentPopup(displayCount: 2, screensHaveSeparateSpaces: false, isUserSessionActive: true))

        session1.recordPopupShown()
        #expect(session1.popupCount == 1)
        // Never repeats in the same launch session
        #expect(!session1.canPresentPopup(displayCount: 2, screensHaveSeparateSpaces: false, isUserSessionActive: true))

        // Next launch session can show once more up to cap
        let session2 = MacOSSeparateSpacesNoticePolicy(defaults: defaults, maxPopupDisplays: 2)
        #expect(session2.canPresentPopup(displayCount: 2, screensHaveSeparateSpaces: false, isUserSessionActive: true))
        session2.recordPopupShown()
        #expect(session2.popupCount == 2)

        // Third launch hits cap
        let session3 = MacOSSeparateSpacesNoticePolicy(defaults: defaults, maxPopupDisplays: 2)
        #expect(!session3.canPresentPopup(displayCount: 2, screensHaveSeparateSpaces: false, isUserSessionActive: true))

        // Reset restores count; dismissal permanently suppresses
        session3.resetPopupCount()
        #expect(session3.canPresentPopup(displayCount: 2, screensHaveSeparateSpaces: false, isUserSessionActive: true))
        MacOSSeparateSpaces.setDismissed(true, defaults: defaults)
        #expect(!session3.canPresentPopup(displayCount: 2, screensHaveSeparateSpaces: false, isUserSessionActive: true))
    }

    @Test("SettingsBackup preserves both Spaces warning dismissal flags")
    func settingsBackupIncludesSpacesWarningKeys() {
        #expect(SettingsBackup.settingKeys.contains(MacOSAutoRearrangeSpaces.dismissedDefaultsKey))
        #expect(SettingsBackup.settingKeys.contains(MacOSSeparateSpaces.dismissedDefaultsKey))
    }
}
