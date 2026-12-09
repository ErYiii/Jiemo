import CoreGraphics
import XCTest
@testable import Jiemo

/// 标注可拖动与水印工具的纯逻辑测试（spec 003）
final class AnnotationDragWatermarkTests: XCTestCase {

    // MARK: - 绘制后回选择模式

    func testShouldReturnToSelectionAfterDrawingRect() {
        XCTAssertTrue(AnnotationFlowPolicy.shouldReturnToSelectionAfterDrawing(
            kind: .rect, continuousDrawing: false
        ))
    }

    func testShouldReturnToSelectionAfterDrawingText() {
        XCTAssertTrue(AnnotationFlowPolicy.shouldReturnToSelectionAfterDrawing(
            kind: .text, continuousDrawing: false
        ))
    }

    func testShouldReturnToSelectionAfterDrawingMosaic() {
        XCTAssertTrue(AnnotationFlowPolicy.shouldReturnToSelectionAfterDrawing(
            kind: .mosaic, continuousDrawing: false
        ))
    }

    func testShouldReturnToSelectionAfterDrawingWatermark() {
        XCTAssertTrue(AnnotationFlowPolicy.shouldReturnToSelectionAfterDrawing(
            kind: .watermark, continuousDrawing: false
        ))
    }

    func testContinuousDrawingKeepsToolActive() {
        XCTAssertFalse(AnnotationFlowPolicy.shouldReturnToSelectionAfterDrawing(
            kind: .rect, continuousDrawing: true
        ))
    }

    func testEraserNeverReturnsToSelection() {
        XCTAssertFalse(AnnotationFlowPolicy.shouldReturnToSelectionAfterDrawing(
            kind: .eraser, continuousDrawing: false
        ))
    }

    // MARK: - 水印类型

    func testWatermarkShortcutIsW() {
        XCTAssertEqual(AnnotationKind.fromShortcut("w"), .watermark)
        XCTAssertEqual(AnnotationKind.watermark.shortcutKey, "W")
    }

    func testWatermarkSupportsColorAndFontSize() {
        XCTAssertTrue(AnnotationKind.watermark.supportsColor)
        XCTAssertTrue(AnnotationKind.watermark.supportsFontSize)
    }

    func testWatermarkDoesNotSupportLineWidth() {
        XCTAssertFalse(AnnotationKind.watermark.supportsLineWidth)
        XCTAssertFalse(AnnotationKind.watermark.supportsFillToggle)
    }

    // MARK: - 水印命中与移动

    func testWatermarkHitTestInsideFrame() {
        let item = Annotation(
            kind: .watermark,
            frame: CGRect(x: 100, y: 100, width: 200, height: 60),
            text: "内部资料"
        )
        XCTAssertTrue(AnnotationHitTester.isPoint(CGPoint(x: 200, y: 130), hitting: item))
        XCTAssertFalse(AnnotationHitTester.isPoint(CGPoint(x: 50, y: 50), hitting: item))
    }

    func testWatermarkTranslationMovesFrame() {
        let item = Annotation(
            kind: .watermark,
            frame: CGRect(x: 100, y: 100, width: 200, height: 60),
            text: "内部资料"
        )
        let moved = item.translated(dx: 30, dy: -20)
        XCTAssertEqual(moved.frame.origin.x, 130)
        XCTAssertEqual(moved.frame.origin.y, 80)
        XCTAssertEqual(moved.frame.size, item.frame.size)
    }

    func testWatermarkClampedInsideImage() {
        let rect = AnnotationFlowPolicy.clampToImage(
            CGRect(x: 380, y: 380, width: 200, height: 60),
            imageSize: CGSize(width: 500, height: 500)
        )
        XCTAssertLessThanOrEqual(rect.maxX, 500)
        XCTAssertLessThanOrEqual(rect.maxY, 500)
        XCTAssertGreaterThanOrEqual(rect.minX, 0)
        XCTAssertGreaterThanOrEqual(rect.minY, 0)
    }

    func testWatermarkEmptyTextIsRejected() {
        XCTAssertFalse(AnnotationFlowPolicy.isValidWatermarkText("   \n  "))
        XCTAssertTrue(AnnotationFlowPolicy.isValidWatermarkText("内部资料"))
    }

    func testWatermarkOpacityCapped() {
        XCTAssertEqual(AnnotationFlowPolicy.watermarkAlpha(requested: 0.9), 0.35)
        XCTAssertEqual(AnnotationFlowPolicy.watermarkAlpha(requested: 0.2), 0.2)
    }
}
