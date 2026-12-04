import XCTest
@testable import Jiemo

/// 贴图快照编解码与异常记录跳过（spec 001 US5）
final class PinPersistenceTests: XCTestCase {

    func testSnapshotCodableRoundTrip() throws {
        let snapshot = PinnedSnapshot(
            id: UUID(),
            imageFileName: "abc.png",
            originX: 100.5,
            originY: 200.25,
            width: 640,
            height: 480,
            zoom: 1.5,
            opacity: 0.8,
            ignoresMouseEvents: true,
            displayID: 42
        )
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(PinnedSnapshot.self, from: data)

        XCTAssertEqual(decoded.id, snapshot.id)
        XCTAssertEqual(decoded.imageFileName, "abc.png")
        XCTAssertEqual(decoded.origin, CGPoint(x: 100.5, y: 200.25))
        XCTAssertEqual(decoded.size, CGSize(width: 640, height: 480))
        XCTAssertEqual(decoded.zoom, 1.5)
        XCTAssertEqual(decoded.opacity, 0.8)
        XCTAssertTrue(decoded.ignoresMouseEvents)
        XCTAssertEqual(decoded.displayID, 42)
    }

    @MainActor
    func testStoreUpsertAndRemove() {
        let suiteName = "PinPersistenceTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("无法创建测试 UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PinPersistenceStore(defaults: defaults, directoryURL: URL(fileURLWithPath: NSTemporaryDirectory()))
        let id = UUID()
        let snapshot = PinnedSnapshot(
            id: id, imageFileName: "x.png",
            originX: 0, originY: 0, width: 100, height: 100,
            zoom: 1, opacity: 1, ignoresMouseEvents: false, displayID: 1
        )
        store.upsert(snapshot)
        XCTAssertEqual(store.snapshots.count, 1)

        let updated = PinnedSnapshot(
            id: id, imageFileName: "x.png",
            originX: 88, originY: 0, width: 100, height: 100,
            zoom: 1, opacity: 1, ignoresMouseEvents: false, displayID: 1
        )
        store.upsert(updated)
        XCTAssertEqual(store.snapshots.count, 1)
        XCTAssertEqual(store.snapshots.first?.originX, 88)

        store.remove(id: id)
        XCTAssertTrue(store.snapshots.isEmpty)
    }
}
