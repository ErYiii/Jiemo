import XCTest
@testable import Jiemo

/// 历史淘汰与失效清理（spec 001 US4）
@MainActor
final class CaptureHistoryStoreTests: XCTestCase {

    func testPruneToLimitCreatesPNGData() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("JiemoHistoryTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = CaptureHistoryStore(directoryURL: dir)
        let data = Data([0x89, 0x50, 0x4E, 0x47])

        for _ in 0..<5 {
            store.add(
                pngData: data,
                pixelSize: CGSize(width: 100, height: 100),
                displayID: 1,
                isLongCapture: false,
                limit: 3
            )
        }

        XCTAssertEqual(store.count, 3)
        XCTAssertEqual(store.allEntries.count, 3)
        XCTAssertTrue(store.allEntries[0].createdAt >= store.allEntries[1].createdAt)
    }

    func testRemoveAndClearAll() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("JiemoHistoryTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = CaptureHistoryStore(directoryURL: dir)
        let data = Data([0x89, 0x50, 0x4E, 0x47])
        guard let entry = store.add(
            pngData: data,
            pixelSize: CGSize(width: 50, height: 50),
            displayID: 1,
            isLongCapture: false
        ) else {
            XCTFail("add 失败")
            return
        }

        XCTAssertEqual(store.count, 1)
        XCTAssertNotNil(store.imageData(for: entry))
        store.remove(id: entry.id)
        XCTAssertEqual(store.count, 0)
        XCTAssertNil(store.imageData(for: entry))
    }

    func testPruneMissingFilesOnLoad() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("JiemoHistoryTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let data = Data([0x89, 0x50, 0x4E, 0x47])
        let first = CaptureHistoryStore(directoryURL: dir)
        guard let entry = first.add(
            pngData: data,
            pixelSize: CGSize(width: 10, height: 10),
            displayID: 1,
            isLongCapture: false
        ) else {
            XCTFail("add 失败")
            return
        }
        try? FileManager.default.removeItem(at: first.imageURL(for: entry))

        let second = CaptureHistoryStore(directoryURL: dir)
        XCTAssertEqual(second.count, 0)
    }
}
