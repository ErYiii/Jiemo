import AppKit
import CoreGraphics
import SwiftUI

/// 桌面贴图置顶窗口管理器（支持同时钉多张截图对照参考）
@MainActor
final class PinWindowManager {

    static let shared = PinWindowManager()

    private var windows: [UUID: PinnedScreenshotWindow] = [:]

    var activeCount: Int { windows.count }

    /// 接管一个已构造好的贴图窗口（用于跨重启恢复）
    func adopt(_ window: PinnedScreenshotWindow) {
        windows[window.pinID] = window
    }

    /// 创建并展示一张置顶贴图窗口
    func pin(
        image: CGImage,
        pngData: Data,
        backingScale: CGFloat,
        initialOrigin: CGPoint? = nil,
        anchorRect: CGRect? = nil,
        id: UUID? = nil,
        onReannotate: (() -> Void)? = nil,
        onSave: @escaping (CGImage, Data, @escaping @MainActor (URL?) -> Void) -> Void,
        onClosed: (() -> Void)? = nil
    ) {
        let id = id ?? UUID()
        let window = PinnedScreenshotWindow(
            id: id,
            image: image,
            pngData: pngData,
            backingScale: backingScale,
            initialOrigin: initialOrigin,
            anchorRect: anchorRect,
            onReannotate: { [weak self] in
                self?.close(id: id, notifyClosed: false)
                onReannotate?()
            },
            onSave: onSave,
            onClose: { [weak self] in
                self?.close(id: id)
            },
            onCloseAll: { [weak self] in
                self?.closeAll()
            },
            onClosed: onClosed
        )
        windows[id] = window
        window.orderFrontRegardless()
    }

    func close(id: UUID, notifyClosed: Bool = true) {
        guard let window = windows.removeValue(forKey: id) else { return }
        window.teardown(notifyClosed: notifyClosed)
        window.orderOut(nil)
        window.close()
    }

