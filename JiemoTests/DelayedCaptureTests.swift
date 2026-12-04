import XCTest
@testable import Jiemo

/// 延时截图状态机（spec 001 US7）
final class DelayedCaptureTests: XCTestCase {

    @MainActor
    func testAvailableDurationsDefault() {
        XCTAssertTrue(DelayedCaptureService.availableDurations.contains(3))
        XCTAssertTrue(DelayedCaptureService.availableDurations.contains(5))
        XCTAssertTrue(DelayedCaptureService.availableDurations.contains(10))
    }

    @MainActor
    func testCancelBeforeFireDoesNotCallOnFire() async {
        let service = DelayedCaptureService()
        let fired = LockBox(value: false)

        service.start(duration: 3, onTick: { _ in }, onFire: {
            fired.set(true)
        })
        XCTAssertTrue(service.isCounting)
        service.cancel()
        XCTAssertFalse(service.isCounting)

        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(fired.value)
    }

    @MainActor
    func testRestartCancelsPreviousSession() async {
        let service = DelayedCaptureService()
        let firstFire = LockBox(value: false)

        service.start(duration: 1, onTick: { _ in }, onFire: {
            firstFire.set(true)
        })
        service.start(duration: 10, onTick: { _ in }, onFire: {})
        try? await Task.sleep(for: .milliseconds(1200))
        XCTAssertFalse(firstFire.value)
    }
}

private final class LockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Bool
    init(value: Bool) { storage = value }
    var value: Bool {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
    func set(_ newValue: Bool) {
        lock.lock(); defer { lock.unlock() }
        storage = newValue
    }
}
