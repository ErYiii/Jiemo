import CoreGraphics
import XCTest
@testable import Jiemo

final class ToolbarLayoutTests: XCTestCase {

    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let barSize = CGSize(width: 520, height: 88)

    func testPreferredBelowRightAligned() {
        let selection = CGRect(x: 300, y: 200, width: 400, height: 300)
        let layout = ToolbarLayout.position(
            selection: selection,
            screenBounds: screen,
            toolbarSize: barSize
        )

        XCTAssertEqual(layout.placement, .belowSelection)
        XCTAssertFalse(layout.secondaryBarAbove)
        // 右对齐：selection.maxX(700) - 520 = 180
        XCTAssertEqual(layout.origin.x, 180)
        XCTAssertEqual(layout.origin.y, 500 + ToolbarLayout.selectionGap)
    }

    func testFlipsAboveWhenBottomSpaceInsufficient() {
        let selection = CGRect(x: 600, y: 550, width: 400, height: 320)
        let layout = ToolbarLayout.position(
            selection: selection,
            screenBounds: screen,
            toolbarSize: barSize
        )

        XCTAssertEqual(layout.placement, .aboveSelection)
        XCTAssertTrue(layout.secondaryBarAbove)
        XCTAssertEqual(layout.origin.y, selection.minY - ToolbarLayout.selectionGap - barSize.height)
    }

    func testPlacesInsideWhenFullScreenSelection() {
        let selection = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let layout = ToolbarLayout.position(
            selection: selection,
            screenBounds: screen,
            toolbarSize: barSize
        )

        XCTAssertEqual(layout.placement, .insideBottom)
        XCTAssertTrue(layout.secondaryBarAbove)
        XCTAssertGreaterThanOrEqual(layout.origin.x, ToolbarLayout.screenMargin)
        XCTAssertLessThanOrEqual(layout.frame.maxX, screen.maxX - ToolbarLayout.screenMargin)
        XCTAssertLessThanOrEqual(layout.frame.maxY, screen.maxY - ToolbarLayout.screenMargin)
    }

    func testHorizontalClampingNearLeftEdge() {
        let selection = CGRect(x: 20, y: 100, width: 120, height: 120)
        let layout = ToolbarLayout.position(
            selection: selection,
            screenBounds: screen,
            toolbarSize: barSize
        )

        // 右对齐会导致 x < 0，应自动钳制至左侧安全边距
        XCTAssertEqual(layout.origin.x, ToolbarLayout.screenMargin)
    }
}
