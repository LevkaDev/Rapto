import AppKit
import CoreGraphics
import Foundation
import Testing
import os
@testable import Rapto

@Suite("Window control access")
struct WindowAccessTests {
    @Test("Setup stays above ordinary windows, yields to system permissions, then floats again")
    @MainActor
    func welcomeWindowLevel() {
        let apps: [String?] = [
            nil, "com.apple.TextEdit", "com.apple.systempreferences", "com.apple.SecurityAgent",
            "com.apple.UserNotificationCenter", "com.apple.finder"
        ]
        let levels = apps.map { OnboardingWindowController.level(forFrontmostApp: $0) }
        #expect(levels == [.floating, .floating, .normal, .normal, .normal, .floating])
    }

    @Test("Setup explains the scope of full access and the limits of selected apps")
    func welcomeGuidance() {
        #expect(WindowAccessScope.denied.explanation.contains("Override System Protections"))
        #expect(WindowAccessScope.limited.explanation.contains("only"))
        #expect(WindowAccessScope.limited.explanation.contains("switch desktops"))
        #expect(WindowAccessScope.limited.welcomeTitle == "Window control is limited")
    }

    @Test("Only full access shows the ready heading and retires the full-control instruction")
    func welcomeAfterGrant() {
        #expect(WindowAccessScope.full.welcomeTitle == "You’re ready to go")
        #expect(WindowAccessScope.full.allAppsInstruction == nil)
        for scope in [WindowAccessScope.denied, .limited] {
            #expect(scope.welcomeTitle != WindowAccessScope.full.welcomeTitle)
            #expect(scope.allAppsInstruction?.contains("Override System Protections") == true)
        }
    }

    @Test("Auto Tiling warnings follow the grant")
    func limitedAccessGuidance() {
        for scope in [WindowAccessScope.denied, .full] {
            #expect(!scope.needsAutoTilingWarning(for: .autoTiling))
        }
        #expect(WindowAccessScope.limited.needsAutoTilingWarning(for: .autoTiling))
        #expect(!WindowAccessScope.limited.needsAutoTilingWarning(for: .dragSnap))
        #expect(!WindowAccessScope.limited.needsAutoTilingWarning(for: .manualAssignment))
    }

    @Test("Repeated checks and multiple windows do not repeat the same app warning")
    func autoTilingAccessNotices() {
        var policy = AutoTilingAccessNoticePolicy()
        let blocked = ["a": "Mail", "b": "Notes"]
        #expect(policy.next(blocked: [:], now: 0) == nil)
        let first = policy.next(blocked: blocked, now: 1)
        #expect(first?.detail.contains("Mail and Notes") == true)
        #expect(first?.detail.contains("Always") == false)
        #expect(policy.next(blocked: blocked, now: 10) == nil)
        #expect(policy.next(blocked: [:], now: 65) == nil)
        #expect(policy.next(blocked: ["b": "Notes"], now: 70) == nil)
        #expect(policy.next(blocked: ["a": "Mail", "c": "Safari"], now: 71)?.detail.contains("Safari") == true)
        #expect(policy.next(blocked: ["d": "Calculator"], now: 75) == nil)
        #expect(policy.next(blocked: ["d": "Calculator"], now: 140) != nil)
    }

    @Test("An explicit mode change can explain limited access once, with named apps taking priority")
    func limitedModeHint() {
        var policy = AutoTilingAccessNoticePolicy()
        policy.requestModeHint()
        #expect(policy.next(blocked: [:], now: 0)?.title == "Auto Tiling is limited")
        policy.requestModeHint()
        #expect(policy.next(blocked: [:], now: 85) == nil)
        var named = AutoTilingAccessNoticePolicy()
        named.requestModeHint()
        #expect(named.next(blocked: ["a": "Notes"], now: 0)?.detail.contains("Notes") == true)
        #expect(named.next(blocked: [:], now: 87) == nil)
    }

    @Test("The current reminder drops restored apps without dismissing the others or starting a new reminder")
    func noticeAfterGrant() {
        var policy = AutoTilingAccessNoticePolicy()
        let both = ["a": "Mail", "b": "Notes"]
        _ = policy.next(blocked: both, now: 1)
        #expect(policy.updateVisible(blocked: both) == nil)
        let update = policy.updateVisible(blocked: ["b": "Notes", "c": "Safari"])
        #expect(update?.detail.contains("Notes") == true)
        #expect(update?.detail.contains("Mail") == false)
        #expect(update?.detail.contains("Safari") == false)
        #expect(policy.displayedIDs == ["b"])
        #expect(policy.next(blocked: both, now: 66) == nil)
        #expect(policy.next(blocked: ["c": "Safari"], now: 70) != nil)
    }

    @Test("Welcome keeps the original permission flow on older versions of macOS")
    func welcomeActions() {
        #expect(WindowAccessScope.denied.welcomeAction(scoped: false) == .allowAccessibility)
        #expect(WindowAccessScope.full.welcomeAction(scoped: false) == .continueSetup)
        #expect(WindowAccessScope.denied.welcomeAction(scoped: true) == .openSettings)
        #expect(WindowAccessScope.limited.welcomeAction(scoped: true) == .openSettings)
        #expect(WindowAccessScope.full.welcomeAction(scoped: true) == .continueSetup)
    }

