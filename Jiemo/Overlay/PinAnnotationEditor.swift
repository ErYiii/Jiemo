import AppKit
import CoreGraphics

/// 贴图原地标注器（FR-016）
///
/// 以前点贴图上的「标注」会关掉贴图、重新弹出全屏冻结覆盖层——画面整块切换，
/// 贴图消失，用户以为自己在重新框选截图。这里改为：**在贴图当前所在的屏幕位置、
/// 按贴图当前显示尺寸**开一个标注窗口，画完原地把贴图内容换掉，位置不变。
///
/// 实现上复用 `CanvasView` 的文档模式（与长图标注同一套画布、工具条与导出逻辑），
/// 只是把窗口装成贴图的大小与位置，不出现任何全屏覆盖层。
@MainActor
final class PinAnnotationEditor: NSObject, NSWindowDelegate {

    /// 标注完成：回调合成后的新图与 PNG 数据，由调用方就地替换贴图内容
    var onCommit: ((CGImage, Data) -> Void)?
    /// 用户取消（Esc / 取消按钮 / 关窗），贴图保持原样
    var onCancel: (() -> Void)?

    private let window: NSWindow
    private let canvas: CanvasView
    private let container: FlippedContainerView
    private let imageView: PinAnnotationImageView
    private let toolbarOverlay: PassthroughOverlayView
    private let snapshot: CaptureSnapshot
    /// 已关窗：避免 teardown 与 windowWillClose 重复触发回调
    private var isTornDown = false

    /// 图片下方为工具栏预留的高度
    ///
    /// 实测一级工具栏 fittingSize 高 68pt（含 14pt 上下 padding），
    /// 额外留 12pt 给阴影与二级面板可能出现的高度波动。
    private static let toolbarReserveHeight: CGFloat = 80

    /// 工具栏完整显示所需的最小宽度（实测一级栏 721pt + 余量）
    ///
    /// 贴图比工具栏窄时窗口要扩到这个宽度，否则工具栏左右被裁；
    /// 图片在更宽的窗口里水平居中。
    private static let toolbarMinWidth: CGFloat = 734

    init(
        image: CGImage,
        backingScale: CGFloat,
        targetFrame: CGRect,
        preferences: PreferencesStore
    ) {
        let scale = max(backingScale, 1.0)
        let logicalSize = CGSize(
            width: CGFloat(image.width) / scale,
            height: CGFloat(image.height) / scale
        )

        // 画布始终按图像原始逻辑尺寸铺开（1:1），因此窗口也取该尺寸，
        // 以贴图当前位置为中心摆放：贴图放大/缩小时不会出现画布与窗口错位。
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(targetFrame) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(origin: .zero, size: logicalSize)
        // 工具栏独立占据图片下方一条，不压在图片内容上。
        // 窗口向下扩展这段高度，图片仍在顶部保持原尺寸。
        let toolbarHeight = Self.toolbarReserveHeight
        let editorSize = CGSize(
            // 窗口至少容纳工具栏，避免工具栏左右被裁
            width: min(max(logicalSize.width, Self.toolbarMinWidth), visible.width),
            // 图片区扣掉工具栏高度，保证「图片 + 工具栏」整体不超出屏幕
            height: max(1, min(logicalSize.height, visible.height - toolbarHeight))
        )
        // 窗口比图片宽时，图片水平居中
        let imageOriginX = max(0, (editorSize.width - logicalSize.width) / 2)
        let imageOrigin = CGPoint(x: imageOriginX, y: 0)

        let center = CGPoint(x: targetFrame.midX, y: targetFrame.midY)
        var editorFrame = CGRect(
            x: center.x - editorSize.width / 2,
            // 向下扩展工具栏区：窗口顶边不动，底部多出一条
            y: center.y - editorSize.height / 2 - toolbarHeight,
            width: editorSize.width,
            height: editorSize.height + toolbarHeight
        ).integral
        // 推回可见区域，避免工具栏落到屏幕外
        editorFrame.origin.x = min(max(editorFrame.origin.x, visible.minX), max(visible.minX, visible.maxX - editorFrame.width))
        editorFrame.origin.y = min(max(editorFrame.origin.y, visible.minY), max(visible.minY, visible.maxY - editorFrame.height))

        // 以贴图自身为「冻结屏幕」：选区覆盖整张图，画布即图像区域。
        // screenFrameAppKit 必须是图片区在屏幕上的位置，不能是整个窗口
        // （窗口还包含底部工具栏区），否则标注坐标会整体偏移。
        let imageAreaFrame = CGRect(
            x: editorFrame.minX + imageOriginX,
            y: editorFrame.minY + toolbarHeight,
            width: logicalSize.width,
            height: logicalSize.height
        )
        self.snapshot = CaptureSnapshot(
            id: 0,
            screenFrameAppKit: imageAreaFrame,
            displayBoundsTopLeft: CGRect(origin: .zero, size: logicalSize),
            backingScaleFactor: scale,
            image: image,
            windows: []
        )

        let document = AnnotationDocument(
            selection: CGRect(origin: .zero, size: logicalSize),
            items: [],
            beautify: BeautifyConfig()
        )

        canvas = CanvasView(
            snapshot: snapshot,
            preferences: preferences,
            initialDocument: document,
            documentMode: true
        )

        // 容器高度 = 图片区 + 底部工具栏区
        let contentSize = editorFrame.size
        container = FlippedContainerView(frame: CGRect(origin: .zero, size: contentSize))

        // 底层图像 + 上层标注画布：画布本身不画背景，只叠标注
        imageView = PinAnnotationImageView(
            frame: CGRect(origin: imageOrigin, size: logicalSize),
            image: image
        )
        container.addSubview(imageView)
        canvas.frame = CGRect(origin: imageOrigin, size: logicalSize)
        container.addSubview(canvas)

        // 工具栏容器只占图片下方的独立区域（顶左坐标），不再覆盖图片内容
        let toolbarArea = CGRect(
            x: 0,
            y: contentSize.height - toolbarHeight,
            width: contentSize.width,
            height: toolbarHeight
        )
        toolbarOverlay = PassthroughOverlayView(frame: toolbarArea)
        toolbarOverlay.autoresizingMask = [.width, .minYMargin]
        container.addSubview(toolbarOverlay)
        canvas.externalToolbarContainer = toolbarOverlay

        // 无标题栏、无边框，位置与尺寸严格对齐贴图，视觉上就是贴图自己在展开工具条
        window = KeyableBorderlessWindow(
            contentRect: editorFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        window.level = .floating + 1
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentView = container

        super.init()
        // 贴图标注的确认语义是「更新这张贴图」，不是复制/保存到别处
        canvas.editorState.confirmButtonTitle = "完成"
        window.delegate = self
        wireCanvas()
    }

    /// 展示标注窗口并接管键盘焦点
    func begin() {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
        canvas.refreshToolbarVisibilityAndPosition()
        canvas.invalidateCanvas()
    }

    /// 关窗并释放（不触发 onCancel，用于提交成功后）
    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        canvas.teardown()
        window.orderOut(nil)
        window.close()
    }

