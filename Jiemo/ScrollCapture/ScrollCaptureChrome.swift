import AppKit
import QuartzCore

/// 层级：选区边框在普通窗口之上、截图覆盖层之下，覆盖层淡出时边框已经在原位，过渡无缝
private extension NSWindow.Level {
    static let scrollCaptureChrome = NSWindow.Level.statusBar
    static let scrollCaptureFloating = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
}

/// 长截图期间所有浮层的公共面板设置：透明、不进窗口循环、跟随所有桌面空间
@MainActor
private func configureFloatingPanel(_ panel: NSPanel, level: NSWindow.Level) {
    panel.isFloatingPanel = true
    panel.level = level
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = false
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.animationBehavior = .none
    panel.isMovable = false
}

/// 层承载视图：顶左坐标，图层不做隐式动画以外的任何绘制
@MainActor
private final class FlippedLayerHostView: NSView {
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let root = CALayer()
        root.isGeometryFlipped = true
        layer = root
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - 选区边框与外部压暗

/// 全屏、鼠标穿透的选区边框窗口
///
/// 刚出现时压暗程度与截图覆盖层完全一致，覆盖层淡出后再慢慢变浅，
/// 用户看到的是「冻结画面溶解成真实桌面」，而不是窗口切换。
/// 鼠标事件全部穿透，滚轮直接落到下面的 App。
@MainActor
final class ScrollRegionChromeWindow: NSPanel {

    /// 拼接期间外部压暗的目标透明度（比框选时浅，保留上下文又能看清选区）
    static let liveDimAlpha: CGFloat = 0.2

    /// 边框的周边视野状态反馈：不用移开视线看提示条即可感知当前采集状态
    enum VisualState: Equatable {
        case normal
        case autoScrolling
        case warning
        case complete
    }

    private let dimLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private var visualState: VisualState = .normal

    init(screenFrame: CGRect, selection: CGRect, backingScale: CGFloat) {
        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        configureFloatingPanel(self, level: .scrollCaptureChrome)
        ignoresMouseEvents = true

        let host = FlippedLayerHostView(frame: CGRect(origin: .zero, size: screenFrame.size))
        contentView = host
        guard let root = host.layer else { return }

        let bounds = CGRect(origin: .zero, size: screenFrame.size)
        let dimPath = CGMutablePath()
        dimPath.addRect(bounds)
        dimPath.addRect(selection)
        dimLayer.path = dimPath
        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = NSColor.black.cgColor
        dimLayer.opacity = Float(OverlayBackdropView.dimAlpha)
        dimLayer.frame = bounds
        dimLayer.contentsScale = backingScale
        root.addSublayer(dimLayer)

        // 与框选时相同的 1pt 白色细线，外加一圈很淡的投影，在浅色页面上也看得清
        borderLayer.path = CGPath(rect: selection.insetBy(dx: -0.5, dy: -0.5), transform: nil)
        borderLayer.fillColor = nil
        borderLayer.strokeColor = NSColor.white.cgColor
        borderLayer.lineWidth = 1
        borderLayer.shadowColor = NSColor.black.cgColor
        borderLayer.shadowOpacity = 0.35
        borderLayer.shadowRadius = 1.5
        borderLayer.shadowOffset = .zero
        borderLayer.frame = bounds
        borderLayer.contentsScale = backingScale
        root.addSublayer(borderLayer)
    }

    /// 覆盖层淡出后，把压暗过渡到拼接时的浅色
    func settleToLive() {
        let target = Float(Self.liveDimAlpha)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            dimLayer.opacity = target
            return
        }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = dimLayer.presentation()?.opacity ?? dimLayer.opacity
        animation.toValue = target
        animation.duration = 0.32
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        dimLayer.opacity = target
        dimLayer.add(animation, forKey: "settle")
    }

