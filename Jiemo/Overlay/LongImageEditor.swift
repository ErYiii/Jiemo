import AppKit

/// 长图标注窗口
///
/// 长图比屏幕还长，不能回到冻结覆盖层原地标注。这里把同一个 `CanvasView` 以「文档模式」
/// 放进可滚动的标准窗口：
/// - 选区固定为整张图，标注坐标与导出链路完全复用（长图本来就包装成虚拟屏幕快照导出）
/// - 图像按 4096 × 4096 像素二维网格切片显示，彻底规避 Core Animation 单张纹理上限（纵横超长图均安全）
/// - 工具条悬浮停靠在窗口底部独立浮层上，滚动 120fps 零抖动，且窄长图不会被裁切
/// - 滚轮滚动长图，按住空格拖动手型平移，方向键 / 翻页键流畅浏览，⌥ + 滚轮调参数
/// - 仅在真正新增或修改标注时关闭窗口（Esc / 关闭按钮）才弹出确认
@MainActor
final class LongImageEditor: NSObject, NSWindowDelegate {

    /// 图像切片的最大边长（像素，纵横二维均按此切片）
    static let sliceTileSize = 4096
    /// 图像四周的标准留白（pt）
    static let margin: CGFloat = 24
    /// 图像底部的额外留白（pt）：滚到最底端时给悬浮工具条及展开的二级样式栏留出呼吸空间，绝不遮挡图片底边标注
    static let bottomToolbarClearance: CGFloat = 124
    /// 窗口最小宽度：保证主工具条完整展示不被裁切
    private static let minimumWindowWidth: CGFloat = 620

    let snapshot: CaptureSnapshot
    private let initialItems: [Annotation]
    private let defaultSubtitle: String
    private let window: NSWindow
    private let rootContainer: FlippedDocumentView
    private let toolbarOverlay: PassthroughOverlayView
    private let scrollView: NSScrollView
    private let documentView: FlippedDocumentView
    private let imageView: LongImageSlicesView
    private let canvas: CanvasView
    private var isClosing = false

    var onConfirm: ((AnnotationDocument) -> Void)?
    var onCopy: ((AnnotationDocument) -> Void)?
    var onSave: ((AnnotationDocument) -> Void)?
    var onPin: ((AnnotationDocument) -> Void)?
    var onClose: (() -> Void)?

