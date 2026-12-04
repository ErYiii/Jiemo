import CoreGraphics
import XCTest
@testable import Jiemo

final class SelectionStateMachineTests: XCTestCase {

    private let screenBounds = CGRect(x: 0, y: 0, width: 1440, height: 900)

    func testDragSelectionAndSquareConstraint() {
        var sm = SelectionStateMachine(screenBounds: screenBounds)
        XCTAssertEqual(sm.phase, .idle)

        sm.beginSelection(at: CGPoint(x: 100, y: 100))
        XCTAssertEqual(sm.phase, .selecting)

        // 锁定正方形：dx = 200, dy = 120 -> 200 × 200
        sm.updateDrag(to: CGPoint(x: 300, y: 220), lockSquare: true)
        XCTAssertEqual(sm.selection, CGRect(x: 100, y: 100, width: 200, height: 200))

        sm.endDrag(at: CGPoint(x: 300, y: 220), windows: [])
        XCTAssertEqual(sm.phase, .selected)
        XCTAssertEqual(sm.selection, CGRect(x: 100, y: 100, width: 200, height: 200))
    }

    func testWindowHoverAndClickSnapping() {
        let windows = [
            WindowInfo(
                id: 1,
                ownerName: "Xcode",
                title: "Jiemo",
                localFrameTopLeft: CGRect(x: 200, y: 120, width: 800, height: 600),
                windowLayer: 0
            ),
            WindowInfo(
                id: 2,
                ownerName: "Safari",
                title: "Docs",
                localFrameTopLeft: CGRect(x: 100, y: 80, width: 1000, height: 700),
                windowLayer: 0
            )
        ]

        var sm = SelectionStateMachine(screenBounds: screenBounds)
        sm.updateHover(at: CGPoint(x: 300, y: 250), windows: windows)
        XCTAssertEqual(sm.hoveredWindow?.id, 1)

        // 极短距离按下并松开（单击）：自动吸附命中窗口
        sm.beginSelection(at: CGPoint(x: 300, y: 250))
        sm.endDrag(at: CGPoint(x: 301, y: 251), windows: windows)
        XCTAssertEqual(sm.phase, .selected)
        XCTAssertEqual(sm.selection, CGRect(x: 200, y: 120, width: 800, height: 600))
    }

    func testResizeHandlesMoveAndKeyboardNudge() {
        var sm = SelectionStateMachine(
            screenBounds: screenBounds,
            initialSelection: CGRect(x: 200, y: 200, width: 300, height: 200)
        )
        XCTAssertEqual(sm.phase, .selected)

        // 命中右下角控制点
        let handle = sm.hitTestHandle(at: CGPoint(x: 500, y: 400))
        XCTAssertEqual(handle, .bottomRight)

        sm.beginResizingSelection(handle: .bottomRight, at: CGPoint(x: 500, y: 400))
        sm.updateDrag(to: CGPoint(x: 550, y: 460))
        sm.endDrag(at: CGPoint(x: 550, y: 460), windows: [])
        XCTAssertEqual(sm.selection, CGRect(x: 200, y: 200, width: 350, height: 260))

        // 方向键 1pt 和 Shift+方向键 10pt 微调
        sm.nudgeSelection(direction: .right, step: 1)
        sm.nudgeSelection(direction: .up, step: 10)
        XCTAssertEqual(sm.selection, CGRect(x: 201, y: 190, width: 350, height: 260))

        // 边界钳制测试：大幅向左移不会越出 x < 0
        sm.nudgeSelection(direction: .left, step: 500)
        XCTAssertEqual(sm.selection?.minX, 0)
    }

    func testEscapeHierarchy() {
        var sm = SelectionStateMachine(
            screenBounds: screenBounds,
            initialSelection: CGRect(x: 100, y: 100, width: 200, height: 200)
        )
        sm.setAnnotating(true)
        XCTAssertEqual(sm.phase, .annotating)

        // 处于标注状态按 Esc：回退到 selected，不退出覆盖层
        XCTAssertFalse(sm.handleEscape(hasActiveTool: true, hasSelectedAnnotation: false))
        XCTAssertEqual(sm.phase, .selected)

        // 处于 selected 状态再按 Esc：返回 true 退出覆盖层
        XCTAssertTrue(sm.handleEscape(hasActiveTool: false, hasSelectedAnnotation: false))
    }

    func testFromCenterOptionDragAndIgnoreWindowSnap() {
        var sm = SelectionStateMachine(screenBounds: screenBounds)
        sm.beginSelection(at: CGPoint(x: 400, y: 300))

        // 按住 Option 从中心对称缩放：到 (460, 340) 应形成 (340, 260, 120, 80)
        sm.updateDrag(to: CGPoint(x: 460, y: 340), lockSquare: false, panOrigin: false, fromCenter: true)
        XCTAssertEqual(sm.selection, CGRect(x: 340, y: 260, width: 120, height: 80))

        // 叠加 Shift 锁定正方形：half = max(60, 40) = 60 -> 120×120
        sm.updateDrag(to: CGPoint(x: 460, y: 340), lockSquare: true, panOrigin: false, fromCenter: true)
        XCTAssertEqual(sm.selection, CGRect(x: 340, y: 240, width: 120, height: 120))

        // 按住 ⌘ 单击应跳过窗口吸附，保持 idle
        let windows = [
            WindowInfo(
                id: 1,
                ownerName: "Safari",
                title: "Web",
                localFrameTopLeft: CGRect(x: 100, y: 100, width: 800, height: 600),
                windowLayer: 0
            )
        ]
        var sm2 = SelectionStateMachine(screenBounds: screenBounds)
        sm2.updateHover(at: CGPoint(x: 200, y: 200), windows: windows)
        sm2.beginSelection(at: CGPoint(x: 200, y: 200))
        sm2.endDrag(at: CGPoint(x: 201, y: 201), windows: windows, ignoreWindowSnap: true)
        XCTAssertEqual(sm2.phase, .idle)
        XCTAssertNil(sm2.selection)
    }