    /// 同步选区边框的状态色与柔和投影（纯 GPU 属性动画，零 CPU 绘屏开销）
    func setVisualState(_ newState: VisualState) {
        guard newState != visualState else { return }
        visualState = newState

        let stroke: CGColor
        let lineWidth: CGFloat
        let shadowColor: CGColor
        let shadowOpacity: Float
        let shadowRadius: CGFloat

        switch newState {
        case .normal:
            stroke = NSColor.white.cgColor
            lineWidth = 1.0
            shadowColor = NSColor.black.cgColor
            shadowOpacity = 0.35
            shadowRadius = 1.5
        case .autoScrolling:
            let tint = NSColor.controlAccentColor.blended(withFraction: 0.35, of: .white) ?? .controlAccentColor
            stroke = tint.cgColor
            lineWidth = 1.5
            shadowColor = NSColor.controlAccentColor.cgColor
            shadowOpacity = 0.45
            shadowRadius = 3.0
        case .warning:
            stroke = NSColor.systemOrange.cgColor
            lineWidth = 1.5
            shadowColor = NSColor.systemOrange.cgColor
            shadowOpacity = 0.4
            shadowRadius = 3.0
        case .complete:
            stroke = NSColor.systemGreen.cgColor
            lineWidth = 1.5
            shadowColor = NSColor.systemGreen.cgColor
            shadowOpacity = 0.4
            shadowRadius = 3.0
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        CATransaction.setDisableActions(reduceMotion)
        CATransaction.setAnimationDuration(reduceMotion ? 0 : 0.22)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        borderLayer.strokeColor = stroke
        borderLayer.lineWidth = lineWidth
        borderLayer.shadowColor = shadowColor
        borderLayer.shadowOpacity = shadowOpacity
        borderLayer.shadowRadius = shadowRadius
        CATransaction.commit()
    }

    func fadeOut(duration: TimeInterval = 0.16, completion: (@MainActor () -> Void)? = nil) {
        fadeOutPanel(self, duration: duration, completion: completion)
    }
}

// MARK: - 实时预览列

/// 贴在选区旁边的长图预览列：每拼接一段就向下生长，超出屏幕高度后整体等比缩小
///
/// 图层结构：卡片 → 圆角裁切层 → 像素空间层（按长图像素坐标摆放每一段，整体只做一次缩放变换）。
/// - 每段显示的是拼接器给的小缩略图（几十 KB），每帧只换最后一段的图像，不往 GPU 反复传整块原图
/// - 新内容只替换最后一段的图像或新增一个子图层，不重画已有内容
/// - 长图变长导致缩放变小时，只动画像素空间层的变换，各段几何不变，不会拉伸变形
/// - 卡片高度随内容生长做动画，新行像被「展开」出来
/// 全程 GPU 合成，主线程每次更新只是改几个图层属性。
@MainActor
final class ScrollPreviewPanel: NSPanel {

    private let side: ScrollCaptureLayout.Side
    /// 横向：图像条是转置的，显示时交换 x、y 转回来；卡片向右生长
    private let axis: ScrollAxis
    /// 横向预览带在选区上方时，卡片贴着带子的底边（靠近选区）
    private let alignsToBottom: Bool
    /// 拼接空间中图像条的宽度（像素；横向时是原图高度）
    private let pixelWidth: CGFloat
    private let cardLayer = CALayer()
    private let contentLayer = CALayer()
    /// 像素空间层：坐标单位为长图像素，transform 负责缩放到卡片尺寸
    private let pixelLayer = CALayer()
    /// 以瓦片稳定 ID 为键：往上补内容导致所有瓦片 originY 下移时，复用已有图层仅更新位置，零重建零闪烁
    private var tileLayers: [Int: CALayer] = [:]
    private let backingScale: CGFloat

