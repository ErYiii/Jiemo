import AppKit
import CoreGraphics
import SwiftUI

/// 桌面贴图置顶窗口管理器（支持同时钉多张截图对照参考）
@MainActor
final class PinWindowManager {

    static let shared = PinWindowManager()

    private var windows: [UUID: PinnedScreenshotWindow] = [:]

    var activeCount: Int { windows.count }

    /// 创建并展示一张置顶贴图窗口
    func pin(
        image: CGImage,
        pngData: Data,
        backingScale: CGFloat,
        initialOrigin: CGPoint? = nil,
        onReannotate: (() -> Void)? = nil,
        onSave: @escaping (CGImage, Data) -> URL?
    ) {
        let id = UUID()
        let window = PinnedScreenshotWindow(
            id: id,
            image: image,
            pngData: pngData,
            backingScale: backingScale,
            initialOrigin: initialOrigin,
            onReannotate: { [weak self] in
                self?.close(id: id)
                onReannotate?()
            },
            onSave: onSave,
            onClose: { [weak self] in
                self?.close(id: id)
            },
            onCloseAll: { [weak self] in
                self?.closeAll()
            }
        )
        windows[id] = window
        window.orderFrontRegardless()
    }

    func close(id: UUID) {
        guard let window = windows.removeValue(forKey: id) else { return }
        window.orderOut(nil)
        window.close()
    }

    func closeAll() {
        let all = Array(windows.values)
        windows.removeAll()
        for win in all {
            win.orderOut(nil)
            win.close()
        }
    }
}

/// 独立桌面置顶贴图窗口
///
/// 交互体验对标 Snipaste / Shottr 贴图：
/// - 任意位置左键拖拽移动；
/// - 滚轮 / 双指滚动平滑缩放（50% ~ 300%）；
/// - Option + 滚轮调节窗口透明度（25% ~ 100%）；
/// - 鼠标悬停显示极简毛玻璃操作栏（标注 / 复制 / 保存 / 100% / 关闭）；
/// - 双击、Esc 或 ⌘W 立即关闭；右键打开完整快捷菜单。
@MainActor
final class PinnedScreenshotWindow: NSPanel {

    let pinID: UUID
    private let cgImage: CGImage
    private let pngData: Data
    private let backingScale: CGFloat
    private let baseLogicalSize: CGSize
    private let initialFitRatio: CGFloat
    private var zoomScale: CGFloat = 1.0
    private var contentOpacity: CGFloat = 1.0

    private let onReannotate: (() -> Void)?
    private let onSave: (CGImage, Data) -> URL?
    private let onCloseCallback: () -> Void
    private let onCloseAllCallback: () -> Void

    private var pinView: PinnedContentView?

