import CoreGraphics
import XCTest
@testable import Jiemo

/// 元素级捕获坐标换算与钻取判据（spec 001 US1）
final class ElementSnapperTests: XCTestCase {

    /// 主屏 1440×900：AX 全局坐标以主屏左上角为原点
    private let primaryHeight: CGFloat = 900

    // MARK: - 坐标换算

    func testAppKitToAXPointOnPrimaryScreen() {
        // AppKit 左下原点 (100, 100) → AX 左上原点 (100, 800)
        let ax = ElementSnapper.toAXPoint(CGPoint(x: 100, y: 100), primaryHeight: primaryHeight)
        XCTAssertEqual(ax.x, 100)
        XCTAssertEqual(ax.y, 800)
    }

    func testAppKitToAXPointUsesPrimaryHeightNotScreenHeight() {
        // 关键回归：副屏高 1080，但翻转必须用主屏 900；
        // 旧实现用当前屏高度会让副屏上的命中点整体偏移。
        let ax = ElementSnapper.toAXPoint(CGPoint(x: 1500, y: 80), primaryHeight: primaryHeight)
        XCTAssertEqual(ax.x, 1500, "AX 是全局坐标，不应减去屏幕 minX")
        XCTAssertEqual(ax.y, 820)
    }

    func testAXFrameToLocalTopLeftOnPrimaryScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        // AX 顶左 (100, 200) 80×40 → 该屏顶左局部坐标同值
        let local = ElementSnapper.toLocalTopLeftFrame(
            CGRect(x: 100, y: 200, width: 80, height: 40),
            in: screen,
            primaryHeight: primaryHeight
        )
        XCTAssertEqual(local.origin.x, 100)
        XCTAssertEqual(local.origin.y, 200, "顶左坐标系下 y 不需要翻转")
        XCTAssertEqual(local.width, 80)
        XCTAssertEqual(local.height, 40)
    }

    func testAXFrameToLocalTopLeftOnSecondaryScreen() {
        // 副屏在主屏右侧、与主屏底边对齐：AppKit frame (1440, 0, 1920, 900)
        // 该屏顶边在 AX 全局坐标 = 主屏高 900 - 屏 maxY 900 = 0
        let screen = CGRect(x: 1440, y: 0, width: 1920, height: 900)
        let local = ElementSnapper.toLocalTopLeftFrame(
            CGRect(x: 1500, y: 100, width: 100, height: 50),
            in: screen,
            primaryHeight: primaryHeight
        )
        XCTAssertEqual(local.origin.x, 60, "局部 x 应减去屏幕 minX")
        XCTAssertEqual(local.origin.y, 100, "顶边对齐主屏底边时，局部 y 与 AX 全局 y 相同")
    }

    func testAXFrameToLocalTopLeftOnScreenAbovePrimary() {
        // 副屏挂在主屏上方（AppKit y 为正、超出主屏高度）
        // AppKit frame (0, 900, 1440, 700)：顶边在 AX = 900 - 1600 = -700
        let screen = CGRect(x: 0, y: 900, width: 1440, height: 700)
        let local = ElementSnapper.toLocalTopLeftFrame(
            CGRect(x: 100, y: -700, width: 80, height: 40),
            in: screen,
            primaryHeight: primaryHeight
        )
        XCTAssertEqual(local.origin.y, 0, "上挂屏的顶边应对应局部 y = 0")
        XCTAssertEqual(local.origin.x, 100)
    }

    // MARK: - 向下钻取判据

    func testMaxDepthIsBounded() {
        XCTAssertGreaterThan(ElementSnapper.maxDepth, 1)
        XCTAssertLessThanOrEqual(ElementSnapper.maxDepth, 16)
    }

    func testMinimumSideConstant() {
        XCTAssertEqual(ElementSnapper.minimumSide, 1.0)
    }

    func testAuthorizationReflectsProcessState() {
        XCTAssertEqual(ElementSnapper.isAuthorized, AXIsProcessTrusted())
    }

    func testCandidateReturnsNilWhenUnauthorized() {
        guard !ElementSnapper.isAuthorized else { return }
        let frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        XCTAssertNil(ElementSnapper.candidate(at: CGPoint(x: 200, y: 200), in: frame))
    }

    func testPicksSmallestContainingRect() {
        let rects = [
            CGRect(x: 0, y: 0, width: 500, height: 800),
            CGRect(x: 600, y: 100, width: 80, height: 24),
            CGRect(x: 600, y: 200, width: 400, height: 60)
        ]
        let index = ElementSnapper.smallestContainingIndex(
            in: rects,
            point: CGPoint(x: 620, y: 110)
        )
        XCTAssertEqual(index, 1, "应选中面积最小且包含该点的按钮")
    }

    func testReturnsNilWhenNoChildContainsPoint() {
        let rects = [
            CGRect(x: 0, y: 0, width: 100, height: 100),
            CGRect(x: 300, y: 300, width: 50, height: 50)
        ]
        XCTAssertNil(
            ElementSnapper.smallestContainingIndex(in: rects, point: CGPoint(x: 200, y: 200))
        )
    }

    func testIgnoresZeroSizedChildren() {
        let rects = [
            CGRect(x: 10, y: 10, width: 0, height: 0),
            CGRect(x: 0, y: 0, width: 200, height: 200)
        ]
        let index = ElementSnapper.smallestContainingIndex(
            in: rects,
            point: CGPoint(x: 10, y: 10)
        )
        XCTAssertEqual(index, 1)
    }

    func testPrefersDeeperSmallerElementOverSibling() {
        let rects = [
            CGRect(x: 0, y: 0, width: 300, height: 40),
            CGRect(x: 8, y: 11, width: 120, height: 18)
        ]
        let index = ElementSnapper.smallestContainingIndex(
            in: rects,
            point: CGPoint(x: 20, y: 20)
        )
        XCTAssertEqual(index, 1)
    }

    func testEmptyChildrenReturnsNil() {
        XCTAssertNil(ElementSnapper.smallestContainingIndex(in: [], point: .zero))
    }
}