    /// - Parameters:
    ///   - columnFrame: 预览列可用区域（AppKit 全局坐标）
    init(
        columnFrame: CGRect,
        side: ScrollCaptureLayout.Side,
        pixelWidth: Int,
        backingScale: CGFloat,
        axis: ScrollAxis = .vertical,
        alignsToBottom: Bool = false
    ) {
        self.side = side
        self.axis = axis
        self.alignsToBottom = alignsToBottom
        self.pixelWidth = CGFloat(pixelWidth)
        self.backingScale = backingScale
        super.init(
            contentRect: columnFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        configureFloatingPanel(self, level: .scrollCaptureFloating)
        ignoresMouseEvents = true

        let host = FlippedLayerHostView(frame: CGRect(origin: .zero, size: columnFrame.size))
        contentView = host
        guard let root = host.layer else { return }

        cardLayer.backgroundColor = NSColor(white: 0.11, alpha: 0.9).cgColor
        cardLayer.cornerRadius = 9
        cardLayer.cornerCurve = .continuous
        cardLayer.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        cardLayer.borderWidth = 0.5
        cardLayer.shadowColor = NSColor.black.cgColor
        cardLayer.shadowOpacity = 0.28
        cardLayer.shadowRadius = 10
        cardLayer.shadowOffset = CGSize(width: 0, height: 4)
        cardLayer.contentsScale = backingScale
        root.addSublayer(cardLayer)

        contentLayer.masksToBounds = true
        contentLayer.cornerRadius = 5
        contentLayer.cornerCurve = .continuous
        contentLayer.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        contentLayer.borderWidth = 0.5
        contentLayer.contentsScale = backingScale
        cardLayer.addSublayer(contentLayer)

        pixelLayer.anchorPoint = .zero
        pixelLayer.position = .zero
        contentLayer.addSublayer(pixelLayer)

        alphaValue = 0
    }

    /// 以长图当前内容刷新预览
    func update(tiles: [StitchTile], outputPixelHeight: Int, animated: Bool) {
        // 吸底栏只在成品里出现，预览只显示主体
        let bodyHeight = tiles.last.map { CGFloat($0.originY + $0.height) } ?? 0
        let column = frame.size
        let isHorizontal = axis == .horizontal
        // 横向：显示时宽高互换（拼接空间的「高」是向右生长的长度）
        let displayPixelSize = isHorizontal
            ? CGSize(width: max(bodyHeight, 1), height: pixelWidth)
            : CGSize(width: pixelWidth, height: max(bodyHeight, 1))
        let layout = ScrollCaptureLayout.previewCard(
            contentPixelSize: displayPixelSize,
            columnSize: column
        )
        let scale = max(layout.scale, 0.0001)

        // 1. 各段在像素空间中的位置不随缩放变化，直接设置，不做动画
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pixelLayer.bounds = CGRect(x: 0, y: 0, width: pixelWidth, height: max(bodyHeight, 1))
        // 相邻两段之间略微重叠避免半像素缝隙，但限制最大重叠比例，防止 60000px 超长图把缩略图拉长遮挡底部
        let rawSeamOverlap = ceil(1 / (scale * backingScale))
        var liveIDs = Set<Int>(minimumCapacity: tiles.count)
        for (index, tile) in tiles.enumerated() {
            liveIDs.insert(tile.id)
            let isLast = index == tiles.count - 1
            let seamOverlap = isLast ? 0 : min(rawSeamOverlap, max(1, CGFloat(tile.height) * 0.015))
            let frame = CGRect(
                x: 0,
                y: CGFloat(tile.originY),
                width: pixelWidth,
                height: CGFloat(tile.height) + seamOverlap
            )
            let layer = tileLayers[tile.id] ?? makeTileLayer(tileID: tile.id)
            if (layer.contents as AnyObject?) !== tile.image {
                layer.contents = tile.image
            }
            layer.frame = frame
            layer.zPosition = CGFloat(index)
        }
        for (id, layer) in tileLayers where !liveIDs.contains(id) {
            layer.removeFromSuperlayer()
            tileLayers[id] = nil
        }
        CATransaction.commit()

        // 2. 卡片尺寸与整体缩放一起做动画：卡片向下生长，内容平滑缩小（尊重减少动态效果）。
        // 拼接每秒可达 120 次更新，隐式动画每次都从「上一个目标值」重新起步，画面会一顿一顿地往前跳；
        // 这里显式从「当前显示的值」接着动画，连续追加时卡片像被匀速拉长一样顺滑
        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let animatedKeys: [(CALayer, String)] = [
            (cardLayer, "bounds"), (cardLayer, "position"), (cardLayer, "shadowPath"),
            (contentLayer, "bounds"), (contentLayer, "position"),
            (pixelLayer, "transform"),
        ]
        let startValues: [Any?] = shouldAnimate
            ? animatedKeys.map { layer, key in layer.presentation()?.value(forKeyPath: key) }
            : []

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let cardX: CGFloat = !isHorizontal && side == .left ? column.width - layout.size.width : 0
        let cardY: CGFloat = isHorizontal && alignsToBottom ? column.height - layout.size.height : 0
        cardLayer.frame = CGRect(x: cardX, y: cardY, width: layout.size.width, height: layout.size.height)
        cardLayer.shadowPath = CGPath(
            roundedRect: cardLayer.bounds,
            cornerWidth: cardLayer.cornerRadius,
            cornerHeight: cardLayer.cornerRadius,
            transform: nil
        )
        let padding = ScrollCaptureLayout.previewPadding
        contentLayer.frame = cardLayer.bounds.insetBy(dx: padding, dy: padding)
        if isHorizontal {
            // 关于对角线翻转并缩放：拼接空间 (u, v) → 显示 (v·s, u·s)，转置的图像条转回正常方向
            pixelLayer.transform = CATransform3DMakeAffineTransform(
                CGAffineTransform(a: 0, b: scale, c: scale, d: 0, tx: 0, ty: 0)
            )
        } else {
            pixelLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        }
        if shouldAnimate {
            for ((layer, key), from) in zip(animatedKeys, startValues) {
                guard let from else { continue }
                let animation = CABasicAnimation(keyPath: key)
                animation.fromValue = from
                animation.toValue = layer.value(forKeyPath: key)
                animation.duration = Self.growthDuration
                animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
                // 同名键替换上一段动画：始终只有一段在跑
                layer.add(animation, forKey: "growth.\(key)")
            }
        }
        CATransaction.commit()
    }

    /// 预览卡片生长动画时长：每次更新都从当前显示值续接，时长越短越跟手（0.2 秒时明显落后于页面）
    private static let growthDuration: CFTimeInterval = 0.14

    private func makeTileLayer(tileID: Int) -> CALayer {
        let layer = CALayer()
        layer.contentsGravity = .resize
        // 预览缩小倍数很大（常见 1/10 以下），用三线性过滤避免条纹与闪烁
        layer.minificationFilter = .trilinear
        layer.magnificationFilter = .linear
        layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "zPosition": NSNull()]
        pixelLayer.addSublayer(layer)
        tileLayers[tileID] = layer
        return layer
    }

