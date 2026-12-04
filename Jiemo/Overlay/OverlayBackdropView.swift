import AppKit
import QuartzCore

/// 覆盖层底座：冻结底图 + 按需压暗遮罩 + 窗口悬停细描边 + 全屏虚线十字参考线
///
/// 视觉分两态（对标 Shottr）：
/// - **空闲态（还没按下鼠标）**：不压暗，冻结底图与真实桌面完全一致，按下快捷键后画面
///   “纹丝不动”，只多出一组黑白虚线十字参考线与精细十字光标，所以感觉瞬间、零延迟。
/// - **框选 / 已选态**：选区外压暗、选区内保持原亮度；压暗以 120ms 柔和淡入出现。
///
/// 性能架构：
/// - 遮罩采用 4 块纯色 GPU `CALayer`（上/下/左/右拼出中间挖空），拖拽时只改 frame，零矢量光栅化。
/// - 十字参考线为固定路径的虚线图层，只栅格化一次，移动时只改位置，纯 GPU 合成。
/// - 所有跟随鼠标的变化一律禁用隐式动画，保证与硬件光标同帧。
///
/// 采用 layer-hosting 模式（左下原点）；对外接口统一接收顶左坐标，内部换算。
@MainActor
final class OverlayBackdropView: NSView {

    /// 选区外压暗浓度（对标 Shottr 实拍观感：明显压暗但保留桌面细节）
    static let dimAlpha: CGFloat = 0.42
    /// 压暗出现 / 消失的淡入淡出时长
    private static let dimFadeDuration: CFTimeInterval = 0.12
    /// 虚线十字参考线的线宽（pt）与虚线节奏
    private static let guideThickness: CGFloat = 1
    private static let guideDashPattern: [NSNumber] = [4, 4]

    private let rootLayer = CALayer()
    private let frozenLayer = CALayer()

    /// 4 块纯色遮罩面板容器（整体 opacity 控制压暗显隐）
    private let dimContainer = CALayer()
    private let dimTop = CALayer()
    private let dimBottom = CALayer()
    private let dimLeft = CALayer()
    private let dimRight = CALayer()

    private let beautifyLayer = BeautifyPreviewLayer()

    /// 空闲态悬停窗口提示：外圈极淡暗色 + 内圈白色细线，不压暗、不填充、不做动画
    private let hoverOuterLayer = CALayer()
    private let hoverInnerLayer = CALayer()

    /// 全屏黑白虚线十字参考线（暗色实线打底 + 白色虚线，深浅背景上都清晰）
    private let guideH = CALayer()
    private let guideV = CALayer()

    /// 元素级捕获高亮：青色细线 + 角标，区别于窗口吸附的白色细描边
    private let elementHighlightLayer = CALayer()

    private var currentCutout: CGRect?
    private var currentHover: CGRect?
    private var currentElementHighlight: CGRect?
    private var isDimVisible = false
    private var hasInitializedDimLayout = false

    init(snapshot: CaptureSnapshot) {
        let bounds = CGRect(origin: .zero, size: snapshot.logicalSize)
        let scale = snapshot.backingScaleFactor
        super.init(frame: bounds)

        layer = rootLayer
        wantsLayer = true
        rootLayer.frame = bounds
        rootLayer.contentsScale = scale

        frozenLayer.frame = bounds
        frozenLayer.contents = snapshot.image
        frozenLayer.contentsScale = scale
        frozenLayer.contentsGravity = .resize
        frozenLayer.magnificationFilter = .nearest
        frozenLayer.actions = Self.noAnimations

        dimContainer.frame = bounds
        dimContainer.contentsScale = scale
        dimContainer.actions = Self.noAnimations
        // 空闲态不压暗：初始完全透明
        dimContainer.opacity = 0
        let dimColor = NSColor.black.withAlphaComponent(Self.dimAlpha).cgColor
        for panel in [dimTop, dimBottom, dimLeft, dimRight] {
            panel.backgroundColor = dimColor
            panel.contentsScale = scale
            panel.actions = Self.noAnimations
            dimContainer.addSublayer(panel)
        }
        dimTop.frame = bounds
        dimBottom.frame = .zero
        dimLeft.frame = .zero
        dimRight.frame = .zero

        beautifyLayer.frame = bounds
        beautifyLayer.applyContentsScale(scale)

        hoverOuterLayer.borderColor = NSColor.black.withAlphaComponent(0.30).cgColor
        hoverOuterLayer.borderWidth = 1
        hoverInnerLayer.borderColor = NSColor.white.withAlphaComponent(0.92).cgColor
        hoverInnerLayer.borderWidth = 1
        for layer in [hoverOuterLayer, hoverInnerLayer] {
            layer.frame = .zero
            layer.isHidden = true
            layer.contentsScale = scale
            layer.actions = Self.noAnimations
        }

        configureGuide(guideH, horizontal: true, length: bounds.width, scale: scale)
        configureGuide(guideV, horizontal: false, length: bounds.height, scale: scale)

        // 元素级捕获预选：对标 Snipaste 的清晰蓝框 + 极轻填充，浅色/深色背景下都能一眼看到
        elementHighlightLayer.borderColor = NSColor.systemBlue.withAlphaComponent(0.95).cgColor
        elementHighlightLayer.borderWidth = 2.0
        elementHighlightLayer.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.10).cgColor
        elementHighlightLayer.cornerRadius = 3
        elementHighlightLayer.frame = .zero
        elementHighlightLayer.isHidden = true
        elementHighlightLayer.contentsScale = scale
        elementHighlightLayer.actions = Self.noAnimations

