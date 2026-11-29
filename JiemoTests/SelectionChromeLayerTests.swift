import AppKit
import XCTest
@testable import Jiemo

/// 框选时尺寸标签的摆放：跟随光标，且不被放大镜面板遮挡
@MainActor
final class SelectionChromeLayerTests: XCTestCase {

    private func makeLayer() -> SelectionChromeLayer {
        let layer = SelectionChromeLayer()
        layer.frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        return layer
    }

    func testBadgeFollowsCursorWhenNothingToAvoid() {
        let layer = makeLayer()
        let selection = CGRect(x: 100, y: 100, width: 400, height: 300)
        let cursor = CGPoint(x: 500, y: 400)
        layer.updateSizeBadge(text: "800 × 600", following: cursor, selection: selection)

        let badge = layer.sizeBadgeFrame
        XCTAssertGreaterThan(badge.minX, cursor.x, "光标在选区右下角时，标签应在光标右侧")
        XCTAssertGreaterThan(badge.minY, cursor.y, "光标在选区右下角时，标签应在光标下方")
    }

    func testBadgeMovesAboveMagnifierWhenOverlapping() {
        let layer = makeLayer()
        let selection = CGRect(x: 100, y: 100, width: 400, height: 300)
        let cursor = CGPoint(x: 500, y: 400)
        // 与 MagnifierView 一致：面板放在光标右下方 22pt
        let magnifier = CGRect(x: cursor.x + 22, y: cursor.y + 22, width: 130, height: 178)
        layer.updateSizeBadge(text: "800 × 600", following: cursor, selection: selection, avoiding: magnifier)

        let badge = layer.sizeBadgeFrame
        XCTAssertFalse(badge.intersects(magnifier), "尺寸标签不应被放大镜遮挡")
        XCTAssertLessThanOrEqual(badge.maxY, magnifier.minY, "应贴在放大镜上方")
        XCTAssertTrue(layer.bounds.contains(badge), "标签应留在屏幕内")
    }

    func testBadgeGoesBelowMagnifierNearTopEdge() {
        let layer = makeLayer()
        let selection = CGRect(x: 100, y: 0, width: 400, height: 10)
        let cursor = CGPoint(x: 500, y: 8)
        let magnifier = CGRect(x: 12, y: 12, width: 1400, height: 178)
        layer.updateSizeBadge(text: "800 × 20", following: cursor, selection: selection, avoiding: magnifier)

        let badge = layer.sizeBadgeFrame
        XCTAssertFalse(badge.intersects(magnifier), "上方放不下时应放到放大镜下方")
        XCTAssertTrue(layer.bounds.contains(badge))
    }
}