    init(snapshot: CaptureSnapshot, document: AnnotationDocument, preferences: PreferencesStore) {
        self.snapshot = snapshot
        // 长图标注窗口不支持外观美化，确保初始文档同样关闭美化避免预览/导出不一致
        var cleanDocument = document
        cleanDocument.beautify.isEnabled = false
        self.initialItems = cleanDocument.items
        let imageSize = snapshot.logicalSize
        let margin = Self.margin

        canvas = CanvasView(
            snapshot: snapshot,
            preferences: preferences,
            initialDocument: cleanDocument,
            documentMode: true
        )

        // 窗口：优先跟随当前鼠标所在屏幕，宽度刚好放下图像（不超过屏幕 90%，且不窄于工具条所需最小宽度），高度占屏幕 90%
        let mouse = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = targetScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let preferredWidth = imageSize.width + margin * 2
        let preferredHeight = imageSize.height + margin + Self.bottomToolbarClearance
        let contentSize = CGSize(
            width: min(max(preferredWidth, Self.minimumWindowWidth), visible.width * 0.9).rounded(),
            height: min(max(preferredHeight, 420), visible.height * 0.9).rounded()
        )

        let docWidth = max(preferredWidth, contentSize.width)
        let docHeight = max(preferredHeight, contentSize.height)
        documentView = FlippedDocumentView(frame: CGRect(origin: .zero, size: CGSize(width: docWidth, height: docHeight)))
        documentView.wantsLayer = true

        let imageOriginX = max(margin, ((docWidth - imageSize.width) / 2).rounded())
        let imageFrame = CGRect(x: imageOriginX, y: margin, width: imageSize.width, height: imageSize.height)
        imageView = LongImageSlicesView(frame: imageFrame, image: snapshot.image, scale: snapshot.backingScaleFactor)
        documentView.addSubview(imageView)
        canvas.frame = imageFrame
        documentView.addSubview(canvas)

        scrollView = NSScrollView(frame: CGRect(origin: .zero, size: contentSize))
        scrollView.autoresizingMask = [.width, .height]
        scrollView.documentView = documentView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .underPageBackgroundColor
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.25
        scrollView.maxMagnification = 3.0

        // 根容器：下层是可滚动文档，上层是穿透空白区的底部悬浮工具条浮层
        rootContainer = FlippedDocumentView(frame: CGRect(origin: .zero, size: contentSize))
        rootContainer.addSubview(scrollView)

        toolbarOverlay = PassthroughOverlayView(frame: CGRect(origin: .zero, size: contentSize))
        toolbarOverlay.autoresizingMask = [.width, .height]
        rootContainer.addSubview(toolbarOverlay)
        canvas.externalToolbarContainer = toolbarOverlay

        window = NSWindow(
            contentRect: CGRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        let pixelWidth = snapshot.image.width, pixelHeight = snapshot.image.height
        let subtitle = "\(pixelWidth) × \(pixelHeight) px · 空格拖动平移 · ⌘+/− 缩放"
        self.defaultSubtitle = subtitle
        window.title = "标注长图"
        window.subtitle = subtitle
        window.isReleasedWhenClosed = false
        window.contentMinSize = CGSize(width: Self.minimumWindowWidth, height: 380)
        window.contentView = rootContainer
        window.collectionBehavior = [.fullScreenPrimary]
        // 居中到当前鼠标所在屏幕可见区域
        let winSize = window.frame.size
        window.setFrameOrigin(CGPoint(
            x: (visible.midX - winSize.width * 0.5).rounded(),
            y: (visible.midY - winSize.height * 0.5).rounded()
        ))

        super.init()
        window.delegate = self
        wireCanvas()
    }

    func show() {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
        // 从顶部开始看
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)

        layoutDocumentAndToolbar()
        canvas.invalidateCanvas()
    }

    /// 窗口当前可见的图像区域（AppKit 全局坐标），导出时预览卡片从这里飞出
    var visibleImageRectGlobal: CGRect? {
        let visibleInCanvas = canvas.visibleRect
        guard !visibleInCanvas.isEmpty else { return nil }
        let inWindow = canvas.convert(visibleInCanvas, to: nil)
        return window.convertToScreen(inWindow)
    }

    /// 关闭窗口（导出后由协调器调用，不再确认）
    func close() {
        guard !isClosing else { return }
        isClosing = true
        canvas.teardown()
        window.orderOut(nil)
        window.close()
        onClose?()
    }

    // MARK: - 布局与画布回调

    /// 窗口缩放时保持窄图水平居中，并重新居中底部悬浮工具条
    private func layoutDocumentAndToolbar() {
        let viewport = scrollView.contentView.bounds.size
        let imageSize = snapshot.logicalSize
        let docWidth = max(imageSize.width + Self.margin * 2, viewport.width)
        let docHeight = max(imageSize.height + Self.margin + Self.bottomToolbarClearance, viewport.height)
        if documentView.frame.size != CGSize(width: docWidth, height: docHeight) {
            documentView.frame.size = CGSize(width: docWidth, height: docHeight)
        }
        let originX = max(Self.margin, ((docWidth - imageSize.width) / 2).rounded())
        let imageFrame = CGRect(x: originX, y: Self.margin, width: imageSize.width, height: imageSize.height)
        if imageView.frame != imageFrame {
            imageView.frame = imageFrame
            canvas.frame = imageFrame
        }
        canvas.refreshToolbarVisibilityAndPosition()
    }

    /// 导出或贴图失败后恢复编辑态，绝不关闭窗口丢弃用户的长图标注
    func restoreAfterFailedExport() {
        guard !isClosing else { return }
        window.subtitle = defaultSubtitle
        canvas.cancelExporting()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
    }

