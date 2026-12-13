import AppKit
import Testing
@testable import Rapto

@MainActor
@Suite("Auto Tiling display transfers")
struct AutoTilingDisplayTransferTests {
    // Both logical displays use the same geometry so the race can run on a single monitor.
    private final class Screens: ScreenManager {
        override func screen(for identifier: String) -> NSScreen? { allScreens().first }
    }

    @MainActor
    private final class Scene {
        let screens = Screens(startMonitoring: false)
        let layout: WindowLayoutManager
        let service: AutoTilingService
        let moved: WindowInfo
        let remaining: WindowInfo
        var writes: [CGWindowID] = []

        init() throws {
            layout = WindowLayoutManager(screenManager: screens, useAppPreferences: false)
            service = AutoTilingService(
                accessibilityService: AccessibilityService(configureSystemTimeout: false),
                screenManager: screens, windowManager: WindowManager(),
                layoutManager: layout, observeSystemEvents: false
            )
            let screen = try #require(screens.allScreens().first)
            let visible = screens.visibleCGFrame(for: screen)
            let halves = visible.divided(atDistance: visible.width / 2, from: .minXEdge)
            func window(_ id: CGWindowID, _ frame: CGRect) -> WindowInfo {
                WindowInfo(windowID: id, ownerPID: pid_t(id), title: "Test", ownerName: "App \(id)",
                           bundleIdentifier: "test.transfer.\(id)", frame: frame)
            }
            moved = window(920001, halves.slice)
            remaining = window(920002, halves.remainder)
            service.preferences.templateFor1Window = PredefinedTemplates.centerFocus.id
            service.preferences.templateFor2Windows = PredefinedTemplates.halvesVertical.id
            service.isWindowEligibleOverride = { _ in true }
            service.windowMoveInProgress = { false }
            service.batchSetFramesHandler = { [weak self] targets in
                self?.writes.append(contentsOf: targets.map { $0.window.windowID })
                return Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, true) })
            }
            service.enumerateWindowsProvider = { [moved, remaining] in [moved, remaining] }
            service.startDynamic(forScreenID: "source")
            layout.setMode(.idle)
            service.enumerateWindowsProvider = { [] }
            service.startDynamic(forScreenID: "destination", skipInitialRedistribute: true)
            writes.removeAll()
        }

        func refresh(_ display: String, with windows: [WindowInfo]) {
            service.enumerateWindowsProvider = { windows }
            service.redistributeNow(forScreenID: display)
            layout.setMode(.idle)
        }

        func finishChecks() {
            service.enumerateWindowsProvider = { [remaining] in [remaining] }
            service.runPendingRedistributions()
            layout.setMode(.idle)
            service.runPendingRedistributions()
        }
    }

    @Test("A transfer retiles the source once in either display order, with or without a prior window check",
          arguments: [true, false], [true, false])
    func transfer(destinationFirst: Bool, detectedByTimer: Bool) throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        if !destinationFirst {
            scene.refresh("source", with: [scene.remaining])
        }
        if detectedByTimer {
            scene.service.takeFromOtherScreens([scene.moved.windowID], into: "destination")
        }
        // The destination can finish before the source verifies its window list.
        scene.refresh("destination", with: [scene.moved])
        scene.finishChecks()

        let source = scene.layout.state(forScreenID: "source")
        #expect(source.template?.id == PredefinedTemplates.centerFocus.id)
        #expect(source.managedWindowIDs == [scene.remaining.windowID])
        #expect(scene.layout.state(forScreenID: "destination").managedWindowIDs == [scene.moved.windowID])
        #expect(scene.writes.filter { $0 == scene.remaining.windowID }.count == 1)
    }

    @Test("A quick return during a second drag uses the final positions after mouse-up")
    func quickReturn() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.takeFromOtherScreens([scene.moved.windowID], into: "destination")
        scene.refresh("destination", with: [scene.moved])
        scene.writes.removeAll()
        scene.service.windowMoveInProgress = { true }
        scene.finishChecks()
        #expect(scene.writes.isEmpty)

        scene.service.windowMoveInProgress = { false }
        scene.service.enumerateWindowsProvider = { [moved = scene.moved, remaining = scene.remaining] in
            [moved, remaining]
        }
        scene.service.runPendingRedistributions()
        scene.layout.setMode(.idle)
        scene.service.enumerateWindowsProvider = { [] }
        scene.service.runPendingRedistributions()
        let source = scene.layout.state(forScreenID: "source")
        #expect(source.template?.id == PredefinedTemplates.halvesVertical.id)
        #expect(source.managedWindowIDs == [scene.moved.windowID, scene.remaining.windowID])
        #expect(scene.layout.state(forScreenID: "destination").managedWindowIDs.isEmpty)
    }

    @Test("A source waiting for its desktop keeps the saved layout request")
    func savedRestoreWins() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.currentSpaceIDForScreen = { $0 == "source" ? nil : "B" }
        scene.service.redistributeWindows(forScreenID: "source", savedSpaceID: "A")
        scene.service.takeFromOtherScreens([scene.moved.windowID], into: "destination")
        scene.refresh("destination", with: [scene.moved])
        scene.finishChecks()
        #expect(!scene.writes.contains(scene.remaining.windowID))
        scene.service.currentSpaceIDForScreen = { _ in "A" }
        scene.finishChecks()
        #expect(scene.layout.state(forScreenID: "source").spaceID == "A")
    }

    @Test("A Manual source loses only the transferred window and keeps its layout")
    func manualSource() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        let slots = scene.layout.state(forScreenID: "source").slots
        scene.service.stop(forScreenID: "source")
        scene.layout.setLayoutWithSlots(template: PredefinedTemplates.halvesVertical, slots: slots, forScreenID: "source")
        scene.layout.setMode(.idle)
        scene.service.takeFromOtherScreens([scene.moved.windowID], into: "destination")
        scene.refresh("destination", with: [scene.moved])
        scene.finishChecks()
        let source = scene.layout.state(forScreenID: "source")
        #expect(source.slots.map(\.frame) == slots.map(\.frame))
        #expect(source.managedWindowIDs == [scene.remaining.windowID])
        #expect(!scene.writes.contains(scene.remaining.windowID))
    }

    @Test("A pending departure cannot retile a different desktop or a stopped display", arguments: [true, false])
    func invalidatedSource(stopped: Bool) throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.refresh("destination", with: [scene.moved])
        if stopped {
            scene.service.stop(forScreenID: "source")
        } else {
            scene.service.invalidateDesktopWork(forScreenID: "source")
        }
        scene.finishChecks()
        #expect(!scene.writes.contains(scene.remaining.windowID))
    }

    @Test("An update scheduled before a second drag waits for the final drop",
          arguments: [false, true])
    func reverseDragDuringScheduledUpdate(layoutBusy: Bool) async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.enumerateWindowsProvider = { [remaining = scene.remaining] in [remaining] }
        if layoutBusy {
            scene.layout.setMode(.applyingLayout)
            scene.service.redistributeNow(forScreenID: "source")
            scene.layout.setMode(.idle)
        } else {
            scene.service.scheduleRedistribution(forScreenID: "source")
        }
        scene.service.windowMoveInProgress = { true }
        try await Task.sleep(for: .milliseconds(400))
        #expect(scene.writes.isEmpty)
        #expect(scene.layout.state(forScreenID: "source").managedWindowIDs == [scene.moved.windowID, scene.remaining.windowID])

        scene.service.enumerateWindowsProvider = { [moved = scene.moved, remaining = scene.remaining] in
            [moved, remaining]
        }
        scene.service.windowMoveInProgress = { false }
        scene.service.runPendingRedistributions()
        scene.layout.setMode(.idle)
        scene.service.runPendingRedistributions()
        #expect(scene.writes.sorted() == [scene.moved.windowID, scene.remaining.windowID])
        #expect(scene.layout.state(forScreenID: "source").template?.id == PredefinedTemplates.halvesVertical.id)
    }

    @Test("A window stuck at the smaller display's full height still needs the bottom gap")
    func pinnedBottomEdge() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        let access = AccessibilityService(configureSystemTimeout: false, allowsWindowControl: false)
        let initial = CGRect(x: 4500, y: 118, width: 1914, height: 1440)
        let target = CGRect(x: 3844, y: 122, width: 1714, height: 1432)
        let display = CGRect(x: 3840, y: 118, width: 3440, height: 1440)
        let item = AccessibilityService.BatchFrameTarget(
            window: scene.moved, axWindow: nil, frame: target, displayBounds: display
        )
        let stuck = CGRect(x: 3844, y: 122, width: 1714, height: 1440)
        var retryBounds: CGRect?
        let accepted = access.batchFrameMatches(stuck, target: item, initial: initial, onPinnedEdge: { retryBounds = $0 })
        #expect(!accepted)
        #expect(retryBounds == display)
        var sizes: [CGSize] = []
        WindowFrameWriter.apply(from: stuck, to: target, retryBounds: retryBounds,
                                position: { _ in Issue.record("Unexpected move") }, size: { sizes.append($0) })
        #expect(sizes == [CGSize(width: 1714, height: 1400), target.size])
        #expect(!access.batchFrameMatches(stuck, target: item, initial: initial, previous: stuck))
        #expect(access.expectedFrame(target, windowID: scene.moved.windowID) == target)
        #expect(access.batchFrameMatches(target, target: item, initial: initial))
    }

    @Test("Auto Tiling verifies all group members against the destination display")
    func displayBoundsReachBatch() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        let screen = try #require(scene.screens.screen(for: "source"))
        let bounds = scene.screens.convertToCGCoordinates(frame: screen.frame, for: screen)
        scene.service.preferences.maxWindows = 2
        let extra = WindowInfo(windowID: 920003, ownerPID: 920003, title: "Test", ownerName: "Third",
                               bundleIdentifier: "test.transfer.third", frame: scene.moved.frame)
        var requests: [AccessibilityService.BatchFrameTarget] = []
        scene.service.batchSetFramesHandler = { targets in
            requests = targets
            return Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, true) })
        }
        scene.refresh("source", with: [scene.moved, scene.remaining, extra])
        #expect(scene.layout.state(forScreenID: "source").slots.contains { $0.windowCount == 2 })
        #expect(requests.count == 3)
        #expect(requests.allSatisfy { $0.displayBounds == bounds && !$0.isGapChange })
    }

    @Test("A partially resized window at a real minimum keeps its measured size")
    func minimumHeightAtDisplayEdge() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        let access = AccessibilityService(configureSystemTimeout: false, allowsWindowControl: false)
        let display = CGRect(x: 3840, y: 118, width: 3440, height: 1440)
        let initial = CGRect(x: 4500, y: 118, width: 1914, height: 1440)
        let target = CGRect(x: 3844, y: 122, width: 1714, height: 1400)
        let clamped = CGRect(x: 3844, y: 122, width: 1714, height: 1420)
        let item = AccessibilityService.BatchFrameTarget(
            window: scene.moved, axWindow: nil, frame: target, displayBounds: display
        )
        #expect(!access.batchFrameMatches(clamped, target: item, initial: initial))
        #expect(access.batchFrameMatches(clamped, target: item, initial: initial, previous: clamped))
        #expect(access.expectedFrame(target, windowID: scene.moved.windowID) == clamped)
        #expect(access.batchFrameMatches(clamped, target: item, initial: clamped, preflight: true))
    }
}