    @Test("The general flag is already true for Ask First before any app is allowed")
    func scopes() {
        let trusted = OSAllocatedUnfairLock(initialState: false)
        let full = OSAllocatedUnfairLock(initialState: false)
        let allowed = OSAllocatedUnfairLock(initialState: Set<String>())
        let probe = WindowAccessProbe(
            trusted: { trusted.withLock { $0 } }, allTarget: "*",
            query: { target, prompt in
                #expect(!prompt)
                return full.withLock { $0 } || allowed.withLock { $0.contains(target) }
            }
        )
        #expect(probe.scope == .denied)
        trusted.withLock { $0 = true }
        #expect(probe.scope == .limited)
        #expect(!probe.canControl("sample"))
        allowed.withLock { $0 = ["sample"] }
        #expect(probe.scope == .limited)
        #expect(probe.canControl("sample"))
        #expect(!probe.canControl("other"))
        #expect(!probe.canControl(nil))
        full.withLock { $0 = true }
        #expect(probe.scope == .full)
        #expect(probe.canControl("other"))
        #expect(probe.canControl(nil))
        full.withLock { $0 = false }
        allowed.withLock { $0 = [] }
        trusted.withLock { $0 = false }
        #expect(probe.scope == .denied)
        #expect(!probe.canControl("sample"))
    }

    @Test("Earlier systems use the original permission without target queries")
    func legacy() {
        let trusted = OSAllocatedUnfairLock(initialState: false)
        let probe = WindowAccessProbe(trusted: { trusted.withLock { $0 } }, allTarget: nil, query: { _, _ in
            Issue.record("Tried a scoped check on a legacy system")
            return false
        })
        #expect(probe.scope == .denied)
        trusted.withLock { $0 = true }
        #expect(probe.scope == .full)
        #expect(probe.canControl("sample"))
    }

    @Test("Only an explicit request may prompt, for that app alone")
    func askFirst() {
        let prompts = OSAllocatedUnfairLock(initialState: [String]())
        let granted = OSAllocatedUnfairLock(initialState: false)
        let probe = WindowAccessProbe(trusted: { true }, allTarget: "*", query: { target, prompt in
            if prompt { prompts.withLock { $0.append(target) } }
            return granted.withLock { $0 } && target == "sample"
        })
        #expect(!probe.canControl("sample"))
        #expect(!probe.canControl(nil, request: true))
        #expect(!probe.canControl("*", request: true))
        #expect(!probe.canControl("", request: true))
        #expect(prompts.withLock { $0.isEmpty })
        #expect(!probe.canControl("sample", request: true))
        #expect(prompts.withLock { $0 } == ["sample"])
        granted.withLock { $0 = true }
        #expect(probe.canControl("sample", request: true))
        #expect(prompts.withLock { $0 } == ["sample"])
        granted.withLock { $0 = false }
        #expect(!probe.canControl("sample"))
    }

    @Test("Restricted apps do not take a slot or turn a denied placement into an empty layout")
    @MainActor
    func permittedSlots() {
        let first = WindowInfo(windowID: 1, ownerPID: 20, title: "", ownerName: "A", frame: .zero)
        let second = WindowInfo(windowID: 2, ownerPID: 30, title: "", ownerName: "B", frame: .zero)
        let third = WindowInfo(windowID: 3, ownerPID: 20, title: "", ownerName: "A", frame: .zero)
        let slots = [[first], [second, third]]
        var checks: [pid_t] = []
        let partial = WindowAccess.permittedAssignments(slots) { pid in
            checks.append(pid)
            return pid == 30
        }
        #expect(partial == [[], [second]])
        #expect(checks == [20, 30])
        #expect(WindowAccess.permittedAssignments(slots, allowed: { _ in false }) == nil)
        #expect(WindowAccess.permittedAssignments([[], []], allowed: { _ in false }) == [[], []])
        #expect(WindowAccess.permittedAssignments(slots, allowed: { _ in true }) == slots)
    }

    @Test("Changing scope updates the bar and doctor even when the general flag stays true")
    @MainActor
    func liveScopeAndDoctor() throws {
        let state = AppState(startServices: false)
        var scope = WindowAccessScope.denied
        state.windowAccessReader = { scope }
        for (next, status) in [(WindowAccessScope.denied, "error"), (.limited, "warn"), (.full, "ok"), (.limited, "warn"), (.denied, "error")] {
            scope = next
            state.refreshAccessibilityPermission()
            #expect(state.windowAccessScope == next)
            #expect(state.spaceBarController.hasAccessibilityPermission == (next != .denied))
            #expect(state.accessibilityPollTask == nil)
            let response = RaptoCommandExecutor.execute(.doctor(json: true), appState: state)
            let json = try #require(JSONSerialization.jsonObject(with: Data(response.stdout.utf8)) as? [String: Any])
            let checks = try #require(json["checks"] as? [[String: String]])
            let access = try #require(checks.first { $0["id"] == "accessibility" })
            #expect(access["status"] == status)
            if next == .limited {
                #expect(access["message"]?.contains("Selected apps") == true)
                #expect(access["message"]?.contains("switch desktops") == true)
            }
        }
    }
}