        for sublayer in [
            frozenLayer, dimContainer, beautifyLayer, hoverOuterLayer, hoverInnerLayer,
            elementHighlightLayer, guideH, guideV
        ] {
            rootLayer.addSublayer(sublayer)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 Storyboard 初始化 OverlayBackdropView")
    }

    /// 禁用所有隐式动画：跟随鼠标的元素必须与硬件光标同帧，任何插值都会显得拖泥带水
    private static let noAnimations: [String: CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "hidden": NSNull(),
        "opacity": NSNull(), "backgroundColor": NSNull(), "contents": NSNull(), "sublayers": NSNull()
    ]

    /// 底座不参与事件处理，所有鼠标事件交给上层画布
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // MARK: - 遮罩与悬停

    /// 是否处于压暗状态（测试与调试用）
    var isDimmed: Bool { isDimVisible }

    /// 同步遮罩与悬停提示
    ///
    /// - Parameters:
    ///   - cutout: 压暗时保持原亮度的区域（选区），顶左坐标；nil 表示整屏压暗
    ///   - dimmed: 是否压暗。空闲态为 false（画面与桌面完全一致），框选 / 已选态为 true
    ///   - hover: 空闲态悬停窗口的细描边区域，顶左坐标；nil 表示隐藏
    func update(cutout: CGRect?, dimmed: Bool, hover: CGRect?) {
        let changed = !hasInitializedDimLayout
            || cutout != currentCutout
            || hover != currentHover
            || dimmed != isDimVisible
        guard changed else { return }
        hasInitializedDimLayout = true
        currentCutout = cutout
        currentHover = hover

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        applyFourPanelCutout(cutout)
        setDimVisible(dimmed)

        if let hover, hover.width >= 2, hover.height >= 2 {
            let inner = alignedLayerRect(hover)
            hoverInnerLayer.frame = inner
            hoverOuterLayer.frame = inner.insetBy(dx: -1, dy: -1)
            hoverInnerLayer.isHidden = false
            hoverOuterLayer.isHidden = false
        } else {
            hoverInnerLayer.isHidden = true
            hoverOuterLayer.isHidden = true
        }

        CATransaction.commit()
    }

    /// 压暗显隐：以显式动画淡入淡出，模型值立即到位（截图 / 测试读取的都是最终态）
    private func setDimVisible(_ visible: Bool) {
        guard visible != isDimVisible else { return }
        isDimVisible = visible
        let target: Float = visible ? 1 : 0
        let from = dimContainer.presentation()?.opacity ?? dimContainer.opacity
        dimContainer.opacity = target

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = target
        fade.duration = Self.dimFadeDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        dimContainer.add(fade, forKey: "dimFade")
    }

    /// 使用 4 块无缝拼接的纯色 GPU 矩形框出中间挖空区，严丝合缝无叠缝、0 矢量路径开销
    private func applyFourPanelCutout(_ cutout: CGRect?) {
        let w = bounds.width
        let h = bounds.height

        guard let cutout, cutout.width >= 1, cutout.height >= 1 else {
            dimTop.frame = CGRect(x: 0, y: 0, width: w, height: h)
            dimBottom.frame = .zero
            dimLeft.frame = .zero
            dimRight.frame = .zero
            return
        }

        let r = alignedLayerRect(cutout)
        let minX = max(0, min(w, r.minX))
        let maxX = max(minX, min(w, r.maxX))
        let minY = max(0, min(h, r.minY))
        let maxY = max(minY, min(h, r.maxY))

        dimTop.frame = CGRect(x: 0, y: maxY, width: w, height: max(0, h - maxY))
        dimBottom.frame = CGRect(x: 0, y: 0, width: w, height: minY)
        dimLeft.frame = CGRect(x: 0, y: minY, width: minX, height: max(0, maxY - minY))
        dimRight.frame = CGRect(x: maxX, y: minY, width: max(0, w - maxX), height: max(0, maxY - minY))
    }

