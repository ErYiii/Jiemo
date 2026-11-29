import Accelerate
import CoreGraphics
import Foundation

/// 马赛克 / 高斯模糊滤镜缓存管理器（纯 CPU：CoreGraphics 降采样 + Accelerate 卷积）
///
/// 为什么不用 Core Image：
/// 实测 Core Image 的 GPU 路径每遇到一个新尺寸就分配一批中间纹理，拖动打码框 240 帧峰值 2.3~3.2GB、
/// 连续导出 25 次常驻近 500MB，`clearCaches()` 也压不住；高斯模糊每帧 25ms，拖动时掉帧。
///
/// 现在的做法：
/// - **马赛克**：把区域按色块大小直接降采样成“每块 1 像素”的小图（降采样本身就是块内求平均），
///   显示时最近邻放大。色块网格锚定在整张截图的原点，拖动打码框时色块纹丝不动。
/// - **高斯模糊**：先按半径降采样，再用 vImage 帐篷卷积两遍近似高斯，显示时双线性放大。
/// - 结果图只有原区域的几十分之一大小，缓存再按 32MB 字节预算淘汰，内存上限可控；
///   不占用 GPU，与系统其它 App 互不争抢。
final class MosaicFilterCache: @unchecked Sendable {

    /// 一次打码的结果：低分辨率图像 + 它应当铺满的区域（截图像素坐标，左上原点）
    struct FilteredTile {
        let image: CGImage
        let coveredPixelRect: CGRect
        /// 放大绘制时是否使用最近邻（马赛克要锐利的方块边，模糊要平滑）
        let usesNearestNeighbor: Bool
    }