    init(
        id: UUID,
        image: CGImage,
        pngData: Data,
        backingScale: CGFloat,
        initialOrigin: CGPoint?,
        onReannotate: (() -> Void)?,
        onSave: @escaping (CGImage, Data) -> URL?,
        onClose: @escaping () -> Void,
        onCloseAll: @escaping () -> Void
    ) {
        self.pinID = id
        self.cgImage = image
        self.pngData = pngData
        self.backingScale = max(backingScale, 1.0)
        self.onReannotate = onReannotate
        self.onSave = onSave
        self.onCloseCallback = onClose
        self.onCloseAllCallback = onCloseAll

        // 截图的真实逻辑尺寸（可能是 826.5pt 这类半点值），不做任何取整或最小值拉伸：
        // 以前用 max(80, w) × max(60, h) 强制最小尺寸，小截图会被拉宽 / 拉高变形；
        // 100% 时又把尺寸四舍五入到整点，图像被轻微缩放而发糊
        let rawSize = CGSize(
            width: CGFloat(image.width) / self.backingScale,
            height: CGFloat(image.height) / self.backingScale
        )

        let mouse = NSEvent.mouseLocation
        let anchorPoint = initialOrigin ?? mouse
        let screen = NSScreen.screens.first(where: { $0.frame.contains(anchorPoint) })
            ?? NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let screenScale = max(screen?.backingScaleFactor ?? self.backingScale, 1.0)

        // 若截图超大（如全屏图），初始贴图自动适配至屏幕 72% 以内，避免霸占整屏
        let maxW = visible.width * 0.72
        let maxH = visible.height * 0.72
        let fitRatio = min(1.0, min(maxW / rawSize.width, maxH / rawSize.height))
        let initialSize = Self.pixelAlignedSize(
            CGSize(width: rawSize.width * fitRatio, height: rawSize.height * fitRatio),
            scale: screenScale
        )
        self.baseLogicalSize = rawSize
        self.initialFitRatio = fitRatio
        self.zoomScale = fitRatio

        let origin: CGPoint
        if let initialOrigin {
            // 选区所在原位贴图；超出屏幕时推回可见区域，避免贴图一出现就半截在屏幕外
            origin = CGPoint(
                x: min(max(initialOrigin.x, visible.minX), max(visible.minX, visible.maxX - initialSize.width)),
                y: min(max(initialOrigin.y, visible.minY), max(visible.minY, visible.maxY - initialSize.height))
            )
        } else {
            origin = CGPoint(
                x: (visible.midX - initialSize.width * 0.5).rounded(),
                y: (visible.midY - initialSize.height * 0.5).rounded()
            )
        }

        super.init(
            contentRect: CGRect(origin: origin, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        let view = PinnedContentView(
            frame: CGRect(origin: .zero, size: initialSize),
            image: image,
            naturalSize: rawSize,
            imageScale: self.backingScale,
            canReannotate: onReannotate != nil
        )
        view.isAtNaturalSize = abs(fitRatio - 1.0) < 0.0005
        view.onScrollZoom = { [weak self] delta, isOption, isPrecise in
            self?.handleScroll(delta: delta, isOption: isOption, isPrecise: isPrecise)
        }
        view.onDoubleClick = { [weak self] in
            self?.onCloseCallback()
        }
        view.onAction = { [weak self] action in
            self?.performPinAction(action)
        }
        view.onContextMenu = { [weak self] in
            self?.buildContextMenu() ?? NSMenu()
        }

        contentView = view
        pinView = view
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 {
            onCloseCallback()
            return
        }
        if flags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "w":
                onCloseCallback()
                return
            case "c":
                performPinAction(.copy)
                return
            case "s":
                performPinAction(.save)
                return
            case "0":
                performPinAction(.resetZoom)
                return
            case "=", "+":
                applyZoom(min(3.0, zoomScale * 1.15))
                return
            case "-":
                applyZoom(max(minimumZoom, zoomScale / 1.15))
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    /// 滚轮缩放 / 调透明度
    ///
    /// 触控板一次轻扫会连发几十个精细滚动事件，不能每个事件固定缩放一档（会瞬间冲到上限），
    /// 改为按滚动量指数缩放：鼠标滚轮每格约 6%，触控板随手指距离连续平滑变化。
    private func handleScroll(delta: CGFloat, isOption: Bool, isPrecise: Bool) {
        guard abs(delta) > 0.01 else { return }
        if isOption {
            let step = isPrecise ? delta * 0.004 : (delta > 0 ? 0.05 : -0.05)
            contentOpacity = min(1.0, max(0.25, contentOpacity + step))
            alphaValue = contentOpacity
            pinView?.showHint("透明度 \(Int((contentOpacity * 100).rounded()))%")
            return
        }

        let exponent = isPrecise ? delta * 0.006 : (delta > 0 ? 0.058 : -0.058)
        var nextZoom = min(3.0, max(minimumZoom, zoomScale * exp(exponent)))
        // 缩放经过 100% 时吸附一下：滚轮来回调整后很容易回到 1:1 像素清晰显示
        // （已在 100% 附近时不吸附，否则会卡在 100% 滚不动）
        let crossesOne = (zoomScale - 1.0) * (nextZoom - 1.0) < 0
        let approachesOne = abs(nextZoom - 1.0) < 0.02 && abs(zoomScale - 1.0) >= 0.02
        if crossesOne || approachesOne {
            nextZoom = 1.0
        }
        guard abs(nextZoom - zoomScale) > 0.0005 else { return }
        applyZoom(nextZoom)
    }

    /// 最小缩放：保证短边不小于 24pt，且不高于初始自适应比例（避免细长图首次滚动猛跳放大）
    private var minimumZoom: CGFloat {
        let shortSide = max(1, min(baseLogicalSize.width, baseLogicalSize.height))
        return min(initialFitRatio, max(0.30, 24 / shortSide))
    }

    /// 尺寸对齐到屏幕物理像素网格（2x 屏允许半点），避免整点取整引起的拉伸
    private static func pixelAlignedSize(_ size: CGSize, scale: CGFloat) -> CGSize {
        CGSize(
            width: max(1, (size.width * scale).rounded()) / scale,
            height: max(1, (size.height * scale).rounded()) / scale
        )
    }

    private func applyZoom(_ newZoom: CGFloat) {
        zoomScale = newZoom
        let scale = max(screen?.backingScaleFactor ?? backingScale, 1.0)
        let targetSize = Self.pixelAlignedSize(
            CGSize(width: baseLogicalSize.width * zoomScale, height: baseLogicalSize.height * zoomScale),
            scale: scale
        )
        // 以窗口中心为锚点缩放，原点对齐物理像素
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let newOrigin = CGPoint(
            x: ((center.x - targetSize.width * 0.5) * scale).rounded() / scale,
            y: ((center.y - targetSize.height * 0.5) * scale).rounded() / scale
        )
        pinView?.isAtNaturalSize = abs(zoomScale - 1.0) < 0.0005
        setFrame(CGRect(origin: newOrigin, size: targetSize), display: true)
        pinView?.showHint("\(Int((zoomScale * 100).rounded()))%")
    }

    private func performPinAction(_ action: PinOverlayAction) {
        switch action {
        case .annotate:
            onReannotate?()
        case .copy:
            ExportService.copyToPasteboard(image: cgImage, pngData: pngData, backingScale: backingScale)
            pinView?.showHint("已复制到剪贴板")
        case .save:
            if let url = onSave(cgImage, pngData) {
                pinView?.showHint("已保存 \(url.lastPathComponent)")
            }
        case .resetZoom:
            applyZoom(1.0)
        case .resetOpacity:
            contentOpacity = 1.0
            alphaValue = 1.0
            pinView?.showHint("透明度 100%")
        case .close:
            onCloseCallback()
        case .closeAll:
            onCloseAllCallback()
        }
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        if onReannotate != nil {
            let item = NSMenuItem(title: "继续标注...", action: #selector(menuAnnotate), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            menu.addItem(.separator())
        }

        let copyItem = NSMenuItem(title: "复制图像（⌘C）", action: #selector(menuCopy), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        let saveItem = NSMenuItem(title: "保存为 PNG（⌘S）", action: #selector(menuSave), keyEquivalent: "")
        saveItem.target = self
        menu.addItem(saveItem)

        menu.addItem(.separator())

        let resetZoomItem = NSMenuItem(title: "还原 100% 大小（⌘0）", action: #selector(menuResetZoom), keyEquivalent: "")
        resetZoomItem.target = self
        menu.addItem(resetZoomItem)

        let resetAlphaItem = NSMenuItem(title: "恢复 100% 不透明", action: #selector(menuResetOpacity), keyEquivalent: "")
        resetAlphaItem.target = self
        menu.addItem(resetAlphaItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: "关闭贴图（Esc）", action: #selector(menuClose), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)

        if PinWindowManager.shared.activeCount > 1 {
            let closeAllItem = NSMenuItem(title: "关闭全部贴图", action: #selector(menuCloseAll), keyEquivalent: "")
            closeAllItem.target = self
            menu.addItem(closeAllItem)
        }
        return menu
    }

    @objc private func menuAnnotate() { performPinAction(.annotate) }
    @objc private func menuCopy() { performPinAction(.copy) }
    @objc private func menuSave() { performPinAction(.save) }
    @objc private func menuResetZoom() { performPinAction(.resetZoom) }
    @objc private func menuResetOpacity() { performPinAction(.resetOpacity) }
    @objc private func menuClose() { performPinAction(.close) }
    @objc private func menuCloseAll() { performPinAction(.closeAll) }
}

private enum PinOverlayAction {
    case annotate
    case copy
    case save
    case resetZoom
    case resetOpacity
    case close
    case closeAll
}

// MARK: - 贴图内容视图与悬停微型操作栏

@MainActor
private final class PinnedContentView: NSView {

    /// 滚轮回调：(滚动量, 是否按住 ⌥, 是否为触控板精细滚动)
    var onScrollZoom: ((CGFloat, Bool, Bool) -> Void)?
    var onDoubleClick: (() -> Void)?
    var onAction: ((PinOverlayAction) -> Void)?
    var onContextMenu: (() -> NSMenu)?

    private let image: CGImage
    /// 图像 100% 时的逻辑尺寸（pt）
    private let naturalSize: CGSize
    /// 图像自身的像素倍率（截图所在屏的 backingScale）
    private let imageScale: CGFloat
    private let canReannotate: Bool
    /// 是否处于 100% 缩放：此时按原始像素 1:1 绘制，不经过任何插值缩放
    var isAtNaturalSize: Bool = false {
        didSet { if oldValue != isAtNaturalSize { needsDisplay = true } }
    }
    private var trackingRef: NSTrackingArea?
    private var controlsHosting: NSHostingView<PinHoverBarView>?
    private var isControlsCompact: Bool = false
    private var hintHosting: NSHostingView<PinHintPillView>?
    private var hintResetTask: DispatchWorkItem?
    private var isHovered: Bool = false

    init(frame: CGRect, image: CGImage, naturalSize: CGSize, imageScale: CGFloat, canReannotate: Bool) {
        self.image = image
        self.naturalSize = naturalSize
        self.imageScale = imageScale
        self.canReannotate = canReannotate
        super.init(frame: frame)

        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        // 暗色发丝边：在浅色与深色背景上都能分清边界，且不会像白色描边那样形成“白边”
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.black.withAlphaComponent(0.28).cgColor

        setupHoverControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 Storyboard 初始化 PinnedContentView")
    }

    private func setupHoverControls() {
        let compact = bounds.width < 165
        isControlsCompact = compact
        let bar = PinHoverBarView(
            canReannotate: canReannotate,
            isCompact: compact,
            onAction: { [weak self] action in self?.onAction?(action) }
        )
        let hosting = NSHostingView(rootView: bar)
        hosting.alphaValue = 0
        hosting.isHidden = true
        addSubview(hosting)
        controlsHosting = hosting
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingRef = area
    }

    override func layout() {
        super.layout()
        layoutControls()
        layoutHint()
    }

    private func layoutControls() {
        guard let hosting = controlsHosting else { return }
        let shouldCompact = bounds.width < 165
        if shouldCompact != isControlsCompact {
            isControlsCompact = shouldCompact
            hosting.rootView = PinHoverBarView(
                canReannotate: canReannotate,
                isCompact: shouldCompact,
                onAction: { [weak self] action in self?.onAction?(action) }
            )
        }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        let x = bounds.width <= size.width + 12
            ? max(2, (bounds.width - size.width) * 0.5)
            : max(6, bounds.width - size.width - 8)
        let y = bounds.height <= size.height + 12
            ? max(2, (bounds.height - size.height) * 0.5)
            : max(6, bounds.height - size.height - 8)
        hosting.frame = CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    private func layoutHint() {
        guard let hint = hintHosting else { return }
        hint.layoutSubtreeIfNeeded()
        let size = hint.fittingSize
        hint.frame = CGRect(
            x: (bounds.width - size.width) * 0.5,
            y: 10,
            width: size.width,
            height: size.height
        )
    }

    func showHint(_ text: String) {
        hintResetTask?.cancel()
        if let existing = hintHosting {
            existing.rootView = PinHintPillView(text: text)
        } else {
            let hosting = NSHostingView(rootView: PinHintPillView(text: text))
            addSubview(hosting)
            hintHosting = hosting
        }
        layoutHint()
        hintHosting?.isHidden = false
        hintHosting?.alphaValue = 1

        let task = DispatchWorkItem { [weak self] in
            guard let hint = self?.hintHosting else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                hint.animator().alphaValue = 0
            } completionHandler: {
                Task { @MainActor in
                    hint.isHidden = true
                }
            }
        }
        hintResetTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: task)
    }

    // 图像直接作为图层内容交给 GPU 合成与缩放：
    // 以前在 draw(_:) 里用 CPU 高质量重采样整张原图，4K 贴图滚轮缩放每帧要几十毫秒，明显跟不上手指；
    // 而且每张贴图还要多占一份窗口尺寸的位图缓存。现在缩放只改窗口尺寸，像素由 GPU 实时采样。
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        if layer.contents == nil {
            layer.contents = image
        }
        layer.contentsGravity = .resize
        // 100% 且图像倍率与屏幕一致：物理像素与截图像素一一对应，用最近邻保证绝对锐利；
        // 其它缩放比例用三线性（缩小）/ 线性（放大）平滑采样
        let screenScale = window?.backingScaleFactor ?? imageScale
        let isPixelExact = isAtNaturalSize && abs(screenScale - imageScale) < 0.01
        layer.magnificationFilter = isPixelExact ? .nearest : .linear
        layer.minificationFilter = isPixelExact ? .nearest : .trilinear
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor
        guard let hosting = controlsHosting else { return }
        layoutControls()
        hosting.isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            hosting.animator().alphaValue = 1
        }
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.black.withAlphaComponent(0.28).cgColor
        guard let hosting = controlsHosting else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            hosting.animator().alphaValue = 0
        } completionHandler: {
            Task { @MainActor in
                if !self.isHovered {
                    hosting.isHidden = true
                }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        let isOption = event.modifierFlags.contains(.option)
        onScrollZoom?(delta, isOption, event.hasPreciseScrollingDeltas)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onContextMenu?()
    }
}

private struct PinHoverBarView: View {
    let canReannotate: Bool
    var isCompact: Bool = false
    let onAction: (PinOverlayAction) -> Void

    var body: some View {
        HStack(spacing: 3) {
            if !isCompact, canReannotate {
                PinMiniButton(symbol: "pencil.tip", tooltip: "继续标注") {
                    onAction(.annotate)
                }
            }
            PinMiniButton(symbol: "doc.on.doc", tooltip: "复制图像（⌘C）") {
                onAction(.copy)
            }
            if !isCompact {
                PinMiniButton(symbol: "square.and.arrow.down", tooltip: "保存 PNG（⌘S）") {
                    onAction(.save)
                }
                PinMiniButton(symbol: "1.magnifyingglass", tooltip: "还原 100%（⌘0）") {
                    onAction(.resetZoom)
                }
            }
            PinMiniButton(symbol: "xmark", tooltip: "关闭贴图（Esc）") {
                onAction(.close)
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 4)
        .background(.ultraThinMaterial, in: .capsule)
        .overlay {
            Capsule()
                .strokeBorder(.white.opacity(0.25), lineWidth: 0.75)
        }
        .shadow(color: .black.opacity(0.28), radius: 8, x: 0, y: 2)
    }
}

private struct PinMiniButton: View {
    let symbol: String
    let tooltip: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 22, height: 22)
                .background(hovered ? Color.primary.opacity(0.14) : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .onHover { hovered = $0 }
    }
}

private struct PinHintPillView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.black.opacity(0.76), in: .capsule)
    }
}