    func testSpacePanClampAtScreenEdgePreservesSize() {
        var sm = SelectionStateMachine(screenBounds: screenBounds)
        sm.beginSelection(at: CGPoint(x: 100, y: 100))
        sm.updateDrag(to: CGPoint(x: 300, y: 250))
        XCTAssertEqual(sm.selection, CGRect(x: 100, y: 100, width: 200, height: 150))

        // 按住空格大幅向左上方平移撞边：选区必须贴边停住，宽高严格保持 200 × 150 不被压扁
        sm.updateDrag(to: CGPoint(x: 300, y: 250), panOrigin: true)
        sm.updateDrag(to: CGPoint(x: 50, y: 20), panOrigin: true)
        XCTAssertEqual(sm.selection, CGRect(x: 0, y: 0, width: 200, height: 150))
    }

    func testCancelActiveDragRestoresInitialSelection() {
        let initial = CGRect(x: 200, y: 200, width: 300, height: 200)
        var sm = SelectionStateMachine(screenBounds: screenBounds, initialSelection: initial)
        sm.setAnnotating(true)

        sm.beginResizingSelection(handle: .topLeft, at: CGPoint(x: 200, y: 200))
        sm.updateDrag(to: CGPoint(x: 120, y: 140))
        XCTAssertNotEqual(sm.selection, initial)

        // 途中按 Esc：撤回本次缩放并保持在标注阶段
        XCTAssertTrue(sm.cancelActiveDrag())
        XCTAssertEqual(sm.selection, initial)
        XCTAssertEqual(sm.dragMode, .none)
        XCTAssertEqual(sm.phase, .annotating)
    }

    func testResizeLockSquareClampedAtBoundaryStaysSquare() {
        var sm = SelectionStateMachine(
            screenBounds: screenBounds,
            initialSelection: CGRect(x: 40, y: 200, width: 100, height: 100)
        )
        // 向左上拖超屏幕左边界（x < 0）且按住 Shift：仍应保持严格 1:1 正方形（最大边长受左边界限制为 140）
        sm.beginResizingSelection(handle: .topLeft, at: CGPoint(x: 40, y: 200))
        sm.updateDrag(to: CGPoint(x: 0, y: 10), lockSquare: true)
        let sel = try! XCTUnwrap(sm.selection)
        XCTAssertEqual(sel.width, sel.height, accuracy: 0.01, "撞边锁定正方形时宽高仍须相等")
        XCTAssertEqual(sel.minX, 0)
    }

    func testDraggingOutThenReturningDoesNotSnapWindow() {
        let windows = [
            WindowInfo(
                id: 1,
                ownerName: "Finder",
                title: "Desktop",
                localFrameTopLeft: CGRect(x: 50, y: 50, width: 900, height: 700),
                windowLayer: 0
            )
        ]
        var sm = SelectionStateMachine(screenBounds: screenBounds)
        sm.updateHover(at: CGPoint(x: 200, y: 200), windows: windows)
        sm.beginSelection(at: CGPoint(x: 200, y: 200))
        // 先拖出明显距离，再拖回起点松手：不应误吸附整个大窗口
        sm.updateDrag(to: CGPoint(x: 360, y: 340))
        sm.updateDrag(to: CGPoint(x: 201, y: 201))
        sm.endDrag(at: CGPoint(x: 201, y: 201), windows: windows)
        XCTAssertEqual(sm.phase, .idle)
        XCTAssertNil(sm.selection)
    }

    func testUpdateSelectionPreservingPhaseKeepsAnnotating() {
        var sm = SelectionStateMachine(
            screenBounds: screenBounds,
            initialSelection: CGRect(x: 100, y: 100, width: 200, height: 150)
        )
        sm.setAnnotating(true)
        sm.updateSelectionPreservingPhase(CGRect(x: 80, y: 100, width: 220, height: 150))
        XCTAssertEqual(sm.phase, .annotating)
        XCTAssertEqual(sm.selection, CGRect(x: 80, y: 100, width: 220, height: 150))
    }

    func testSmallSelectionHitTestPrefersNearestHandle() {
        // 12×12 小选区：四个角手柄在 8pt 容差内互相重叠，应命中离指针最近的角而不是总偏向 topLeft
        let sm = SelectionStateMachine(
            screenBounds: screenBounds,
            initialSelection: CGRect(x: 100, y: 100, width: 12, height: 12)
        )
        XCTAssertEqual(sm.hitTestHandle(at: CGPoint(x: 112, y: 112)), .bottomRight)
        XCTAssertEqual(sm.hitTestHandle(at: CGPoint(x: 112, y: 100)), .topRight)
        XCTAssertEqual(sm.hitTestHandle(at: CGPoint(x: 100, y: 112)), .bottomLeft)
    }

    func testCancelExportingRestoresEditingPhase() {
        var sm = SelectionStateMachine(
            screenBounds: screenBounds,
            initialSelection: CGRect(x: 100, y: 100, width: 200, height: 150)
        )
        sm.setAnnotating(true)
        sm.beginExporting()
        XCTAssertEqual(sm.phase, .exporting)
        sm.cancelExporting(hasActiveTool: true)
        XCTAssertEqual(sm.phase, .annotating)
    }
}
