import CoreGraphics
import Foundation

/// 一块已拼接的图像条（长图按从上到下的顺序由若干条拼成）
///
/// 交给界面的是**预览缩略图**：成品像素留在拼接器里，界面每帧只换一张很小的图，
/// 不会把几兆的整块像素反复传给 GPU。
struct StitchTile: Sendable {
    /// 稳定编号：同一块内容生长时编号不变，预览复用同一个图层，只换图像
    let id: Int
    /// 预览缩略图（显示时拉伸到 `height` 行）
    let image: CGImage
    /// 在长图中的起始行（像素）
    let originY: Int
    /// 在长图中占的行数（像素，成品尺度）
    let height: Int
}

/// 喂入一帧后的结果
enum StitchIngestOutcome: Equatable, Sendable {
    /// 第一帧，长图初始化为整帧
    case first
    /// 画面没有滚动
    case unchanged
    /// 向下滚出了新内容，追加了若干行
    case appended(rows: Int)
    /// 发生了滚动，但仍在已拼接范围内（往回滚，或滚回原处）
    case moved
    /// 与参考帧对不上（滚得太快），本帧被丢弃，等待重新对齐
    case lostTrack
    /// 已达长度上限，不再追加
    case limitReached
}

/// 长截图拼接器
///
/// 坐标模型：把页面看成一条无限长的「内容坐标」，每一帧对应其中一段。
/// - `position`：参考帧顶部在内容坐标中的位置，每次对齐后累加位移
/// - `coveredHeight`：已拼接的主体高度；新帧底部超过它才追加超出的那部分
/// - `coveredTop`：已拼接主体的上边界；往上滚过起点时，帧顶部超出它的部分补在长图顶部
///
/// 所以来回滚动不会把图拼乱：在已拼接范围内往回滚只移动 `position`，不追加任何东西；
/// 从页面中间开始截、再往上滚，长图会向上生长（内容坐标可以是负数）。
///
/// 固定栏处理：
/// - 吸顶栏只保留首帧里的那一份：第一次滚动时把首帧拆成「顶栏 + 主体」，
///   往下追加的行来自帧的下半部分，往上补的行插在顶栏与原主体之间，都不会重复顶栏
/// - 吸底栏在第一次滚动时确定高度，主体不含它，完成时把最后一帧的吸底栏接在末尾
///
/// 成品自上而下：吸顶栏（首帧）→ 主体 `coveredTop..<coveredHeight` → 吸底栏（最前沿一帧）
///
/// 存储：主体按最多 512 行一块保存紧凑像素，新行原地追加进最后一块，不重建图像；
/// 每块同时维护一份盒式缩小的预览缩略图（增量计算，只算新进来的几行），界面每帧只换一张几十 KB 的小图。
/// 成品在完成时一次性按行复制进位图，不经过任何重采样。
///
/// 全局重新对齐：滚得太快对不上参考帧时，用已拼主体所有行的签名找当前画面的位置。
/// 用户往回滚到已拼范围内的**任何地方**都能立刻接上，不必回到断开的那一屏。
///
/// 滚动条残留：右边缘窄列由 `ScrollbarResidueCleaner` 多帧投票，合成成品时替换成干净的像素。
///
/// 橡皮筋回弹：触控板滚到页面尽头时内容会被拉过头、露出一段纯色背景再弹回去。
/// 拉过头的那几帧与正常滚动无法区分，纯色背景会被追加进长图。合成时把首尾「最后一帧之外、
/// 且整行纯色」的那一段裁掉：最后一帧停在哪里，长图就到哪里，不会多出一截空白。
///
/// 线程：非线程安全，只能在一个串行队列上使用。
final class ScrollStitcher {

    let pixelWidth: Int
    let pixelHeight: Int
    let maxOutputHeight: Int
    let colorSpace: CGColorSpace
    /// 预览缩略图的缩小倍数（宽高同倍，k × k 像素平均成 1 个）
    let thumbnailFactor: Int
    /// 预览缩略图宽度（像素）
    let thumbnailWidth: Int

    /// 吸底栏超过帧高的这个比例时，视为碰巧相同的空白内容而不是固定栏
    static let maximumFixedBottomRatio = 0.25
    /// 长图位图预算：合成成品时整张图需要一次性放进内存
    static let outputByteBudget = 256 * 1024 * 1024
    static let absoluteMaxHeight = 60_000
    /// 每块图像条最多的行数：每帧新增的几十行先并入最后一块，避免图层数随帧数增长
    static let tileChunkRows = 512
    /// 全局重新对齐：候选位置至少要有这么多锚点票，逐行验证的重叠至少这么多行
    static let relockMinimumVotes = 8
    static let relockMinimumOverlap = 48
    /// 签名索引里「出现过不止一次」的标记
    private static let duplicateRow = Int.min

    private let band: Range<Int>
    private let bytesPerTightRow: Int

