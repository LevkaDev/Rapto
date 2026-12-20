import AppKit
import Testing
@testable import Rapto

@MainActor
@Suite("Auto Tiling desktop return")
struct AutoTilingDesktopReturnTests {
    private final class NoLiveWindows: WindowManager {
        override func enumerateWindows(includeIgnored: Bool = false) -> [WindowInfo] { [] }
    }

    private final class PlayerAccess: AccessibilityService {
        var fullScreenID: CGWindowID?
        override func isWindowFullScreen(_ window: WindowInfo) -> Bool { window.windowID == fullScreenID }
    }

    @MainActor
    private final class Scene {
        let app = AppState(startServices: false)
        let screenID: String
        let displayID: String
        let service: AutoTilingService
        let template = PredefinedTemplates.halvesVertical
        let layout: WindowLayoutManager
        let windows: [WindowInfo]
        let frames: [CGRect]
        var writes: [CGWindowID] = []
        var rows: [[String: Any]] = []

        init(access: AccessibilityService? = nil) throws {
            let screens = app.screenManager
            let screen = try #require(screens.allScreens().first)
            screenID = screens.identifier(for: screen)
            displayID = screens.displayIdentifier(for: screen)
            layout = app.layoutManager
            service = AutoTilingService(
                accessibilityService: access ?? app.accessibilityService, screenManager: screens,
                windowManager: NoLiveWindows(), layoutManager: layout, observeSystemEvents: false
            )
            let visible = screens.visibleCGFrame(for: screen)
            let split = visible.divided(atDistance: floor(visible.width * 0.7), from: .minXEdge)
            let sizes = [split.slice, split.remainder]
            frames = sizes
            windows = sizes.enumerated().map { index, frame in
                WindowInfo(
                    windowID: CGWindowID(910001 + index), ownerPID: pid_t(910001 + index),
                    title: "Test", ownerName: "App \(index)", bundleIdentifier: "test.return.\(index)", frame: frame
                )
            }
            app.autoTilingService = service
            service.allTemplates = [template]
            service.preferences.templateFor2Windows = template.id
            service.enumerateWindowsProvider = { [windows] in windows }
            service.isWindowEligibleOverride = { _ in true }
            service.batchSetFramesHandler = { [weak self] targets in
                self?.writes.append(contentsOf: targets.map { $0.window.windowID })
                return Dictionary(uniqueKeysWithValues: targets.map { ($0.window.windowID, true) })
            }
            layout.existingWindowIDs = { [windows] in Set(windows.map(\.windowID)) }
            rows = windows.map { window in
                [kCGWindowNumber as String: window.windowID, kCGWindowOwnerPID as String: window.ownerPID,
                 kCGWindowBounds as String: window.frame.dictionaryRepresentation]
            }
            service.fullScreenWindowList = { [weak self] in self?.rows ?? [] }
            service.startDynamic(forScreenID: screenID, skipInitialRedistribute: true)
            let slots = template.zones.enumerated().map { index, zone in
                Slot(id: zone.id, index: index, frame: sizes[index], windows: [windows[index]])
            }
            layout.setLayoutWithSlots(template: template, slots: slots, forScreenID: screenID, spaceID: "A")
            layout.saveLayoutInfo(forSpaceID: "A", screenID: screenID)
            layout.clearLayout(forScreenID: screenID)
            layout.setMode(.idle)
            app.previousDisplaySpaceIDs[displayID] = "A"
            switchTo("B")
        }

        func switchTo(_ spaceID: String) {
            app.handleDisplaySpaceChanged(displayID: displayID, to: spaceID)
        }

        func restoreA() throws {
            switchTo("A")
            let saved = try #require(layout.loadSavedLayoutInfo(forSpaceID: "A", screenID: screenID))
            let restored = layout.restoreLayout(
                from: saved, template: template, currentWindows: windows, forScreenID: screenID, spaceID: "A"
            )
            try #require(restored)
            layout.setMode(.idle)
            try #require(layout.state(forScreenID: screenID).slots.map(\.frame) == frames)
        }

