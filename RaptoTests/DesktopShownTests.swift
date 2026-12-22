import CoreGraphics
import Testing
@testable import Rapto

@Suite("Showing the desktop")
struct DesktopShownTests {
    private let height: CGFloat = 1620
    private let expected = CGRect(x: 1920, y: 795, width: 1, height: 1)

    @Test("A window pushed to the screen edge counts as shifted, one in place does not")
    func shifted() {
        let inPlace = CGRect(x: 1920, y: height - expected.maxY, width: 1, height: 1)
        #expect(!MissionControlWatcher.isShifted(inPlace, from: expected, primaryHeight: height))
        #expect(!MissionControlWatcher.isShifted(inPlace.offsetBy(dx: 0.5, dy: -0.5), from: expected, primaryHeight: height))
        #expect(MissionControlWatcher.isShifted(CGRect(x: 3828, y: 552, width: 1, height: 1), from: expected, primaryHeight: height))
        #expect(MissionControlWatcher.isShifted(CGRect(x: 1920, y: 1608, width: 1, height: 1), from: expected, primaryHeight: height))
    }

    @Test("A display above or left of the primary one does not look like a shift")
    func otherOrigins() {
        let panel = CGRect(x: -900, y: 2000, width: 1, height: 1)
        let actual = CGRect(x: -900, y: height - panel.maxY, width: 1, height: 1)
        #expect(!MissionControlWatcher.isShifted(actual, from: panel, primaryHeight: height))
    }
}