    private struct CacheKey: Hashable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
        let mode: MosaicMode
        let intensityBucket: Int
        let sourceID: ObjectIdentifier
    }

    private var cache: [CacheKey: FilteredTile] = [:]
    /// 插入顺序（最旧在前），用于按字节预算淘汰
    private var insertionOrder: [CacheKey] = []
    private var cachedBytes: Int = 0
    private let maxBytes = 32 * 1_048_576
    private let lock = NSLock()

    init() {}

    /// 当前缓存占用字节数（测试用）
    var currentCachedBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return cachedBytes
    }

    /// 清除所有缓存（退出覆盖层时调用，立即归还内存）
    func clear() {
        lock.lock()
        cache.removeAll(keepingCapacity: false)
        insertionOrder.removeAll(keepingCapacity: false)
        cachedBytes = 0
        lock.unlock()
    }

    /// 马赛克色块边长（物理像素）
    static func pixelateBlockSize(intensity: Double, scale: CGFloat) -> Int {
        let clamped = min(max(intensity, 1.0), 5.0)
        return max(2, Int(((5.0 + clamped * 4.5) * Double(max(scale, 1.0))).rounded()))
    }

    /// 生成或命中缓存的打码结果
    func filteredTile(
        from sourceImage: CGImage,
        displayRectTopLeft: CGRect,
        screenSizePt: CGSize,
        mode: MosaicMode,
        intensity: Double
    ) -> FilteredTile? {
        guard mode != .solidRedact, screenSizePt.width > 0 else { return nil }

        let imageBounds = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
        let pixelRect = CoordinateSpace.localTopLeftRectToImagePixels(
            displayRectTopLeft,
            screenSizePt: screenSizePt,
            imagePixelSize: imageBounds.size
        )
        guard pixelRect.width >= 2, pixelRect.height >= 2 else { return nil }

        let scale = CGFloat(sourceImage.width) / screenSizePt.width
        let clampedIntensity = min(max(intensity, 1.0), 5.0)

        // 计算需要采样并铺满的区域：马赛克扩到色块网格，模糊向外扩出采样边距
        let coverRect: CGRect
        switch mode {
        case .pixelate:
            let block = CGFloat(Self.pixelateBlockSize(intensity: clampedIntensity, scale: scale))
            coverRect = CGRect(
                x: (pixelRect.minX / block).rounded(.down) * block,
                y: (pixelRect.minY / block).rounded(.down) * block,
                width: 0, height: 0
            ).union(CGRect(
                x: (pixelRect.maxX / block).rounded(.up) * block,
                y: (pixelRect.maxY / block).rounded(.up) * block,
                width: 0, height: 0
            )).intersection(imageBounds)
        case .gaussianBlur:
            let radius = Self.blurRadius(intensity: clampedIntensity, scale: scale)
            coverRect = pixelRect.insetBy(dx: -radius * 2, dy: -radius * 2).integral.intersection(imageBounds)
        case .solidRedact:
            return nil
        }
        guard !coverRect.isNull, coverRect.width >= 2, coverRect.height >= 2 else { return nil }

        let key = CacheKey(
            x: Int(coverRect.minX), y: Int(coverRect.minY),
            width: Int(coverRect.width), height: Int(coverRect.height),
            mode: mode,
            intensityBucket: Int((clampedIntensity * 10.0).rounded()),
            sourceID: ObjectIdentifier(sourceImage)
        )

        lock.lock()
        if let hit = cache[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        guard let crop = sourceImage.cropping(to: coverRect) else { return nil }
        let colorSpace = sourceImage.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        let tile: FilteredTile?
        switch mode {
        case .pixelate:
            let block = CGFloat(Self.pixelateBlockSize(intensity: clampedIntensity, scale: scale))
            let cols = max(1, Int((coverRect.width / block).rounded(.up)))
            let rows = max(1, Int((coverRect.height / block).rounded(.up)))
            tile = Self.downsample(crop, width: cols, height: rows, colorSpace: colorSpace).map {
                FilteredTile(image: $0, coveredPixelRect: coverRect, usesNearestNeighbor: true)
            }
        case .gaussianBlur:
            let radius = Self.blurRadius(intensity: clampedIntensity, scale: scale)
            tile = Self.blurred(crop, radius: radius, colorSpace: colorSpace).map {
                FilteredTile(image: $0, coveredPixelRect: coverRect, usesNearestNeighbor: false)
            }
        case .solidRedact:
            tile = nil
        }

        if let tile {
            let bytes = tile.image.bytesPerRow * tile.image.height
            lock.lock()
            if bytes <= maxBytes / 2, cache[key] == nil {
                while cachedBytes + bytes > maxBytes, !insertionOrder.isEmpty {
                    let oldest = insertionOrder.removeFirst()
                    if let removed = cache.removeValue(forKey: oldest) {
                        cachedBytes -= removed.image.bytesPerRow * removed.image.height
                    }
                }
                cache[key] = tile
                insertionOrder.append(key)
                cachedBytes += bytes
            }
            lock.unlock()
        }
        return tile
    }

    // MARK: - 实现

    private static func blurRadius(intensity: Double, scale: CGFloat) -> CGFloat {
        CGFloat(4.0 + intensity * 4.0) * max(scale, 1.0)
    }

    private static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    /// 高质量降采样（CoreGraphics 缩小时按面积加权平均，等价于块内取平均色）
    private static func downsample(_ image: CGImage, width: Int, height: Int, colorSpace: CGColorSpace) -> CGImage? {
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// 降采样 + 两遍帐篷卷积（近似高斯）
    private static func blurred(_ image: CGImage, radius: CGFloat, colorSpace: CGColorSpace) -> CGImage? {
        // 降采样倍数：保证小图上的卷积半径约 4px，大面积模糊也只需处理很少的像素
        let factor = max(1, (radius / 4).rounded(.down))
        let w = max(1, Int((CGFloat(image.width) / factor).rounded(.up)))
        let h = max(1, Int((CGFloat(image.height) / factor).rounded(.up)))
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: bitmapInfo
        ), let data = ctx.data else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let rowBytes = ctx.bytesPerRow
        var src = vImage_Buffer(data: data, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: rowBytes)
        guard let tmpData = malloc(rowBytes * h) else { return nil }
        defer { free(tmpData) }
        var tmp = vImage_Buffer(data: tmpData, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: rowBytes)

        let smallRadius = max(1, Int((radius / factor).rounded(.up)))
        let kernel = UInt32(smallRadius * 2 + 1)
        let flags = vImage_Flags(kvImageEdgeExtend)
        // 两遍帐篷卷积 ≈ 高斯；结果写回 ctx 自身的像素内存
        guard vImageTentConvolve_ARGB8888(&src, &tmp, nil, 0, 0, kernel, kernel, nil, flags) == kvImageNoError,
              vImageTentConvolve_ARGB8888(&tmp, &src, nil, 0, 0, kernel, kernel, nil, flags) == kvImageNoError
        else { return nil }
        return ctx.makeImage()
    }
}