    // MARK: - 画布回调

    private func wireCanvas() {
        canvas.onConfirmExport = { [weak self] document in
            self?.commit(document: document)
        }
        canvas.onCopyExport = { [weak self] document in
            self?.commit(document: document)
        }
        canvas.onSaveExport = { [weak self] document in
            self?.commit(document: document)
        }
        canvas.onPinExport = { [weak self] document in
            self?.commit(document: document)
        }
        canvas.onCancelAll = { [weak self] in
            self?.requestCancel()
        }
    }

    /// 合成新图后交给协调器替换贴图内容
    private func commit(document: AnnotationDocument) {
        canvas.commitPendingEdits()
        do {
            let composed = try ExportService.composeImage(
                frozenImage: snapshot.image,
                screenSizePt: snapshot.logicalSize,
                backingScale: snapshot.backingScaleFactor,
                document: document
            )
            let data = try ExportService.encodePNG(
                from: composed,
                backingScale: snapshot.backingScaleFactor
            )
            AppLogger.overlay.info("贴图原地标注完成，尺寸 \(composed.width, privacy: .public)×\(composed.height, privacy: .public)")
            teardown()
            onCommit?(composed, data)
        } catch {
            AppLogger.overlay.error("贴图原地标注合成失败：\(error.localizedDescription, privacy: .public)")
            // 失败时保留窗口，避免用户画好的标注丢失
            canvas.cancelExporting()
        }
    }

    private func requestCancel() {
        canvas.commitPendingEdits()
        let changed = !canvas.currentDocument.items.isEmpty
        guard changed else {
            teardown()
            onCancel?()
            return
        }
        let alert = NSAlert()
        alert.messageText = "放弃这次标注？"
        alert.informativeText = "关闭后新画的标注不会保留，贴图保持原样。"
        alert.addButton(withTitle: "继续编辑")
        alert.addButton(withTitle: "放弃")
        alert.buttons.last?.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .alertSecondButtonReturn else {
                    self?.window.makeFirstResponder(self?.canvas)
                    return
                }
                self.teardown()
                self.onCancel?()
            }
        }
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        // 用户用 Esc 之外的路径关窗时按取消处理；已 teardown 的不再回调
        guard !isTornDown else { return }
        isTornDown = true
        canvas.teardown()
        onCancel?()
    }
}

/// 顶左坐标容器（与贴图内容坐标系一致）
private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}

/// 可成为 key window 的无边框窗口
///
/// `.borderless` 的 NSWindow 默认 `canBecomeKey == false`，键盘事件根本不会送进来：
/// Esc 取消、⌘Z 撤销、工具快捷键全部失效，用户只能强杀进程。标注编辑器必须收键盘。
private final class KeyableBorderlessWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 空白区鼠标穿透的浮层：只让底部工具条接收点击
private final class PassthroughOverlayView: NSView {
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

/// 直接按逻辑像素绘制贴图原图，避免二次插值
private final class PinAnnotationImageView: NSView {
    private let image: CGImage

    init(frame: CGRect, image: CGImage) {
        self.image = image
        super.init(frame: frame)
        wantsLayer = true
        layer?.contents = image
        layer?.contentsGravity = .resize
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 Storyboard 初始化 PinAnnotationImageView")
    }

    override var isFlipped: Bool { true }
}
