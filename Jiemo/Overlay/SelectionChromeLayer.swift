import AppKit
import QuartzCore

/// 选区装饰图层：选区边框、8 个控制点、尺寸标签、悬停窗口标签
///
/// 这些元素每一帧都随鼠标变化。若在 `draw(_:)` 中绘制，每次移动都要 CPU 重绘
/// 整屏画布（4K 屏约 830 万像素）；做成独立图层后，移动时只改路径与位置，由 GPU 合成。
///
/// 作为 `CanvasView` 的第 0 个子图层插入：位于画布自身绘制内容（标注）之上、
/// 工具条 / 放大镜等子视图之下。宿主视图为 flipped，本图层使用顶左坐标。
@MainActor
final class SelectionChromeLayer: CALayer, @unchecked Sendable {

    private static let handleRadius: CGFloat = 3.5

    /// 外圈极淡暗色描边：选区紧贴浅色内容时仍能看清边界
    private let outerBorder = CAShapeLayer()
    /// 主边框：Shottr 式 1pt 纯白细线，画在选区外侧，不压住截图内容
    private let innerBorder = CAShapeLayer()
    private let handles = CAShapeLayer()
    private let sizeBadge = BadgeLayer()
    private let hoverBadge = BadgeLayer()
    /// 滚轮调参 / 保存默认外观的纯 GPU 胶囊浮标（零画布 CPU 重绘）
    private let parameterBadge = BadgeLayer()

    override init() {
        super.init()
        // 只在主线程创建；显式承担「已在主线程」的约定，兼容 Swift 6.0 / 6.1 的隔离诊断
        MainActor.assumeIsolated { [self] in
            setup()
        }
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 Storyboard 初始化 SelectionChromeLayer")
    }

    private func setup() {
        actions = Self.noAnimations

        outerBorder.fillColor = nil
        outerBorder.strokeColor = NSColor.black.withAlphaComponent(0.28).cgColor
        outerBorder.lineWidth = 1

        innerBorder.fillColor = nil
        innerBorder.strokeColor = NSColor.white.withAlphaComponent(0.96).cgColor
        innerBorder.lineWidth = 1

        // 白色小圆点 + 极淡暗边，低调不抢戏；无动态阴影，120Hz 拖拽零离屏开销
        handles.fillColor = NSColor.white.cgColor
        handles.strokeColor = NSColor.black.withAlphaComponent(0.32).cgColor
        handles.lineWidth = 0.75

        for sublayer in [outerBorder, innerBorder, handles, sizeBadge, hoverBadge, parameterBadge] {
            sublayer.actions = Self.noAnimations
            sublayer.isHidden = true
            addSublayer(sublayer)
        }
    }

    /// 禁用所有隐式动画：拖拽时边框必须与鼠标严格同步，任何过渡都会显得“拖泥带水”
    private static let noAnimations: [String: CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "path": NSNull(),
        "hidden": NSNull(), "contents": NSNull(), "opacity": NSNull()
    ]

    /// 统一同步根图层与全部子图层的 Retina 分辨率缩放比
    func applyContentsScale(_ scale: CGFloat) {
        contentsScale = scale
        for sublayer in [outerBorder, innerBorder, handles, sizeBadge, hoverBadge, parameterBadge] {
            sublayer.contentsScale = scale
        }
    }

    // MARK: - 更新

    /// 更新选区边框与控制点；selection 为 nil 时全部隐藏
    /// 当 `isBeautifyActive == true` 时，将选区裁剪框弱化为轻柔细虚线，避免遮挡 macOS 圆角外观的观感
    func updateSelection(_ selection: CGRect?, showHandles: Bool, isBeautifyActive: Bool = false) {
        guard let selection, selection.width >= 1, selection.height >= 1 else {
            outerBorder.isHidden = true
            innerBorder.isHidden = true
            handles.isHidden = true
            return
        }
        // 与遮罩挖空使用同一套整点对齐，边框紧贴挖空外沿，1pt 线条落在像素网格上保持锐利
        let aligned = Self.integralAligned(selection)
        if isBeautifyActive {
            // 美化开启时卡片自身已有边界，不再叠加白色选区框（否则截图内容边缘出现白线）
            outerBorder.isHidden = true
            innerBorder.isHidden = true
        } else {
            innerBorder.path = CGPath(rect: aligned.insetBy(dx: -0.5, dy: -0.5), transform: nil)
            outerBorder.path = CGPath(rect: aligned.insetBy(dx: -1.5, dy: -1.5), transform: nil)
            innerBorder.isHidden = false
            outerBorder.isHidden = false
        }

        if showHandles {
            let handlePath = CGMutablePath()
            let r = Self.handleRadius
            for handle in SelectionResizeHandle.allCases {
                let c = handle.position(in: aligned)
                handlePath.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            }
            handles.path = handlePath
            handles.isHidden = false
        } else {
            handles.isHidden = true
        }
    }

    /// 与 `OverlayBackdropView` 遮罩挖空一致的整点对齐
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

    /// 尺寸标签当前位置（测试用）
    var sizeBadgeFrame: CGRect { sizeBadge.frame }

    /// 更新选区尺寸标签（贴在锚点矩形左上角外侧）
    func updateSizeBadge(text: String?, anchor: CGRect) {
        place(sizeBadge, text: text, anchor: anchor)
    }

