import AppKit
import CoreGraphics
import QuartzCore

/// macOS 外观美化纯 GPU 实时预览图层
///
/// 挂载在 `OverlayBackdropView` 的遮罩层之上，实现 100% 所见即所得（WYSIWYG）的实时预览：
/// - 渐变壁纸衬垫 / 透明棋盘格（通过 evenOdd 蒙版将圆角卡片中心镂空，露出底层高清冻结屏幕）
/// - 卡片外侧真实立体悬浮投影（仅作用于卡片外部，不遮挡内部内容）
/// - 顶部原生红黄绿窗口标题栏（按需光栅化缓存，切换深浅色/圆角即时响应）
/// - 精致发丝边框与外框边界线（切换无/紧凑/标准/展陈留白即时伸缩）
///
/// 坐标系与宿主 `OverlayBackdropView` 一致（左下原点）；对外接口接收顶左坐标并内部换算。
@MainActor
final class BeautifyPreviewLayer: CALayer, @unchecked Sendable {

    private static let noAnimations: [String: CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "path": NSNull(),
        "hidden": NSNull(), "contents": NSNull(), "opacity": NSNull(),
        "colors": NSNull(), "locations": NSNull(), "shadowPath": NSNull(),
        "backgroundColor": NSNull()
    ]

    /// 壁纸/棋盘格容器（使用 evenOdd mask 镂空圆角卡片区域）
    private let backgroundHostLayer = CALayer()
    private let gradientLayer = CAGradientLayer()
    private let checkerboardLayer = CALayer()
    private let backgroundMaskLayer = CAShapeLayer()

    /// 卡片外侧投影容器（使用 evenOdd mask 确保投影不遮挡内部原图）
    private let shadowHostLayer = CALayer()
    private let shadowCasterLayer = CAShapeLayer()
    private let shadowMaskLayer = CAShapeLayer()

    /// 原生红黄绿窗口标题栏容器（使用与卡片相同的连续圆角裁切，保证 20pt 大圆角下不露尖角）
    private let headerClipLayer = CALayer()
    private let headerLayer = CALayer()

    /// 卡片发丝高光边框
    private let cardBorderLayer = CAShapeLayer()

    /// 最终导出画布外框边界线
    private let outerFrameBorderLayer = CAShapeLayer()

    /// 缓存上次标题栏光栅化参数，避免拖动无关操作重复绘制
    private struct HeaderCacheKey: Equatable {
        let width: Int
        let height: Int
        let isDark: Bool
        let cornerRadiusTenths: Int
        let scaleTenths: Int
    }
    private var lastHeaderKey: HeaderCacheKey?
    private var lastSelection: CGRect?
    private var lastConfig: BeautifyConfig?

    override init() {
        super.init()
        // 该图层只在主线程创建；CALayer 的初始化必须留在 nonisolated 的 init 中完成。
        // 这里显式承担「已在主线程」的约定，兼容 Swift 6.0 / 6.1 两种编译器的隔离诊断。
        MainActor.assumeIsolated { [self] in
            setup()
        }
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 Storyboard 初始化 BeautifyPreviewLayer")
    }