    private var reference: [UInt64]?
    /// 上一帧的水平三栏子带签名（仅在整行因固定侧边栏对齐失败时用作容错）
    private var referenceSegments: [[UInt64]] = []
    private var position = 0
    /// 已拼接主体的下边界（内容坐标，不含）
    private var coveredHeight = 0
    /// 已拼接主体的上边界（内容坐标）；第一次滚动后等于吸顶栏高度，往上补内容时变小，可为负
    private var coveredTop = 0
    /// 吸顶栏高度（第一次滚动时确定）
    private var headerHeight = 0
    /// 吸顶栏像素（首帧顶部）
    private var header: PixelChunk?
    /// 主体像素块，自上而下（originY 为内容坐标）
    private var chunks: [PixelChunk] = []
    /// 最下面一块还没满，往下的新内容并入它
    private var isBottomChunkOpen = false
    /// 最上面一块还没满，往上补的内容并入它
    private var isTopChunkOpen = false
    /// 吸底栏高度：nil 表示还没发生过滚动、尚未确定
    private var fixedBottom: Int?
    private var footer: Data?
    private var nextTileID = 0
    /// 最近一次对齐得到的吸顶栏高度（静止帧沿用）
    private var lastFixedTop = 0
    private let residueCleaner: ScrollbarResidueCleaner
    /// 主体末尾连续纯色行的起点（内容坐标）；nil 表示最后一行不是纯色。只统计首帧之后追加的行
    private var trailingUniformStart: Int?
    /// 主体开头连续纯色行的终点（内容坐标，不含）；nil 表示第一行不是纯色。只统计往上补进来的行
    private var leadingUniformEnd: Int?
    /// 最近一次对齐时的位置与吸顶栏高度：合成时据此判断最后一帧停在哪里
    private var lastAlignedPosition = 0
    /// 主体每一行的签名（下标 0 对应内容坐标 `coveredTop`），全局重新对齐时逐行验证用
    private var bodySignatures: [UInt64] = []
    /// 签名 → 内容行；同一签名出现多次的记为 `duplicateRow`，不作锚点
    private var signatureRows: [UInt64: Int] = [:]
    /// 缩略图纵向累加的复用缓冲（UInt32 防止极宽长图 k > 257 时累加溢出）
    private var rowAccumulator: [UInt32] = []

    private(set) var isLimitReached = false
    /// 全局重新对齐成功的次数（测试与日志用）
    private(set) var relockCount = 0

    /// 预览图像条（originY 为成品坐标，自上而下连续，不含吸底栏）
    var tiles: [StitchTile] {
        let shift = headerHeight - coveredTop
        var result: [StitchTile] = []
        result.reserveCapacity(chunks.count + 1)
        if let header, let image = header.preview {
            result.append(StitchTile(id: header.id, image: image, originY: 0, height: header.rows))
        }
        for chunk in chunks {
            guard let image = chunk.preview else { continue }
            result.append(StitchTile(id: chunk.id, image: image, originY: chunk.originY + shift, height: chunk.rows))
        }
        return result
    }

    /// 是否已经发生过至少一次有效滚动
    var hasScrolled: Bool { fixedBottom != nil }

    /// 成品高度（吸顶栏 + 主体 + 吸底栏）
    var outputHeight: Int { headerHeight + (coveredHeight - coveredTop) + (fixedBottom ?? 0) }

    /// 往上补进来的行数（测试与日志用）
    var prependedRows: Int { max(0, headerHeight - coveredTop) }