    /// 卡片中「图片」部分在 AppKit 全局坐标中的位置（用于完成时飞向预览卡片）
    var imageRectGlobal: CGRect {
        let card = cardLayer.frame.insetBy(dx: ScrollCaptureLayout.previewPadding, dy: ScrollCaptureLayout.previewPadding)
        return CGRect(
            x: frame.minX + card.minX,
            y: frame.maxY - card.maxY,
            width: card.width,
            height: card.height
        )
    }

    func fadeIn() {
        fadeInPanel(self, offsetY: 0)
    }

    func fadeOut(duration: TimeInterval = 0.16, completion: (@MainActor () -> Void)? = nil) {
        fadeOutPanel(self, duration: duration, completion: completion)
    }
}

// MARK: - 淡入淡出

/// 面板淡入：可选从下方轻微上浮，弹簧收尾
@MainActor
func fadeInPanel(_ panel: NSWindow, offsetY: CGFloat) {
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    let target = panel.frame
    if offsetY != 0, !reduceMotion {
        panel.setFrame(target.offsetBy(dx: 0, dy: -offsetY), display: false)
    }
    panel.orderFrontRegardless()
    NSAnimationContext.runAnimationGroup { context in
        context.duration = reduceMotion ? 0.12 : 0.24
        context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
        panel.animator().alphaValue = 1
        if offsetY != 0, !reduceMotion {
            panel.animator().setFrame(target, display: true)
        }
    }
}

/// 面板淡出后关闭
@MainActor
func fadeOutPanel(_ panel: NSWindow, duration: TimeInterval, completion: (@MainActor () -> Void)?) {
    NSAnimationContext.runAnimationGroup { context in
        context.duration = duration
        context.timingFunction = CAMediaTimingFunction(name: .easeIn)
        panel.animator().alphaValue = 0
    } completionHandler: {
        MainActor.assumeIsolated {
            panel.orderOut(nil)
            panel.close()
            completion?()
        }
    }
}
