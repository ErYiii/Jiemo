import Accelerate
import AppKit
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit

/// 长截图采集参数
struct ScrollCaptureContext: Sendable {
    let displayID: CGDirectDisplayID
    /// 显示器在 AppKit 全局坐标中的 frame
    let screenFrameAppKit: CGRect
    let backingScale: CGFloat
    /// 选区（显示器局部顶左坐标，pt，已对齐到整像素）
    let selection: CGRect
    /// 是否以 Display P3 广色域采集（匹配「保留屏幕原色」设置与 P3 显示器）
    let usesDisplayP3: Bool
    /// 采集帧率：跟随显示器刷新率（ProMotion 120Hz），帧间重叠更多，快速轻扫也不容易滚丢
    let frameRate: Int

    init(
        displayID: CGDirectDisplayID,
        screenFrameAppKit: CGRect,
        backingScale: CGFloat,
        selection: CGRect,
        usesDisplayP3: Bool = false,
        frameRate: Int = 60
    ) {
        self.displayID = displayID
        self.screenFrameAppKit = screenFrameAppKit
        self.backingScale = backingScale
        self.selection = selection
        self.usesDisplayP3 = usesDisplayP3
        self.frameRate = min(120, max(30, frameRate))
    }

    var colorSpaceName: CFString {
        usesDisplayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB
    }

    var colorSpace: CGColorSpace {
        if usesDisplayP3, let p3 = CGColorSpace(name: CGColorSpace.displayP3) {
            return p3
        }
        return ExportService.sRGBColorSpace
    }

    var pixelWidth: Int { Int((selection.width * backingScale).rounded()) }
    var pixelHeight: Int { Int((selection.height * backingScale).rounded()) }

    /// 选区在 AppKit 全局坐标中的位置
    var selectionGlobalAppKit: CGRect {
        CGRect(
            x: screenFrameAppKit.minX + selection.minX,
            y: screenFrameAppKit.maxY - selection.maxY,
            width: selection.width,
            height: selection.height
        )
    }
}

/// 拼接方向
enum ScrollAxis: Sendable, Equatable {
    /// 纵向：向下滚动，长图向下生长
    case vertical
    /// 横向：向右滚动，长图向右生长。帧先转置（行列互换）再交给同一套拼接器，
    /// 拼接结果中的「行」对应原图的「列」，预览与成品再转置回来
    case horizontal
}

/// 推送给界面的拼接进度
struct ScrollCaptureProgress: Sendable {
    let outcome: StitchIngestOutcome
    /// 已锁定的方向；nil 表示还没发生过可识别的滚动
    let axis: ScrollAxis?
    /// 拼接空间中的图像条（横向时是转置后的）
    let tiles: [StitchTile]
    /// 成品高度（像素，含吸底栏）
    let outputPixelHeight: Int
    let hasScrolled: Bool
    let isLimitReached: Bool
}

/// 长截图帧流：持续采集选区画面并在后台串行队列上实时拼接
///
/// - 用 `SCStream` 只采集选区（`sourceRect`），按原生分辨率输出 BGRA
/// - 截墨自己的窗口（边框、提示条、预览列）整体排除在采集之外，可以放在选区附近甚至盖在选区上
/// - 拼接在采集回调所在的串行队列上同步完成，处理不过来时由系统按 `queueDepth` 丢帧，
///   不会积压、不会拖慢主线程
///
/// 线程：`stitcher` 与状态只在 `queue` 上访问，因此标为 `@unchecked Sendable`。
final class ScrollFrameStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {

    enum StreamError: LocalizedError {
        case displayUnavailable
        case firstFrameTimeout
        case selfFilterUnavailable

        var errorDescription: String? {
            switch self {
            case .displayUnavailable: return "找不到选区所在的显示器"
            case .firstFrameTimeout: return "系统录屏服务没有返回画面，请稍后重试"
            case .selfFilterUnavailable: return "无法排除截墨自身界面，请稍后重试"
            }
        }
    }

    let context: ScrollCaptureContext