    /// 拖动框选时尺寸标签跟随光标：放在光标背离选区的一侧，绝不遮挡正在框选的内容
    ///
    /// - Parameter obstacle: 需要避让的区域（放大镜面板）。标签与它重叠时贴到它的正上方，上方放不下则放到正下方
    func updateSizeBadge(text: String, following cursor: CGPoint, selection: CGRect, avoiding obstacle: CGRect? = nil) {
        sizeBadge.text = text
        let size = sizeBadge.bounds.size
        let gap: CGFloat = 14
        let goRight = cursor.x >= selection.midX
        let goDown = cursor.y >= selection.midY
        var x = goRight ? cursor.x + gap : cursor.x - gap - size.width
        var y = goDown ? cursor.y + gap : cursor.y - gap - size.height
        // 贴近屏幕边缘时翻到另一侧，并最终钳制在屏幕内
        if x + size.width > bounds.maxX - 6 { x = cursor.x - gap - size.width }
        if x < 6 { x = cursor.x + gap }
        if y + size.height > bounds.maxY - 6 { y = cursor.y - gap - size.height }
        if y < 6 { y = cursor.y + gap }
        x = min(max(6, x), max(6, bounds.maxX - size.width - 6))
        y = min(max(6, y), max(6, bounds.maxY - size.height - 6))
        if let obstacle, CGRect(x: x, y: y, width: size.width, height: size.height).intersects(obstacle) {
            x = min(max(6, obstacle.minX), max(6, bounds.maxX - size.width - 6))
            let above = obstacle.minY - 6 - size.height
            y = above >= 6 ? above : min(obstacle.maxY + 6, bounds.maxY - size.height - 6)
        }
        sizeBadge.frame = CGRect(origin: CGPoint(x: x.rounded(), y: y.rounded()), size: size)
        sizeBadge.isHidden = false
    }

    /// 更新悬停窗口标签（应用名 + 尺寸）
    func updateHoverBadge(text: String?, anchor: CGRect?) {
        place(hoverBadge, text: text, anchor: anchor ?? .zero)
    }

    /// 更新滚轮调参 / 保存默认外观的纯 GPU 胶囊提示（贴近选区顶部居中，0 CPU 画布重绘）
    func updateParameterBadge(text: String?, selection: CGRect?) {
        guard let text, !text.isEmpty, let selection else {
            parameterBadge.isHidden = true
            return
        }
        parameterBadge.text = text
        let size = parameterBadge.bounds.size
        let rawX = selection.midX - size.width * 0.5
        let x = min(max(8, rawX), max(8, bounds.maxX - size.width - 8))
        let y = min(max(12, selection.minY + 14), max(12, bounds.maxY - size.height - 12))
        parameterBadge.frame = CGRect(origin: CGPoint(x: x.rounded(), y: y.rounded()), size: size)
        parameterBadge.isHidden = false
    }

    /// 标签默认贴在锚点矩形左上角外侧；放不下时移到内侧，并限制在屏幕内
    private func place(_ badge: BadgeLayer, text: String?, anchor: CGRect) {
        guard let text else {
            badge.isHidden = true
            return
        }
        badge.text = text
        let size = badge.bounds.size
        var x = anchor.minX
        var y = anchor.minY - size.height - 6
        if y < 6 {
            x = anchor.minX + 6
            y = anchor.minY + 6
        }
        x = min(max(6, x), max(6, bounds.maxX - size.width - 6))
        badge.frame = CGRect(origin: CGPoint(x: x.rounded(), y: y.rounded()), size: size)
        badge.isHidden = false
    }
}

/// 深色胶囊文字标签：文字变化时才重新栅格化，移动时只改位置
@MainActor
final class BadgeLayer: CALayer {

    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
    private static let padX: CGFloat = 8
    private static let padY: CGFloat = 3.5

    var text: String = "" {
        didSet {
            guard text != oldValue else { return }
            rasterize()
        }
    }

    private func rasterize() {
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: NSColor.white]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let size = CGSize(
            width: ceil(textSize.width + Self.padX * 2),
            height: ceil(textSize.height + Self.padY * 2)
        )
        bounds = CGRect(origin: .zero, size: size)

        let scale = max(contentsScale, 1)
        let pxW = max(1, Int((size.width * scale).rounded()))
        let pxH = max(1, Int((size.height * scale).rounded()))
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
        ) else { return }

        // 单次 CGContext 离屏光栅化，零冗余位图拷贝
        ctx.scaleBy(x: scale, y: scale)
        let rect = CGRect(origin: .zero, size: size)
        let pill = CGPath(
            roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: 6,
            cornerHeight: 6,
            transform: nil
        )
        ctx.setFillColor(NSColor(white: 0.08, alpha: 0.84).cgColor)
        ctx.addPath(pill)
        ctx.fillPath()
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.16).cgColor)
        ctx.setLineWidth(0.75)
        ctx.addPath(pill)
        ctx.strokePath()

        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        (text as NSString).draw(
            at: NSPoint(x: Self.padX, y: Self.padY - 0.5),
            withAttributes: attrs
        )
        NSGraphicsContext.current = previous
        contents = ctx.makeImage()
    }
}
