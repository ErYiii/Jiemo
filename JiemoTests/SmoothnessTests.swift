import AppKit
import XCTest
@testable import Jiemo

/// 体验细节回归测试：撤销合并粒度、剪贴板“先承诺后交付”
final class SmoothnessTests: XCTestCase {

    // MARK: - 撤销合并

    func testCoalescedRecordsCollapseIntoSingleUndoStep() {
        var stack = UndoStack(initial: 0)
        // 模拟滚轮连续调粗细 10 次：同一合并组
        for value in 1...10 {
            stack.record(value, coalescingKey: "style-1")
        }
        XCTAssertEqual(stack.current, 10)
        XCTAssertEqual(stack.undoCount, 1, "连续调节应只产生一步撤销")
        stack.undo()
        XCTAssertEqual(stack.current, 0, "一次撤销应回到调节前")
        stack.redo()
        XCTAssertEqual(stack.current, 10)
    }

    func testDifferentKeysOrPlainRecordsStartNewSteps() {
        var stack = UndoStack(initial: 0)
        stack.record(1, coalescingKey: "style-1")
        stack.record(2, coalescingKey: "style-1")
        stack.record(3)                              // 中间插入一次独立操作
        stack.record(4, coalescingKey: "style-1")    // 同名组也不能并入上一组
        stack.record(5, coalescingKey: "nudge-2")
        XCTAssertEqual(stack.undoCount, 4)
        stack.undo()
        XCTAssertEqual(stack.current, 4)
        stack.undo()
        XCTAssertEqual(stack.current, 3)
        stack.undo()
        XCTAssertEqual(stack.current, 2)
    }

    func testUndoBreaksCoalescingGroup() {
        var stack = UndoStack(initial: 0)
        stack.record(1, coalescingKey: "g")
        stack.record(2, coalescingKey: "g")
        stack.undo()
        XCTAssertEqual(stack.current, 0)
        // 撤销后再用同一组标识记录：必须是全新的一步，不能悄悄改写已撤销前的历史
        stack.record(7, coalescingKey: "g")
        XCTAssertEqual(stack.undoCount, 1)
        XCTAssertFalse(stack.canRedo)
        stack.undo()
        XCTAssertEqual(stack.current, 0)
    }

    // MARK: - 剪贴板先承诺后交付

    private func makePasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("io.github.r0exper.jiemo.tests.\(UUID().uuidString)"))
    }

    @MainActor
    func testPasteBeforeEncodingFinishesWaitsForData() {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        let writer = PromisedPasteboardWriter(pasteboard: pasteboard)
        writer.promise()
        XCTAssertEqual(pasteboard.types?.contains(.png), true, "确认瞬间剪贴板上就应登记 PNG")

        let payload = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) })
        let provider = writer.provider
        // 模拟后台压缩 80ms 后才完成，而粘贴方此刻就来取数据
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.08) {
            provider.fulfill(payload)
        }
        let start = Date()
        let read = pasteboard.data(forType: .png)
        XCTAssertEqual(read, payload, "粘贴方应拿到本次截图，而不是空数据或旧内容")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)

        writer.finalize(with: payload)
        XCTAssertEqual(pasteboard.data(forType: .png), payload)
    }

    @MainActor
    func testUnrequestedPromiseIsReplacedWithConcreteData() {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        let writer = PromisedPasteboardWriter(pasteboard: pasteboard)
        writer.promise()
        let promisedCount = pasteboard.changeCount

        let payload = Data(repeating: 0xAB, count: 1024)
        writer.provider.fulfill(payload)
        writer.finalize(with: payload)
        XCTAssertNotEqual(pasteboard.changeCount, promisedCount, "无人取用时应换成实际数据（截墨退出后仍可粘贴）")
        XCTAssertEqual(pasteboard.data(forType: .png), payload)
    }

    @MainActor
    func testFailedExportClearsOwnPromiseOnly() {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        let writer = PromisedPasteboardWriter(pasteboard: pasteboard)
        writer.promise()
        writer.provider.fulfill(nil)
        writer.finalize(with: nil)
        XCTAssertNil(pasteboard.data(forType: .png), "导出失败不应留下取不到数据的空承诺")

        // 剪贴板已被其它内容覆盖时，失败收尾不能清掉别人的内容
        let second = PromisedPasteboardWriter(pasteboard: pasteboard)
        second.promise()
        pasteboard.clearContents()
        pasteboard.setString("别人复制的文字", forType: .string)
        second.provider.fulfill(nil)
        second.finalize(with: nil)
        XCTAssertEqual(pasteboard.string(forType: .string), "别人复制的文字")
    }
}
