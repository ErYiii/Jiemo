import CoreGraphics
import XCTest
@testable import Jiemo

final class AnnotationModelTests: XCTestCase {

    func testUndoRedoAndBranchClear() {
        let initial = AnnotationDocument(selection: CGRect(x: 0, y: 0, width: 400, height: 300))
        var stack = UndoStack(initial: initial)
        XCTAssertFalse(stack.canUndo)
        XCTAssertFalse(stack.canRedo)

        var doc1 = stack.current
        doc1.append(Annotation(kind: .rect, frame: CGRect(x: 10, y: 10, width: 80, height: 60)))
        stack.record(doc1)

        var doc2 = stack.current
        doc2.append(Annotation(kind: .ellipse, frame: CGRect(x: 100, y: 40, width: 60, height: 60)))
        stack.record(doc2)

        XCTAssertEqual(stack.current.items.count, 2)
        XCTAssertTrue(stack.canUndo)

        stack.undo()
        XCTAssertEqual(stack.current.items.count, 1)
        XCTAssertTrue(stack.canRedo)

        // 在撤销后追加新变更，重做栈必须清空
        var doc3 = stack.current
        doc3.append(Annotation(kind: .arrow, points: [CGPoint(x: 10, y: 10), CGPoint(x: 90, y: 90)]))
        stack.record(doc3)
        XCTAssertFalse(stack.canRedo)
        XCTAssertEqual(stack.current.items.last?.kind, .arrow)
    }

    func testCounterAutoIncrementAndRenumberOnDelete() {
        var doc = AnnotationDocument(selection: CGRect(x: 0, y: 0, width: 500, height: 400))

        let c1 = Annotation(kind: .counter, frame: CGRect(x: 10, y: 10, width: 28, height: 28))
        let c2 = Annotation(kind: .counter, frame: CGRect(x: 60, y: 10, width: 28, height: 28))
        let c3 = Annotation(kind: .counter, frame: CGRect(x: 110, y: 10, width: 28, height: 28))

        doc.append(c1)
        doc.append(c2)
        doc.append(c3)

        XCTAssertEqual(doc.items.compactMap(\.number), [1, 2, 3])

        // 删除中间的序号 2，剩余序号应自动顺排为 [1, 2]
        doc.remove(id: c2.id)
        XCTAssertEqual(doc.items.compactMap(\.number), [1, 2])
        XCTAssertEqual(doc.nextCounterNumber(), 3)
    }

    func testHitTestingPrecision() {
        let rectItem = Annotation(
            kind: .rect,
            frame: CGRect(x: 50, y: 50, width: 120, height: 80)
        )
        let arrowItem = Annotation(
            kind: .arrow,
            points: [CGPoint(x: 20, y: 200), CGPoint(x: 180, y: 200)]
        )
        let counterItem = Annotation(
            kind: .counter,
            frame: CGRect(x: 220, y: 60, width: 28, height: 28),
            number: 1
        )
        let items = [rectItem, arrowItem, counterItem]

        // 命中空心矩形边框
        XCTAssertEqual(AnnotationHitTester.hitTest(at: CGPoint(x: 50, y: 90), in: items), rectItem.id)
        // 空心矩形正中央不拦截点击
        XCTAssertNil(AnnotationHitTester.hitTest(at: CGPoint(x: 110, y: 90), in: items))
        // 命中箭头中段
        XCTAssertEqual(AnnotationHitTester.hitTest(at: CGPoint(x: 100, y: 203), in: items), arrowItem.id)
        // 命中序号徽章
        XCTAssertEqual(AnnotationHitTester.hitTest(at: CGPoint(x: 234, y: 74), in: items), counterItem.id)
    }