    private func setup() {
        actions = Self.noAnimations
        isHidden = true

        // 1. 壁纸与棋盘格层
        backgroundHostLayer.actions = Self.noAnimations
        backgroundHostLayer.masksToBounds = true
        backgroundMaskLayer.actions = Self.noAnimations
        backgroundMaskLayer.fillRule = .evenOdd
        backgroundMaskLayer.fillColor = NSColor.white.cgColor
        backgroundHostLayer.mask = backgroundMaskLayer

        gradientLayer.actions = Self.noAnimations
        // 左下坐标系：(0, 1) 为左上角 → (1, 0) 为右下角，与 BeautifyRenderer 导出方向 100% 一致
        gradientLayer.startPoint = CGPoint(x: 0, y: 1)
        gradientLayer.endPoint = CGPoint(x: 1, y: 0)

        checkerboardLayer.actions = Self.noAnimations
        checkerboardLayer.backgroundColor = Self.checkerboardPatternColor
        checkerboardLayer.isHidden = true

        backgroundHostLayer.addSublayer(gradientLayer)
        backgroundHostLayer.addSublayer(checkerboardLayer)

        // 2. 卡片外部真实投影层
        shadowHostLayer.actions = Self.noAnimations
        shadowMaskLayer.actions = Self.noAnimations
        shadowMaskLayer.fillRule = .evenOdd
        shadowMaskLayer.fillColor = NSColor.white.cgColor
        shadowHostLayer.mask = shadowMaskLayer

        shadowCasterLayer.actions = Self.noAnimations
        shadowCasterLayer.fillColor = NSColor.black.cgColor
        shadowCasterLayer.shadowColor = NSColor.black.cgColor
        shadowCasterLayer.shadowOpacity = 0.34
        shadowCasterLayer.shadowRadius = 18
        shadowCasterLayer.shadowOffset = CGSize(width: 0, height: -10)
        shadowHostLayer.addSublayer(shadowCasterLayer)

        // 3. 原生红黄绿标题栏层（外层按整张卡片圆角裁切，确保任意圆角大小与导出 100% 一致）
        headerClipLayer.actions = Self.noAnimations
        headerClipLayer.masksToBounds = true
        headerClipLayer.isHidden = true
        headerLayer.actions = Self.noAnimations
        headerClipLayer.addSublayer(headerLayer)

        // 4. 卡片发丝高光边框
        cardBorderLayer.actions = Self.noAnimations
        cardBorderLayer.fillColor = nil
        cardBorderLayer.lineWidth = 1.0

        // 5. 最终导出画布外框轮廓线
        outerFrameBorderLayer.actions = Self.noAnimations
        outerFrameBorderLayer.fillColor = nil
        outerFrameBorderLayer.strokeColor = NSColor.white.withAlphaComponent(0.32).cgColor
        outerFrameBorderLayer.lineWidth = 1.0

        for sub in [backgroundHostLayer, shadowHostLayer, headerClipLayer, cardBorderLayer, outerFrameBorderLayer] {
            addSublayer(sub)
        }
    }

    /// 统一同步根图层与全部子图层的 Retina 分辨率缩放比
    func applyContentsScale(_ scale: CGFloat) {
        contentsScale = scale
        for sub in [
            backgroundHostLayer, gradientLayer, checkerboardLayer, backgroundMaskLayer,
            shadowHostLayer, shadowCasterLayer, shadowMaskLayer,
            headerClipLayer, headerLayer, cardBorderLayer, outerFrameBorderLayer
        ] {
            sub.contentsScale = scale
        }
    }

