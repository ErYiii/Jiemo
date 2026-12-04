import CoreGraphics
import XCTest
@testable import Jiemo

/// 元素级捕获坐标换算（spec 001 US1）
final class ElementSnapperTests: XCTestCase {

    func testAppKitToAXPointOnPrimaryScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        // AppKit 左下原点 (100, 100) → AX 左上角原点 (100, 800)
        let ax = ElementSnapper.toAXPoint(CGPoint(x: 100, y: 100), in: screen)
        XCTAssertEqual(ax.x, 100)
        XCTAssertEqual(ax.y, 800)
    }

    func testAppKitToAXPointOnSecondaryScreen() {
        let screen = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let ax = ElementSnapper.toAXPoint(CGPoint(x: 1500, y: 80), in: screen)
        XCTAssertEqual(ax.x, 60)
        XCTAssertEqual(ax.y, 1000)
    }

    func testAXFrameToAppKitFrameRoundTrip() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        // AX 左上角原点矩形 (100, 200, 80, 40) → AppKit 左下原点 (100, 660, 80, 40)
        let local = ElementSnapper.toAppKitFrame(
            CGRect(x: 100, y: 200, width: 80, height: 40),
            in: screen
        )
        XCTAssertEqual(local.origin.x, 100)
        XCTAssertEqual(local.origin.y, 660)
        XCTAssertEqual(local.width, 80)
        XCTAssertEqual(local.height, 40)
    }

    func testMinimumSideConstant() {
        XCTAssertEqual(ElementSnapper.minimumSide, 1.0)
    }
}
