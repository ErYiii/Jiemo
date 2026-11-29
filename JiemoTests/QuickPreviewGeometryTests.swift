import XCTest
@testable import Jiemo

/// 校验预览卡片尺寸、停靠位置与飞入落点的几何计算
final class QuickPreviewGeometryTests: XCTestCase {

    private let visible = CGRect(x: 0, y: 80, width: 1512, height: 870)

    func testCardKeepsAspectRatioWithinMaxThumbnail() {
        let size = QuickPreviewGeometry.cardSize(for: CGSize(width: 2880, height: 1800))
        XCTAssertEqual(size.width, 240)
        XCTAssertEqual(size.height, 150)
    }

    func testExtremeAspectRatioIsClampedToMinimumCard() {
        let tall = QuickPreviewGeometry.cardSize(for: CGSize(width: 100, height: 4000))
        XCTAssertEqual(tall.width, QuickPreviewGeometry.minCard.width, "极窄截图卡片宽度不应小于最小值")
        let wide = QuickPreviewGeometry.cardSize(for: CGSize(width: 5000, height: 60))
        XCTAssertEqual(wide.height, QuickPreviewGeometry.minCard.height, "极扁截图卡片高度不应小于最小值")
    }

    func testCardRectSnapsToEachCornerOfVisibleFrame() {
        let size = CGSize(width: 200, height: 120)
        let m = QuickPreviewGeometry.edgeMargin

        let br = QuickPreviewGeometry.cardRect(size: size, corner: .bottomRight, visibleFrame: visible)
        XCTAssertEqual(br.maxX, visible.maxX - m)
        XCTAssertEqual(br.minY, visible.minY + m, "底部停靠应避开程序坞（visibleFrame 已扣除）")

        let tl = QuickPreviewGeometry.cardRect(size: size, corner: .topLeft, visibleFrame: visible)
        XCTAssertEqual(tl.minX, visible.minX + m)
        XCTAssertEqual(tl.maxY, visible.maxY - m, "顶部停靠应避开菜单栏")
    }

    func testFlightTargetMatchesThumbnailDrawRect() {
        // 飞入落点 = 卡片内等比居中的图片区域，与缩略图绘制区域完全一致才能无缝交接
        let card = CGRect(x: 100, y: 100, width: 132, height: 80)
        let rect = QuickPreviewGeometry.imageRect(in: card, pixelSize: CGSize(width: 100, height: 400))
        XCTAssertEqual(rect.height, 80, accuracy: 0.001)
        XCTAssertEqual(rect.width, 20, accuracy: 0.001)
        XCTAssertEqual(rect.midX, card.midX, accuracy: 0.001)
        XCTAssertEqual(rect.midY, card.midY, accuracy: 0.001)
    }
}
