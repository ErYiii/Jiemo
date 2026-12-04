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

final class QuickPreviewLongImageTests: XCTestCase {

    func testLongImageShowsTopPortionOnly() {
        let visible = QuickPreviewGeometry.longImageVisiblePixelSize(CGSize(width: 1280, height: 10_152))
        XCTAssertEqual(visible.width, 1280)
        XCTAssertEqual(visible.height, (1280 * QuickPreviewGeometry.longImageMaxAspect).rounded())
    }

    func testShortLongCaptureIsNotCropped() {
        // 只滚了一点点的长截图，本身就不长，不裁
        let size = CGSize(width: 1280, height: 900)
        XCTAssertEqual(QuickPreviewGeometry.longImageVisiblePixelSize(size), size)
    }

    func testLongImageCardIsWideEnoughForStatusText() {
        let visible = QuickPreviewGeometry.longImageVisiblePixelSize(CGSize(width: 1280, height: 30_000))
        let card = QuickPreviewGeometry.cardSize(for: visible)
        XCTAssertGreaterThanOrEqual(card.width, 160, "卡片要放得下「已保存 1280 × 30000」")
        XCTAssertLessThanOrEqual(card.height, QuickPreviewGeometry.maxThumbnail.height)
    }

    func testPayloadDisplayImageIsTopCrop() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 100, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        let payload = QuickPreviewPayload(
            image: image, pngData: Data(), backingScale: 2, pixelSize: CGSize(width: 100, height: 1000),
            statusBadge: "已复制", savedFileURL: nil, fileNameTemplate: "", canAnnotate: false, isLongImage: true
        )
        XCTAssertEqual(payload.displayImage.height, 90)
        XCTAssertEqual(payload.displayImage.width, 100)

        let regular = QuickPreviewPayload(
            image: image, pngData: Data(), backingScale: 2, pixelSize: CGSize(width: 100, height: 1000),
            statusBadge: "已复制", savedFileURL: nil, fileNameTemplate: "", canAnnotate: true
        )
        XCTAssertEqual(regular.displayImage.height, 1000, "普通截图不受影响")
    }

    func testWideLongImageCropsLeadingEdgeAndDetectsWidePin() {
        // 横向超宽长图：预览卡片只展示左侧一段，避免压成细横条
        let visible = QuickPreviewGeometry.longImageVisiblePixelSize(CGSize(width: 12_000, height: 800))
        XCTAssertEqual(visible.height, 800)
        XCTAssertEqual(visible.width, (800 * QuickPreviewGeometry.longImageMaxWideAspect).rounded())

        // 贴图窗口正确识别超宽横图
        XCTAssertTrue(PinnedScreenshotWindow.isWideImage(CGSize(width: 4000, height: 600), visibleWidth: 1500))
        XCTAssertFalse(PinnedScreenshotWindow.isWideImage(CGSize(width: 1000, height: 600), visibleWidth: 1500))
    }
}