    /// - Parameter previewPixelWidth: 预览缩略图的目标宽度（像素）；缺省按预览列宽度与缩放倍数计算
    init(
        pixelWidth: Int,
        pixelHeight: Int,
        backingScale: CGFloat,
        colorSpace: CGColorSpace,
        maxOutputHeight: Int? = nil,
        previewPixelWidth: Int? = nil
    ) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.colorSpace = colorSpace
        let band = RowSignature.sampleBand(pixelWidth: pixelWidth, backingScale: backingScale)
        self.band = band
        self.bytesPerTightRow = pixelWidth * 4
        // 滚动条修补列宽独立限定在右边缘约 18pt（仅在取样带未退回整行时启用），
        // 避免 4K/5K 宽选区把 6%（可达 250px+）的右侧正文误当滚动条篡改
        let scrollbarWidth = Int((18 * max(backingScale, 1)).rounded())
        let residueLower = max(band.upperBound, pixelWidth - scrollbarWidth)
        self.residueCleaner = ScrollbarResidueCleaner(
            columns: band.upperBound < pixelWidth && band.count < pixelWidth && residueLower < pixelWidth
                ? residueLower..<pixelWidth
                : 0..<0
        )
        let budgetHeight = Self.outputByteBudget / max(1, pixelWidth * 4)
        self.maxOutputHeight = max(
            pixelHeight,
            maxOutputHeight ?? min(Self.absoluteMaxHeight, budgetHeight)
        )
        // 预览列内宽 × 缩放倍数就够清晰；整数倍缩小，盒式平均不产生摩尔纹
        let previewInner = ScrollCaptureLayout.previewColumnWidth - ScrollCaptureLayout.previewPadding * 2
        let target = max(1, previewPixelWidth ?? Int((previewInner * max(backingScale, 1)).rounded()))
        let factor = max(1, pixelWidth / target)
        self.thumbnailFactor = factor
        self.thumbnailWidth = max(1, pixelWidth / factor)
    }

    /// 喂入一帧 BGRA 位图（尺寸必须与初始化时一致）
    func ingest(base: UnsafeRawPointer, bytesPerRow: Int) -> StitchIngestOutcome {
        let segmented = RowSignature.hashRowsSegmented(
            base: base,
            height: pixelHeight,
            bytesPerRow: bytesPerRow,
            band: band
        )
        let signature = segmented.full

        guard let previous = reference else {
            reference = signature
            referenceSegments = segmented.segments
            coveredHeight = pixelHeight
            let data = copyRows(base: base, bytesPerRow: bytesPerRow, rows: 0..<pixelHeight)
            chunks = [makeChunk(data: data, rows: pixelHeight, originY: 0, growsUpward: false)]
            bodySignatures = signature
            rebuildSignatureIndex()
            residueCleaner.observe(
                base: base, bytesPerRow: bytesPerRow, frameRows: 0..<pixelHeight, contentOrigin: 0,
                coveredRange: coveredTop..<coveredHeight, appendedRanges: [0..<pixelHeight],
                isQuiet: false, isTrusted: true
            )
            return .first
        }

        // 发生过滚动后，滚动区域已知：变化区域占满它就是滚丢了，不能当作原地变化
        let knownScrollArea: Range<Int>? = fixedBottom.map { bottom in
            lastFixedTop..<max(lastFixedTop, pixelHeight - bottom)
        }
        var match = ScrollOffsetEstimator.estimate(
            previous: previous, current: signature, knownScrollArea: knownScrollArea
        )
        // 整行对不上时，尝试三栏子带容错：选区含左侧/右侧固定侧边栏（文档站目录、微信、IDE）时，
        // 侧边栏不动而正文区在滚，单看移动子带即可精确识别位移
        if match == .noMatch,
           referenceSegments.count == segmented.segments.count,
           !segmented.segments.isEmpty,
           let segmentEstimate = Self.estimateFromSegments(
               previous: referenceSegments,
               current: segmented.segments,
               knownScrollArea: knownScrollArea
           ) {
            match = .shifted(segmentEstimate)
        }

        switch match {
        case .unchanged:
            // 原地变化（光标、动画）也更新参考帧，后续比较更贴近当前画面
            reference = signature
            referenceSegments = segmented.segments
            // 静止帧（滚动条淡出过程）同步刷新最前沿吸底栏，避免底栏残留滑块
            let bottomBand = fixedBottom ?? 0
            if bottomBand > 0, position + pixelHeight - bottomBand >= coveredHeight {
                footer = copyRows(
                    base: base,
                    bytesPerRow: bytesPerRow,
                    rows: (pixelHeight - bottomBand)..<pixelHeight
                )
            }
            // 静止帧（滚动条淡出过程）也参与投票：最后一屏靠它取到干净的边缘
            residueCleaner.observe(
                base: base, bytesPerRow: bytesPerRow,
                frameRows: lastFixedTop..<max(lastFixedTop, pixelHeight - bottomBand),
                contentOrigin: position, coveredRange: coveredTop..<coveredHeight,
                appendedRanges: [], isQuiet: true
            )
            return .unchanged

        case .noMatch:
            // 和参考帧对不上：在整条已拼内容里找当前画面，找到就直接接上
            if let located = relocate(signature) {
                relockCount += 1
                AppLogger.capture.debug("长截图重新对齐：位移 \(located - self.position, privacy: .public) 行")
                return applyShift(
                    ScrollEstimate(
                        offset: located - position,
                        fixedTop: lastFixedTop,
                        fixedBottom: fixedBottom ?? 0,
                        agreement: 1
                    ),
                    signature: signature, segments: segmented.segments, base: base, bytesPerRow: bytesPerRow
                )
            }
            // 保留旧参考帧：用户往回滚到有重叠的位置就能接上
            return .lostTrack

        case .shifted(let estimate):
            return applyShift(estimate, signature: signature, segments: segmented.segments, base: base, bytesPerRow: bytesPerRow)
        }
    }

    /// 整行因固定侧边栏对不上时，在 3 个水平子带中择优识别移动区域的滚动位移
    private static func estimateFromSegments(
        previous: [[UInt64]],
        current: [[UInt64]],
        knownScrollArea: Range<Int>?
    ) -> ScrollEstimate? {
        var estimates: [ScrollEstimate] = []
        var unchangedCount = 0
        for idx in 0..<previous.count {
            switch ScrollOffsetEstimator.estimate(
                previous: previous[idx],
                current: current[idx],
                knownScrollArea: knownScrollArea
            ) {
            case .shifted(let estimate):
                estimates.append(estimate)
            case .unchanged:
                unchangedCount += 1
            case .noMatch:
                break
            }
        }
        // 至少有一栏确实在滚，且其余栏要么静止（固定侧边栏）要么滚出相同位移
        guard !estimates.isEmpty else { return nil }
        if estimates.count >= 2 {
            // 两栏位移一致直接采纳，置信度极高
            for i in 0..<estimates.count {
                for j in (i + 1)..<estimates.count where estimates[i].offset == estimates[j].offset {
                    return estimates[i].agreement >= estimates[j].agreement ? estimates[i] : estimates[j]
                }
            }
        }
        // 仅有一栏在滚（例如大侧边栏 + 窄正文，或正文 + 动图）：要求至少存在静止边栏且吻合率达标准阈值
        guard unchangedCount >= 1 else { return nil }
        return estimates
            .filter { $0.agreement >= ScrollOffsetEstimator.requiredAgreement }
            .max { $0.agreement < $1.agreement }
    }

    /// 按对齐结果移动视口，补上新露出来的内容
    private func applyShift(
        _ estimate: ScrollEstimate,
        signature: [UInt64],
        segments: [[UInt64]],
        base: UnsafeRawPointer,
        bytesPerRow: Int
    ) -> StitchIngestOutcome {
        reference = signature
        referenceSegments = segments
        position += estimate.offset
        lastAlignedPosition = position
        establishFixedBarsIfNeeded(
            top: estimate.fixedTop,
            bottom: estimate.fixedBottom,
            base: base,
            bytesPerRow: bytesPerRow
        )
        let bottomBand = fixedBottom ?? 0
        // 吸底栏只取「最前沿」那一帧的：它紧接在已拼接主体之后，内容才连续
        if bottomBand > 0, position + pixelHeight - bottomBand >= coveredHeight {
            footer = copyRows(
                base: base,
                bytesPerRow: bytesPerRow,
                rows: (pixelHeight - bottomBand)..<pixelHeight
            )
        }
        lastFixedTop = estimate.fixedTop
        let topBefore = coveredTop
        let coveredBefore = coveredHeight
        let prepend = prependNewContent(
            base: base,
            bytesPerRow: bytesPerRow,
            signature: signature,
            currentFixedTop: estimate.fixedTop,
            bottomBand: bottomBand
        )
        var outcome = appendNewContent(base: base, bytesPerRow: bytesPerRow, signature: signature, bottomBand: bottomBand)
        if prepend.rows > 0 {
            if case .appended(let rows) = outcome {
                outcome = .appended(rows: rows + prepend.rows)
            } else {
                outcome = .appended(rows: prepend.rows)
            }
        } else if prepend.hitLimit, outcome == .moved {
            outcome = .limitReached
        }
        var appendedRanges: [Range<Int>] = []
        if coveredTop < topBefore {
            appendedRanges.append(coveredTop..<topBefore)
        }
        if coveredBefore < coveredHeight {
            appendedRanges.append(coveredBefore..<coveredHeight)
        }
        residueCleaner.observe(
            base: base, bytesPerRow: bytesPerRow,
            frameRows: estimate.fixedTop..<max(estimate.fixedTop, pixelHeight - bottomBand),
            contentOrigin: position, coveredRange: coveredTop..<coveredHeight,
            appendedRanges: appendedRanges, isQuiet: false
        )
        return outcome
    }

    /// 合成最终长图（像素级逐行复制，不做任何缩放与颜色转换）
    func makeImage() -> CGImage? {
        let body = trimmedBodyRange
        let bottomBand = fixedBottom ?? 0
        let total = headerHeight + body.count + bottomBand
        guard total > 0, header != nil || !chunks.isEmpty else { return nil }
        if body != coveredTop..<coveredHeight {
            AppLogger.capture.info(
                "长截图裁掉回弹空白：顶部 \(body.lowerBound - self.coveredTop, privacy: .public) 行，底部 \(self.coveredHeight - body.upperBound, privacy: .public) 行"
            )
        }
        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: total,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: Self.bitmapInfo
        ), let destination = context.data else { return nil }
        // 位图内存第 0 行是图像顶部
        let rowBytes = context.bytesPerRow
        func copy(_ data: Data, fromRow: Int, count: Int, toRow: Int) {
            guard count > 0 else { return }
            data.withUnsafeBytes { buffer in
                guard let source = buffer.baseAddress else { return }
                for index in 0..<count {
                    memcpy(
                        destination.advanced(by: (toRow + index) * rowBytes),
                        source.advanced(by: (fromRow + index) * bytesPerTightRow),
                        bytesPerTightRow
                    )
                }
            }
        }
        if let header {
            copy(header.data, fromRow: 0, count: min(header.rows, headerHeight), toRow: 0)
        }
        // 主体：内容坐标 body.lowerBound 对应成品第 headerHeight 行；裁掉的部分不复制
        let shift = headerHeight - body.lowerBound
        for chunk in chunks {
            let lower = max(chunk.originY, body.lowerBound)
            let upper = min(chunk.originY + chunk.rows, body.upperBound)
            guard lower < upper else { continue }
            chunk.copyRows(
                fromLocalRow: lower - chunk.originY,
                count: upper - lower,
                tightRowBytes: bytesPerTightRow,
                toDestination: destination,
                destinationRowBytes: rowBytes,
                destinationStartRow: lower + shift
            )
        }
        if let footer, bottomBand > 0 {
            copy(footer, fromRow: 0, count: bottomBand, toRow: total - bottomBand)
        }
        applyResiduePatches(to: context, body: body)
        return context.makeImage()
    }

    /// 成品实际使用的主体范围（内容坐标）：去掉首尾回弹露出的纯色空白
    ///
    /// 只裁「最后一帧视口之外」且与视口相接的纯色段：仍在屏幕上的行一定是页面本身的内容。
    var trimmedBodyRange: Range<Int> {
        var top = coveredTop
        var bottom = coveredHeight
        guard hasScrolled else { return top..<bottom }
        // 视口上沿只认首帧确定的吸顶栏：逐帧的 fixedTop 会把碰巧相同的纯色行也算进去，用它会误裁真实内容
        let viewportTop = lastAlignedPosition + headerHeight
        let viewportBottom = lastAlignedPosition + pixelHeight - (fixedBottom ?? 0)
        // 只在最后一帧正好停在纯色段边上时裁（回弹后停在页面尽头的样子）；
        // 中途往反方向滚走了，那段纯色就是页面本身的留白，保留
        if let start = trailingUniformStart, viewportBottom >= start, viewportBottom < bottom {
            bottom = max(viewportBottom, top + 1)
        }
        if let end = leadingUniformEnd, viewportTop <= end, viewportTop > top {
            top = min(viewportTop, bottom - 1)
        }
        return top..<bottom
    }

    /// 把右边缘窄列替换成投票选出的干净像素（直接写位图内存：位图第 0 行是图像顶部）
    private func applyResiduePatches(to context: CGContext, body: Range<Int>) {
        let patches = residueCleaner.resolve()
        AppLogger.capture.info("长截图滚动条残留修补 \(patches.count, privacy: .public) 行")
        if ProcessInfo.processInfo.environment["JIEMO_AUTOSCROLL_DEBUG"] == "1" {
            print("滚动条残留修补 \(patches.count) 行")
        }
        guard !patches.isEmpty, let data = context.data else { return }
        let rowBytes = context.bytesPerRow
        let columnOffset = residueCleaner.columns.lowerBound * 4
        // 内容坐标 → 成品行号：主体从吸顶栏下方开始
        let shift = headerHeight - body.lowerBound
        for (row, pixels) in patches where body.contains(row) {
            pixels.withUnsafeBytes { source in
                guard let source = source.baseAddress else { return }
                memcpy(data.advanced(by: (row + shift) * rowBytes + columnOffset), source, pixels.count)
            }
        }
    }

    /// 修补了多少行（测试与日志用）
    var residuePatchCount: Int { residueCleaner.patches.count }

    /// 成品合成完毕后释放中间像素与索引，降低后续转置/导出阶段的内存峰值
    func releaseWorkingMemory() {
        reference = nil
        referenceSegments.removeAll(keepingCapacity: false)
        header = nil
        chunks.removeAll(keepingCapacity: false)
        footer = nil
        isBottomChunkOpen = false
        isTopChunkOpen = false
        bodySignatures.removeAll(keepingCapacity: false)
        signatureRows.removeAll(keepingCapacity: false)
    }

    // MARK: - 内部

    static let bitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    /// 吸顶栏超过帧高的这个比例时，不当作固定栏（往上补内容时从帧顶开始取）
    static let maximumFixedTopRatio = 0.5

    /// 第一次滚动时确定吸顶 / 吸底栏高度：首帧裁掉吸底栏，再拆成「顶栏 + 主体」
    private func establishFixedBarsIfNeeded(
        top detectedTop: Int,
        bottom detectedBottom: Int,
        base: UnsafeRawPointer,
        bytesPerRow: Int
    ) {
        guard fixedBottom == nil else { return }
        let limit = Int(Double(pixelHeight) * Self.maximumFixedBottomRatio)
        let bottomBand = detectedBottom <= limit ? detectedBottom : 0
        fixedBottom = bottomBand
        guard let first = chunks.first else { return }
        let bodyHeight = pixelHeight - bottomBand
        if bottomBand > 0 {
            coveredHeight = bodyHeight
            residueCleaner.discard(rowsFrom: bodyHeight)
            // 立即保存首帧吸底栏：即使首次滚动方向向上（position < 0），成品也不会丢失底栏留下透明空洞
            footer = copyRows(
                base: base,
                bytesPerRow: bytesPerRow,
                rows: bodyHeight..<pixelHeight
            )
        }
        let topLimit = Int(Double(pixelHeight) * Self.maximumFixedTopRatio)
        let headerRows = detectedTop <= topLimit && detectedTop < bodyHeight ? detectedTop : 0
        let rowBytes = bytesPerTightRow
        if headerRows > 0 {
            headerHeight = headerRows
            coveredTop = headerRows
            header = makeChunk(
                data: Data(first.data[0..<(headerRows * rowBytes)]),
                rows: headerRows, originY: 0, growsUpward: false
            )
            chunks[0] = makeChunk(
                data: Data(first.data[(headerRows * rowBytes)..<(bodyHeight * rowBytes)]),
                rows: bodyHeight - headerRows, originY: headerRows, growsUpward: false
            )
        } else if bottomBand > 0 {
            chunks[0] = makeChunk(
                data: Data(first.data[0..<(bodyHeight * rowBytes)]),
                rows: bodyHeight, originY: 0, growsUpward: false
            )
        }
        // 签名只保留主体（首帧时下标与内容坐标一致）
        if coveredTop != 0 || coveredHeight != bodySignatures.count {
            bodySignatures = Array(bodySignatures[coveredTop..<coveredHeight])
            rebuildSignatureIndex()
        }
    }

    /// 往上滚过已拼接范围的上边界：把帧中位于上边界之上的主体行补到长图顶部
    /// - Returns: 补进来的行数与是否撞到长度上限
    private func prependNewContent(
        base: UnsafeRawPointer,
        bytesPerRow: Int,
        signature: [UInt64],
        currentFixedTop: Int,
        bottomBand: Int
    ) -> (rows: Int, hitLimit: Bool) {
        // 帧中主体从吸顶栏下方开始（同时规避滚动后才动态出现的吸顶栏，避免重复拼进正文）
        let dynamicTopLimit = Int(Double(pixelHeight) * Self.maximumFixedTopRatio)
        var effectiveFixedTop = currentFixedTop <= dynamicTopLimit ? currentFixedTop : 0
        // 两帧顶部碰巧相同的纯色行（页面开头的留白）不是吸顶栏：不剔掉的话，滚到页面最顶端时
        // 这几行永远补不进来。吸顶栏下沿的纯色行一并算作内容，最多多出几行同色背景
        while effectiveFixedTop > headerHeight,
              isUniformRow(base.advanced(by: (effectiveFixedTop - 1) * bytesPerRow)) {
            effectiveFixedTop -= 1
        }
        let frameStart = max(headerHeight, effectiveFixedTop)
        var end = min(pixelHeight - bottomBand, coveredTop - position)
        guard position + frameStart < coveredTop, frameStart < end else { return (0, false) }
        guard !isLimitReached else { return (0, true) }
        let remaining = maxOutputHeight - outputHeight
        guard remaining > 0 else {
            isLimitReached = true
            return (0, true)
        }
        // 超出上限时保留紧挨上边界的那部分，保证连续
        var start = frameStart
        if end - start > remaining {
            start = end - remaining
            isLimitReached = true
        }
        end = max(start, end)
        let rows = end - start
        guard rows > 0 else { return (0, isLimitReached) }
        let strip = copyRows(base: base, bytesPerRow: bytesPerRow, rows: start..<end)
        let newTop = coveredTop - rows
        if isTopChunkOpen, let first = chunks.first, first.rows + rows <= Self.tileChunkRows {
            // 并入最上面那块：新行在前
            prependRows(strip, count: rows, to: first)
        } else {
            chunks.insert(makeChunk(data: strip, rows: rows, originY: newTop, growsUpward: true), at: 0)
            isTopChunkOpen = rows < Self.tileChunkRows
        }
        // 签名：新行插在最前面
        bodySignatures.insert(contentsOf: signature[start..<end], at: 0)
        for (index, hash) in signature[start..<end].enumerated() {
            indexSignature(hash, row: newTop + index)
        }
        // 这些内容坐标在首帧里是吸顶栏的像素，残留修补里关于它们的记录作废
        residueCleaner.discard(rows: newTop..<coveredTop)
        // 开头连续纯色行：新行全是纯色就与原来的连成一段，否则截止到第一条非纯色行
        let firstSolid = firstNonUniformRow(in: strip, rows: rows)
        if firstSolid == rows {
            leadingUniformEnd = leadingUniformEnd ?? coveredTop
        } else {
            leadingUniformEnd = firstSolid > 0 ? newTop + firstSolid : nil
        }
        coveredTop = newTop
        return (rows, isLimitReached)
    }

    private func appendNewContent(
        base: UnsafeRawPointer,
        bytesPerRow: Int,
        signature: [UInt64],
        bottomBand: Int
    ) -> StitchIngestOutcome {
        let frameBodyEnd = pixelHeight - bottomBand
        let newBottom = position + frameBodyEnd
        guard newBottom > coveredHeight else { return .moved }
        guard !isLimitReached else { return .limitReached }

        // 本帧中第一条尚未拼接的行
        let start = max(0, coveredHeight - position)
        var end = frameBodyEnd
        guard start < end else { return .moved }

        let remaining = maxOutputHeight - outputHeight
        guard remaining > 0 else {
            isLimitReached = true
            return .limitReached
        }
        if end - start > remaining {
            end = start + remaining
            isLimitReached = true
        }

        let rows = end - start
        let strip = copyRows(base: base, bytesPerRow: bytesPerRow, rows: start..<end)
        if isBottomChunkOpen, let last = chunks.last, last.rows + rows <= Self.tileChunkRows {
            // 并入最后一块：原地追加，只补算缩略图新增的几行
            appendRows(strip, count: rows, to: last)
        } else {
            let chunk = makeChunk(data: strip, rows: rows, originY: coveredHeight, growsUpward: false)
            chunk.data.reserveCapacity(Self.tileChunkRows * bytesPerTightRow)
            chunks.append(chunk)
            isBottomChunkOpen = rows < Self.tileChunkRows
        }
        bodySignatures.append(contentsOf: signature[start..<end])
        for (index, hash) in signature[start..<end].enumerated() {
            indexSignature(hash, row: coveredHeight + index)
        }
        // 末尾连续纯色行：从后往前数新行里的纯色段，全是纯色就接上原来的那段
        let solidTail = uniformTailCount(in: strip, rows: rows)
        if solidTail == rows {
            trailingUniformStart = trailingUniformStart ?? coveredHeight
        } else {
            trailingUniformStart = solidTail > 0 ? coveredHeight + rows - solidTail : nil
        }
        coveredHeight += rows
        return .appended(rows: rows)
    }

    // MARK: - 全局重新对齐

    /// 在整条已拼主体里找当前画面：返回当前帧顶部对应的内容坐标，找不到返回 nil
    ///
    /// 只用在整条主体里唯一的行签名投票，再对重叠区逐行验证（与相邻帧对齐的吻合率要求相同），
    /// 大片重复内容（空行、列表分隔线）不会把画面对到错误的位置
    private func relocate(_ signature: [UInt64]) -> Int? {
        guard hasScrolled, !signatureRows.isEmpty, signature.count == pixelHeight else { return nil }
        let top = min(max(headerHeight, lastFixedTop), pixelHeight / 2)
        let bottom = pixelHeight - (fixedBottom ?? 0)
        guard bottom - top >= Self.relockMinimumOverlap else { return nil }
        var votes: [Int: Int] = [:]
        for index in top..<bottom {
            guard let row = signatureRows[signature[index]], row != Self.duplicateRow else { continue }
            votes[row - index, default: 0] += 1
        }
        let candidates = votes
            .filter { $0.value >= Self.relockMinimumVotes }
            .sorted { $0.value > $1.value }
            .prefix(3)
        for (candidate, _) in candidates {
            // 帧第 i 行 ↔ 内容第 candidate + i 行；只验证落在已拼主体里的部分
            let start = max(top, coveredTop - candidate)
            let end = min(bottom, coveredHeight - candidate)
            let overlap = end - start
            guard overlap >= Self.relockMinimumOverlap else { continue }
            var matched = 0
            for index in start..<end where bodySignatures[candidate + index - coveredTop] == signature[index] {
                matched += 1
            }
            if Double(matched) >= Double(overlap) * ScrollOffsetEstimator.requiredAgreement {
                return candidate
            }
        }
        return nil
    }

    private func indexSignature(_ hash: UInt64, row: Int) {
        if let existing = signatureRows[hash] {
            if existing != row { signatureRows[hash] = Self.duplicateRow }
        } else {
            signatureRows[hash] = row
        }
    }

    private func rebuildSignatureIndex() {
        signatureRows.removeAll(keepingCapacity: true)
        signatureRows.reserveCapacity(bodySignatures.count)
        for (index, hash) in bodySignatures.enumerated() {
            indexSignature(hash, row: coveredTop + index)
        }
    }

    // MARK: - 像素块与预览缩略图

    /// 一块主体像素（紧凑 BGRA 行）与它的预览缩略图
    ///
    /// 缩略图把 k 行 × k 列平均成一个像素。完整的 k 行组存进 `thumbnail`，只在新行进来时补算；
    /// 不足 k 行的那一组每次现算（向下生长的块在底部，向上生长的块在顶部）。
    ///
    /// 向上生长优化：`reversedSegments` 按「从旧到新（即自底向上）」尾部追加各段，
    /// 每帧往上补内容只做 O(新增行数) 的追加，彻底消除 O(N²) 整块拷贝。
    private final class PixelChunk {
        let id: Int
        var originY: Int
        var rows: Int
        /// 向下生长块使用的连续像素缓冲
        var data: Data
        /// 向上生长块使用的分片像素（元素自底向上排列，每片内部行为自顶向下）
        var reversedSegments: [(data: Data, rows: Int)] = []
        /// 向上生长块顶部尚未凑满一个 k 行组的余量行（自顶向下，最多 k - 1 行）
        var upwardPendingTop = Data()
        var upwardPendingTopRows = 0
        let growsUpward: Bool
        var thumbnail = Data()
        var preview: CGImage?

        init(id: Int, originY: Int, rows: Int, data: Data, growsUpward: Bool) {
            self.id = id
            self.originY = originY
            self.rows = rows
            self.growsUpward = growsUpward
            if growsUpward {
                self.data = Data()
                self.reversedSegments = [(data, rows)]
            } else {
                self.data = data
            }
        }

        /// 将本块局部行区间 `[fromLocalRow, fromLocalRow + count)` 逐行复制到目标位图
        func copyRows(
            fromLocalRow: Int,
            count: Int,
            tightRowBytes: Int,
            toDestination destination: UnsafeMutableRawPointer,
            destinationRowBytes: Int,
            destinationStartRow: Int
        ) {
            guard count > 0 else { return }
            if !growsUpward {
                data.withUnsafeBytes { buffer in
                    guard let source = buffer.baseAddress else { return }
                    for index in 0..<count {
                        memcpy(
                            destination.advanced(by: (destinationStartRow + index) * destinationRowBytes),
                            source.advanced(by: (fromLocalRow + index) * tightRowBytes),
                            tightRowBytes
                        )
                    }
                }
                return
            }
            // reversedSegments 逆序即自顶向下排列
            let targetStart = fromLocalRow
            let targetEnd = fromLocalRow + count
            var segTop = 0
            for segment in reversedSegments.reversed() {
                let segBottom = segTop + segment.rows
                let overlapStart = max(targetStart, segTop)
                let overlapEnd = min(targetEnd, segBottom)
                if overlapStart < overlapEnd {
                    let localInSeg = overlapStart - segTop
                    let copyCount = overlapEnd - overlapStart
                    let destRowBase = destinationStartRow + (overlapStart - targetStart)
                    segment.data.withUnsafeBytes { buffer in
                        guard let source = buffer.baseAddress else { return }
                        for index in 0..<copyCount {
                            memcpy(
                                destination.advanced(by: (destRowBase + index) * destinationRowBytes),
                                source.advanced(by: (localInSeg + index) * tightRowBytes),
                                tightRowBytes
                            )
                        }
                    }
                }
                segTop = segBottom
                if segTop >= targetEnd { break }
            }
        }
    }

    private func makeChunk(data: Data, rows: Int, originY: Int, growsUpward: Bool) -> PixelChunk {
        let chunk = PixelChunk(id: takeTileID(), originY: originY, rows: rows, data: data, growsUpward: growsUpward)
        let groups = rows / thumbnailFactor
        let offset = growsUpward ? rows % thumbnailFactor : 0
        chunk.thumbnail = thumbnailRows(of: data, groups: (0..<groups).map { group in
            (offset + group * thumbnailFactor)..<(offset + (group + 1) * thumbnailFactor)
        })
        if growsUpward, offset > 0 {
            chunk.upwardPendingTop = Data(data[0..<(offset * bytesPerTightRow)])
            chunk.upwardPendingTopRows = offset
        }
        refreshPreview(chunk)
        return chunk
    }

    /// 向下生长的块追加新行
    private func appendRows(_ strip: Data, count: Int, to chunk: PixelChunk) {
        let k = thumbnailFactor
        let oldGroups = chunk.rows / k
        chunk.data.append(strip)
        chunk.rows += count
        let newGroups = chunk.rows / k
        if newGroups > oldGroups {
            chunk.thumbnail.append(thumbnailRows(of: chunk.data, groups: (oldGroups..<newGroups).map { group in
                (group * k)..<((group + 1) * k)
            }))
        }
        refreshPreview(chunk)
    }

    /// 向上生长的块在顶部插入新行（O(新增行数) 追加，不再整块拷贝；缩略图从块底部对齐）
    private func prependRows(_ strip: Data, count: Int, to chunk: PixelChunk) {
        let k = thumbnailFactor
        chunk.reversedSegments.append((strip, count))
        chunk.rows += count
        chunk.originY -= count

        // 把新行与之前顶部不足 k 行的余量拼在一起（规模极小：新增行数 + < k 行）
        var combined = strip
        if chunk.upwardPendingTopRows > 0 {
            combined.append(chunk.upwardPendingTop)
        }
        let combinedRows = count + chunk.upwardPendingTopRows
        let completedGroups = combinedRows / k
        let newRemainder = combinedRows % k
        if completedGroups > 0 {
            var added = thumbnailRows(of: combined, groups: (0..<completedGroups).map { group in
                (newRemainder + group * k)..<(newRemainder + (group + 1) * k)
            })
            added.append(chunk.thumbnail)
            chunk.thumbnail = added
        }
        if newRemainder > 0 {
            chunk.upwardPendingTop = Data(combined[0..<(newRemainder * bytesPerTightRow)])
            chunk.upwardPendingTopRows = newRemainder
        } else {
            chunk.upwardPendingTop.removeAll(keepingCapacity: true)
            chunk.upwardPendingTopRows = 0
        }
        refreshPreview(chunk)
    }

    /// 用完整的缩略图行加上不足一组的那几行，生成这一块的预览图像
    private func refreshPreview(_ chunk: PixelChunk) {
        let k = thumbnailFactor
        let remainder = chunk.rows % k
        var pixels: Data
        var thumbRows = chunk.rows / k
        if remainder > 0 {
            let partial: Data
            if chunk.growsUpward {
                partial = thumbnailRows(of: chunk.upwardPendingTop, groups: [0..<chunk.upwardPendingTopRows])
                pixels = partial
                pixels.append(chunk.thumbnail)
            } else {
                let partialRange = (chunk.rows - remainder)..<chunk.rows
                partial = thumbnailRows(of: chunk.data, groups: [partialRange])
                pixels = chunk.thumbnail
                pixels.append(partial)
            }
            thumbRows += 1
        } else {
            pixels = chunk.thumbnail
        }
        chunk.preview = makeImage(data: pixels, width: thumbnailWidth, rows: thumbRows)
    }

    /// 把紧凑像素中的若干组行盒式平均成缩略图行：每组输出一行，每 k 列平均成一个像素
    ///
    /// 两步走：先把一组的 k 行逐字节累加到一行（简单连续的加法，编译器能向量化），
    /// 再把每 k 个像素横向合并。预乘 Alpha 的 BGRA 直接按通道平均即可，结果仍是合法的预乘像素。
    private func thumbnailRows(of data: Data, groups: [Range<Int>]) -> Data {
        guard !groups.isEmpty else { return Data() }
        let k = thumbnailFactor
        let width = thumbnailWidth
        let sourceRowBytes = bytesPerTightRow
        // 只累加缩略图覆盖到的列（右边不足 k 列的余数丢弃）
        let usedBytes = width * k * 4
        var output = Data(count: groups.count * width * 4)
        if rowAccumulator.count < usedBytes {
            rowAccumulator = [UInt32](repeating: 0, count: usedBytes)
        }
        data.withUnsafeBytes { sourceBuffer in
            output.withUnsafeMutableBytes { outputBuffer in
                rowAccumulator.withUnsafeMutableBufferPointer { accumulatorBuffer in
                    guard let source = sourceBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let destination = outputBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let sum = accumulatorBuffer.baseAddress else { return }
                    for (groupIndex, group) in groups.enumerated() {
                        // 1. 纵向：k 行逐字节相加（UInt32 彻底杜绝极大缩放因子 k > 257 时溢出）
                        sum.update(repeating: 0, count: usedBytes)
                        for row in group {
                            let rowBase = source + row * sourceRowBytes
                            for index in 0..<usedBytes {
                                sum[index] &+= UInt32(rowBase[index])
                            }
                        }
                        // 2. 横向：每 k 个像素的同一通道相加，求平均
                        let samples = UInt32(group.count * k)
                        let half = samples / 2
                        let outRow = destination + groupIndex * width * 4
                        for x in 0..<width {
                            let pixelBase = x * k * 4
                            var b: UInt32 = 0, g: UInt32 = 0, r: UInt32 = 0, a: UInt32 = 0
                            for i in 0..<k {
                                let offset = pixelBase + i * 4
                                b &+= sum[offset]
                                g &+= sum[offset + 1]
                                r &+= sum[offset + 2]
                                a &+= sum[offset + 3]
                            }
                            let slot = x * 4
                            outRow[slot] = UInt8((b + half) / samples)
                            outRow[slot + 1] = UInt8((g + half) / samples)
                            outRow[slot + 2] = UInt8((r + half) / samples)
                            outRow[slot + 3] = UInt8((a + half) / samples)
                        }
                    }
                }
            }
        }
        return output
    }

    // MARK: - 纯色行

    /// 一行在取样带内是否只有一种颜色（回弹露出的背景、页面末尾的留白）
    private func isUniformRow(_ row: UnsafeRawPointer) -> Bool {
        guard !band.isEmpty else { return false }
        let first = row.loadUnaligned(fromByteOffset: band.lowerBound * 4, as: UInt32.self)
        for x in band {
            if row.loadUnaligned(fromByteOffset: x * 4, as: UInt32.self) != first { return false }
        }
        return true
    }

    /// 紧凑像素条中第一条非纯色行的下标；全是纯色返回 rows
    private func firstNonUniformRow(in strip: Data, rows: Int) -> Int {
        strip.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            for index in 0..<rows where !isUniformRow(base.advanced(by: index * bytesPerTightRow)) {
                return index
            }
            return rows
        }
    }

    /// 紧凑像素条末尾连续纯色行的数量
    private func uniformTailCount(in strip: Data, rows: Int) -> Int {
        strip.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            var count = 0
            while count < rows, isUniformRow(base.advanced(by: (rows - 1 - count) * bytesPerTightRow)) {
                count += 1
            }
            return count
        }
    }

    private func takeTileID() -> Int {
        defer { nextTileID += 1 }
        return nextTileID
    }

    private func copyRows(base: UnsafeRawPointer, bytesPerRow: Int, rows: Range<Int>) -> Data {
        var data = Data(count: rows.count * bytesPerTightRow)
        data.withUnsafeMutableBytes { buffer in
            guard let destination = buffer.baseAddress else { return }
            for (offset, row) in rows.enumerated() {
                memcpy(
                    destination.advanced(by: offset * bytesPerTightRow),
                    base.advanced(by: row * bytesPerRow),
                    bytesPerTightRow
                )
            }
        }
        return data
    }

    private func makeImage(data: Data, width: Int, rows: Int) -> CGImage? {
        guard rows > 0, let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: rows,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: Self.bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