    func closeAll() {
        let all = Array(windows.values)
        windows.removeAll()
        for win in all {
            win.teardown(notifyClosed: true)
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
/// - 双击、Esc 或 ⌘W 立即关闭；右键打开完整快捷菜单；
/// - 超长图（长截图）按宽度适配、窗口限高，滚轮上下滚动查看，⌘ + 滚轮缩放。
@MainActor
final class PinnedScreenshotWindow: NSPanel {

    let pinID: UUID
    private var cgImage: CGImage
    private var pngData: Data
    private let backingScale: CGFloat
    private let baseLogicalSize: CGSize
    private let initialFitRatio: CGFloat
    private var zoomScale: CGFloat = 1.0
    private var contentOpacity: CGFloat = 1.0

    /// 超长图滚动方向：超长竖图上下滚动，超宽横图左右滚动
    enum LongScrollMode: Equatable {
        case none
        case vertical
        case horizontal
    }

    private let scrollMode: LongScrollMode
    /// 超长图模式下滚动轴上的最大窗口尺寸（pt：竖图限高，横图限宽），跨屏时动态跟随当前屏
    private var maxViewportSpan: CGFloat
    /// 当前可见区域起始边在（已缩放）内容中的位置（pt）
    private var viewportOffset: CGFloat = 0

    private var isScrollableLongImage: Bool { scrollMode != .none }

    private var onReannotate: (() -> Void)?
    private var onSave: ((CGImage, Data, @escaping @MainActor (URL?) -> Void) -> Void)?
    private var onCloseCallback: (() -> Void)?
    private var onCloseAllCallback: (() -> Void)?
    private var onClosedCallback: (() -> Void)?

    private var pinView: PinnedContentView?
    /// 正在进行的原地标注编辑器（同一时刻只允许一个）
    private var activeEditor: PinAnnotationEditor?

    init(
        id: UUID,
        image: CGImage,
        pngData: Data,
        backingScale: CGFloat,
        initialOrigin: CGPoint?,
        anchorRect: CGRect?,
        onReannotate: (() -> Void)?,
        onSave: @escaping (CGImage, Data, @escaping @MainActor (URL?) -> Void) -> Void,
        onClose: @escaping () -> Void,
        onCloseAll: @escaping () -> Void,
        onClosed: (() -> Void)?
    ) {
        self.pinID = id
        self.cgImage = image
        self.pngData = pngData
        self.backingScale = max(backingScale, 1.0)
        self.onReannotate = onReannotate
        self.onSave = onSave
        self.onCloseCallback = onClose
        self.onCloseAllCallback = onCloseAll
        self.onClosedCallback = onClosed

        // 截图的真实逻辑尺寸（可能是 826.5pt 这类半点值），不做任何取整或最小值拉伸
        let rawSize = CGSize(
            width: CGFloat(image.width) / self.backingScale,
            height: CGFloat(image.height) / self.backingScale
        )

        let mouse = NSEvent.mouseLocation
        // 优先用选区中心点匹配目标显示器，防止美化 padding 导致左下角负坐标误落入相邻副屏
        let anchorPoint = anchorRect.map { CGPoint(x: $0.midX, y: $0.midY) } ?? initialOrigin ?? mouse
        let screen = NSScreen.screens.first(where: { $0.frame.contains(anchorPoint) })
            ?? NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let screenScale = max(screen?.backingScaleFactor ?? self.backingScale, 1.0)

        // 若截图超大（如全屏图），初始贴图自动适配至屏幕 72% 以内，避免霸占整屏
        let maxW = visible.width * 0.72
        let maxH = visible.height * 0.72
        // 超长竖图按宽度适配、窗口限高；超宽横图按高度适配、窗口限宽，避免压成细条看不清
        let mode: LongScrollMode
        if Self.isTallImage(rawSize, visibleHeight: visible.height) {
            mode = .vertical
        } else if Self.isWideImage(rawSize, visibleWidth: visible.width) {
            mode = .horizontal
        } else {
            mode = .none
        }
        let fitRatio: CGFloat
        let viewportLimit: CGFloat
        let rawTargetSize: CGSize
        switch mode {
        case .vertical:
            fitRatio = min(1.0, maxW / rawSize.width)
            viewportLimit = (visible.height * 0.8).rounded()
            rawTargetSize = CGSize(width: rawSize.width * fitRatio, height: min(rawSize.height * fitRatio, viewportLimit))
        case .horizontal:
            fitRatio = min(1.0, maxH / rawSize.height)
            viewportLimit = (visible.width * 0.8).rounded()
            rawTargetSize = CGSize(width: min(rawSize.width * fitRatio, viewportLimit), height: rawSize.height * fitRatio)
        case .none:
            fitRatio = min(1.0, min(maxW / rawSize.width, maxH / rawSize.height))
            viewportLimit = 0
            rawTargetSize = CGSize(width: rawSize.width * fitRatio, height: rawSize.height * fitRatio)
        }
        let initialSize = Self.pixelAlignedSize(rawTargetSize, scale: screenScale)
        self.baseLogicalSize = rawSize
        self.initialFitRatio = fitRatio
        self.zoomScale = fitRatio
        self.scrollMode = mode
        self.maxViewportSpan = viewportLimit

        let origin: CGPoint
        if let anchorRect {
            // 按选区原位居中贴图（缩放时缩向选区中心而非左下角），并推回目标屏可见区域
            let idealX = anchorRect.midX - initialSize.width * 0.5
            let idealY = anchorRect.midY - initialSize.height * 0.5
            origin = CGPoint(
                x: min(max(idealX, visible.minX), max(visible.minX, visible.maxX - initialSize.width)),
                y: min(max(idealY, visible.minY), max(visible.minY, visible.maxY - initialSize.height))
            )
        } else if let initialOrigin {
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

        installContentView(image: image, size: initialSize, naturalSize: rawSize)
        if mode != .none {
            updateViewport(showIndicator: false)
        }
    }

    /// 构建并装配内容视图（初始化与原地标注后替换内容共用）
    private func installContentView(image: CGImage, size: CGSize, naturalSize: CGSize) {
        let view = PinnedContentView(
            frame: CGRect(origin: .zero, size: size),
            image: image,
            naturalSize: naturalSize,
            imageScale: backingScale,
            canReannotate: onReannotate != nil
        )
        view.isAtNaturalSize = abs(zoomScale - 1.0) < 0.0005
        view.onScrollZoom = { [weak self] deltaX, deltaY, modifiers, isPrecise, isMomentum in
            self?.handleScroll(
                deltaX: deltaX,
                deltaY: deltaY,
                modifiers: modifiers,
                isPrecise: isPrecise,
                isMomentum: isMomentum
            )
        }
        view.onDoubleClick = { [weak self] in
            self?.onCloseCallback?()
        }
        view.onAction = { [weak self] action in
            self?.performPinAction(action)
        }
        view.onContextMenu = { [weak self] in
            self?.buildContextMenu() ?? NSMenu()
        }

        pinView?.teardown()
        contentView = view
        pinView = view
    }

    /// 原地标注完成后替换贴图内容：位置与尺寸不变，只换像素（FR-016）
    func replaceContent(image: CGImage, pngData: Data) {
        self.cgImage = image
        self.pngData = pngData
        let size = frame.size
        let naturalSize = CGSize(
            width: CGFloat(image.width) / backingScale,
            height: CGFloat(image.height) / backingScale
        )
        installContentView(image: image, size: size, naturalSize: naturalSize)
        if scrollMode != .none {
            updateViewport(showIndicator: false)
        }
    }

    /// 彻底清理贴图视图树、定时器、纹理与闭包，杜绝关闭后内存残留
    func teardown(notifyClosed: Bool) {
        pinView?.teardown()
        pinView = nil
        contentView = nil
        onReannotate = nil
        onSave = nil
        onCloseCallback = nil
        onCloseAllCallback = nil
        let closed = onClosedCallback
        onClosedCallback = nil
        if notifyClosed {
            closed?()
        }
    }

    /// 高度显著超过屏幕高度（或高宽比 > 1.8 且超过 0.85 屏高）的竖长图，按超长竖图滚动查看
    nonisolated static func isTallImage(_ size: CGSize, visibleHeight: CGFloat) -> Bool {
        guard size.width > 0, size.height > visibleHeight * 0.85 else { return false }
        return size.height / size.width > 1.8 || size.height > visibleHeight * 1.4
    }

    /// 宽度显著超过屏幕宽度（或宽高比 > 1.8 且超过 0.85 屏宽）的超宽横图，按超宽横图滚动查看
    nonisolated static func isWideImage(_ size: CGSize, visibleWidth: CGFloat) -> Bool {
        guard size.height > 0, size.width > visibleWidth * 0.85 else { return false }
        return size.width / size.height > 1.8 || size.width > visibleWidth * 1.4
    }

    override func orderFrontRegardless() {
        super.orderFrontRegardless()
        switch scrollMode {
        case .vertical:
            pinView?.showHint("滚动查看 · ⌘ + 滚轮缩放", duration: 2.2)
        case .horizontal:
            pinView?.showHint("横向滚动查看 · ⌘ + 滚轮缩放", duration: 2.2)
        case .none:
            break
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 {
            onCloseCallback?()
            return
        }
        if isScrollableLongImage, flags.isDisjoint(with: [.command, .option, .control]) {
            let page = max(40, (scrollMode == .horizontal ? frame.width : frame.height) - 60)
            switch event.keyCode {
            case 125 where scrollMode == .vertical: scrollViewport(by: 60); return            // ↓
            case 126 where scrollMode == .vertical: scrollViewport(by: -60); return           // ↑
            case 124 where scrollMode == .horizontal: scrollViewport(by: 60); return          // →
            case 123 where scrollMode == .horizontal: scrollViewport(by: -60); return         // ←
            case 121, 49: scrollViewport(by: flags.contains(.shift) ? -page : page); return   // PageDown / 空格
            case 116: scrollViewport(by: -page); return                                       // PageUp
            case 119: scrollViewport(by: .greatestFiniteMagnitude); return                    // End
            case 115: scrollViewport(by: -.greatestFiniteMagnitude); return                   // Home
            default: break
            }
        }
        if flags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "w":
                onCloseCallback?()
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
    private func handleScroll(
        deltaX: CGFloat,
        deltaY: CGFloat,
        modifiers: NSEvent.ModifierFlags,
        isPrecise: Bool,
        isMomentum: Bool
    ) {
        let isOption = modifiers.contains(.option)
        // 超长/超宽图：普通滚轮或触控板滑动用来平移查看（保留触控板惯性），⌘ + 滚轮才缩放
        if scrollMode == .vertical, !isOption, !modifiers.contains(.command) {
            guard abs(deltaY) > 0.01 else { return }
            scrollViewport(by: -(isPrecise ? deltaY : deltaY * 12))
            return
        }
        if scrollMode == .horizontal, !isOption, !modifiers.contains(.command) {
            // 横向超宽图同时响应触控板横滑（deltaX）与单轴鼠标滚轮（deltaY）
            let primaryDelta = abs(deltaX) >= abs(deltaY) ? deltaX : deltaY
            guard abs(primaryDelta) > 0.01 else { return }
            scrollViewport(by: -(isPrecise ? primaryDelta : primaryDelta * 12))
            return
        }
        // 缩放与调透明度时忽略触控板抬手后的惯性事件，避免一轻扫瞬间冲到 300% / 30% 刹不住车
        guard !isMomentum else { return }
        let delta = deltaY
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
        let oldZoom = zoomScale
        zoomScale = newZoom
        let currentScreen = screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = currentScreen?.visibleFrame
        let scale = max(currentScreen?.backingScaleFactor ?? backingScale, 1.0)
        // 跨屏拖动后动态跟随当前屏可见尺寸，避免从大屏拖到小屏后缩放溢出屏高
        if let visible {
            switch scrollMode {
            case .vertical:
                maxViewportSpan = (visible.height * 0.82).rounded()
            case .horizontal:
                maxViewportSpan = (visible.width * 0.82).rounded()
            case .none:
                break
            }
        }
        let contentWidth = baseLogicalSize.width * zoomScale
        let contentHeight = baseLogicalSize.height * zoomScale
        let rawSize: CGSize
        switch scrollMode {
        case .vertical:
            rawSize = CGSize(width: contentWidth, height: min(contentHeight, maxViewportSpan))
        case .horizontal:
            rawSize = CGSize(width: min(contentWidth, maxViewportSpan), height: contentHeight)
        case .none:
            rawSize = CGSize(width: contentWidth, height: contentHeight)
        }
        let targetSize = Self.pixelAlignedSize(rawSize, scale: scale)
        var newOrigin: CGPoint
        switch scrollMode {
        case .vertical:
            // 超长竖图：顶边不动，水平以中心为锚；可见内容按比例跟随
            viewportOffset *= newZoom / max(oldZoom, 0.0001)
            newOrigin = CGPoint(
                x: ((frame.midX - targetSize.width * 0.5) * scale).rounded() / scale,
                y: ((frame.maxY - targetSize.height) * scale).rounded() / scale
            )
        case .horizontal:
            // 超宽横图：左边不动，垂直以中心为锚；可见内容按比例跟随
            viewportOffset *= newZoom / max(oldZoom, 0.0001)
            newOrigin = CGPoint(
                x: (frame.minX * scale).rounded() / scale,
                y: ((frame.midY - targetSize.height * 0.5) * scale).rounded() / scale
            )
        case .none:
            // 以窗口中心为锚点缩放，原点对齐物理像素
            let center = CGPoint(x: frame.midX, y: frame.midY)
            newOrigin = CGPoint(
                x: ((center.x - targetSize.width * 0.5) * scale).rounded() / scale,
                y: ((center.y - targetSize.height * 0.5) * scale).rounded() / scale
            )
        }
        // 放大后保证窗口右上角与操作栏不冲出屏幕外无法关闭（至少 60pt 留在可见区内，且顶边不超屏顶）
        if let visible {
            let minKeep: CGFloat = min(80, min(targetSize.width, targetSize.height))
            newOrigin.x = min(max(newOrigin.x, visible.minX + minKeep - targetSize.width), visible.maxX - minKeep)
            newOrigin.y = min(max(newOrigin.y, visible.minY + minKeep - targetSize.height), visible.maxY - targetSize.height)
        }
        pinView?.isAtNaturalSize = abs(zoomScale - 1.0) < 0.0005
        setFrame(CGRect(origin: newOrigin, size: targetSize), display: true)
        if isScrollableLongImage { updateViewport(showIndicator: true) }
        pinView?.showHint("\(Int((zoomScale * 100).rounded()))%")
    }

    // MARK: - 超长图滚动

    private func scrollViewport(by distance: CGFloat) {
        let before = viewportOffset
        viewportOffset += distance
        updateViewport(showIndicator: true)
        // 到头了还在滚：轻微的触觉反馈，告诉用户已经是顶 / 底（或左 / 右）
        if abs(viewportOffset - before) < 0.01, abs(distance) > 0.5 {
            pinView?.flashScrollEdge()
        }
    }

    /// 夹紧滚动位置并把可见区域同步给内容视图
    private func updateViewport(showIndicator: Bool) {
        let isHorizontal = scrollMode == .horizontal
        let contentSpan = (isHorizontal ? baseLogicalSize.width : baseLogicalSize.height) * zoomScale
        let viewportSpan = isHorizontal ? frame.width : frame.height
        let maxOffset = max(0, contentSpan - viewportSpan)
        // 对齐到物理像素：100% 时保持最近邻采样的绝对锐利
        let scale = max(screen?.backingScaleFactor ?? backingScale, 1.0)
        viewportOffset = (min(max(0, viewportOffset), maxOffset) * scale).rounded() / scale
        pinView?.setViewport(
            offset: viewportOffset / max(contentSpan, 0.0001),
            fraction: min(1, viewportSpan / max(contentSpan, 0.0001)),
            isHorizontal: isHorizontal,
            showIndicator: showIndicator
        )
    }

    /// 在贴图当前位置展开标注，画完原地更新内容（不再重开全屏覆盖层）
    private func beginInPlaceAnnotation() {
        // 长图/超宽图仍走窗口式标注编辑器：它们的可见区域只是原图一段，不适合原地标注
        if isScrollableLongImage {
            onReannotate?()
            return
        }
        guard activeEditor == nil else { return }
        let editor = PinAnnotationEditor(
            image: cgImage,
            backingScale: backingScale,
            targetFrame: frame,
            preferences: PreferencesStore.shared
        )
        editor.onCommit = { [weak self] image, data in
            guard let self else { return }
            self.activeEditor = nil
            self.alphaValue = 1.0
            self.replaceContent(image: image, pngData: data)
            self.pinView?.showHint("标注已更新")
        }
        editor.onCancel = { [weak self] in
            guard let self else { return }
            self.activeEditor = nil
            self.alphaValue = 1.0
        }
        activeEditor = editor
        // 标注期间隐藏贴图与悬浮条，避免与编辑器窗口重叠
        alphaValue = 0.001
        editor.begin()
    }

    private func performPinAction(_ action: PinOverlayAction) {
        switch action {
        case .annotate:
            beginInPlaceAnnotation()
        case .copy:
            ExportService.copyToPasteboard(image: cgImage, pngData: pngData, backingScale: backingScale)
            pinView?.showHint("已复制到剪贴板")
        case .save:
            onSave?(cgImage, pngData) { [weak self] url in
                if let url {
                    self?.pinView?.showHint("已保存 \(url.lastPathComponent)")
                }
            }
        case .resetZoom:
            applyZoom(1.0)
        case .resetOpacity:
            contentOpacity = 1.0
            alphaValue = 1.0
            pinView?.showHint("透明度 100%")
        case .toggleMousePassThrough:
            // 穿透后自身不再接收事件，逃生通道是菜单栏「关闭全部贴图」
            ignoresMouseEvents.toggle()
            pinView?.showHint(ignoresMouseEvents ? "鼠标穿透已开启" : "鼠标穿透已关闭")
            AppLogger.overlay.info("贴图鼠标穿透：\(self.ignoresMouseEvents, privacy: .public)")
        case .close:
            onCloseCallback?()
        case .closeAll:
            onCloseAllCallback?()
        }
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        if onReannotate != nil {
            let item = NSMenuItem(title: "标注…", action: #selector(menuAnnotate), keyEquivalent: "")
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

        let passThroughItem = NSMenuItem(
            title: ignoresMouseEvents ? "关闭鼠标穿透" : "开启鼠标穿透",
            action: #selector(menuToggleMousePassThrough),
            keyEquivalent: ""
        )
        passThroughItem.target = self
        menu.addItem(passThroughItem)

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
    @objc private func menuToggleMousePassThrough() { performPinAction(.toggleMousePassThrough) }
    @objc private func menuClose() { performPinAction(.close) }
    @objc private func menuCloseAll() { performPinAction(.closeAll) }
}

private enum PinOverlayAction {
    case annotate
    case copy
    case save
    case resetZoom
    case resetOpacity
    case toggleMousePassThrough
    case close
    case closeAll
}

// MARK: - 贴图内容视图与悬停微型操作栏

@MainActor
private final class PinnedContentView: NSView {

    /// 滚轮回调：(水平滚动量, 垂直滚动量, 修饰键, 是否为触控板精细滚动, 是否为触控板惯性)
    var onScrollZoom: ((CGFloat, CGFloat, NSEvent.ModifierFlags, Bool, Bool) -> Void)?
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
    private var hintToken: Int = 0
    private var isHovered: Bool = false

    /// 超长图可见区域（单位坐标，纵向从顶部算起，横向从左侧算起）
    private var viewportOffset: CGFloat = 0
    private var viewportFraction: CGFloat = 1
    private var isViewportHorizontal = false
    /// 超过 Core Animation 单张纹理安全尺寸（12000px）时，使用 4096×4096 静态二维切片容器平移，
    /// 彻底消除每帧 `image.cropping` 上传 GPU 纹理卡顿与缩小超 16384px 黑屏
    private var usesTiledSlices: Bool {
        image.width > 12_000 || image.height > 12_000
    }
    private var tiledContainerLayer: CALayer?
    private var tiledSliceLayers: [CALayer] = []
    /// 超长图滚动指示条（细胶囊，静止后淡出）
    private var indicatorLayer: CALayer?
    private var indicatorFadeTask: DispatchWorkItem?

    override var acceptsFirstResponder: Bool { true }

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

        setupTiledSlicesIfNeeded()
        setupHoverControls()
    }

    /// 彻底释放定时器、切片纹理与回调
    func teardown() {
        hintResetTask?.cancel()
        hintResetTask = nil
        indicatorFadeTask?.cancel()
        indicatorFadeTask = nil
        onScrollZoom = nil
        onDoubleClick = nil
        onAction = nil
        onContextMenu = nil
        for slice in tiledSliceLayers {
            slice.contents = nil
            slice.removeFromSuperlayer()
        }
        tiledSliceLayers.removeAll()
        tiledContainerLayer?.removeFromSuperlayer()
        tiledContainerLayer = nil
        indicatorLayer?.removeFromSuperlayer()
        indicatorLayer = nil
        layer?.contents = nil
        controlsHosting?.removeFromSuperview()
        controlsHosting = nil
        hintHosting?.removeFromSuperview()
        hintHosting = nil
    }

    private func setupTiledSlicesIfNeeded() {
        guard usesTiledSlices, let root = layer else { return }
        let container = CALayer()
        container.anchorPoint = .zero
        container.position = .zero
        container.actions = ["position": NSNull(), "bounds": NSNull(), "transform": NSNull()]
        container.zPosition = -1

        let tileSize = 4096
        let imgH = image.height
        var row = 0
        while row < imgH {
            let h = min(tileSize, imgH - row)
            var col = 0
            while col < image.width {
                let w = min(tileSize, image.width - col)
                let cropRect = CGRect(x: col, y: row, width: w, height: h)
                if let slice = image.cropping(to: cropRect) {
                    let sliceLayer = CALayer()
                    sliceLayer.contents = slice
                    sliceLayer.contentsGravity = .resize
                    sliceLayer.actions = ["bounds": NSNull(), "position": NSNull()]
                    // 非翻转图层坐标系：原图顶行（row == 0）位于 container 最上方（y = imgH - row - h）
                    sliceLayer.frame = CGRect(x: col, y: imgH - row - h, width: w, height: h)
                    container.addSublayer(sliceLayer)
                    tiledSliceLayers.append(sliceLayer)
                }
                col += w
            }
            row += h
        }
        root.insertSublayer(container, at: 0)
        tiledContainerLayer = container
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
        if usesTiledSlices {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            applyContentsRect()
            CATransaction.commit()
        }
        layoutIndicator()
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

    func showHint(_ text: String, duration: TimeInterval = 1.0) {
        hintResetTask?.cancel()
        hintToken += 1
        let token = hintToken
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
            guard let self, self.hintToken == token, let hint = self.hintHosting else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                hint.animator().alphaValue = 0
            } completionHandler: { [weak self, weak hint] in
                Task { @MainActor in
                    // 只有未被新的 showHint 打断时才隐藏，杜绝动画竞态把刚弹出的提示闪灭
                    guard let self, self.hintToken == token else { return }
                    hint?.isHidden = true
                }
            }
        }
        hintResetTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: task)
    }

    // MARK: - 超长图可见区域

    /// 设置可见区域：offset 为可见区起始边在整图中的比例，fraction 为可见尺寸占整图的比例
    func setViewport(offset: CGFloat, fraction: CGFloat, isHorizontal: Bool, showIndicator: Bool) {
        viewportOffset = offset
        viewportFraction = fraction
        isViewportHorizontal = isHorizontal
        // 直接改图层，不走隐式动画：滚动要跟手
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyContentsRect()
        layoutIndicator()
        CATransaction.commit()
        if showIndicator, fraction < 1 {
            revealIndicator()
        }
    }

    private func applyContentsRect() {
        guard let layer else { return }
        if usesTiledSlices, let container = tiledContainerLayer {
            // 静态 4096×4096 切片容器：只更新 transform + position，120fps 零纹理上传、永不爆 16384px 上限
            let imgW = CGFloat(image.width)
            let imgH = CGFloat(image.height)
            let scaleX: CGFloat
            let scaleY: CGFloat
            let posX: CGFloat
            let posY: CGFloat
            if isViewportHorizontal {
                let totalW = bounds.width / max(viewportFraction, 0.0001)
                scaleX = totalW / max(imgW, 1)
                scaleY = bounds.height / max(imgH, 1)
                posX = -viewportOffset * totalW
                posY = 0
            } else {
                let totalH = bounds.height / max(viewportFraction, 0.0001)
                scaleX = bounds.width / max(imgW, 1)
                scaleY = totalH / max(imgH, 1)
                posX = 0
                // 非翻转坐标：顶部偏移 viewportOffset=0 时，图像顶端对齐 bounds.height，因此底边在 bounds.height - totalH
                posY = bounds.height - totalH + viewportOffset * totalH
            }
            container.bounds = CGRect(x: 0, y: 0, width: imgW, height: imgH)
            container.transform = CATransform3DMakeScale(scaleX, scaleY, 1)
            container.position = CGPoint(x: posX, y: posY)
            return
        }
        if isViewportHorizontal {
            layer.contentsRect = CGRect(x: viewportOffset, y: 0, width: viewportFraction, height: 1)
        } else {
            // contentsRect 的单位坐标跟随图层几何：非翻转图层 y 轴向上，图像顶部在 y = 1
            let y = layer.isGeometryFlipped ? viewportOffset : 1 - viewportOffset - viewportFraction
            layer.contentsRect = CGRect(x: 0, y: y, width: 1, height: viewportFraction)
        }
    }

    private func ensureIndicatorLayer() -> CALayer {
        if let indicatorLayer { return indicatorLayer }
        let indicator = CALayer()
        indicator.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        indicator.borderColor = NSColor.white.withAlphaComponent(0.55).cgColor
        indicator.borderWidth = 0.5
        indicator.cornerRadius = 2.5
        indicator.opacity = 0
        indicator.zPosition = 10
        layer?.addSublayer(indicator)
        indicatorLayer = indicator
        return indicator
    }

    private func layoutIndicator() {
        guard viewportFraction < 1 else {
            indicatorLayer?.opacity = 0
            return
        }
        let indicator = ensureIndicatorLayer()
        let inset: CGFloat = 3
        let progress = viewportOffset / max(0.0001, 1 - viewportFraction)
        if isViewportHorizontal {
            let track = bounds.width - inset * 2
            let width = max(28, track * viewportFraction)
            let left = inset + (track - width) * min(1, max(0, progress))
            indicator.frame = CGRect(x: left, y: inset, width: width, height: 5)
        } else {
            let track = bounds.height - inset * 2
            let height = max(28, track * viewportFraction)
            // 非翻转坐标：顶部在 maxY
            let top = bounds.maxY - inset - (track - height) * min(1, max(0, progress))
            indicator.frame = CGRect(x: bounds.width - inset - 5, y: top - height, width: 5, height: height)
        }
    }

    private func revealIndicator() {
        let indicator = ensureIndicatorLayer()
        indicatorFadeTask?.cancel()
        indicator.removeAnimation(forKey: "fade")
        indicator.opacity = 1
        let task = DispatchWorkItem { [weak indicator] in
            guard let indicator else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = 0.35
            indicator.opacity = 0
            indicator.add(fade, forKey: "fade")
        }
        indicatorFadeTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: task)
    }

    /// 滚到顶 / 底后继续滚：触觉反馈一次
    private var lastEdgeFeedback: TimeInterval = 0
    func flashScrollEdge() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastEdgeFeedback > 0.6 else { return }
        lastEdgeFeedback = now
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        revealIndicator()
    }

    // 图像直接作为图层内容交给 GPU 合成与缩放：
    // 以前在 draw(_:) 里用 CPU 高质量重采样整张原图，4K 贴图滚轮缩放每帧要几十毫秒，明显跟不上手指；
    // 而且每张贴图还要多占一份窗口尺寸的位图缓存。现在缩放只改窗口尺寸，像素由 GPU 实时采样。
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        if !usesTiledSlices, layer.contents == nil {
            layer.contents = image
        }
        layer.contentsGravity = .resize
        applyContentsRect()
        // 100% 且图像倍率与屏幕一致：物理像素与截图像素一一对应，用最近邻保证绝对锐利；
        // 其它缩放比例用三线性（缩小）/ 线性（放大）平滑采样
        let screenScale = window?.backingScaleFactor ?? imageScale
        let isPixelExact = isAtNaturalSize && abs(screenScale - imageScale) < 0.01
        let magFilter: CALayerContentsFilter = isPixelExact ? .nearest : .linear
        let minFilter: CALayerContentsFilter = isPixelExact ? .nearest : .trilinear
        layer.magnificationFilter = magFilter
        layer.minificationFilter = minFilter
        for slice in tiledSliceLayers {
            slice.magnificationFilter = magFilter
            slice.minificationFilter = minFilter
        }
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
        } completionHandler: { [weak self, weak hosting] in
            Task { @MainActor in
                if self?.isHovered == false {
                    hosting?.isHidden = true
                }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        // nonactivatingPanel 点击时主动成为 keyWindow（不抢占前台 App），让 Esc / ⌘C / ⌘S / 方向键立即生效
        window?.makeKey()
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isMomentum = !event.momentumPhase.isEmpty
        onScrollZoom?(event.scrollingDeltaX, event.scrollingDeltaY, modifiers, event.hasPreciseScrollingDeltas, isMomentum)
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
                PinMiniButton(symbol: "pencil.tip", tooltip: "标注") {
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
