import AppKit
import Foundation

/// 延时截图会话状态（FR-019 / data-model.md: DelayedCaptureSession）
enum DelayedCaptureState: Sendable, Equatable {
    case idle
    case counting(remaining: Int)
    case firing
    case cancelled
}

/// 延时截图服务：倒计时结束后回调主流程；Esc / 显示器变化 / 睡眠可取消
@MainActor
final class DelayedCaptureService {

    static let shared = DelayedCaptureService()

    /// 可选时长（spec.md Assumptions: 3/5/10 秒，默认 3 秒）
    static let availableDurations: [TimeInterval] = [3, 5, 10]

    private var task: Task<Void, Never>?
    private var escMonitor: Any?
    private(set) var state: DelayedCaptureState = .idle

    var isCounting: Bool {
        if case .counting = state { return true }
        return false
    }

    /// 开始倒计时
    ///
    /// - Parameters:
    ///   - duration: 倒计时秒数
    ///   - onTick: 每秒回调剩余秒数（UI 显示）
    ///   - onFire: 倒计时结束回调（执行一次截图）
    func start(
        duration: TimeInterval,
        onTick: @escaping @MainActor (Int) -> Void,
        onFire: @escaping @MainActor () -> Void
    ) {
        cancel()
        let seconds = max(1, Int(duration.rounded()))
        state = .counting(remaining: seconds)
        onTick(seconds)

        // 全局 Esc 监听：倒计时中按 Esc 立即取消（FR-019）
        escMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            Task { @MainActor in self?.cancel() }
        }

        task = Task { @MainActor in
            for remaining in stride(from: seconds - 1, through: 0, by: -1) {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled {
                    state = .cancelled
                    return
                }
                state = .counting(remaining: remaining)
                onTick(remaining)
            }
            guard !Task.isCancelled else {
                state = .cancelled
                return
            }
            state = .firing
            removeEscMonitor()
            onFire()
            state = .idle
        }
    }

    private func removeEscMonitor() {
        if let escMonitor {
            NSEvent.removeMonitor(escMonitor)
            self.escMonitor = nil
        }
    }

    /// 取消倒计时；不得产生截图或导出
    func cancel() {
        removeEscMonitor()
        guard isCounting else { return }
        task?.cancel()
        task = nil
        state = .cancelled
        AppLogger.capture.info("延时截图已取消")
    }
}
