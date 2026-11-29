import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 可重新打开标注的截图会话（最近一次截图、每张贴图各持有一个）
///
/// 二次标注需要整块屏幕的冻结原图（4K 屏约 33MB 位图）。以前最近一次截图和**每一张贴图**
/// 都直接持有这张位图：钉 10 张贴图就常驻 300MB+，且永不释放。
///
/// 现在：位图只在刚截完的短时间内保留（随时秒开二次标注）；空闲一段时间后在后台以
/// 低优先级压缩为无损 PNG（全屏截图通常只有几 MB），需要时再解码。整个过程无损。
@MainActor
final class ReopenableCapture {

    let document: AnnotationDocument

    private var liveSnapshot: CaptureSnapshot?
    private var compressed: CompressedSnapshot?
    private var isDiscarded = false
    /// 线程安全取消槽：确保 deinit 释放时也能立即取消尚未触发的延迟压缩任务
    private let scheduledWork = ScheduledWorkSlot()

    /// 压缩后的快照：PNG 数据 + 还原 CaptureSnapshot 所需的屏幕几何
    private struct CompressedSnapshot: Sendable {
        let pngData: Data
        let id: CGDirectDisplayID
        let screenFrameAppKit: CGRect
        let displayBoundsTopLeft: CGRect
        let backingScaleFactor: CGFloat
        let windows: [WindowInfo]
    }

    init(snapshot: CaptureSnapshot, document: AnnotationDocument, compressAfter delay: TimeInterval) {
        self.liveSnapshot = snapshot
        self.document = document
        scheduleCompression(after: delay)
    }

    deinit {
        scheduledWork.cancel()
    }

    /// 当前是否仍持有完整位图（测试 / 调试用）
    var isHoldingBitmap: Bool { liveSnapshot != nil }

    /// 取出可用于覆盖层的快照（已压缩时同步解码，4K 约几十毫秒）
    func snapshot() -> CaptureSnapshot? {
        guard !isDiscarded else { return nil }
        if let liveSnapshot { return liveSnapshot }
        guard let compressed,
              let source = CGImageSourceCreateWithData(compressed.pngData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(
                  source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              ) else {
            return nil
        }
        let restored = CaptureSnapshot(
            id: compressed.id,
            screenFrameAppKit: compressed.screenFrameAppKit,
            displayBoundsTopLeft: compressed.displayBoundsTopLeft,
            backingScaleFactor: compressed.backingScaleFactor,
            image: image,
            windows: compressed.windows
        )
        // 短暂保留解码结果，连续操作时不重复解码；之后再次释放位图
        liveSnapshot = restored
        scheduleCompression(after: 30)
        return restored
    }

    /// 立即释放（贴图关闭或被新截图替换时）
    func discard() {
        isDiscarded = true
        scheduledWork.cancel()
        liveSnapshot = nil
        compressed = nil
    }

    private func scheduleCompression(after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            self?.compressNow()
        }
        scheduledWork.replace(with: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func compressNow() {
        guard !isDiscarded, let snapshot = liveSnapshot else { return }
        // 已有压缩数据（解码后再次空闲）：直接丢弃位图即可
        if compressed != nil {
            liveSnapshot = nil
            return
        }
        Task { [weak self] in
            let data = await Task.detached(priority: .utility) {
                Self.encodeLosslessPNG(snapshot.image)
            }.value
            guard let self, !self.isDiscarded, let data else { return }
            self.compressed = CompressedSnapshot(
                pngData: data,
                id: snapshot.id,
                screenFrameAppKit: snapshot.screenFrameAppKit,
                displayBoundsTopLeft: snapshot.displayBoundsTopLeft,
                backingScaleFactor: snapshot.backingScaleFactor,
                windows: snapshot.windows
            )
            // 压缩期间若又被取用（liveSnapshot 被换成别的实例），保留新的
            if self.liveSnapshot?.image === snapshot.image {
                self.liveSnapshot = nil
            }
        }
    }

    nonisolated private static func encodeLosslessPNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}

/// 供 `@MainActor` 类在 `deinit` 中安全取消挂起任务的轻量容器
private final class ScheduledWorkSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var current: DispatchWorkItem?

    func replace(with work: DispatchWorkItem) {
        lock.lock()
        let old = current
        current = work
        lock.unlock()
        old?.cancel()
    }

    func cancel() {
        lock.lock()
        let old = current
        current = nil
        lock.unlock()
        old?.cancel()
    }
}
