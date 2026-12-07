import Testing
import CoreGraphics
@testable import Rapto

@Suite("Drag to Snap preview spring and geometry")
struct DragSnapPreviewTests {

    @Test("Spring converges cleanly to its target without stalling")
    func springConvergesToTarget() {
        var spring = DragSnapSpring(0)
        spring.target = 640

        for _ in 0..<60 {
            spring.step(1.0 / 120.0)
        }

        #expect(spring.isSettled)
        #expect(spring.value == 640)
        #expect(spring.velocity == 0)
    }

    @Test("Spring can redirect mid-flight and settle on the new target")
    func springRedirectsMidFlight() {
        var spring = DragSnapSpring(0)
        spring.target = 960

        for _ in 0..<8 {
            spring.step(1.0 / 120.0)
        }
        #expect(!spring.isSettled)
        #expect(spring.velocity > 0)

        spring.target = 120
        for _ in 0..<90 {
            spring.step(1.0 / 120.0)
        }

        #expect(spring.isSettled)
        #expect(spring.value == 120)
    }

    @Test("Opening preview uses dragged frame when nearby, blends when far, and snaps immediately for Reduce Motion")
    func initialLocalFrameBehavior() {
        let screen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let target = CGRect(x: 8, y: 8, width: 1268, height: 1400)

        let nearbyStart = CGRect(x: 200, y: 300, width: 800, height: 600)
        let nearResult = DragSnapPreviewGeometry.initialLocalFrame(
            targetLocalFrame: target,
            startLocalFrame: nearbyStart,
            screenBounds: screen,
            reduceMotion: false
        )
        #expect(nearResult == nearbyStart)

        let farStart = CGRect(x: 1900, y: 200, width: 500, height: 400)
        let farResult = DragSnapPreviewGeometry.initialLocalFrame(
            targetLocalFrame: target,
            startLocalFrame: farStart,
            screenBounds: screen,
            reduceMotion: false
        )
        #expect(farResult.minX < farStart.minX)
        #expect(farResult.minX > target.minX)

        let otherDisplayStart = CGRect(x: 3000, y: 100, width: 600, height: 400)
        let offscreenResult = DragSnapPreviewGeometry.initialLocalFrame(
            targetLocalFrame: target,
            startLocalFrame: otherDisplayStart,
            screenBounds: screen,
            reduceMotion: false
        )
        #expect(offscreenResult.width < target.width)
        #expect(offscreenResult.midX == target.midX)

        let reduced = DragSnapPreviewGeometry.initialLocalFrame(
            targetLocalFrame: target,
            startLocalFrame: nearbyStart,
            screenBounds: screen,
            reduceMotion: true
        )
        #expect(reduced == target)
    }

    @Test("Hint display mode degrades gracefully from full pill to title-only to hidden")
    func hintDisplayModeDegradation() {
        #expect(
            DragSnapPreviewGeometry.hintDisplayMode(for: CGSize(width: 400, height: 300), hasDetail: true)
                == .titleAndDetail
        )
        #expect(
            DragSnapPreviewGeometry.hintDisplayMode(for: CGSize(width: 200, height: 90), hasDetail: true)
                == .titleOnly
        )
        #expect(
            DragSnapPreviewGeometry.hintDisplayMode(for: CGSize(width: 400, height: 300), hasDetail: false)
                == .titleOnly
        )
        #expect(
            DragSnapPreviewGeometry.hintDisplayMode(for: CGSize(width: 120, height: 60), hasDetail: true)
                == .hidden
        )
    }

    @Test("Corner radius clamps safely on narrow or tiny preview frames")
    func cornerRadiusClampsSafely() {
        #expect(DragSnapPreviewGeometry.clampedCornerRadius(for: CGSize(width: 800, height: 600)) == 18)
        #expect(DragSnapPreviewGeometry.clampedCornerRadius(for: CGSize(width: 40, height: 300)) == 10)
        #expect(DragSnapPreviewGeometry.clampedCornerRadius(for: .zero) == 0)
    }
}
