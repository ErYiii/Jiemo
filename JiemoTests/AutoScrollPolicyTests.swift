import CoreGraphics
import XCTest
@testable import Jiemo

final class AutoScrollPolicyTests: XCTestCase {

    func testBaseSpeedFollowsViewportAndIsClamped() {
        let normal = AutoScrollPolicy(viewportHeight: 800, now: 0)
        XCTAssertEqual(normal.baseSpeed, 800 * AutoScrollPolicy.viewportsPerSecond, accuracy: 0.001)
        XCTAssertEqual(AutoScrollPolicy(viewportHeight: 60, now: 0).baseSpeed, AutoScrollPolicy.minimumSpeed)
        XCTAssertEqual(AutoScrollPolicy(viewportHeight: 5000, now: 0).baseSpeed, AutoScrollPolicy.maximumSpeed)
    }

    func testDeltaIsSpeedTimesGainTimesElapsedAndCapsLongGaps() {
        let policy = AutoScrollPolicy(viewportHeight: 800, now: 0)
        XCTAssertEqual(policy.delta(now: 1, elapsed: 1.0 / 60.0), policy.speed * policy.gain / 60, accuracy: 0.001)
        // 主线程卡顿造成的长间隔不应一次滚出一大截（否则必然对不上）
        XCTAssertEqual(policy.delta(now: 1, elapsed: 2), policy.speed * policy.gain * 0.1, accuracy: 0.001)
    }

    /// 模拟系统把合成滚动放大若干倍：增益应收敛到让实际速度接近目标
    private func simulate(acceleration: CGFloat, seconds: Double) -> AutoScrollPolicy {
        var policy = AutoScrollPolicy(viewportHeight: 800, now: 0)
        let dt = 1.0 / 60.0
        var now = 0.0
        while now < seconds {
            now += dt
            let sent = policy.delta(now: now, elapsed: dt)
            policy.noteProgress(now: now, points: sent * acceleration)
        }
        return policy
    }

    func testGainConvergesWhenSystemAccelerates() {
        let policy = simulate(acceleration: 7, seconds: 4)
        let actual = policy.speed * policy.gain * 7
        XCTAssertEqual(actual / policy.baseSpeed, 1, accuracy: 0.1, "系统放大 7 倍时，实际速度应收敛到目标")
    }

    func testGainConvergesWithoutAcceleration() {
        let policy = simulate(acceleration: 1, seconds: 6)
        let actual = policy.speed * policy.gain
        XCTAssertEqual(actual / policy.baseSpeed, 1, accuracy: 0.1, "系统不加速时，增益应升到 1 附近")
    }

    func testLostTrackSlowsDownPausesAndRecovers() {
        var policy = AutoScrollPolicy(viewportHeight: 800, now: 0)
        let base = policy.speed
        policy.noteLostTrack(now: 10)
        XCTAssertEqual(policy.speed, base / 2, accuracy: 0.001)
        XCTAssertEqual(policy.delta(now: 10.1, elapsed: 1.0 / 60.0), 0, "对不上后先停顿")
        XCTAssertGreaterThan(policy.delta(now: 10.5, elapsed: 1.0 / 60.0), 0)
        for step in 0..<20 {
            policy.noteProgress(now: 11 + Double(step) * 0.1, points: 0)
        }
        XCTAssertEqual(policy.speed, base, accuracy: 0.001, "有新内容后逐步恢复到基准速度，不超过基准")
    }

    func testStallMeansReachedBottom() {
        var policy = AutoScrollPolicy(viewportHeight: 800, now: 0)
        XCTAssertFalse(policy.isStalled(now: 1))
        policy.noteProgress(now: 1, points: 10)
        XCTAssertFalse(policy.isStalled(now: 1 + AutoScrollPolicy.stallTimeout - 0.01))
        XCTAssertTrue(policy.isStalled(now: 1 + AutoScrollPolicy.stallTimeout))
    }

    func testLostTrackPauseDoesNotCountAsStall() {
        var policy = AutoScrollPolicy(viewportHeight: 800, now: 0)
        policy.noteProgress(now: 5, points: 10)
        policy.noteLostTrack(now: 6.3)
        XCTAssertFalse(policy.isStalled(now: 5 + AutoScrollPolicy.stallTimeout + 0.1), "停顿恢复期间不算到底")
    }