        func settle() async throws {
            for _ in 0..<100 where service.isPausedForSpaceChange {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try #require(!service.isPausedForSpaceChange)
        }

        func expectAUnchanged() {
            let state = layout.state(forScreenID: screenID)
            #expect(state.spaceID == "A")
            #expect(state.slots.map(\.frame) == frames)
            #expect(writes.isEmpty)
        }
    }

    @Test("Entering full screen preserves the slots until the desktop change", arguments: [0, 1], [false, true])
    func fullScreenEntry(playerIndex: Int, activation: Bool) async throws {
        try await checkEntry(playerIndex: playerIndex, activation: activation, useFrame: false)
    }

    @Test("WindowServer reports full screen before the player answers AX", arguments: [0, 1], [false, true])
    func fullScreenFrame(playerIndex: Int, activation: Bool) async throws {
        try await checkEntry(playerIndex: playerIndex, activation: activation, useFrame: true)
    }

    private func checkEntry(playerIndex: Int, activation: Bool, useFrame: Bool) async throws {
        let access = PlayerAccess()
        let scene = try Scene(access: access)
        defer { scene.service.stop() }
        try scene.restoreA()
        let other = scene.windows[1 - playerIndex]
        if useFrame {
            let screen = try #require(scene.app.screenManager.screen(for: scene.screenID))
            let bounds = scene.app.screenManager.convertToCGCoordinates(frame: screen.frame, for: screen)
            scene.rows[playerIndex][kCGWindowBounds as String] = bounds.dictionaryRepresentation
        } else {
            access.fullScreenID = scene.windows[playerIndex].windowID
        }
        scene.service.enumerateWindowsProvider = { [other] }
        scene.service.allTemplates.append(PredefinedTemplates.full)
        scene.service.preferences.templateFor1Window = PredefinedTemplates.full.id

        if activation {
            scene.service.redistributeNow(forScreenID: scene.screenID)
        } else {
            await scene.service.compareWindowsWithKnown(verifyDelay: 0)
        }
        scene.expectAUnchanged()
        // Neither signal is guaranteed to remain available throughout the animation.
        access.fullScreenID = nil
        scene.rows[playerIndex].removeValue(forKey: kCGWindowBounds as String)
        scene.service.runPendingRedistributions()
        scene.expectAUnchanged()
        scene.layout.saveLayoutInfo(forSpaceID: "A", screenID: scene.screenID)
        let saved = try #require(scene.layout.loadSavedLayoutInfo(forSpaceID: "A", screenID: scene.screenID))
        #expect(saved.slots.flatMap { $0.groupWindowIDs ?? [] } == scene.windows.map(\.windowID))
        scene.switchTo("video")
        scene.layout.clearLayout(forScreenID: scene.screenID)
        scene.switchTo("A")
        scene.service.beginFullScreenReturn(forScreenID: scene.screenID, spaceID: "A")
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: "A")
        #expect(scene.writes.isEmpty)
        scene.service.enumerateWindowsProvider = { [windows = scene.windows] in Array(windows.reversed()) }
        scene.service.runPendingRedistributions()
        scene.expectAUnchanged()
        let slots = scene.layout.state(forScreenID: scene.screenID).slots
        #expect(slots.map { $0.primaryWindow?.windowID } == scene.windows.map(\.windowID))
    }

