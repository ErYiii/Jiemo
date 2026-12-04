import XCTest
@testable import Jiemo

/// 直线与橡皮擦工具模型（spec 001 US8）
final class AnnotationToolExpansionTests: XCTestCase {

    func testNewToolsHaveUniqueShortcuts() {
        XCTAssertEqual(AnnotationKind.line.shortcutKey, "I")
        XCTAssertEqual(AnnotationKind.eraser.shortcutKey, "E")
        XCTAssertTrue(AnnotationKind.line.digitShortcut.isEmpty)
        XCTAssertTrue(AnnotationKind.eraser.digitShortcut.isEmpty)

        let letters = AnnotationKind.allCases.map(\.shortcutKey)
        XCTAssertEqual(Set(letters).count, letters.count)
    }

    func testShortcutLookup() {
        XCTAssertEqual(AnnotationKind.fromShortcut("i"), .line)
        XCTAssertEqual(AnnotationKind.fromShortcut("E"), .eraser)
        XCTAssertNil(AnnotationKind.fromShortcut(""))
    }

    func testStyleSupport() {
        XCTAssertTrue(AnnotationKind.line.supportsLineWidth)
        XCTAssertTrue(AnnotationKind.line.supportsColor)
        XCTAssertFalse(AnnotationKind.eraser.supportsColor)
        XCTAssertFalse(AnnotationKind.eraser.supportsLineWidth)
    }

    func testLineHitTestAlongSegment() {
        let line = Annotation(
            kind: .line,
            frame: CGRect(x: 0, y: 0, width: 100, height: 0),
            points: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)],
            style: AnnotationStyle(lineWidth: 3)
        )
        XCTAssertTrue(AnnotationHitTester.isPoint(CGPoint(x: 50, y: 1), hitting: line))
        XCTAssertFalse(AnnotationHitTester.isPoint(CGPoint(x: 50, y: 40), hitting: line))
    }

    func testEraserIsNotHittable() {
        let eraser = Annotation(
            kind: .eraser,
            frame: CGRect(x: 0, y: 0, width: 20, height: 20),
            style: AnnotationStyle()
        )
        XCTAssertFalse(AnnotationHitTester.isPoint(CGPoint(x: 10, y: 10), hitting: eraser))
    }
}
