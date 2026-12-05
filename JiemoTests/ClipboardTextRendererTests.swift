import CoreGraphics
import XCTest
@testable import Jiemo

/// 剪贴板文字贴图的纯逻辑测试（spec 002 US1/US3）
///
/// 宪法 V：可纯逻辑判断的行为必须先写测试，且先失败再实现。
final class ClipboardTextRendererTests: XCTestCase {

    // MARK: - 空白判定（US1）

    func testEmptyStringHasNoText() {
        XCTAssertNil(ClipboardTextRenderer.normalizedText(from: ""))
    }

    func testWhitespaceOnlyHasNoText() {
        XCTAssertNil(ClipboardTextRenderer.normalizedText(from: "   \n\t  \n"))
    }

    func testPlainTextIsKept() {
        XCTAssertEqual(ClipboardTextRenderer.normalizedText(from: "hello"), "hello")
    }

    // MARK: - 文本规范化（US3）

    func testTabExpandsToFixedSpaces() {
        let out = ClipboardTextRenderer.normalizedText(from: "a\tb")
        XCTAssertEqual(out, "a    b")
    }

    func testNewlinesArePreserved() {
        let out = ClipboardTextRenderer.normalizedText(from: "第一行\n第二行\n第三行")
        XCTAssertEqual(out, "第一行\n第二行\n第三行")
    }

    func testControlCharactersReplacedWithSpace() {
        let out = ClipboardTextRenderer.normalizedText(from: "a\u{01}b")
        XCTAssertEqual(out, "a b")
    }

    func testTrimRemovesOuterWhitespaceButKeepsInner() {
        let out = ClipboardTextRenderer.normalizedText(from: "  hello  world  ")
        XCTAssertEqual(out, "hello  world")
    }

    // MARK: - 布局计算（US3）

    func testShortTextWidthIsBelowMax() {
        let layout = try? ClipboardTextRenderer.layout(
            for: "hello",
            font: ClipboardTextRenderer.defaultFont(),
            maxWidth: ClipboardTextRenderer.maxContentWidth,
            padding: ClipboardTextRenderer.padding,
            maxHeight: 1000
        )
        XCTAssertNotNil(layout)
        XCTAssertLessThan(layout?.contentSize.width ?? .greatestFiniteMagnitude,
                          ClipboardTextRenderer.maxContentWidth)
        XCTAssertEqual(layout?.lineCount, 1)
    }

    func testLongTextWidthCappedAndWraps() {
        let long = String(repeating: "长文本测试 ", count: 200)
        let layout = try? ClipboardTextRenderer.layout(
            for: long,
            font: ClipboardTextRenderer.defaultFont(),
            maxWidth: ClipboardTextRenderer.maxContentWidth,
            padding: ClipboardTextRenderer.padding,
            maxHeight: 5000
        )
        XCTAssertNotNil(layout)
        XCTAssertLessThanOrEqual(layout?.contentSize.width ?? .greatestFiniteMagnitude,
                                 ClipboardTextRenderer.maxContentWidth)
        XCTAssertGreaterThan(layout?.lineCount ?? 0, 1)
    }

    func testMultiLineTextLineCount() {
        let layout = try? ClipboardTextRenderer.layout(
            for: "第一行\n第二行\n第三行",
            font: ClipboardTextRenderer.defaultFont(),
            maxWidth: ClipboardTextRenderer.maxContentWidth,
            padding: ClipboardTextRenderer.padding,
            maxHeight: 1000
        )
        XCTAssertEqual(layout?.lineCount, 3)
    }

    func testImageSizeIncludesPadding() {
        let layout = try? ClipboardTextRenderer.layout(
            for: "hello",
            font: ClipboardTextRenderer.defaultFont(),
            maxWidth: ClipboardTextRenderer.maxContentWidth,
            padding: 16,
            maxHeight: 1000
        )
        let p = ClipboardTextRenderer.padding
        XCTAssertNotNil(layout)
        let width = layout?.imageSize.width ?? 0
        let height = layout?.imageSize.height ?? 0
        let expectedWidth = (layout?.contentSize.width ?? 0) + p * 2
        let expectedHeight = (layout?.contentSize.height ?? 0) + p * 2
        XCTAssertEqual(width, expectedWidth, accuracy: 1)
        XCTAssertEqual(height, expectedHeight, accuracy: 1)
    }

    func testTooLongTextThrows() {
        let huge = String(repeating: "很长很长的一行文字\n", count: 1000)
        XCTAssertThrowsError(
            try ClipboardTextRenderer.layout(
                for: huge,
                font: ClipboardTextRenderer.defaultFont(),
                maxWidth: ClipboardTextRenderer.maxContentWidth,
                padding: ClipboardTextRenderer.padding,
                maxHeight: 1000
            )
        ) { error in
            XCTAssertEqual(error as? TextRenderError, .tooLong)
        }
    }
}
