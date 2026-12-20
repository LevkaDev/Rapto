import AppKit
import Testing
@testable import Rapto

@MainActor
@Suite("Auto Tiling groups after a Dock restore")
struct AutoTilingDockOrderTests {
    private final class Windows: WindowManager {
        var visible: [WindowInfo] = []
        var minimized: Set<CGWindowID> = []
        override func enumerateWindows(includeIgnored: Bool = false) -> [WindowInfo] { visible }
        override func windowExists(_ id: CGWindowID) -> Bool {
            // A single-window CG lookup can miss a minimized window that is still in .optionAll.
            visible.contains { $0.windowID == id }
        }
    }

    private final class Accessibility: AccessibilityService {
        let windows: Windows
        init(_ windows: Windows) {
            self.windows = windows
            super.init(configureSystemTimeout: false, allowsWindowControl: false)
        }
        override func isWindowMinimized(_ window: WindowInfo) -> Bool {
            windows.minimized.contains(window.windowID)
        }
    }

    @MainActor
    private final class Scene {
        let windows = Windows()
        let screenID: String
        let layout: WindowLayoutManager
        let service: AutoTilingService
        let all: [WindowInfo]
        var ids: [[CGWindowID]] {
            layout.state(forScreenID: screenID).slots.map { $0.windows.map(\.windowID) }
        }

        init(_ groups: [[CGWindowID]] = [[1, 2, 3], [4]], sameApp: Bool = true) throws {
            let screens = ScreenManager(startMonitoring: false)
            let screen = try #require(screens.allScreens().first)
            screenID = screens.identifier(for: screen)
            layout = WindowLayoutManager(screenManager: screens, useAppPreferences: false)
            service = AutoTilingService(accessibilityService: Accessibility(windows), screenManager: screens,
                                        windowManager: windows, layoutManager: layout, observeSystemEvents: false)
            let template = PredefinedTemplates.halvesVertical
            let slots = template.zones.enumerated().map { index, zone in
                let area = screens.calculateAbsoluteFrame(relativeFrame: zone.relativeFrame, in: screen.visibleFrame)
                let frame = screens.convertToCGCoordinates(frame: area, for: screen)
                let members = groups[index].map { id in
                    let pid: pid_t = sameApp ? 940001 : 940000 + pid_t(id)
                    return WindowInfo(windowID: id, ownerPID: pid, title: "Test", ownerName: "Editor",
                                      bundleIdentifier: "test.editor.\(pid)", frame: frame)
                }
                return Slot(id: zone.id, index: index, frame: frame, windows: members)
            }
            all = slots.flatMap(\.windows)
            windows.visible = all
            layout.existingWindowIDs = { [windows] in Set(windows.visible.map(\.windowID)).union(windows.minimized) }
            service.windowMoveInProgress = { false }
            service.allTemplates = [template]
            service.preferences.templateFor2Windows = template.id
            service.preferences.maxWindows = 2
            service.isWindowEligibleOverride = { _ in true }
            service.batchSetFramesHandler = { Dictionary(uniqueKeysWithValues: $0.map { ($0.window.windowID, true) }) }
            service.startDynamic(forScreenID: screenID, skipInitialRedistribute: true)
            layout.setLayoutWithSlots(template: template, slots: slots, forScreenID: screenID, spaceID: "desktop")
            layout.setMode(.idle)
        }

        func refresh(minimized: Set<CGWindowID>, closed: Set<CGWindowID> = []) {
            windows.minimized = minimized
            windows.visible = all.reversed().filter { !minimized.contains($0.windowID) && !closed.contains($0.windowID) }
            service.redistributeNow(forScreenID: screenID)
            layout.setMode(.idle)
        }

        func cycle(_ direction: CycleDirection, from id: CGWindowID) -> CGWindowID? {
            layout.cycleWindowsSkippingMinimized(in: 0, direction: direction,
                visibleWindowIDs: Set(windows.visible.map(\.windowID)), forScreenID: screenID, currentWindowID: id)?.windowID
        }
    }

    @Test("Raising the limit fills the new slot without promoting a grouped window to the large slot",
          arguments: [true, false])
    func expandGroup(sameApp: Bool) throws {
        let scene = try Scene([[1], [2, 3, 4]], sameApp: sameApp)
        defer { scene.service.stop() }
        scene.service.allTemplates.append(PredefinedTemplates.onePlusTwoLeft)
        scene.service.preferences.templateFor3Windows = PredefinedTemplates.onePlusTwoLeft.id
        scene.service.preferences.maxWindows = 3
        scene.refresh(minimized: [])
        #expect(scene.ids.first == [1])
        #expect(scene.ids.contains([2, 3]))
        #expect(scene.ids.contains([4]))
        let expanded = scene.ids
        scene.refresh(minimized: [])
        #expect(scene.ids == expanded)
    }

    @Test("A removal during expansion fills multiple new slots without bringing back the closed window")
    func expandOnRemoval() throws {
        let scene = try Scene([[1], [2, 3, 4, 5, 6]])
        defer { scene.service.stop() }
        scene.service.allTemplates.append(PredefinedTemplates.quarters)
        scene.service.preferences.templateFor4Windows = PredefinedTemplates.quarters.id
        scene.service.preferences.maxWindows = 4
        scene.windows.visible.removeAll { $0.windowID == 6 }
        scene.service.syncLayoutAfterWindowRemovalForScreen(screenID: scene.screenID, visibleWindowIDs: [1, 2, 3, 4, 5])
        #expect(scene.ids.count == 4)
        #expect(scene.ids.contains([2, 3]))
        #expect(scene.ids.flatMap { $0 }.sorted() == [1, 2, 3, 4, 5])
        #expect(scene.ids.allSatisfy { !$0.isEmpty })
    }

