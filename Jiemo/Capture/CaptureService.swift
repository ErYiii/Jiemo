import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

/// 屏幕描述信息（用于主线程快照 NSScreen 属性，避免后台线程访问 AppKit）
private struct ScreenDescriptor: Sendable {
    let displayID: CGDirectDisplayID
    let frameAppKit: CGRect
    let displayBoundsTopLeft: CGRect
    let backingScaleFactor: CGFloat
}

/// 高性能多屏并发截取与窗口列表预热服务
///
/// 性能设计：
/// 1. 预热 `SCShareableContent` 并在屏幕参数变化时刷新，降低首次按键延迟。
/// 2. 触发截图时用 `withThrowingTaskGroup` 并发对所有显示器调用 `SCScreenshotManager.captureImage`。
/// 3. 自动剔除截墨自身窗口及不可见系统装饰窗口，按前后顺序构建悬停吸附窗口列表。
actor CaptureService {

    static let shared = CaptureService()

    private var cachedContent: SCShareableContent?
    private var lastContentRefresh: ContinuousClock.Instant?
    /// 截屏整体超时：正常 2 块屏约 100ms，3 秒足以覆盖任何正常情况
    static let captureTimeout: Duration = .seconds(3)
    /// 窗口列表缓存短时有效窗口（用于极速响应，超时或显式调用时刷新）
    private let cacheWarmDuration: Duration = .seconds(2)

    /// 预热可共享内容（在应用启动、屏幕配置变更后调用，不阻塞主线程）
    func prewarm() async {
        guard CGPreflightScreenCaptureAccess() else { return }
        do {
            let content = try await Self.fetchShareableContentWithTimeout(Self.captureTimeout)
            cachedContent = content
            lastContentRefresh = .now
            AppLogger.capture.debug("预热 SCShareableContent 成功，显示器数：\(content.displays.count)")

            await triggerPrivacyReminderIfDue(display: content.displays.first)
        } catch {
            AppLogger.capture.debug("预热 SCShareableContent 跳过：\(error.localizedDescription, privacy: .public)")
        }
    }

    /// 用 1 像素探针截图提前触发 macOS 的屏幕录制隐私提醒
    ///
    /// macOS 15+ 对直接截屏的 App 每 30 天弹一次「正在请求绕过系统无痕浏览窗口选择器」，
    /// 触发点是实际截图调用（`SCScreenshotManager`），而非读取窗口列表。
    /// 若等到用户按快捷键才触发，提醒会盖在冻结画面上打断截图。
    /// 因此在启动 / 唤醒等用户未截图的时机先截 1 像素：未到期时系统静默放行，
    /// 到期时提醒在此刻弹出，真正截图时不再打扰。
    private func triggerPrivacyReminderIfDue(display: SCDisplay?) async {
        guard let display else { return }
        let scDisplay = UncheckedSendableBox(display)
        do {
            _ = try await Self.withTimeout(.seconds(2)) {
                let filter = SCContentFilter(display: scDisplay.value, excludingWindows: [])
                let config = SCStreamConfiguration()
                config.sourceRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                config.width = 1
                config.height = 1
                config.showsCursor = false
                return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            }
            AppLogger.capture.debug("隐私提醒探针截图完成")
        } catch {
            AppLogger.capture.debug("隐私提醒探针截图跳过：\(error.localizedDescription, privacy: .public)")
        }
    }

    /// 清空预热缓存（如显示器拔插或分辨率改变时）
    func invalidateCache() {
        cachedContent = nil
        lastContentRefresh = nil
    }

    /// 并发截取所有显示器并返回每块屏的冻结快照
    ///
    /// - Parameter containingPoint: 只截取包含该点（AppKit 全局坐标）的那块屏。全屏截图只需要一块屏，
    ///   不必把其它屏也截一遍（多屏时省掉一半以上的截屏耗时与位图内存）。找不到时退回全部屏幕。
    func captureAllDisplays(containingPoint: CGPoint? = nil) async throws -> [CaptureSnapshot] {
        guard CGPreflightScreenCaptureAccess() else {
            throw CaptureError.permissionDenied
        }

        let startInstant = ContinuousClock.now

        // 在主线程快速读取当前所有 NSScreen 的精确布局与 DPI
        let allDescriptors: [ScreenDescriptor] = await MainActor.run {
            NSScreen.screens.compactMap { screen in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return nil
                }
                let displayID = CGDirectDisplayID(number.uint32Value)
                return ScreenDescriptor(
                    displayID: displayID,
                    frameAppKit: screen.frame,
                    displayBoundsTopLeft: CGDisplayBounds(displayID),
                    backingScaleFactor: screen.backingScaleFactor
                )
            }
        }

        guard !allDescriptors.isEmpty else {
            throw CaptureError.noDisplaysFound
        }
        let screenDescriptors: [ScreenDescriptor]
        if let point = containingPoint {
            if let match = allDescriptors.first(where: { $0.frameAppKit.contains(point) }) {
                screenDescriptors = [match]
            } else if let nearest = allDescriptors.min(by: {
                Self.squaredDistance(from: point, to: $0.frameAppKit) < Self.squaredDistance(from: point, to: $1.frameAppKit)
            }) {
                // 鼠标顶在副屏最右/最下边缘时（半开区间 contains 返回 false），选距离最近的屏幕兜底，不误截主屏
                screenDescriptors = [nearest]
            } else {
                screenDescriptors = allDescriptors
            }
        } else {
            screenDescriptors = allDescriptors
        }

        // 截图只需要 SCDisplay（显示器很少变化，复用预热缓存）；
        // 窗口列表改用 <1ms 的 CGWindowListCopyWindowInfo 内存快照，彻底省去每次截图等待 SCShareableContent（30~60ms）的串行开销。
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var displaySource = cachedContent
        if let cached = displaySource {
            let cachedIDs = Set(cached.displays.map(\.displayID))
            if !screenDescriptors.allSatisfy({ cachedIDs.contains($0.displayID) }) {
                displaySource = nil
            }
        }
        if displaySource == nil {
            displaySource = try await fetchShareableContent(forceRefresh: true)
        }
        guard let displaySource else { throw CaptureError.noDisplaysFound }

        let displayByID: [CGDirectDisplayID: SCDisplay] = Dictionary(
            uniqueKeysWithValues: displaySource.displays.map { ($0.displayID, $0) }
        )

        // 与多屏抓图同时提取当前所有可见窗口（纯内存读取，<1ms）
        let rawWindows = Self.fetchOnScreenWindowsFast(excludingPID: ownPID)

        // 并发对每块屏幕执行硬件加速截图；整体加超时保护：
        // ScreenCaptureKit 偶尔（多见于睡眠唤醒后）迟迟不回调，没有超时的话本次截图永远挂起，
        // 之后每次按快捷键都会因“正在截图”被忽略，只能重启 App
        let targets = UncheckedSendableBox(
            screenDescriptors.compactMap { descriptor in
                displayByID[descriptor.displayID].map { (descriptor, $0) }
            }
        )
        let images: [CGDirectDisplayID: CGImage] = try await Self.withTimeout(Self.captureTimeout) {
            try await withThrowingTaskGroup(of: (CGDirectDisplayID, CGImage).self) { group in
                for (descriptor, display) in targets.value {
                    let scDisplay = UncheckedSendableBox(display)
                    group.addTask {
                        let image = try await Self.captureSingleDisplay(display: scDisplay.value, descriptor: descriptor)
                        return (descriptor.displayID, image)
                    }
                }
                var results: [CGDirectDisplayID: CGImage] = [:]
                for try await (id, image) in group {
                    results[id] = image
                }
                return results
            }
        }

        let snapshots: [CaptureSnapshot] = screenDescriptors.compactMap { descriptor in
            guard let image = images[descriptor.displayID] else { return nil }
            return CaptureSnapshot(
                id: descriptor.displayID,
                screenFrameAppKit: descriptor.frameAppKit,
                displayBoundsTopLeft: descriptor.displayBoundsTopLeft,
                backingScaleFactor: descriptor.backingScaleFactor,
                image: image,
                windows: Self.buildLocalWindows(
                    from: rawWindows,
                    displayBoundsTopLeft: descriptor.displayBoundsTopLeft
                )
            )
        }

        guard !snapshots.isEmpty else {
            throw CaptureError.noDisplaysFound
        }

        let elapsed = startInstant.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15
        AppLogger.capture.info(
            "多屏冻结截屏完成：\(snapshots.count) 块屏，总耗时 \(String(format: "%.1f", ms), privacy: .public) ms"
        )

        return snapshots
    }

    /// 让异步操作与超时竞速，谁先结束用谁的结果
    ///
    /// 不能用任务组实现：任务组退出前会等待所有子任务结束，而卡住的系统调用无法取消，
    /// 超时就永远不会生效。这里用非结构化任务 + 只恢复一次的 continuation，超时即刻返回。
    static func withTimeout<T: Sendable>(
        _ timeout: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = ResumeOnceGate<T>()
        return try await withCheckedThrowingContinuation { continuation in
            gate.install(continuation)
            let work = Task {
                do {
                    gate.resume(with: .success(try await operation()))
                } catch {
                    gate.resume(with: .failure(error))
                }
            }
            Task {
                try? await Task.sleep(for: timeout)
                let secondsText = Self.formatTimeoutChinese(timeout)
                let timedOut = gate.resume(with: .failure(
                    CaptureError.captureFailed("系统截屏服务无响应（超过 \(secondsText)），请稍后重试")
                ))
                if timedOut {
                    work.cancel()
                    AppLogger.capture.error("截屏超时，已放弃本次截图")
                }
            }
        }
    }

    private static func formatTimeoutChinese(_ duration: Duration) -> String {
        let totalSeconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        if totalSeconds >= 1, abs(totalSeconds - totalSeconds.rounded()) < 0.05 {
            return "\(Int(totalSeconds.rounded())) 秒"
        }
        return String(format: "%.1f 秒", totalSeconds)
    }

    private static func fetchShareableContentWithTimeout(_ timeout: Duration) async throws -> SCShareableContent {
        let boxed: UncheckedSendableBox<SCShareableContent> = try await withTimeout(timeout) {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            return UncheckedSendableBox(content)
        }
        return boxed.value
    }

    private func fetchShareableContent(forceRefresh: Bool) async throws -> SCShareableContent {
        if !forceRefresh,
           let cached = cachedContent,
           let last = lastContentRefresh,
           last.duration(to: .now) < cacheWarmDuration {
            return cached
        }
        let content = try await Self.fetchShareableContentWithTimeout(Self.captureTimeout)
        cachedContent = content
        lastContentRefresh = .now
        return content
    }

    private static func captureSingleDisplay(
        display: SCDisplay,
        descriptor: ScreenDescriptor
    ) async throws -> CGImage {
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        let scale = max(descriptor.backingScaleFactor, 1.0)
        config.width = Int((descriptor.frameAppKit.width * scale).rounded())
        config.height = Int((descriptor.frameAppKit.height * scale).rounded())
        config.showsCursor = false
        config.capturesAudio = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.scalesToFit = false

        do {
            return try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
        } catch let error as SCStreamError where error.code == .userDeclined {
            // 系统设置里开关是开的，但授权记录与当前签名不匹配（如替换过 App）时也会走到这里：
            // 交给权限引导处理（含「重置授权」），不要只弹一句看不懂的“截屏失败”
            throw CaptureError.permissionDenied
        } catch {
            throw CaptureError.captureFailed(error.localizedDescription)
        }
    }

    /// 纯内存读取当前 WindowServer 窗口列表（耗时 < 1ms，保持精确前后 Z-order）
    private struct RawWindowEntry: Sendable {
        let id: CGWindowID
        let ownerName: String
        let title: String
        let frameTopLeft: CGRect
        let windowLayer: Int
    }

    private static func fetchOnScreenWindowsFast(excludingPID ownPID: pid_t) -> [RawWindowEntry] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var result: [RawWindowEntry] = []
        result.reserveCapacity(infoList.count)

        for dict in infoList {
            guard let pid = dict[kCGWindowOwnerPID as String] as? Int32, pid != ownPID else {
                continue
            }
            let layer = dict[kCGWindowLayer as String] as? Int ?? 0
            // 排除桌面壁纸、菜单栏与系统覆盖层，保留常规窗口与常见浮窗
            guard layer >= 0 && layer < 25 else { continue }

            let alpha = dict[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.01 else { continue }

            guard let boundsDict = dict[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 24,
                  bounds.height >= 24 else {
                continue
            }

            let ownerName = dict[kCGWindowOwnerName as String] as? String ?? ""
            let title = dict[kCGWindowName as String] as? String ?? ""
            // 彻底排除 WindowServer/WindowManager 合成器透明全屏层以及无标题的 Dock 辅助透明层
            if ownerName == "Window Server" || ownerName == "WindowManager" {
                continue
            }
            if ownerName == "Dock" && title.isEmpty {
                continue
            }

            let windowID = CGWindowID(dict[kCGWindowNumber as String] as? UInt32 ?? 0)

            result.append(
                RawWindowEntry(
                    id: windowID,
                    ownerName: ownerName,
                    title: title,
                    frameTopLeft: bounds,
                    windowLayer: layer
                )
            )
        }
        return result
    }

    private static func buildLocalWindows(
        from rawWindows: [RawWindowEntry],
        displayBoundsTopLeft: CGRect
    ) -> [WindowInfo] {
        let screenLocalBounds = CGRect(origin: .zero, size: displayBoundsTopLeft.size)
        var result: [WindowInfo] = []
        result.reserveCapacity(rawWindows.count)

        for window in rawWindows {
            let localRect = CoordinateSpace.globalTopLeftToDisplayLocal(
                window.frameTopLeft,
                displayBoundsTopLeft: displayBoundsTopLeft
            )
            let clipped = GeometryHelpers.clipRect(localRect, to: screenLocalBounds)
            // 仅保留在本屏幕内可见面积有意义的窗口
            guard clipped.width >= 24, clipped.height >= 24 else { continue }
            result.append(
                WindowInfo(
                    id: window.id,
                    ownerName: window.ownerName,
                    title: window.title,
                    localFrameTopLeft: clipped,
                    windowLayer: window.windowLayer
                )
            )
        }
        return result
    }

    /// 点到矩形边界的最短欧氏距离平方（矩形内为 0）
    private static func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }
}

/// SCDisplay 等 ScreenCaptureKit 对象未标注 Sendable，但只读使用是线程安全的；
/// 用于把它们传入截屏超时保护的子任务
private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// 只允许恢复一次的 continuation 闸门（截屏结果与超时谁先到用谁）
private final class ResumeOnceGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    /// continuation 安装前就已产生的结果（理论上不会发生，兜底）
    private var pending: Result<T, Error>?
    private var isFinished = false

    func install(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let pending {
            self.pending = nil
            lock.unlock()
            continuation.resume(with: pending)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    /// 返回 true 表示本次调用是第一个结果（真正生效）；之后的调用一律忽略
    @discardableResult
    func resume(with result: Result<T, Error>) -> Bool {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return false
        }
        isFinished = true
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        } else {
            pending = result
            lock.unlock()
        }
        return true
    }
}
