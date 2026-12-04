import CoreGraphics
import XCTest
@testable import Jiemo

final class ScrollCaptureLayoutTests: XCTestCase {

    private let screen = CGSize(width: 1512, height: 982)

    func testPreviewColumnPrefersRightSide() {
        let selection = CGRect(x: 200, y: 120, width: 700, height: 600)
        let column = ScrollCaptureLayout.previewColumn(selection: selection, screenSize: screen)
        XCTAssertEqual(column.side, .right)
        XCTAssertEqual(column.frame.minX, selection.maxX + ScrollCaptureLayout.gap)
        XCTAssertEqual(column.frame.minY, selection.minY, "预览列顶部与选区对齐")
        XCTAssertEqual(column.frame.maxY, screen.height - ScrollCaptureLayout.screenMargin)
    }

    func testPreviewColumnFallsBackToLeftSide() {
        let selection = CGRect(x: 600, y: 100, width: 880, height: 600)
        let column = ScrollCaptureLayout.previewColumn(selection: selection, screenSize: screen)
        XCTAssertEqual(column.side, .left)
        XCTAssertEqual(column.frame.maxX, selection.minX - ScrollCaptureLayout.gap)
    }

    func testPreviewColumnGoesInsideForFullWidthSelection() {
        let selection = CGRect(x: 0, y: 0, width: screen.width, height: screen.height)
        let column = ScrollCaptureLayout.previewColumn(selection: selection, screenSize: screen)
        XCTAssertEqual(column.side, .inside)
        XCTAssertGreaterThanOrEqual(column.frame.minX, ScrollCaptureLayout.screenMargin)
        XCTAssertLessThanOrEqual(column.frame.maxX, screen.width)
    }

    func testPreviewColumnKeepsMinimumHeightNearScreenBottom() {
        let selection = CGRect(x: 100, y: 900, width: 400, height: 70)
        let column = ScrollCaptureLayout.previewColumn(selection: selection, screenSize: screen)
        XCTAssertGreaterThanOrEqual(column.frame.height, ScrollCaptureLayout.minimumColumnHeight)
        XCTAssertLessThanOrEqual(column.frame.maxY, screen.height - ScrollCaptureLayout.screenMargin)
    }

    func testPreviewCardFillsWidthWhileShort() {
        let column = CGSize(width: ScrollCaptureLayout.previewColumnWidth, height: 800)
        let card = ScrollCaptureLayout.previewCard(contentPixelSize: CGSize(width: 1280, height: 1400), columnSize: column)
        XCTAssertEqual(card.size.width, column.width)
        XCTAssertLessThan(card.size.height, column.height)
    }

    func testPreviewCardShrinksToFitWhenLong() {
        let column = CGSize(width: ScrollCaptureLayout.previewColumnWidth, height: 800)
        let card = ScrollCaptureLayout.previewCard(contentPixelSize: CGSize(width: 1280, height: 40_000), columnSize: column)
        XCTAssertEqual(card.size.height, column.height, accuracy: 1, "超长时高度贴满可用区域，始终看到全貌")
        XCTAssertLessThan(card.size.width, column.width)
    }
}