    @Test("A returning window fills the new slot before another group splits")
    func expandOnRestore() throws {
        let scene = try Scene([[1], [2, 3, 4]])
        defer { scene.service.stop() }
        scene.refresh(minimized: [3])
        scene.service.allTemplates.append(PredefinedTemplates.onePlusTwoLeft)
        scene.service.preferences.templateFor3Windows = PredefinedTemplates.onePlusTwoLeft.id
        scene.service.preferences.maxWindows = 3
        scene.refresh(minimized: [])
        #expect(scene.ids.contains([2, 4]))
        #expect(scene.ids.contains([3]))
        #expect(scene.ids.contains([1]))
    }

    @Test("An unchanged layout keeps a deliberately empty slot next to a group")
    func keepGroup() throws {
        let scene = try Scene([[1, 2, 3], []])
        defer { scene.service.stop() }
        scene.refresh(minimized: [])
        #expect(scene.ids == [[1, 2, 3], []])
    }

    @Test("Restoring B preserves A → B → C in both directions", arguments: [true, false], [true, false])
    func middleMember(sameApp: Bool, removalOnly: Bool) throws {
        let scene = try Scene(sameApp: sameApp)
        defer { scene.service.stop() }
        if removalOnly {
            scene.windows.visible.removeAll { $0.windowID == 2 }
            scene.windows.minimized = [2]
            scene.service.syncLayoutAfterWindowRemovalForScreen(screenID: scene.screenID, visibleWindowIDs: [1, 3, 4])
        } else {
            scene.refresh(minimized: [2])
        }
        #expect(scene.ids == [[1, 3], [4]])
        scene.refresh(minimized: [])
        #expect(scene.ids == [[1, 2, 3], [4]])
        #expect(scene.cycle(.forward, from: 1) == 2)
        #expect(scene.cycle(.backward, from: 2) == 1)
        #expect(scene.cycle(.backward, from: 1) == 3)
    }

    @Test("A group can rotate while two windows are minimized", arguments: [true, false])
    func multipleReturns(reverse: Bool) throws {
        let scene = try Scene([[1, 2, 3, 5], [4]])
        defer { scene.service.stop() }
        scene.refresh(minimized: [2])
        scene.refresh(minimized: [2, 3])
        #expect(scene.cycle(.forward, from: 1) == 5)
        scene.refresh(minimized: reverse ? [2] : [3])
        scene.refresh(minimized: [])
        #expect(scene.ids == [[5, 1, 2, 3], [4]])
    }

    @Test("Restoring a member of the second group does not send it to the first group of the same app")
    func secondGroup() throws {
        let scene = try Scene([[4], [1, 2, 3]])
        defer { scene.service.stop() }
        scene.refresh(minimized: [2])
        scene.refresh(minimized: [])
        #expect(scene.ids == [[4], [1, 2, 3]])
    }

    @Test("A closed window is never reinserted")
    func closedMember() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.refresh(minimized: [2])
        scene.refresh(minimized: [], closed: [2])
        #expect(scene.ids == [[1, 3], [4]])
        #expect(scene.cycle(.forward, from: 1) == 3)
    }

    @Test("An empty slot takes priority when the other window closes during a restore")
    func freeSlot() throws {
        let scene = try Scene([[1, 2], [4]])
        defer { scene.service.stop() }
        scene.refresh(minimized: [2])
        scene.refresh(minimized: [], closed: [4])
        #expect(scene.ids == [[1], [2]])
    }

    @Test("A window that left the desktop, display or group follows normal placement",
          arguments: ["desktop", "display", "float", "explicit"])
    func invalidation(_ action: String) throws {
        let scene = try Scene([[4], [1, 2, 3]])
        defer { scene.service.stop() }
        scene.refresh(minimized: [2])
        switch action {
        case "desktop": scene.service.invalidateDesktopWork(forScreenID: scene.screenID)
        case "display": scene.service.takeFromOtherScreens([2], into: "other")
        case "float": scene.service.forgetWindow(2)
        default: scene.service.markWindowKnown(2, onScreenID: scene.screenID)
        }
        scene.refresh(minimized: [])
        #expect(scene.ids == [[4, 2], [1, 3]])
    }

    @Test("A different process reusing a window ID cannot claim the minimized member's place")
    func reusedID() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.refresh(minimized: [2])
        let original = try #require(scene.all.first { $0.windowID == 2 })
        scene.windows.minimized = []
        scene.windows.visible.append(WindowInfo(windowID: 2, ownerPID: 940002, title: original.title,
            ownerName: original.ownerName, bundleIdentifier: original.bundleIdentifier, frame: original.frame))
        scene.service.redistributeNow(forScreenID: scene.screenID)
        #expect(scene.ids == [[1, 3, 2], [4]])
    }

    @Test("Cycling before Auto Tiling notices a minimize keeps the hidden member between its neighbors")
    func earlyCycle() throws {
        let scene = try Scene()
        defer { scene.service.stop() }
        scene.windows.visible.removeAll { $0.windowID == 2 }
        #expect(scene.cycle(.forward, from: 1) == 3)
        #expect(scene.ids == [[3, 1, 2], [4]])
        #expect(scene.cycle(.forward, from: 3) == 1)
        #expect(scene.ids == [[1, 2, 3], [4]])
    }
}