    /// 更新元素级捕获高亮（顶左坐标；nil 表示隐藏）
    func updateElementHighlight(_ rect: CGRect?) {
        guard rect != currentElementHighlight else { return }
        currentElementHighlight = rect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let rect, rect.width >= 2, rect.height >= 2 {
            elementHighlightLayer.frame = alignedLayerRect(rect)
            elementHighlightLayer.isHidden = false
        } else {
            elementHighlightLayer.isHidden = true
        }
        CATransaction.commit()
    }

    /// 同步 macOS 外观实时预览层（壁纸衬垫 / 透明棋盘格 / 真实投影 / 连续圆角 / 红黄绿标题栏）
    func updateBeautify(selection: CGRect?, config: BeautifyConfig) {
        beautifyLayer.update(selection: selection, config: config, containerSize: bounds.size)
    }

    // MARK: - 虚线十字参考线

    /// 构建一条全屏参考线：暗色实线打底保证浅色背景可见，白色虚线保证深色背景可见
    private func configureGuide(_ guide: CALayer, horizontal: Bool, length: CGFloat, scale: CGFloat) {
        let t = Self.guideThickness
        guide.frame = horizontal
            ? CGRect(x: 0, y: 0, width: length, height: t)
            : CGRect(x: 0, y: 0, width: t, height: length)
        guide.isHidden = true
        guide.contentsScale = scale
        guide.actions = Self.noAnimations

        let base = CALayer()
        base.frame = guide.bounds
        base.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        base.contentsScale = scale
        base.actions = Self.noAnimations

        // 路径固定、只栅格化一次；之后移动整条线只改 position
        let dash = CAShapeLayer()
        dash.frame = guide.bounds
        dash.contentsScale = scale
        dash.actions = Self.noAnimations
        let path = CGMutablePath()
        if horizontal {
            path.move(to: CGPoint(x: 0, y: t / 2))
            path.addLine(to: CGPoint(x: length, y: t / 2))
        } else {
            path.move(to: CGPoint(x: t / 2, y: 0))
            path.addLine(to: CGPoint(x: t / 2, y: length))
        }
        dash.path = path
        dash.fillColor = nil
        dash.strokeColor = NSColor.white.withAlphaComponent(0.92).cgColor
        dash.lineWidth = t
        dash.lineDashPattern = Self.guideDashPattern
        dash.lineCap = .butt

        guide.addSublayer(base)
        guide.addSublayer(dash)
    }

    /// 更新虚线十字参考线位置（顶左坐标，按物理像素对齐保证锐利）；nil 表示隐藏
    func updateCrosshair(at point: CGPoint?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let point {
            let scale = max(rootLayer.contentsScale, 1.0)
            let half = Self.guideThickness / 2
            // 线条以光标热点为中心，起点对齐到物理像素网格
            let x = ((point.x - half) * scale).rounded() / scale
            let yLayer = ((bounds.height - point.y - half) * scale).rounded() / scale
            guideV.frame.origin = CGPoint(x: x, y: 0)
            guideH.frame.origin = CGPoint(x: 0, y: yLayer)
            guideH.isHidden = false
            guideV.isHidden = false
        } else {
            guideH.isHidden = true
            guideV.isHidden = true
        }
        CATransaction.commit()
    }

    /// 释放大尺寸底图
    func teardown() {
        frozenLayer.contents = nil
        beautifyLayer.teardown()
    }

    /// 顶左坐标 → 整数对齐的图层左下坐标，确保 4 块半透明遮罩边缘绝不出现叠缝
    private func alignedLayerRect(_ rect: CGRect) -> CGRect {
        let std = rect.standardized
        let minX = std.minX.rounded()
        let maxX = std.maxX.rounded()
        let topMinY = std.minY.rounded()
        let topMaxY = std.maxY.rounded()
        return CGRect(
            x: minX,
            y: bounds.height - topMaxY,
            width: max(0, maxX - minX),
            height: max(0, topMaxY - topMinY)
        )
    }
}
