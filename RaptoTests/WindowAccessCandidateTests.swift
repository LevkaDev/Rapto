import AppKit
import Testing
@testable import Rapto

@MainActor
struct WindowAccessCandidateTests {
    private func window(_ id: CGWindowID, _ bundle: String, title: String = "", width: CGFloat = 600) -> WindowInfo {
        WindowInfo(
            windowID: id, ownerPID: 100_000 + pid_t(id), title: title, ownerName: bundle.capitalized,
            bundleIdentifier: bundle, frame: CGRect(x: 0, y: 0, width: width, height: 500)
        )
    }

    @Test("Restricted apps are identified once even without Screen Recording or window titles")
    func restrictedVisibleWindows() {
        let windows = [
            window(1, "notes"), window(2, "notes"), window(3, "mail"), window(4, "allowed"),
            window(5, "ignored"), window(6, "com.apple.systempreferences"), window(7, "small", width: 250),
            window(8, "popup", title: "Save As"), window(9, "floating"), window(10, "hidden")
        ]
        let apps = WindowAccess.restrictedApps(
            onScreen: windows, blockedPIDs: Set(windows.map(\.ownerPID)).subtracting([100_004]),
            ignoredBundleIDs: ["ignored"], isEligible: { $0.windowID != 9 },
            hiddenWindowIDs: { ids in
                #expect(ids == [1, 2, 3, 10])
                return [10]
            }
        )
        #expect(apps == ["notes": "Notes", "mail": "Mail"])
    }

    @Test("Unconfirmed desktops never produce a warning and allowed apps need no desktop lookup")
    func missingDesktop() {
        let windows = [window(1, "notes")]
        for blocked: Set<pid_t> in [[], [100_001]] {
            let apps = WindowAccess.restrictedApps(
                onScreen: windows, blockedPIDs: blocked, ignoredBundleIDs: [], isEligible: { _ in true },
                hiddenWindowIDs: { _ in
                    #expect(!blocked.isEmpty)
                    return nil
                }
            )
            #expect(apps.isEmpty)
        }
    }
}