    @Test("A full-screen frame from another process or display cannot hold the old slot", arguments: [false, true])
    func unrelatedFullScreenFrame(otherProcess: Bool) throws {
        let scene = try Scene(access: PlayerAccess())
        defer { scene.service.stop() }
        try scene.restoreA()
        let right = scene.windows[1]
        let screen = try #require(scene.app.screenManager.screen(for: scene.screenID))
        let bounds = scene.app.screenManager.convertToCGCoordinates(frame: screen.frame, for: screen)
        let frame = otherProcess ? bounds : bounds.offsetBy(dx: bounds.width, dy: 0)
        scene.rows[0][kCGWindowBounds as String] = frame.dictionaryRepresentation
        if otherProcess { scene.rows[0][kCGWindowOwnerPID as String] = pid_t(950003) }
        scene.service.enumerateWindowsProvider = { [right] }
        scene.service.allTemplates.append(PredefinedTemplates.full)
        scene.service.preferences.templateFor1Window = PredefinedTemplates.full.id
        scene.service.redistributeNow(forScreenID: scene.screenID)
        #expect(scene.writes == [right.windowID])
    }

    @Test("Closing the player or missing the desktop change releases the slot", arguments: [false, true])
    func interruptedFullScreenEntry(closed: Bool) async throws {
        let access = PlayerAccess()
        let scene = try Scene(access: access)
        defer { scene.service.stop() }
        try scene.restoreA()
        let left = scene.windows[0]
        access.fullScreenID = scene.windows[1].windowID
        scene.service.enumerateWindowsProvider = { [left] }
        scene.service.allTemplates.append(PredefinedTemplates.full)
        scene.service.preferences.templateFor1Window = PredefinedTemplates.full.id
        await scene.service.compareWindowsWithKnown(verifyDelay: 0)
        scene.expectAUnchanged()
        if closed {
            scene.rows.removeLast()
            scene.layout.existingWindowIDs = { [left.windowID] }
        } else {
            // A retry halfway through the entry window must not extend its deadline.
            try await Task.sleep(for: .milliseconds(650))
            scene.service.runPendingRedistributions()
            try await Task.sleep(for: .milliseconds(650))
        }
        scene.service.runPendingRedistributions()
        #expect(scene.writes == [left.windowID])
        #expect(scene.layout.state(forScreenID: scene.screenID).slots.count == 1)
    }

    @Test("Cancelling full screen without a desktop change keeps the original pair")
    func cancelFullScreenEntry() async throws {
        let access = PlayerAccess()
        let scene = try Scene(access: access)
        defer { scene.service.stop() }
        try scene.restoreA()
        let player = scene.windows[1]
        let classifier = WindowClassifier.shared
        classifier.cacheClassification(.notTilable(.fullscreen), for: player.windowID, pid: player.ownerPID)
        defer { classifier.invalidateFullScreen(for: player) }
        scene.service.isWindowEligibleOverride = { window in
            classifier.getCachedClassification(for: window.windowID) == nil
        }
        access.fullScreenID = player.windowID
        var endedFocus = false
        scene.service.isWindowFocused = { $0 == player.windowID }
        scene.service.onFocusEnded = { _ in endedFocus = true }
        await scene.service.compareWindowsWithKnown(verifyDelay: 0)
        #expect(!endedFocus)
        scene.expectAUnchanged()
        access.fullScreenID = nil
        scene.service.runPendingRedistributions()
        #expect(classifier.getCachedClassification(for: player.windowID) == nil)
        let slots = scene.layout.state(forScreenID: scene.screenID).slots
        #expect(slots.map(\.frame) == scene.frames)
        #expect(slots.map { $0.primaryWindow?.windowID } == scene.windows.map(\.windowID))
    }