    private let queue = DispatchQueue(label: "io.github.r0exper.jiemo.scroll-capture", qos: .userInteractive)
    /// 纵向拼接器：锁定为横向后释放
    private var verticalStitcher: ScrollStitcher?
    /// 横向拼接器：方向锁定前与纵向同时尝试，锁定为纵向后释放
    private var horizontalStitcher: ScrollStitcher?
    /// 已锁定的方向（只在 queue 上读写）
    private var axis: ScrollAxis?
    /// 转置目标缓冲区（横向时每帧复用；旋转后原地水平反射，无需额外 scratch 缓冲）
    private var transposeBuffer: [UInt8] = []
    private var activeStitcher: ScrollStitcher? {
        axis == .horizontal ? (horizontalStitcher ?? verticalStitcher) : (verticalStitcher ?? horizontalStitcher)
    }
    private let onProgress: @Sendable (ScrollCaptureProgress) -> Void
    private let onFailure: @Sendable (Error) -> Void

    // 以下状态只在 queue 上读写
    private var stream: SCStream?
    private var isStopped = false
    private var lastReportedOutcome: StitchIngestOutcome?

    init(
        context: ScrollCaptureContext,
        onProgress: @escaping @Sendable (ScrollCaptureProgress) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void
    ) {
        self.context = context
        self.onProgress = onProgress
        self.onFailure = onFailure
        let space = context.colorSpace
        self.verticalStitcher = ScrollStitcher(
            pixelWidth: context.pixelWidth,
            pixelHeight: context.pixelHeight,
            backingScale: context.backingScale,
            colorSpace: space
        )
        // 转置后宽高互换
        self.horizontalStitcher = ScrollStitcher(
            pixelWidth: context.pixelHeight,
            pixelHeight: context.pixelWidth,
            backingScale: context.backingScale,
            colorSpace: space
        )
        super.init()
    }

    /// 启动采集（首帧到达前返回；首帧通过 onProgress 的 `.first` 通知）
    func start() async throws {
        let content = try await CaptureService.withTimeout(CaptureService.captureTimeout) {
            UncheckedBox(try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true))
        }.value
        guard let display = content.displays.first(where: { $0.displayID == context.displayID }) else {
            throw StreamError.displayUnavailable
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var ownApps = content.applications.filter { $0.processID == ownPID }
        if ownApps.isEmpty {
            // 若在屏窗口列表暂未登记截墨，回退查询全部进程，绝不静默把自身边框/HUD 录进长图
            let fullContent = try await CaptureService.withTimeout(CaptureService.captureTimeout) {
                UncheckedBox(try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false))
            }.value
            ownApps = fullContent.applications.filter { $0.processID == ownPID }
        }
        guard !ownApps.isEmpty else {
            throw StreamError.selfFilterUnavailable
        }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