    func testDuplicateAndDualShortcutMapping() {
        var doc = AnnotationDocument(selection: CGRect(x: 0, y: 0, width: 500, height: 400))
        let c1 = Annotation(kind: .counter, frame: CGRect(x: 40, y: 40, width: 28, height: 28))
        doc.append(c1)

        let duplicatedID = doc.duplicate(id: c1.id)
        XCTAssertNotNil(duplicatedID)
        XCTAssertEqual(doc.items.count, 2)
        // 复制序号时应自动顺延为 2 且位置偏移
        XCTAssertEqual(doc.items[1].number, 2)
        XCTAssertEqual(doc.items[1].frame.origin.x, 56)

        // 字母键与数字键 1~9 双套快捷键均应精确映射
        XCTAssertEqual(AnnotationKind.fromShortcut("r"), .rect)
        XCTAssertEqual(AnnotationKind.fromShortcut("1"), .rect)
        XCTAssertEqual(AnnotationKind.fromShortcut("m"), .mosaic)
        XCTAssertEqual(AnnotationKind.fromShortcut("7"), .mosaic)
        XCTAssertEqual(AnnotationKind.fromShortcut("9"), .spotlight)
    }

    func testFilledRectAndEllipseHitTestInterior() {
        var filledStyle = AnnotationStyle()
        filledStyle.isFilled = true
        let filledRect = Annotation(
            kind: .rect,
            frame: CGRect(x: 20, y: 20, width: 140, height: 100),
            style: filledStyle
        )
        let filledEllipse = Annotation(
            kind: .ellipse,
            frame: CGRect(x: 200, y: 20, width: 120, height: 100),
            style: filledStyle
        )
        let items = [filledRect, filledEllipse]

        XCTAssertEqual(AnnotationHitTester.hitTest(at: CGPoint(x: 90, y: 70), in: items), filledRect.id)
        XCTAssertEqual(AnnotationHitTester.hitTest(at: CGPoint(x: 260, y: 70), in: items), filledEllipse.id)
    }

    @MainActor
    func testEditorStateHighlightColorIsolatedFromRegularTools() {
        let state = EditorState(initialStyle: AnnotationStyle(color: .defaultRed))
        state.toggleTool(.rect)
        let customBlue = AnnotationColor(hex: "#007AFF")
        state.updateColor(customBlue)
        XCTAssertEqual(state.style.color, customBlue)

        // 切到高亮笔自动切为荧光黄，切回箭头应自动恢复之前的晴蓝
        state.toggleTool(.highlight)
        XCTAssertEqual(state.style.color, .defaultHighlightYellow)

        let customGreen = AnnotationColor(hex: "#34C759")
        state.updateColor(customGreen)

        state.toggleTool(.arrow)
        XCTAssertEqual(state.style.color, customBlue)

        // 再次切回高亮笔应记住刚刚给高亮笔挑的翠绿
        state.toggleTool(.highlight)
        XCTAssertEqual(state.style.color, customGreen)

        // 经由 V / Esc / Tab 的 syncActiveTool(nil) 退出高亮笔，也必须恢复常规主色
        state.syncActiveTool(nil)
        XCTAssertEqual(state.style.color, customBlue)
    }

    func testCoreTextMeasureTextSizeAndScaledFontSize() {
        let small = AnnotationRenderer.measureTextSize(
            text: "这是一段中文与 English 混排的多行标注测试文本",
            fontSize: 16,
            maxWidth: 140
        )
        let large = AnnotationRenderer.measureTextSize(
            text: "这是一段中文与 English 混排的多行标注测试文本",
            fontSize: 32,
            maxWidth: 140
        )
        XCTAssertGreaterThan(large.height, small.height, "字号放大后 CoreText 测得高度必须随之增大")

        let textItem = Annotation(
            kind: .text,
            frame: CGRect(x: 10, y: 10, width: 120, height: 30),
            style: AnnotationStyle(fontSize: 18),
            text: "标题文字"
        )
        let enlarged = textItem.scaled(to: CGRect(x: 10, y: 10, width: 240, height: 60))
        XCTAssertGreaterThan(enlarged.style.fontSize, 18, "拖拽文字角手柄放大应同步放大字号")
        XCTAssertGreaterThanOrEqual(enlarged.frame.height, 60)
    }
}