    @Test("Exiting full screen never expands the right window into the left slot while the player returns")
    func playerReturns() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.switchTo("A")
        let right = scene.windows[1]
        scene.service.enumerateWindowsProvider = { [right] }
        let screen = try #require(scene.app.screenManager.screen(for: scene.screenID))
        scene.app.restoreAutoTilingLayoutOnSpaceReturn(spaceID: "A", screenID: scene.screenID, screen: screen, fromFullScreen: true)
        #expect(scene.writes.isEmpty)
        #expect(scene.layout.operationMode == .idle)
        scene.service.enumerateWindowsProvider = { [windows = scene.windows] in Array(windows.reversed()) }
        scene.service.runPendingRedistributions()
        scene.expectAUnchanged()
        let slots = scene.layout.state(forScreenID: scene.screenID).slots
        #expect(slots.map { $0.primaryWindow?.windowID } == scene.windows.map(\.windowID))
    }

    @Test("A transient player overlay must not change a two-window layout to three slots")
    func extraPlayerWindow() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.switchTo("A")
        let player = scene.windows[0]
        let overlay = WindowInfo(windowID: 910003, ownerPID: player.ownerPID, title: "Video",
                                 ownerName: player.ownerName, bundleIdentifier: player.bundleIdentifier, frame: player.frame)
        scene.service.enumerateWindowsProvider = { [windows = scene.windows] in windows + [overlay] }
        scene.service.beginFullScreenReturn(forScreenID: scene.screenID, spaceID: "A")
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: "A")
        #expect(scene.writes.isEmpty)
        scene.service.enumerateWindowsProvider = { [windows = scene.windows] in windows }
        scene.service.runPendingRedistributions()
        scene.expectAUnchanged()
    }

    @Test("A temporarily ineligible player gets only one correction and its neighbor never moves")
    func staleFullScreenStatus() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.switchTo("A")
        let player = scene.windows[0].with(frame: scene.frames[0].offsetBy(dx: 30, dy: 0))
        let right = scene.windows[1]
        scene.service.enumerateWindowsProvider = { [player, right] }
        scene.service.isWindowEligibleOverride = { $0.windowID == right.windowID }
        scene.service.beginFullScreenReturn(forScreenID: scene.screenID, spaceID: "A")
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: "A")
        scene.service.redistributeNow(forScreenID: scene.screenID)
        scene.service.syncLayoutAfterWindowRemovalForScreen(screenID: scene.screenID, visibleWindowIDs: [right.windowID])
        scene.service.runPendingRedistributions()
        #expect(scene.writes.isEmpty)
        scene.service.isWindowEligibleOverride = { _ in true }
        scene.service.runPendingRedistributions()
        #expect(scene.writes == [player.windowID])
        #expect(scene.layout.state(forScreenID: scene.screenID).slots.map(\.frame) == scene.frames)
    }

    @Test("A closed window or expired wait lets a one-window desktop expand", arguments: [false, true])
    func realRemoval(expired: Bool) throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.switchTo("A")
        let right = scene.windows[1]
        scene.service.enumerateWindowsProvider = { [right] }
        scene.service.allTemplates = [PredefinedTemplates.full, scene.template]
        scene.service.preferences.templateFor1Window = PredefinedTemplates.full.id
        if !expired { scene.layout.existingWindowIDs = { [right.windowID] } }
        let start = ContinuousClock.now - .seconds(expired ? 10 : 0)
        scene.service.beginFullScreenReturn(forScreenID: scene.screenID, spaceID: "A", now: start)
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: "A")
        #expect(scene.writes == [right.windowID])
        #expect(scene.layout.state(forScreenID: scene.screenID).slots.count == 1)
    }

    @Test("Switching away while the player stays in full screen does not delay tiling")
    func playerOnAnotherDesktop() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.switchTo("A")
        let right = scene.windows[1]
        scene.service.enumerateWindowsProvider = { [right] }
        scene.service.windowsOnOtherDesktops = { [id = scene.windows[0].windowID, display = scene.screenID] ids, screenID in
            #expect(screenID == display)
            #expect(ids == [id])
            return [id]
        }
        scene.service.beginFullScreenReturn(forScreenID: scene.screenID, spaceID: "A")
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: "A")
        #expect(scene.writes == [right.windowID])
    }

    @Test("Switching desktops discards an incomplete full-screen restore")
    func leaveDuringExit() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.switchTo("A")
        scene.service.enumerateWindowsProvider = { [] }
        scene.service.beginFullScreenReturn(forScreenID: scene.screenID, spaceID: "A")
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: "A")
        scene.switchTo("B")
        scene.service.enumerateWindowsProvider = { [windows = scene.windows] in windows }
        scene.service.runPendingRedistributions()
        #expect(!scene.layout.state(forScreenID: scene.screenID).isActive)
        scene.service.redistributeNow(forScreenID: scene.screenID)
        #expect(scene.writes.count == 2)
    }

    @Test("Only stale full-screen exclusions of the same process are invalidated")
    func fullScreenCache() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        let classifier = WindowClassifier()
        let player = scene.windows[0]
        classifier.cacheClassification(.notTilable(.fullscreen), for: player.windowID, pid: player.ownerPID)
        classifier.invalidateFullScreen(for: player)
        #expect(classifier.getCachedClassification(for: player.windowID) == nil)
        classifier.cacheClassification(.notTilable(.fullscreen), for: player.windowID, pid: player.ownerPID + 1)
        classifier.invalidateFullScreen(for: player)
        #expect(classifier.getCachedClassification(for: player.windowID) == .notTilable(.fullscreen))
        classifier.cacheClassification(.notTilable(.modal), for: player.windowID, pid: player.ownerPID)
        classifier.invalidateFullScreen(for: player)
        #expect(classifier.getCachedClassification(for: player.windowID) == .notTilable(.modal))
    }

    @Test("Returning to a 70/30 desktop cancels the previous desktop's queued redistribution")
    func quickReturn() async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.pauseUntilSpaceSettles(nanoseconds: 0)
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: "B")
        scene.service.pauseUntilSpaceSettles(nanoseconds: 0)
        try scene.restoreA()
        try await scene.settle()
        scene.expectAUnchanged()
    }

    @Test("Busy layout retries cannot write over the restored desktop", arguments: [true, false])
    func busyReturn(restoringSavedLayout: Bool) async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.layout.setMode(.applyingLayout)
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: restoringSavedLayout ? "B" : nil)
        try scene.restoreA()
        try await Task.sleep(nanoseconds: 450_000_000)
        scene.expectAUnchanged()
    }

    @Test("Fresh Auto Tiling slots carry a desktop for inspection without claiming a saved layout")
    func snapshotDesktop() async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.currentSpaceIDForScreen = { _ in "B" }
        try await scene.settle()
        scene.service.redistributeWindows(forScreenID: scene.screenID)
        let state = scene.layout.state(forScreenID: scene.screenID)
        #expect(state.isActive)
        #expect(state.observedSpaceID == "B")
        #expect(state.spaceID == nil)
    }

    @Test("A second monitor switching desktops does not discard the first monitor's restore")
    func independentDisplay() async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.currentSpaceIDForScreen = { _ in "B" }
        scene.service.pauseUntilSpaceSettles(nanoseconds: 0)
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: "B")
        scene.app.handleDisplaySpaceChanged(displayID: "other-screen", to: "other-desktop")
        scene.service.pauseUntilSpaceSettles(nanoseconds: 0)
        try await scene.settle()
        #expect(scene.layout.state(forScreenID: scene.screenID).spaceID == "B")
        #expect(Set(scene.writes) == Set(scene.windows.map(\.windowID)))
    }

    @Test("Check the saved desktop again at execution even without a switch callback", arguments: [true, false])
    func changedOrUnconfirmedDesktop(missing: Bool) async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.currentSpaceIDForScreen = { _ in "B" }
        scene.service.pauseUntilSpaceSettles(nanoseconds: 0)
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: "B")
        scene.service.currentSpaceIDForScreen = { _ in missing ? nil : "A" }
        try await scene.settle()
        #expect(scene.writes.isEmpty)
        // A missing screen can return without a desktop change callback.
        // Only a confirmed mismatch should have discarded B's request.
        scene.service.currentSpaceIDForScreen = { _ in "B" }
        scene.service.runPendingRedistributions()
        scene.service.runPendingRedistributions()
        #expect(scene.writes.count == (missing ? 2 : 0))
    }

    @Test("Resync can confirm a switch before an old request runs")
    func switchDuringResync() async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.pauseUntilSpaceSettles(nanoseconds: 0)
        scene.service.redistributeNow(forScreenID: scene.screenID)
        scene.service.syncSpacesBeforeRedistribution = { false }
        try await scene.settle()
        #expect(scene.writes.isEmpty)
        scene.service.syncSpacesBeforeRedistribution = { [weak scene] in
            scene?.switchTo("A")
            return true
        }
        scene.service.runPendingRedistributions()
        #expect(scene.app.previousDisplaySpaceIDs[scene.displayID] == "A")
        #expect(scene.writes.isEmpty)
    }

    @Test("A delayed refresh after moving a window belongs to the original desktop", arguments: [true, false])
    func delayedMove(switchDesktop: Bool) async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        let task = scene.app.scheduleAutoTilingAfterMove(forScreenID: scene.screenID, delay: .zero)
        if switchDesktop { try scene.restoreA() }
        await task.value
        if switchDesktop {
            scene.expectAUnchanged()
        } else {
            #expect(scene.writes.count == 2)
        }
    }

    @Test("A desktop visited before its initial layout was saved still gets tiled on return")
    func firstVisitInterrupted() async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        let screen = try #require(scene.app.screenManager.screen(for: scene.screenID))
        scene.switchTo("C")
        scene.switchTo("B")
        scene.service.pauseUntilSpaceSettles(nanoseconds: 0)
        scene.app.restoreAutoTilingLayoutOnSpaceReturn(spaceID: "B", screenID: scene.screenID, screen: screen)
        try await scene.settle()
        #expect(scene.layout.state(forScreenID: scene.screenID).spaceID == "B")
        #expect(scene.writes.count == 2)
    }

    @Test("A live refresh runs after the animation without a saved layout request")
    func liveRefresh() async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.pauseUntilSpaceSettles(nanoseconds: 0)
        scene.service.redistributeNow(forScreenID: scene.screenID)
        try await scene.settle()
        #expect(scene.writes.count == 2)
    }

    @Test("A busy layout retries normally on the same desktop")
    func sameDesktopRetry() async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.layout.setMode(.applyingLayout)
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: "B")
        scene.layout.setMode(.idle)
        for _ in 0..<100 where scene.writes.isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(scene.layout.state(forScreenID: scene.screenID).spaceID == "B")
        #expect(scene.writes.count == 2)
    }

    @Test("A generic refresh cannot replace a queued saved desktop on the same display")
    func keepSavedDesktop() async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.pauseUntilSpaceSettles(nanoseconds: 0)
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: "B")
        scene.service.redistributeNow(forScreenID: scene.screenID)
        try await scene.settle()
        #expect(scene.layout.state(forScreenID: scene.screenID).spaceID == "B")
        #expect(scene.writes.count == 2)
    }

    @Test("A retry from an earlier visit is stale even when the screen returns to the same desktop")
    func previousVisit() async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.layout.setMode(.applyingLayout)
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: "B")
        scene.switchTo("A")
        scene.switchTo("B")
        scene.layout.setMode(.idle)
        try await Task.sleep(nanoseconds: 450_000_000)
        #expect(scene.writes.isEmpty)
    }

    @Test("Stopping one screen invalidates its busy retry while the service keeps running elsewhere")
    func stopAndRestart() async throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.service.startDynamic(forScreenID: "other-screen", skipInitialRedistribute: true)
        scene.layout.setMode(.applyingLayout)
        scene.service.redistributeWindows(forScreenID: scene.screenID, savedSpaceID: "B")
        scene.service.stop(forScreenID: scene.screenID)
        scene.service.startDynamic(forScreenID: scene.screenID, skipInitialRedistribute: true)
        scene.layout.setMode(.idle)
        try await Task.sleep(nanoseconds: 450_000_000)
        #expect(scene.writes.isEmpty)
    }
}