    /// 同步美化预览状态（顶左坐标系）
    func update(selection rawSelection: CGRect?, config: BeautifyConfig, containerSize: CGSize) {
        // 与遮罩挖空（OverlayBackdropView 按整点取整）使用同一套对齐，
        // 否则壁纸边缘与压暗区之间会露出半个点宽的未压暗亮缝（看起来像白边）
        let selection = rawSelection.map(Self.integralAligned)
        guard config.isEnabled,
              let selection,
              selection.width >= 1,
              selection.height >= 1 else {
            if !isHidden {
                isHidden = true
                lastSelection = nil
                lastConfig = nil
            }
            return
        }

        if !isHidden && lastSelection == selection && lastConfig == config {
            return
        }
        lastSelection = selection
        lastConfig = config
        isHidden = false

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let cardTopLeft = config.cardRect(for: selection)
        let frameTopLeft = config.previewFrameRect(for: selection)

        let cardLayerRect = toLayerRect(cardTopLeft, containerHeight: containerSize.height)
        let frameLayerRect = toLayerRect(frameTopLeft, containerHeight: containerSize.height)

        let radius = max(0, min(config.cornerRadius, min(cardLayerRect.width, cardLayerRect.height) * 0.5))

        // 1. 壁纸衬垫容器与镂空蒙版
        backgroundHostLayer.frame = frameLayerRect
        let localBounds = CGRect(origin: .zero, size: frameLayerRect.size)
        gradientLayer.frame = localBounds
        checkerboardLayer.frame = localBounds

        let cardInFrame = CGRect(
            x: cardLayerRect.minX - frameLayerRect.minX,
            y: cardLayerRect.minY - frameLayerRect.minY,
            width: cardLayerRect.width,
            height: cardLayerRect.height
        )
        let maskPath = CGMutablePath()
        maskPath.addRect(localBounds)
        maskPath.addPath(makeRoundedRectPath(cardInFrame, radius: radius))
        backgroundMaskLayer.frame = localBounds
        backgroundMaskLayer.path = maskPath

        let colors = config.background.gradientColors
        if config.effectivePadding <= 0.5 {
            // 无留白：成品圆角外是透明的，预览中以遮罩同色填充，读作“画面之外”，不露壁纸
            gradientLayer.isHidden = true
            checkerboardLayer.isHidden = true
            backgroundHostLayer.backgroundColor = NSColor.black
                .withAlphaComponent(OverlayBackdropView.dimAlpha).cgColor
        } else if config.background == .transparent || colors.count < 2 {
            backgroundHostLayer.backgroundColor = nil
            gradientLayer.isHidden = true
            checkerboardLayer.isHidden = false
        } else {
            backgroundHostLayer.backgroundColor = nil
            checkerboardLayer.isHidden = true
            gradientLayer.isHidden = false
            gradientLayer.colors = colors.map(\.cgColor)
            gradientLayer.locations = colors.enumerated().map { idx, _ in
                NSNumber(value: Double(idx) / Double(colors.count - 1))
            }
        }

        // 2. 卡片外侧投影层（裁剪在美化画布内、且镂空卡片内部）
        if config.shadowEnabled && config.effectivePadding > 0 {
            shadowHostLayer.isHidden = false
            shadowHostLayer.frame = frameLayerRect
            let shadowMaskPath = CGMutablePath()
            shadowMaskPath.addRect(localBounds)
            shadowMaskPath.addPath(makeRoundedRectPath(cardInFrame, radius: radius))
            shadowMaskLayer.frame = localBounds
            shadowMaskLayer.path = shadowMaskPath

            let localCardPath = makeRoundedRectPath(cardInFrame, radius: radius)
            shadowCasterLayer.frame = localBounds
            shadowCasterLayer.path = localCardPath
            shadowCasterLayer.shadowPath = localCardPath
        } else {
            shadowHostLayer.isHidden = true
        }

        // 3. 原生红黄绿窗口标题栏（贴合卡片顶部，裁切容器与整张卡片完全重合，20pt 大圆角同样严丝合缝）
        let headerH = config.effectiveHeaderHeight
        if headerH > 0 {
            headerClipLayer.frame = cardLayerRect
            headerClipLayer.cornerRadius = radius
            headerClipLayer.cornerCurve = .continuous
            headerClipLayer.isHidden = false
            // 非翻转图层坐标系：卡片顶部在 y = cardLayerRect.height - headerH
            headerLayer.frame = CGRect(
                x: 0,
                y: cardLayerRect.height - headerH,
                width: cardLayerRect.width,
                height: headerH
            )
            updateHeaderContentsIfNeeded(
                size: CGSize(width: cardLayerRect.width, height: headerH),
                isDark: config.darkWindowHeader,
                cornerRadius: 0
            )
        } else {
            headerClipLayer.isHidden = true
        }

        // 4. 卡片内侧发丝边框（路径内缩半个点，线条完全落在卡片内部，与导出一致，不向外溢出亮边）
        cardBorderLayer.frame = bounds
        let borderRadius = max(0, radius - 0.5)
        cardBorderLayer.path = makeRoundedRectPath(cardLayerRect.insetBy(dx: 0.5, dy: 0.5), radius: borderRadius)
        cardBorderLayer.strokeColor = config.darkWindowHeader
            ? NSColor.black.withAlphaComponent(0.35).cgColor
            : NSColor.black.withAlphaComponent(0.12).cgColor

        // 5. 不再绘制画布外框轮廓线：成品没有这条线，预览出现白色外框会造成“白边”误解
        outerFrameBorderLayer.isHidden = true

        CATransaction.commit()
    }

