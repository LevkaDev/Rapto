import AppKit
import Testing
@testable import Rapto

@MainActor
struct ManualGapPlacementTests {
    private let start = CGRect(x: 1922, y: 34, width: 1914, height: 1582)
    private let widerGap = CGRect(x: 1926, y: 34, width: 1910, height: 1582)
    private let inset = CGRect(x: 1926, y: 50, width: 1894, height: 1550)

    private func request(_ frame: CGRect) -> AccessibilityService.BatchFrameTarget {
        let window = WindowInfo(windowID: 22, ownerPID: 91_001, title: "", ownerName: "Test",
                                bundleIdentifier: "com.example.test", frame: start)
        return .init(window: window, axWindow: nil, frame: frame, isGapChange: true)
    }

    @Test
    func smallGapChangesReachTheRightEdgeEvenWhenAppKitIgnoresTheFirstShrink() {
        let service = AccessibilityService(configureSystemTimeout: false, allowsWindowControl: false)
        var frame = start
        for target in [widerGap, inset, start] {
            let initial = frame
            let item = request(target)
            func write(retry: Bool) {
                WindowFrameWriter.apply(from: frame, to: target, retryingGapChange: retry, position: { frame.origin = $0 }, size: { size in
                    // At the display seam, AppKit acknowledged small shrinks without changing the width.
                    if size.width >= frame.width || frame.minX + size.width <= 3840 - 24 {
                        frame.size.width = size.width
                    }
                    frame.size.height = size.height
                })
            }
            write(retry: false)
            if target != start {
                #expect(!service.batchFrameMatches(frame, target: item, initial: initial))
                write(retry: true)
            }
            #expect(service.batchFrameMatches(frame, target: item, initial: initial))
            #expect(frame == target)
            #expect(service.expectedFrame(inset, windowID: 22) == inset)
        }
    }

    @Test
    func unchangedWidthIsNotAMinimumEvenIfTheHeightChanged() {
        let service = AccessibilityService(configureSystemTimeout: false, allowsWindowControl: false)
        var actual = inset
        actual.size.width = start.width
        let placed = service.batchFrameMatches(actual, target: request(inset), initial: start, previous: actual)
        #expect(!placed)
        #expect(service.expectedFrame(inset, windowID: 22) == inset)
    }

    @Test
    func confirmedMinimumOnOneAxisDoesNotKeepAStaleLimitOnTheOther() {
        let service = AccessibilityService(configureSystemTimeout: false, allowsWindowControl: false)
        var clamped = inset
        clamped.size.width = 1900
        #expect(!service.batchFrameMatches(clamped, target: request(inset), initial: start))
        #expect(service.batchFrameMatches(clamped, target: request(inset), initial: start, previous: clamped))
        #expect(service.expectedFrame(inset, windowID: 22) == clamped)
        #expect(!service.batchFrameMatches(clamped, target: request(inset), initial: clamped, preflight: true))

        var heightLimit = inset
        heightLimit.size.height += 10
        #expect(service.batchFrameMatches(heightLimit, target: request(inset), initial: start, previous: heightLimit))
        #expect(service.expectedFrame(inset, windowID: 22) == heightLimit)
        #expect(service.batchFrameMatches(inset, target: request(inset), initial: heightLimit))
        #expect(service.expectedFrame(inset, windowID: 22) == inset)
    }

    @Test
    func onlyStablePartialShrinksAtTheRequestedOriginCanEstablishAMinimum() {
        let service = AccessibilityService(configureSystemTimeout: false, allowsWindowControl: false)
        var partial = inset
        partial.size.width += 6
        let misplaced = partial.offsetBy(dx: 4, dy: 0)
        let item = request(inset)
        #expect(!service.batchFrameMatches(partial, target: item, initial: nil, previous: partial))
        #expect(!service.batchFrameMatches(partial, target: item, initial: start, previous: widerGap))
        #expect(!service.batchFrameMatches(misplaced, target: item, initial: start, previous: misplaced))
        #expect(service.expectedFrame(inset, windowID: 22) == inset)
    }

    @Test
    func retryOnlyShrinksTheOversizedAxisBeforeGrowingToTheTarget() {
        let actual = CGRect(x: 0, y: 0, width: 900, height: 900)
        let target = CGRect(x: 0, y: 0, width: 900, height: 896)
        var sizes: [CGSize] = []
        WindowFrameWriter.apply(from: actual, to: target, retryingGapChange: true,
                                position: { _ in Issue.record("Unexpected move") }, size: { sizes.append($0) })
        #expect(sizes.count == 2)
        #expect(sizes.first?.width == target.width)
        #expect((sizes.first?.height ?? 900) < target.height)
        #expect(sizes.last == target.size)
    }

    @Test
    func fractionalZonesUseTheRoundedOuterEdges() {
        let item = request(CGRect(x: 1146.6, y: 30, width: 1146.6, height: 900))
        let expected = CGRect(x: 1147, y: 30, width: 1146, height: 900)
        #expect(item.placementFrame == expected)
        let service = AccessibilityService(configureSystemTimeout: false, allowsWindowControl: false)
        #expect(service.batchFrameMatches(expected, target: item, initial: start))
        #expect(!service.batchFrameMatches(expected.offsetBy(dx: 1, dy: 0), target: item, initial: start))
    }

    private final class Capture: AccessibilityService {
        var batches: [[BatchFrameTarget]] = []

        override func batchSetWindowFrames(
            _ targets: [BatchFrameTarget], onWillMove: (() -> Void)? = nil
        ) -> [CGWindowID: Bool] {
            batches.append(targets)
            return [:]
        }
    }

    @Test
    func onlyManualGapChangesRequestPreciseEdgesForAllGroupMembers() {
        let ax = Capture(configureSystemTimeout: false, allowsWindowControl: false)
        let screens = ScreenManager(startMonitoring: false)
        let screenID = screens.identifier(for: screens.activeScreen())
        let layout = WindowLayoutManager(screenManager: screens, useAppPreferences: false)
        let template = PredefinedTemplates.halvesVertical
        let group = [request(start).window, WindowInfo(windowID: 23, ownerPID: 91_001, title: "", ownerName: "Test",
                                                      bundleIdentifier: "com.example.test", frame: start)]
        layout.setLayoutWithSlots(template: template, slots: [
            Slot(id: template.zones[0].id, index: 0, frame: .zero),
            Slot(id: template.zones[1].id, index: 1, frame: start, windows: group)
        ], forScreenID: screenID, spaceID: "test")
        let snap = SnapBackService(accessibilityService: ax, screenManager: screens, windowManager: WindowManager(),
                                   layoutManager: layout, observeMouseEvents: false)
        snap.enumerateWindowsProvider = { group }
        screens.windowGap = 12
        screens.screenEdgeGap = 20
        snap.reapplyLayout(forScreenIDs: [screenID])
        snap.moveWindowsToSlots(forScreenID: screenID)
        #expect(ax.batches.map { $0.map(\.isGapChange) } == [[true, true], [false, false]])
        #expect(ax.batches.first?.map { $0.window.windowID } == [22, 23])
    }
}