    private func wireCanvas() {
        canvas.onConfirmExport = { [weak self] document in
            self?.window.subtitle = "正在导出长图…"
            self?.onConfirm?(document)
        }
        canvas.onCopyExport = { [weak self] document in
            self?.window.subtitle = "正在复制长图…"
            self?.onCopy?(document)
        }
        canvas.onSaveExport = { [weak self] document in
            self?.window.subtitle = "正在保存长图…"
            self?.onSave?(document)
        }
        canvas.onPinExport = { [weak self] document in
            self?.window.subtitle = "正在生成贴图…"
            self?.onPin?(document)
        }
        canvas.onCancelAll = { [weak self] in self?.requestClose() }
    }

    /// 窗口已关闭（或正在关闭）
    var isClosed: Bool { isClosing }

    /// 把窗口提到最前（例如用户想打开另一张长图时，先让他处理这里未保存的标注）
    func bringToFront() {
        guard !isClosing else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// 用户要关闭：仅在本次真正修改了标注时才先确认，避免误按 Esc 丢掉辛苦画的标注
    ///
    /// - Parameter onClosed: 窗口真正关闭后调用；用户选择「继续编辑」或正在导出时不调用
    func requestClose(onClosed: (() -> Void)? = nil) {
        guard !isClosing, !canvas.isExporting else { return }
        canvas.commitPendingEdits()
        guard canvas.currentDocument.items != initialItems else {
            close()
            onClosed?()
            return
        }
        let alert = NSAlert()
        alert.messageText = "放弃对长图的标注？"
        alert.informativeText = "关闭后这次添加或修改的标注不会保留。"
        alert.addButton(withTitle: "继续编辑")
        alert.addButton(withTitle: "放弃")
        alert.buttons.last?.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                if response == .alertSecondButtonReturn {
                    self.close()
                    onClosed?()
                } else {
                    self.window.makeFirstResponder(self.canvas)
                }
            }
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        layoutDocumentAndToolbar()
    }

    func windowDidResignKey(_ notification: Notification) {
        // 切窗或窗口失焦时复位空格抓手并提交活跃文本，防止回到窗口后一直卡在手型无法标注
        canvas.resetTransientInputState()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        requestClose()
        return false
    }
}

/// 顶左坐标的文档与容器视图
private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// 悬浮工具条承载层：空白区域鼠标完全穿透给底下的滚动视图与画布，仅工具条自身响应点击
private final class PassthroughOverlayView: NSView {
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

/// 长图二维切片显示：每片宽、高均不超过 `LongImageEditor.sliceTileSize` 像素，
/// 彻底规避 Core Animation 单张纹理尺寸上限（纵长与横宽长图皆适用）
private final class LongImageSlicesView: NSView {

    override var isFlipped: Bool { true }

    init(frame: CGRect, image: CGImage, scale: CGFloat) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.cgColor
        // 淡淡的投影，让图像从背景中浮出来
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -2)
        layer?.masksToBounds = false
        // 必须给出投影路径：否则每次滚动合成都要按整张长图（可达几万像素高）的透明度离屏算一遍投影，滚动掉帧
        updateShadowPath()

        let tileSize = LongImageEditor.sliceTileSize
        var originRow = 0
        while originRow < image.height {
            let height = min(tileSize, image.height - originRow)
            var originCol = 0
            while originCol < image.width {
                let width = min(tileSize, image.width - originCol)
                let cropRect = CGRect(x: originCol, y: originRow, width: width, height: height)
                if let slice = image.cropping(to: cropRect) {
                    let sliceLayer = CALayer()
                    sliceLayer.contents = slice
                    sliceLayer.contentsScale = scale
                    sliceLayer.contentsGravity = .resize
                    sliceLayer.magnificationFilter = .nearest
                    sliceLayer.minificationFilter = .trilinear
                    // 图层在翻转视图里：y 向下
                    sliceLayer.frame = CGRect(
                        x: CGFloat(originCol) / scale,
                        y: CGFloat(originRow) / scale,
                        width: CGFloat(width) / scale,
                        height: CGFloat(height) / scale
                    )
                    layer?.addSublayer(sliceLayer)
                }
                originCol += width
            }
            originRow += height
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 Storyboard 初始化")
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateShadowPath()
    }

    private func updateShadowPath() {
        layer?.shadowPath = CGPath(rect: CGRect(origin: .zero, size: bounds.size), transform: nil)
    }

    // 图像只是背景，鼠标交给上面的画布
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
