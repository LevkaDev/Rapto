import Testing
import Foundation
import CoreGraphics
@testable import Rapto

@Suite("Floating Group Indicator")
struct GroupIndicatorTests {

    @Test("Refined indicator sizes produce compact capsules and transpose cleanly for vertical mode")
    func badgeSizesAndTransposition() {
        #expect(GroupIndicatorSize.small.capsuleThickness == 32)
        #expect(GroupIndicatorSize.medium.capsuleThickness == 42)
        #expect(GroupIndicatorSize.large.capsuleThickness == 54)

        for size in GroupIndicatorSize.allCases {
            let horizontal = GroupIndicatorGeometry.badgeSize(windowCount: 3, size: size, orientation: .horizontal)
            let vertical = GroupIndicatorGeometry.badgeSize(windowCount: 3, size: size, orientation: .vertical)

            #expect(horizontal.height == size.capsuleThickness)
            #expect(vertical.width == size.capsuleThickness)
            #expect(horizontal.width == vertical.height)
            #expect(horizontal.height == vertical.width)

            let horizontalFour = GroupIndicatorGeometry.badgeSize(windowCount: 4, size: size, orientation: .horizontal)
            #expect(horizontalFour.width - horizontal.width == size.cellSize + size.iconSpacing)
        }

        let clamped = GroupIndicatorGeometry.badgeSize(windowCount: 0, size: .medium, orientation: .horizontal)
        let single = GroupIndicatorGeometry.badgeSize(windowCount: 1, size: .medium, orientation: .horizontal)
        #expect(clamped == single)
    }

    @Test("Horizontal indicators sit in top corners and vertical indicators center along side edges")
    func framePlacementHorizontalAndVertical() {
        let slot = CGRect(x: 100, y: 40, width: 800, height: 900)
        let screenHeight: CGFloat = 1080
        let margin = GroupIndicatorGeometry.slotMargin

        let hLeft = GroupIndicatorGeometry.frame(
            forSlotCG: slot,
            primaryScreenHeight: screenHeight,
            windowCount: 3,
            size: .medium,
            position: .left,
            orientation: .horizontal
        )
        let hRight = GroupIndicatorGeometry.frame(
            forSlotCG: slot,
            primaryScreenHeight: screenHeight,
            windowCount: 3,
            size: .medium,
            position: .right,
            orientation: .horizontal
        )

        #expect(hLeft.minX == slot.minX + margin)
        #expect(hRight.maxX == slot.maxX - margin)
        #expect(hLeft.minY == hRight.minY)
        #expect(hLeft.maxY == screenHeight - (slot.minY + margin))

        let vLeft = GroupIndicatorGeometry.frame(
            forSlotCG: slot,
            primaryScreenHeight: screenHeight,
            windowCount: 3,
            size: .medium,
            position: .left,
            orientation: .vertical
        )
        let vRight = GroupIndicatorGeometry.frame(
            forSlotCG: slot,
            primaryScreenHeight: screenHeight,
            windowCount: 3,
            size: .medium,
            position: .right,
            orientation: .vertical
        )

        #expect(vLeft.minX == slot.minX + margin)
        #expect(vRight.maxX == slot.maxX - margin)
        #expect(vLeft.minY == vRight.minY)
        let expectedMidYAppKit = screenHeight - slot.midY
        #expect(abs(vLeft.midY - expectedMidYAppKit) <= 1.0)
    }

    @Test("Vertical indicator clamps inside short slots instead of overflowing above the top edge")
    func verticalClampingOnShortSlot() {
        let shortSlot = CGRect(x: 0, y: 100, width: 600, height: 120)
        let screenHeight: CGFloat = 1080
        let margin = GroupIndicatorGeometry.slotMargin

        let frame = GroupIndicatorGeometry.frame(
            forSlotCG: shortSlot,
            primaryScreenHeight: screenHeight,
            windowCount: 6,
            size: .large,
            position: .right,
            orientation: .vertical
        )

        // Top edge in AppKit coordinates must not rise above slot.minY + margin in CG coordinates
        #expect(frame.maxY == screenHeight - (shortSlot.minY + margin))
        #expect(frame.maxX == shortSlot.maxX - margin)
    }

    @Test("Settings backup and search include group indicator orientation")
    func backupAndSearchIncludeOrientation() {
        #expect(SettingsBackup.settingKeys.contains("groupIndicatorOrientation"))
        #expect(GroupIndicatorOrientation.horizontal.rawValue == "Horizontal")
        #expect(GroupIndicatorOrientation.vertical.rawValue == "Vertical")

        let verticalResults = SettingsSearch.filter(query: "vertical")
        #expect(verticalResults.contains { $0.id == "behavior.windowGrouping" && $0.tab == .behavior })

        let orientationResults = SettingsSearch.filter(query: "orientation")
        #expect(orientationResults.contains { $0.id == "behavior.windowGrouping" && $0.tab == .behavior })
    }
}