    func testResumeRestartsStallTimer() {
        var policy = AutoScrollPolicy(viewportHeight: 800, now: 0)
        policy.resume(now: 100)
        XCTAssertFalse(policy.isStalled(now: 100.5))
    }

    func testLostTrackBacktracksPartOfViewport() {
        var policy = AutoScrollPolicy(viewportHeight: 800, now: 0)
        policy.noteLostTrack(now: 1)
        var total: CGFloat = 0
        for _ in 0..<200 {
            total += policy.takeBacktrack(elapsed: 1.0 / 120.0)
        }
        XCTAssertEqual(total, 800 * AutoScrollPolicy.backtrackViewports * policy.gain, accuracy: 0.01)
        XCTAssertEqual(policy.takeBacktrack(elapsed: 1.0 / 120.0), 0, "退够就停")
    }

    func testBacktrackGivesUpAfterRepeatedLosses() {
        var policy = AutoScrollPolicy(viewportHeight: 800, now: 0)
        for index in 0...AutoScrollPolicy.maximumBacktracks {
            policy.noteLostTrack(now: Double(index))
            while policy.takeBacktrack(elapsed: 0.1) > 0 {}
        }
        XCTAssertEqual(policy.pendingBacktrack, 0, "连续接不上几次后不再回退，避免来回拉锯")
        policy.noteProgress(now: 10, points: 30)
        policy.noteLostTrack(now: 11)
        XCTAssertGreaterThan(policy.pendingBacktrack, 0, "有新内容后重新计数")
    }

    func testMotionCountsAsAliveOnlyWhileRecovering() {
        var policy = AutoScrollPolicy(viewportHeight: 800, now: 0)
        policy.noteMotion(now: 1.2)
        XCTAssertTrue(policy.isStalled(now: 1.5), "平时画面在已拼范围内移动不算推进")
        policy.noteLostTrack(now: 2)
        policy.noteMotion(now: 3.5)
        XCTAssertFalse(policy.isStalled(now: 4.5), "回退途中画面在动，不能判为到底")
        XCTAssertTrue(policy.isStalled(now: 5))
    }

    func testBacktrackRespectsRecoveryPause() {
        var policy = AutoScrollPolicy(viewportHeight: 800, now: 0)
        policy.noteLostTrack(now: 10)
        // 停顿期间传入 now 时不得提前回退，给页面懒加载留出喘息时间
        XCTAssertEqual(policy.takeBacktrack(now: 10.1, elapsed: 1.0 / 60.0), 0)
        // 停顿结束后开始正常回退
        XCTAssertGreaterThan(policy.takeBacktrack(now: 10.35, elapsed: 1.0 / 60.0), 0)
    }

    func testRetryBacktrackTriggersUntilMaximumAttempts() {
        var policy = AutoScrollPolicy(viewportHeight: 800, now: 0)
        policy.noteLostTrack(now: 1)
        var t = 1.4
        while policy.takeBacktrack(now: t, elapsed: 0.05) > 0 {
            t += 0.05
        }
        XCTAssertFalse(policy.shouldRetryBacktrack(now: t + 0.1))
        XCTAssertTrue(policy.shouldRetryBacktrack(now: t + 0.4), "一轮回退结束仍对不上时应允许下一轮重试")
    }

    /// 滚丢状态下开始自动滚动：必须立刻进入回退恢复，不能先盲目往前滚
    @MainActor
    func testStartWhileTrackLostBacktracksImmediately() {
        let scroller = AutoScroller(selectionGlobal: CGRect(x: 0, y: 0, width: 400, height: 800))
        scroller.isTrackLost = { true }
        scroller.start()
        defer { scroller.stop() }
        XCTAssertTrue(scroller.policy.isRecovering)
        XCTAssertGreaterThan(scroller.policy.pendingBacktrack, 0)

        let normal = AutoScroller(selectionGlobal: CGRect(x: 0, y: 0, width: 400, height: 800))
        normal.isTrackLost = { false }
        normal.start()
        defer { normal.stop() }
        XCTAssertFalse(normal.policy.isRecovering)
        XCTAssertEqual(normal.policy.pendingBacktrack, 0)
    }
}