    /// 各边取整到整点
    private static func integralAligned(_ rect: CGRect) -> CGRect {
        let std = rect.standardized
        let minX = std.minX.rounded()
        let minY = std.minY.rounded()
        return CGRect(
            x: minX,
            y: minY,
            width: max(0, std.maxX.rounded() - minX),
            height: max(0, std.maxY.rounded() - minY)
        )
    }

    func teardown() {
        headerLayer.contents = nil
        lastHeaderKey = nil
        lastSelection = nil
        lastConfig = nil
    }

    // MARK: - 内部渲染辅助

    private func updateHeaderContentsIfNeeded(size: CGSize, isDark: Bool, cornerRadius: CGFloat) {
        let w = max(1, Int(size.width.rounded()))
        let h = max(1, Int(size.height.rounded()))
        let scale = max(contentsScale, 1.0)
        let key = HeaderCacheKey(
            width: w,
            height: h,
            isDark: isDark,
            cornerRadiusTenths: Int((cornerRadius * 10).rounded()),
            scaleTenths: Int((scale * 10).rounded())
        )
        guard key != lastHeaderKey else { return }
        lastHeaderKey = key

        let pxW = max(1, Int((CGFloat(w) * scale).rounded()))
        let pxH = max(1, Int((CGFloat(h) * scale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return
        }

        // 切入顶左逻辑坐标系，与 BeautifyRenderer.drawMacOSWindowHeader 保持完全一致
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: scale, y: -scale)

        let rect = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
        let topRadius = min(cornerRadius, rect.height * 0.5)
        if topRadius > 0.1 {
            let clip = CGMutablePath()
            clip.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            clip.addLine(to: CGPoint(x: rect.minX, y: rect.minY + topRadius))
            clip.addArc(
                tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                tangent2End: CGPoint(x: rect.minX + topRadius, y: rect.minY),
                radius: topRadius
            )
            clip.addLine(to: CGPoint(x: rect.maxX - topRadius, y: rect.minY))
            clip.addArc(
                tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                tangent2End: CGPoint(x: rect.maxX, y: rect.minY + topRadius),
                radius: topRadius
            )
            clip.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            clip.closeSubpath()
            ctx.addPath(clip)
            ctx.clip()
        }

        BeautifyRenderer.drawMacOSWindowHeader(in: rect, isDark: isDark, context: ctx)
        headerLayer.contents = ctx.makeImage()
    }

    private func toLayerRect(_ rect: CGRect, containerHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX,
            y: containerHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    private func makeRoundedRectPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
        if radius > 0.1 {
            return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        return CGPath(rect: rect, transform: nil)
    }

    /// 缓存透明棋盘格图案，避免每次弹出覆盖层重复绘制 pattern
    private static let checkerboardPatternColor: CGColor = makeCheckerboardPatternColor()

    /// 生成细腻透明棋盘格图案，供“纯净透明”壁纸预设实时预览使用
    private static func makeCheckerboardPatternColor() -> CGColor {
        let tileSize: CGFloat = 16
        let image = NSImage(size: NSSize(width: tileSize, height: tileSize), flipped: false) { rect in
            NSColor(white: 0.92, alpha: 0.85).setFill()
            rect.fill()
            NSColor(white: 0.78, alpha: 0.85).setFill()
            let half = tileSize * 0.5
            NSRect(x: 0, y: 0, width: half, height: half).fill()
            NSRect(x: half, y: half, width: half, height: half).fill()
            return true
        }
        return NSColor(patternImage: image).cgColor
    }
}
