import CoreGraphics
import Foundation
import Testing
@testable import Rapto

@MainActor
@Suite("Group order on desktop return")
struct DesktopGroupOrderTests {
    private let template = PredefinedTemplates.halvesVertical
    private let space = "desktop-a"
    private let screens = ScreenManager(startMonitoring: false)
    private var screenID: String { screens.identifier(for: screens.activeScreen()) }

    private func frame(_ index: Int) -> CGRect {
        let visible = screens.visibleCGFrame(for: screens.activeScreen())
        let halves = visible.divided(atDistance: visible.width / 2, from: .minXEdge)
        return index == 0 ? halves.slice : halves.remainder
    }

    private func window(_ id: CGWindowID, app: Int32? = nil, slot: Int = 0, bundled: Bool = true) -> WindowInfo {
        let app = app ?? Int32(id)
        return WindowInfo(
            windowID: id, ownerPID: 90000 + app, title: "Test", ownerName: "App \(app)",
            bundleIdentifier: bundled ? "test.app.\(app)" : nil, frame: frame(slot)
        )
    }

    private func save(_ groups: [[WindowInfo]], using manager: WindowLayoutManager) throws -> SavedLayoutInfo {
        let store = TestDefaults(prefix: "rapto.group-order")
        defer { store.remove() }
        manager.storageDefaults = store.defaults
        let slots = template.zones.enumerated().map { index, zone in
            Slot(id: zone.id, index: index, frame: frame(index), windows: groups[index])
        }
        manager.setLayoutWithSlots(template: template, slots: slots, forScreenID: screenID, spaceID: space)
        manager.saveLayoutInfo(forSpaceID: space, screenID: screenID)
        manager.clearLayout(forScreenID: screenID)
        manager.setMode(.idle)
        return try #require(manager.loadSavedLayoutInfo(forSpaceID: space, screenID: screenID))
    }

    private func ids(_ manager: WindowLayoutManager) -> [[CGWindowID]] {
        manager.state(forScreenID: screenID).slots.map { $0.windows.map(\.windowID) }
    }