        let config = SCStreamConfiguration()
        config.sourceRect = context.selection
        config.width = context.pixelWidth
        config.height = context.pixelHeight
        config.scalesToFit = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = context.colorSpaceName
        config.showsCursor = false
        config.capturesAudio = false
        // 跟随显示器刷新率（60 / 120fps）；处理不过来时系统直接丢弃旧帧
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(context.frameRate))
        config.queueDepth = 4

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        // 启动是异步的：等待期间会话可能已被取消（准备阶段按 Esc）。
        // 取消时还拿不到 stream，所以用非阻塞异步队列检查，避免在 Swift 并发池上调用 queue.sync 阻塞线程
        let cancelledBeforeStart: Bool = await withCheckedContinuation { continuation in
            queue.async {
                guard !self.isStopped else {
                    continuation.resume(returning: true)
                    return
                }
                self.stream = stream
                continuation.resume(returning: false)
            }
        }
        guard !cancelledBeforeStart else { return }
        try await stream.startCapture()
        let cancelledDuringStart: Bool = await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.isStopped)
            }
        }
        if cancelledDuringStart {
            // 启动过程中被取消：取消时的 stopCapture 可能早于启动完成而失效，这里补停一次
            try? await stream.stopCapture()
            return
        }
        AppLogger.capture.info(
            "长截图采集已启动：\(self.context.pixelWidth, privacy: .public)×\(self.context.pixelHeight, privacy: .public) px"
        )
    }

    /// 停止采集并在后台合成成品；没有任何帧时返回 nil
    func finish() async -> CGImage? {
        let stream = await stopReceiving()
        try? await stream?.stopCapture()
        return await withCheckedContinuation { continuation in
            queue.async {
                let result: CGImage? = autoreleasepool {
                    guard let stitcher = self.activeStitcher,
                          let image = stitcher.makeImage() else {
                        return nil
                    }
                    // 合成完成立即释放瓦片与转置缓存，降低后续转置与 PNG 编码期间的内存峰值
                    stitcher.releaseWorkingMemory()
                    self.transposeBuffer.removeAll(keepingCapacity: false)
                    self.verticalStitcher = nil
                    self.horizontalStitcher = nil
                    // 横向：拼接空间是转置的，转置回来
                    return self.axis == .horizontal ? Self.transposed(image) : image
                }
                continuation.resume(returning: result)
            }
        }
    }

    /// 取消：停止采集，丢弃已拼接内容
    func cancel() async {
        let stream = await stopReceiving()
        try? await stream?.stopCapture()
        queue.async {
            self.verticalStitcher?.releaseWorkingMemory()
            self.horizontalStitcher?.releaseWorkingMemory()
            self.verticalStitcher = nil
            self.horizontalStitcher = nil
            self.transposeBuffer.removeAll(keepingCapacity: false)
        }
    }

    private func stopReceiving() async -> SCStream? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.isStopped = true
                let stream = self.stream
                self.stream = nil
                continuation.resume(returning: UncheckedBox(stream))
            }
        }.value
    }

    // MARK: - SCStreamOutput（运行在 queue 上）

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !isStopped, Self.isCompleteFrame(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard CVPixelBufferGetWidth(pixelBuffer) == context.pixelWidth,
              CVPixelBufferGetHeight(pixelBuffer) == context.pixelHeight else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }

        let outcome = ingest(base: UnsafeRawPointer(base), bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer))

        // 只在有新内容、画面在动或状态变化时通知界面，静止时主线程零开销。
        // 「移动」每帧都报：界面靠它判断画面是否还在动，只报第一帧的话，
        // 在已拼范围内往回滚再往下滚时会误报「似乎已经到底」，自动滚动回退时也会被当成停滞
        let shouldReport: Bool
        switch outcome {
        case .first, .appended, .moved:
            shouldReport = true
        default:
            shouldReport = outcome != lastReportedOutcome
        }
        lastReportedOutcome = outcome
        guard shouldReport, let stitcher = activeStitcher else { return }

        onProgress(ScrollCaptureProgress(
            outcome: outcome,
            axis: axis,
            tiles: stitcher.tiles,
            outputPixelHeight: stitcher.outputHeight,
            hasScrolled: stitcher.hasScrolled,
            isLimitReached: stitcher.isLimitReached
        ))
    }

    /// 按方向喂帧：方向未定时两种方向都试，先出现有效滚动（追加或移动）的那个方向胜出
    private func ingest(base: UnsafeRawPointer, bytesPerRow: Int) -> StitchIngestOutcome {
        switch axis {
        case .vertical:
            return verticalStitcher?.ingest(base: base, bytesPerRow: bytesPerRow) ?? .lostTrack
        case .horizontal:
            return ingestTransposed(base: base, bytesPerRow: bytesPerRow) ?? .lostTrack
        case nil:
            let vertical = verticalStitcher?.ingest(base: base, bytesPerRow: bytesPerRow) ?? .lostTrack
            if Self.isMovement(vertical) {
                axis = .vertical
                horizontalStitcher?.releaseWorkingMemory()
                horizontalStitcher = nil
                transposeBuffer.removeAll(keepingCapacity: false)
                return vertical
            }
            if let horizontal = ingestTransposed(base: base, bytesPerRow: bytesPerRow), Self.isMovement(horizontal) {
                axis = .horizontal
                verticalStitcher?.releaseWorkingMemory()
                verticalStitcher = nil
                AppLogger.capture.info("长截图方向：横向")
                return horizontal
            }
            return vertical
        }
    }

    private static func isMovement(_ outcome: StitchIngestOutcome) -> Bool {
        switch outcome {
        case .appended, .moved, .limitReached: return true
        default: return false
        }
    }

    /// 转置一帧后喂给横向拼接器
    private func ingestTransposed(base: UnsafeRawPointer, bytesPerRow: Int) -> StitchIngestOutcome? {
        guard let horizontalStitcher else { return nil }
        let width = context.pixelWidth, height = context.pixelHeight
        let destinationRowBytes = height * 4
        if transposeBuffer.count != destinationRowBytes * width {
            transposeBuffer = [UInt8](repeating: 0, count: destinationRowBytes * width)
        }
        return transposeBuffer.withUnsafeMutableBytes { destination -> StitchIngestOutcome? in
            guard let destBase = destination.baseAddress,
                  Self.transpose(
                    source: base, width: width, height: height, sourceRowBytes: bytesPerRow,
                    destination: destBase, destinationRowBytes: destinationRowBytes
                  ) else { return nil }
            return horizontalStitcher.ingest(
                base: UnsafeRawPointer(destBase), bytesPerRow: destinationRowBytes
            )
        }
    }

    // MARK: - 转置

    /// BGRA 位图转置（行列互换）：顺时针旋转 90° 再原地水平翻转（无需中间临时缓冲）。
    /// 原图右边缘 → 转置后底边（向右滚的新内容出现在底部）；原图底边（横向滚动条）→ 转置后右边缘
    static func transpose(
        source: UnsafeRawPointer, width: Int, height: Int, sourceRowBytes: Int,
        destination: UnsafeMutableRawPointer, destinationRowBytes: Int
    ) -> Bool {
        var src = vImage_Buffer(
            data: UnsafeMutableRawPointer(mutating: source),
            height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: sourceRowBytes
        )
        var dest = vImage_Buffer(
            data: destination, height: vImagePixelCount(width),
            width: vImagePixelCount(height), rowBytes: destinationRowBytes
        )
        var background: [UInt8] = [0, 0, 0, 0]
        guard vImageRotate90_ARGB8888(
            &src, &dest, UInt8(kRotate90DegreesClockwise), &background, vImage_Flags(kvImageNoFlags)
        ) == kvImageNoError else { return false }
        // vImageHorizontalReflect_ARGB8888 官方支持原地操作，省去整帧 scratch 缓冲
        return vImageHorizontalReflect_ARGB8888(&dest, &dest, vImage_Flags(kvImageNoFlags)) == kvImageNoError
    }

    /// 转置一张 CGImage（横向成品转回正常方向），保留原始色彩空间
    ///
    /// 优先直接读取 `CGDataProvider` 的 32-bit 像素字节做 vImage 转置，省去一整份源图 CGContext（可降 ~256MB 峰值内存）。
    static func transposed(_ image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        let space = image.colorSpace ?? ExportService.sRGBColorSpace
        guard let output = CGContext(
            data: nil, width: height, height: width, bitsPerComponent: 8, bytesPerRow: height * 4,
            space: space, bitmapInfo: ScrollStitcher.bitmapInfo
        ), let outputData = output.data else { return nil }

        // 零额外源缓冲快速路径：源图本身是 32-bit 4字节像素且字节序/Alpha 兼容时直接转置
        let expectedAlpha: Set<CGImageAlphaInfo> = [.premultipliedFirst, .noneSkipFirst]
        let is32Little = image.bitmapInfo.contains(.byteOrder32Little)
        if image.bitsPerComponent == 8,
           image.bitsPerPixel == 32,
           is32Little,
           expectedAlpha.contains(image.alphaInfo),
           let providerData = image.dataProvider?.data {
            let sourceRowBytes = image.bytesPerRow
            let requiredBytes = sourceRowBytes * height
            if CFDataGetLength(providerData) >= requiredBytes,
               let sourcePtr = CFDataGetBytePtr(providerData) {
                let ok = transpose(
                    source: sourcePtr, width: width, height: height, sourceRowBytes: sourceRowBytes,
                    destination: outputData, destinationRowBytes: height * 4
                )
                return ok ? output.makeImage() : nil
            }
        }

        // 兜底：其它像素格式先标准化到 BGRA 上下文再转置
        guard let source = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: space, bitmapInfo: ScrollStitcher.bitmapInfo
        ) else { return nil }
        source.interpolationQuality = .none
        source.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let sourceData = source.data else { return nil }
        let ok = transpose(
            source: sourceData, width: width, height: height, sourceRowBytes: width * 4,
            destination: outputData, destinationRowBytes: height * 4
        )
        return ok ? output.makeImage() : nil
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        AppLogger.capture.error("长截图采集中断：\(error.localizedDescription, privacy: .public)")
        queue.async {
            guard !self.isStopped else { return }
            self.isStopped = true
            self.onFailure(error)
        }
    }

    /// 只处理内容完整的帧：空闲帧（画面没变）、空白帧、挂起帧都跳过
    private static func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
            let rawStatus = attachments.first?[.status] as? Int,
            let status = SCFrameStatus(rawValue: rawStatus) else {
            return false
        }
        return status == .complete
    }
}

/// ScreenCaptureKit 对象没有标注 Sendable，但这里只做只读传递
private struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