    @Test("The next and previous windows survive a changed stacking order", arguments: [false, true])
    func cycleAfterReturn(sameApp: Bool) throws {
        let manager = WindowLayoutManager(screenManager: screens)
        let group = (1...4).map { window(CGWindowID($0), app: sameApp ? 1 : nil) }
        let saved = try save([group, []], using: manager)
        let live = [group[2], group[0], group[3], group[1]]
        try #require(manager.restoreLayout(
            from: saved, template: template, currentWindows: live, forScreenID: screenID, spaceID: space
        ))
        #expect(ids(manager) == [[1, 2, 3, 4], []])
        let next = manager.cycleWindowsSkippingMinimized(
            in: 0, direction: .forward, visibleWindowIDs: [1, 2, 3, 4], forScreenID: screenID
        )
        #expect(next?.windowID == 2)
        let previous = manager.cycleWindowsSkippingMinimized(
            in: 0, direction: .backward, visibleWindowIDs: [1, 2, 3, 4], forScreenID: screenID
        )
        #expect(previous?.windowID == 1)
    }

    @Test("Surviving members come before a new window of the missing primary's app")
    func survivingMembers() throws {
        let manager = WindowLayoutManager(screenManager: screens)
        let second = window(2, bundled: false)
        let saved = try save([[window(1), second, window(3)], []], using: manager)
        try #require(manager.restoreLayout(
            from: saved, template: template, currentWindows: [window(4, app: 1), window(3), second],
            forScreenID: screenID, spaceID: space
        ))
        #expect(ids(manager) == [[2, 3, 4], []])
    }

    @Test("A resolution change cannot swap same-app windows between two groups")
    func shiftedGroups() throws {
        let manager = WindowLayoutManager(screenManager: screens)
        let left = [window(1, app: 7), window(2, app: 7)]
        let right = [window(3, app: 7, slot: 1), window(4, app: 7, slot: 1)]
        let saved = try save([left, right], using: manager)
        let live = (left + right).reversed().map { $0.with(frame: frame(0)) }
        try #require(manager.restoreLayout(
            from: saved, template: template, currentWindows: live, forScreenID: screenID, spaceID: space,
            allowIdentityFallbackWithoutOverlap: true
        ))
        #expect(ids(manager) == [[1, 2], [3, 4]])
        #expect(manager.state(forScreenID: screenID).slots[1].primaryWindow?.frame == frame(0))
    }

    @Test("Older saved layouts retain the order of unambiguous apps")
    func legacyLayout() throws {
        let manager = WindowLayoutManager(screenManager: screens)
        let group = [window(1), window(2), window(3)]
        let legacy = SavedLayoutInfo(templateID: template.id, slots: [
            .init(slotID: template.zones[0].id, index: 0, ownerName: group[0].ownerName,
                  bundleIdentifier: group[0].bundleIdentifier, frame: frame(0),
                  groupBundleIDs: group.compactMap(\.bundleIdentifier), groupPIDs: [81, 82, 83])
        ])
        let decoded = try JSONDecoder().decode(SavedLayoutInfo.self, from: JSONEncoder().encode(legacy))
        try #require(manager.restoreLayout(
            from: decoded, template: template, currentWindows: group.reversed(), forScreenID: screenID
        ))
        #expect(ids(manager) == [[1, 2, 3], []])
    }

    @Test("A moved window or a recycled number cannot claim the old slot")
    func rejectStaleMatches() throws {
        let manager = WindowLayoutManager(screenManager: screens)
        let saved = try save([[window(1), window(2), window(3), window(4)], []], using: manager)
        let live = [window(1, app: 99), window(2, slot: 1), window(4), window(3)]
        try #require(manager.restoreLayout(
            from: saved, template: template, currentWindows: live, forScreenID: screenID, spaceID: space
        ))
        #expect(ids(manager) == [[3, 4], [2]])
    }

    @Test("After a Mac restart even identical window numbers and PIDs no longer identify windows")
    func previousBoot() throws {
        let manager = WindowLayoutManager(screenManager: screens)
        let group = [window(1, app: 7), window(2, app: 7)]
        var saved = try save([group, []], using: manager)
        saved.bootTime = -1
        try #require(manager.restoreLayout(
            from: saved, template: template, currentWindows: group.reversed(), forScreenID: screenID
        ))
        #expect(ids(manager) == [[2, 1], []])
    }

    @Test("App names cannot identify a window shared by two slots or an incomplete group")
    func ambiguousAppOrder() throws {
        let manager = WindowLayoutManager(screenManager: screens)
        let left = [window(1), window(2)]
        let right = window(3, app: 2, slot: 1)
        var saved = try save([left, [right]], using: manager)
        saved.bootTime = -1
        let live = [window(1), right, window(4)]
        try #require(manager.restoreLayout(
            from: saved, template: template, currentWindows: live, forScreenID: screenID,
            allowIdentityFallbackWithoutOverlap: true
        ))
        #expect(ids(manager) == [[1], [3]])

        let incomplete = [window(1, bundled: false), window(2), window(3)]
        var other = try save([incomplete, []], using: manager)
        other.bootTime = nil
        try #require(manager.restoreLayout(
            from: other, template: template, currentWindows: incomplete, forScreenID: screenID
        ))
        #expect(ids(manager) == [[1, 2, 3], []])
    }

    @Test("Drag to Snap keeps its cycle when visiting another desktop or mode")
    func snapOrderAfterReturn() throws {
        let snap = DragSnapService(
            accessibilityService: AccessibilityService(), screenManager: screens,
            windowManager: WindowManager(), observeMouseEvents: false
        )
        snap.start(forScreenID: screenID)
        defer { snap.stop() }
        for id: CGWindowID in [1, 2, 3] {
            snap.seedSnappedWindowForTesting(window: window(id), relativeFrame: .zero, zoneFrame: frame(0), screenID: screenID)
        }
        let frames: [CGWindowID: CGRect] = [1: frame(0), 2: frame(0), 3: frame(0)]
        snap.spaceIDForScreen = { _ in "a" }
        let first = try #require(snap.snapGroups(windowFrames: frames).first)
        #expect(snap.nextWindowInSnapGroup(
            groupKey: first.key, memberIDsInZOrder: [1, 2, 3], currentWindowID: 1, direction: .forward
        ) == 2)
        #expect(snap.snapGroupOrder(groupKey: first.key, memberIDsInZOrder: [1, 3]) == [1, 3])
        #expect(snap.snapGroupOrder(groupKey: first.key, memberIDsInZOrder: [3, 1, 2]) == [1, 2, 3])
        snap.spaceIDForScreen = { _ in "b" }
        let other = try #require(snap.snapGroups(windowFrames: frames).first)
        #expect(first.key != other.key)
        snap.pruneSnapGroupCycleOrders(activeKeys: [other.key])
        snap.spaceIDForScreen = { _ in "a" }
        let returned = try #require(snap.snapGroups(windowFrames: frames).first)
        #expect(snap.nextWindowInSnapGroup(
            groupKey: returned.key, memberIDsInZOrder: [2, 1, 3], currentWindowID: 2, direction: .forward
        ) == 3)
        snap.stop(forScreenID: screenID)
        snap.start(forScreenID: screenID)
        #expect(snap.nextWindowInSnapGroup(
            groupKey: returned.key, memberIDsInZOrder: [3, 2, 1], currentWindowID: 3, direction: .forward
        ) == 1)
    }

    @Test("Icon order is independent of the front window, brief gaps and other desktops")
    func indicatorOrder() {
        var icons = GroupIconOrder()
        let group = [window(1), window(2), window(3)]
        let shuffled = [window(3), window(1), window(2)]
        let displayed = icons.update(key: "a", assigned: group, visible: shuffled)
        #expect(displayed == group)
        #expect(displayed.first?.id == shuffled[1].id)
        #expect(icons.update(key: "b", assigned: shuffled, visible: group) == shuffled)
        let rotated = [window(2), window(3), window(1)]
        #expect(icons.update(key: "a", assigned: rotated, visible: [window(3), window(1)]) == [window(1), window(3)])
        #expect(icons.update(key: "a", assigned: rotated, visible: rotated) == group)
        let changed = [window(4), window(3), window(1)]
        #expect(icons.update(key: "a", assigned: changed, visible: changed) == [window(1), window(3), window(4)])
    }

    @Test("Auto Tiling keeps both groups, promoting a spare window only when a slot is empty",
          arguments: [false, true])
    func autoTilingReturn(lostRightGroup: Bool) throws {
        let manager = WindowLayoutManager(screenManager: screens)
        let left = [window(1), window(2), window(3)]
        let right = [window(4, slot: 1), window(5, slot: 1)]
        let saved = try save([left, right], using: manager)
        let store = TestDefaults(prefix: "rapto.auto-group-order")
        defer { store.remove() }
        manager.storageDefaults = store.defaults
        store.defaults.set(try JSONEncoder().encode(saved), forKey: WindowLayoutManager.storageKey(forSpaceID: space, screenID: screenID))
        let service = AutoTilingService(
            accessibilityService: AccessibilityService(), screenManager: screens, windowManager: WindowManager(),
            layoutManager: manager, observeSystemEvents: false
        )
        defer { service.stop() }
        service.allTemplates = [template]
        service.preferences.templateFor2Windows = template.id
        service.preferences.maxWindows = 2
        service.enumerateWindowsProvider = { Array((lostRightGroup ? left : left + right).reversed()) }
        service.isWindowEligibleOverride = { _ in true }
        service.batchSetFramesHandler = { Dictionary(uniqueKeysWithValues: $0.map { ($0.window.windowID, true) }) }
        service.startDynamic(forScreenID: screenID, savedSpaceID: space)
        #expect(ids(manager) == (lostRightGroup ? [[1, 2], [3]] : [[1, 2, 3], [4, 5]]))
    }
}
