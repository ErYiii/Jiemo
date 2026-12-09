import AppKit
import CoreGraphics
import SwiftUI

/// 标注编辑拖拽意图
private enum AnnotationInteraction {
    case none
    case drawing(kind: AnnotationKind, startInSelection: CGPoint, draft: Annotation)
    case moving(id: UUID, initialAnnotation: Annotation, startInSelection: CGPoint)
    case resizing(id: UUID, initialAnnotation: Annotation, handle: AnnotationHandle)
}

/// 高性能 AppKit 交互画布（负责暗色遮罩、全屏对齐线、窗口吸附、选区控制、9 种标注、滚轮调参、macOS 外观预览）
///
/// 性能架构：
/// - 冻结底图、暗色遮罩、悬停窗口描边由下层 `OverlayBackdropView` 的 GPU 图层合成，
///   本视图只绘制选区边框、标注与标签；绘制前在 `viewWillDraw` 中把状态同步给底座。
/// - 空闲移动时做悬停窗口脏检查，仅在需要更新参考线或窗口变更时触发主画布重绘，120fps 极其丝滑。
/// - `isFlipped == true`，整个画布与顶左坐标系（`SelectionStateMachine`、`AnnotationRenderer`）完全对齐。
@MainActor
final class CanvasView: NSView {

    // MARK: - 外部回调

    var onPointerEnteredScreen: (() -> Void)?
    var onSelectionActivated: (() -> Void)?
    var onConfirmExport: ((AnnotationDocument) -> Void)?
    /// 显式复制（⌘C）：即使偏好设为「仅保存到文件」，按 ⌘C 仍应复制到剪贴板
    var onCopyExport: ((AnnotationDocument) -> Void)?
    var onSaveExport: ((AnnotationDocument) -> Void)?
    var onSaveAsExport: ((AnnotationDocument) -> Void)?
    var onPinExport: ((AnnotationDocument) -> Void)?
    /// 长截图回调：设置后工具条才出现长截图按钮
    var onLongCaptureExport: ((AnnotationDocument) -> Void)? {
        didSet { editorState.canLongCapture = onLongCaptureExport != nil }
    }
    var onCancelAll: (() -> Void)?

    // MARK: - 核心状态与依赖

    let snapshot: CaptureSnapshot
    let preferences: PreferencesStore
    let editorState: EditorState
    /// 是否强制进入原地标注模式（例如由「区域截图并标注」快捷键或二次标注触发）
    let forceAnnotateInPlace: Bool
    /// 由「长截图」快捷键发起：框选松手（或回车）直接进入长截图
    let launchesScrollCapture: Bool
    /// 文档模式（长图编辑窗口）：画布放在滚动视图里，选区固定为整张图。
    /// 不能重新框选、拖动或缩放选区；滚轮用来滚动（⌥ + 滚轮调参数）；工具条停靠在可见区域内；没有放大镜
    let isDocumentMode: Bool

    /// 下层底座（底图 + 遮罩 + macOS 外观预览 + 悬停描边），由 OverlayController 组装注入
    weak var backdrop: OverlayBackdropView?
    /// 外部悬浮工具条容器（长图标注窗口注入）：工具条直接悬浮停靠在窗口底部，滚动零抖动且不被窄图裁切
    ///
    /// 文档模式一创建就有选区，初始化时工具条已经挂在画布上；容器是之后才注入的，
    /// 这里把已挂载的工具条迁过去，否则它会留在画布里、随长图一起滚出窗口
    weak var externalToolbarContainer: NSView? {
        didSet {
            guard let container = externalToolbarContainer,
                  let hosting = toolbarHostingView,
                  hosting.superview !== container else { return }
            hosting.removeFromSuperview()
            container.addSubview(hosting)
        }
    }

    /// 选区边框 / 控制点 / 尺寸与窗口标签（GPU 图层，作为第 0 个子图层）
    private let chromeLayer = SelectionChromeLayer()
    /// 上一次请求重绘的区域，用于与新区域合并，擦除旧位置残影
    private var lastDirtyRegion: CGRect = .null

    /// 像素放大镜（按需延迟创建，默认不占视野与 CPU；按 L 键可随时瞬时开关）
    private var magnifierView: MagnifierView?
    private var isMagnifierEnabled: Bool
    /// 打码结果缓存（按需延迟创建，冻结首帧零开销）
    private var hasInitializedMosaicCache = false
    private lazy var mosaicCache: MosaicFilterCache = {
        hasInitializedMosaicCache = true
        return MosaicFilterCache()
    }()

    private(set) var stateMachine: SelectionStateMachine
    private var undoStack: UndoStack<AnnotationDocument>
    private var annotationInteraction: AnnotationInteraction = .none
    private var selectedAnnotationID: UUID?

    private var toolbarHostingView: NSHostingView<SelectionToolbarView>?
    private var activeTextEditor: InlineTextEditor?
    private var editingExistingTextID: UUID?
    /// 新建文字类标注时记录目标类型（.text 或 .watermark）
    private var pendingTextKind: AnnotationKind = .text
    /// 工具条外层为阴影预留的额外内边距补偿（SelectionToolbarView.padding(14) 相对原 4pt 多出 10pt）
    private static let toolbarShadowCompensation: CGFloat = 10.0

    private var lastPointerTopLeft: CGPoint = .zero
    private var isPointerInside: Bool = false
    private var isSpaceKeyPressed: Bool = false
    private var isCommandKeyPressed: Bool = false
    /// 元素级捕获：当前鼠标命中的界面元素（空闲态、未按住 ⌘ 时有效）
    private var hoveredElement: ElementCandidate?
    /// 待查询的最新目标点（鼠标移动只更新它，不排队）
    private var pendingElementQuery: ElementQuery?
    /// 是否已有一次后台命中查询在执行
    private var isElementQueryInFlight = false
    /// 文档模式按住空格拖动手型平移的起点（窗口坐标与 clipView 初始偏移）
    private var documentPanStart: (mouseInWindow: CGPoint, clipOrigin: CGPoint)?
    private var trackingAreaRef: NSTrackingArea?

    /// 滚轮调参或快捷反馈时的轻量微型提示文案（如“粗细 4.5 pt”）
    private var parameterOverlayText: String?
    private var parameterOverlayResetTask: DispatchWorkItem?
    private var scrollAccumulator: CGFloat = 0

    /// 连续编辑的撤销合并状态（同一标注、同一类操作、相邻两次间隔不超过 `coalescingWindow`）
    private var coalescingGroup: (kind: String, id: UUID, serial: Int, last: ContinuousClock.Instant)?
    private var coalescingSerial = 0
    private static let coalescingWindow: Duration = .milliseconds(1000)

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    /// 文档模式在普通窗口里：窗口不在前台时，第一下点击也直接开始画，不只是激活窗口
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isDocumentMode || super.acceptsFirstMouse(for: event) }

    var currentDocument: AnnotationDocument {
        undoStack.current
    }

    /// 是否已进入导出阶段（用于防止长图标注窗口在异步导出期间重复触发关闭或导出）
    var isExporting: Bool {
        stateMachine.phase == .exporting
    }

    /// 提交当前未结束的内联文字编辑（关闭长图窗口前调用，避免刚打好的文字漏算进脏检查）
    func commitPendingEdits() {
        commitActiveTextEditorIfNeeded()
    }

    /// 导出/贴图失败时退出 `.exporting` 阶段，保留画布与标注
    func cancelExporting() {
        stateMachine.cancelExporting(hasActiveTool: editorState.activeTool != nil)
        refreshToolbarVisibilityAndPosition()
        invalidateCanvas()
    }

    /// 窗口失焦时复位临时按键与拖拽状态，并提交活跃文字输入
    func resetTransientInputState() {
        isSpaceKeyPressed = false
        documentPanStart = nil
        commitActiveTextEditorIfNeeded()
        updateCursorForCurrentPoint()
    }

    // MARK: - 初始化

    init(
        snapshot: CaptureSnapshot,
        preferences: PreferencesStore,
        initialSelection: CGRect? = nil,
        initialDocument: AnnotationDocument? = nil,
        forceAnnotateInPlace: Bool = false,
        launchesScrollCapture: Bool = false,
        documentMode: Bool = false
    ) {
        self.snapshot = snapshot
        self.preferences = preferences
        self.forceAnnotateInPlace = forceAnnotateInPlace || documentMode
        self.launchesScrollCapture = launchesScrollCapture
        self.isDocumentMode = documentMode
        self.isMagnifierEnabled = documentMode ? false : preferences.showMagnifier

        let defaultStyle = AnnotationStyle(
            color: AnnotationColor(hex: preferences.defaultColorHex),
            lineWidth: CGFloat(preferences.defaultLineWidth),
            fontSize: CGFloat(preferences.defaultFontSize),
            mosaicMode: .pixelate,
            mosaicIntensity: preferences.defaultMosaicIntensity
        )
        let defaultBeautify = initialDocument?.beautify ?? preferences.defaultBeautifyConfig
        self.editorState = EditorState(
            initialStyle: defaultStyle,
            initialBeautify: defaultBeautify,
            confirmButtonTitle: preferences.defaultExportAction.confirmButtonTitle
        )

        let localBounds = CGRect(origin: .zero, size: snapshot.logicalSize)
        let resolvedSelection = initialDocument?.selection ?? initialSelection
        self.stateMachine = SelectionStateMachine(
            screenBounds: localBounds,
            initialSelection: resolvedSelection
        )
        let startingDoc: AnnotationDocument
        if let initialDocument {
            startingDoc = initialDocument
        } else {
            startingDoc = AnnotationDocument(
                selection: stateMachine.selection ?? .zero,
                items: [],
                beautify: defaultBeautify
            )
        }
        self.undoStack = UndoStack(initial: startingDoc)

        super.init(frame: localBounds)
        editorState.canBeautify = !documentMode

        wantsLayer = true
        layer?.masksToBounds = true
        setupChromeLayer()
        bindEditorStateCallbacks()
        syncUndoRedoState()
        // 若已有初始选区（重截上次区域或二次标注），立即挂载工具条；否则真正按需懒加载
        if stateMachine.selection != nil {
            ensureToolbarMounted()
            refreshToolbarVisibilityAndPosition()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 Storyboard 初始化 CanvasView")
    }

    private func setupChromeLayer() {
        chromeLayer.frame = bounds
        chromeLayer.applyContentsScale(snapshot.backingScaleFactor)
        // 插在第 0 位：盖在标注（本视图 draw 内容）之上，低于工具条、放大镜等子视图
        layer?.insertSublayer(chromeLayer, at: 0)
        setupScrollModeBadgeIfNeeded()
    }

    // MARK: - 长截图模式提示

    /// 由长截图快捷键打开时，屏幕顶部中央显示一枚 HUD 胶囊，说明当前是长截图模式；开始框选后淡出
    private var scrollModeBadge: NSView?
    private var isScrollModeBadgeVisible = true

    private func setupScrollModeBadgeIfNeeded() {
        guard launchesScrollCapture else { return }
        let effect = PassthroughEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.appearance = NSAppearance(named: .vibrantDark)
        effect.wantsLayer = true

        let icon = NSImageView(image: NSImage(
            systemSymbolName: "rectangle.expand.vertical",
            accessibilityDescription: nil
        ) ?? NSImage())
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        icon.contentTintColor = .controlAccentColor
        let title = NSTextField(labelWithString: "长截图")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .white
        let detail = NSTextField(labelWithString: "框选要滚动的区域，松手开始")
        detail.font = .systemFont(ofSize: 13)
        detail.textColor = NSColor.white.withAlphaComponent(0.72)
        let stack = NSStackView(views: [icon, title, detail])
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 14, bottom: 7, right: 16)
        let size = stack.fittingSize
        stack.frame = CGRect(origin: .zero, size: size)
        effect.addSubview(stack)

        // 放在菜单栏下方一点；所有屏都显示，用户在哪块屏框选都能看到
        let menuBarInset: CGFloat = 44
        effect.frame = CGRect(
            x: ((bounds.width - size.width) / 2).rounded(),
            y: menuBarInset,
            width: size.width,
            height: size.height
        )
        effect.layer?.cornerRadius = size.height / 2
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        // 深色背景上也看得清边缘
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        addSubview(effect)
        scrollModeBadge = effect
    }

    private func updateScrollModeBadge() {
        guard let badge = scrollModeBadge else { return }
        let shouldShow = stateMachine.phase == .idle
        guard shouldShow != isScrollModeBadgeVisible else { return }
        isScrollModeBadgeVisible = shouldShow
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            badge.animator().alphaValue = shouldShow ? 1 : 0
        }
    }

    private func ensureMagnifierMounted() -> MagnifierView {
        if let existing = magnifierView {
            return existing
        }
        let view = MagnifierView()
        view.configure(
            image: snapshot.image,
            screenSizePt: snapshot.logicalSize,
            scale: snapshot.backingScaleFactor
        )
        view.isHidden = true
        addSubview(view)
        magnifierView = view
        return view
    }

    private func ensureToolbarMounted() {
        guard toolbarHostingView == nil else { return }
        let hosting = NSHostingView(rootView: SelectionToolbarView(editorState: editorState))
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.isHidden = true
        // 材质（ultraThinMaterial）由 AppKit 的 NSVisualEffectView 渲染，跟随的是
        // 视图 appearance 而不是 SwiftUI 的 colorScheme。系统处于浅色时若不定死，
        // 工具条会变成中灰底 + 深色图标，落在深色截图上对比度只有 3:1，几乎看不清。
        hosting.appearance = NSAppearance(named: .darkAqua)
        if let container = externalToolbarContainer {
            container.addSubview(hosting)
        } else {
            addSubview(hosting)
        }
        toolbarHostingView = hosting
    }

    private func bindEditorStateCallbacks() {
        editorState.onToolSelected = { [weak self] tool in
            guard let self else { return }
            self.commitActiveTextEditorIfNeeded()
            if tool != nil {
                self.selectAnnotation(nil)
            }
            self.stateMachine.setAnnotating(tool != nil)
            self.refreshToolbarVisibilityAndPosition()
            self.updateCursorForCurrentPoint()
            self.invalidateCanvas()
        }

        editorState.onStyleUpdated = { [weak self] newStyle in
            guard let self else { return }
            if let textEditor = self.activeTextEditor {
                textEditor.applyStyle(newStyle)
                // 点击工具条修改颜色/字号后立即把输入焦点还给文字框，避免打字中断；
                // 此时绝不写入 undoStack（等待回车确认时一次性入栈，Esc 取消可完整还原旧样式）
                self.window?.makeFirstResponder(textEditor)
            } else if let selectedID = self.selectedAnnotationID {
                var doc = self.undoStack.current
                if let index = doc.items.firstIndex(where: { $0.id == selectedID }) {
                    var updated = doc.items[index]
                    // 滚轮 / 滑块连续调粗细、字号、打码强度合并为一步撤销；换颜色等离散操作仍各占一步
                    let key = Self.isContinuousStyleChange(from: updated.style, to: newStyle)
                        ? self.coalescingKey(kind: "style", id: selectedID)
                        : nil
                    let fontChanged = abs(updated.style.fontSize - newStyle.fontSize) > 0.1
                    updated.style = newStyle
                    // 选中文字标注调整字号时，用 CoreText 同步重算包围盒，避免字号变大被原小框裁切
                    if updated.kind == .text, fontChanged, let text = updated.text, !text.isEmpty,
                       let selection = self.stateMachine.selection {
                        let maxW = max(60, selection.width - updated.frame.minX - 8)
                        let measured = AnnotationRenderer.measureTextSize(
                            text: text,
                            fontSize: newStyle.fontSize,
                            maxWidth: maxW
                        )
                        updated.frame = CGRect(
                            origin: updated.frame.origin,
                            size: CGSize(
                                width: max(measured.width, min(updated.frame.width, maxW)),
                                height: measured.height
                            )
                        )
                    }
                    doc.items[index] = updated
                    self.undoStack.record(doc, coalescingKey: key)
                    self.syncUndoRedoState()
                    self.invalidateCanvas()
                }
            }
            // 打码模式切换（马赛克/模糊 ↔ 安全遮挡）会动态增减强度滑块，同步更新工具条外框防裁剪
            self.refreshToolbarVisibilityAndPosition()
            self.scheduleToolbarRelayout()
        }

        editorState.onBeautifyUpdated = { [weak self] newBeautify in
            guard let self else { return }
            self.commitActiveTextEditorIfNeeded()
            var doc = self.undoStack.current
            doc.beautify = newBeautify
            self.undoStack.record(doc)
            self.syncUndoRedoState()
            self.refreshToolbarVisibilityAndPosition()
            self.scheduleToolbarRelayout()
            self.invalidateCanvas()
        }

        editorState.onSaveBeautifyDefault = { [weak self] in
            guard let self else { return }
            self.preferences.saveBeautifyAsDefault(self.editorState.beautify)
            self.editorState.didSaveBeautifyDefault = true
            self.showParameterOverlay("已保存为默认 macOS 外观")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.editorState.didSaveBeautifyDefault = false
            }
        }

        editorState.onPanelVisibilityChanged = { [weak self] in
            guard let self else { return }
            self.commitActiveTextEditorIfNeeded()
            self.refreshToolbarVisibilityAndPosition()
            self.scheduleToolbarRelayout()
        }

        editorState.onUndo = { [weak self] in self?.performUndo() }
        editorState.onRedo = { [weak self] in self?.performRedo() }
        editorState.onPin = { [weak self] in self?.triggerPin() }
        editorState.onSave = { [weak self] in self?.triggerSave() }
        editorState.onSaveAs = { [weak self] in self?.triggerSaveAs() }
        editorState.onCancel = { [weak self] in self?.onCancelAll?() }
        editorState.onConfirm = { [weak self] in self?.triggerConfirm() }
        editorState.onLongCapture = { [weak self] in self?.triggerLongCapture() }
    }

    /// 覆盖层刚展示时立即同步当前鼠标位置，首帧即呈现窗口悬停高亮、对齐十字线与放大镜
    func syncInitialPointer(globalAppKitLocation: CGPoint) {
        guard snapshot.screenFrameAppKit.contains(globalAppKitLocation) else { return }
        let localAppKit = CGPoint(
            x: globalAppKitLocation.x - snapshot.screenFrameAppKit.minX,
            y: globalAppKitLocation.y - snapshot.screenFrameAppKit.minY
        )
        let localTopLeft = CoordinateSpace.appKitPointToTopLeft(
            localAppKit,
            containerHeight: snapshot.logicalSize.height
        )
        isPointerInside = true
        handlePointerMoved(to: localTopLeft)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    /// 彻底清理大内存对象与回调，避免连续截图内存累积
    func teardown() {
        parameterOverlayResetTask?.cancel()
        parameterOverlayResetTask = nil
        commitActiveTextEditorIfNeeded()
        activeTextEditor?.removeFromSuperview()
        activeTextEditor = nil
        editorState.clearCallbacks()
        if hasInitializedMosaicCache {
            mosaicCache.clear()
        }
        magnifierView?.clearResources()
        magnifierView?.removeFromSuperview()
        magnifierView = nil
        backdrop?.teardown()
        toolbarHostingView?.removeFromSuperview()
        toolbarHostingView = nil
        onPointerEnteredScreen = nil
        onSelectionActivated = nil
        onConfirmExport = nil
        onCopyExport = nil
        onSaveExport = nil
        onSaveAsExport = nil
        onPinExport = nil
        onLongCaptureExport = nil
        onCancelAll = nil
    }

    /// 当另一块屏幕开始框选时，清空本屏的悬停与放大镜
    func deactivateIdleVisuals() {
        isPointerInside = false
        isSpaceKeyPressed = false
        magnifierView?.isHidden = true
        // 本屏还留着未标注的旧选区：一并撤掉，保证全局只有一个选区与一组工具条
        let hasSelection = stateMachine.phase == .selected || stateMachine.phase == .annotating
        if hasSelection && undoStack.current.items.isEmpty && activeTextEditor == nil {
            stateMachine.clearSelection()
            selectAnnotation(nil)
            editorState.syncActiveTool(nil)
            editorState.isBeautifyPanelOpen = false
            refreshToolbarVisibilityAndPosition()
            invalidateCanvas()
            return
        }
        if stateMachine.phase == .idle {
            stateMachine.updateHover(at: CGPoint(x: -9999, y: -9999), windows: [])
            invalidateCanvas()
        }
    }

    // MARK: - 鼠标与滚轮事件

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        onPointerEnteredScreen?()
        let pt = convert(event.locationInWindow, from: nil)
        handlePointerMoved(to: pt)
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        magnifierView?.isHidden = true
        if stateMachine.phase == .idle {
            stateMachine.updateHover(at: CGPoint(x: -9999, y: -9999), windows: [])
            invalidateCanvas()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        isPointerInside = true
        let pt = convert(event.locationInWindow, from: nil)
        handlePointerMoved(to: pt)
    }

    /// 判断画布局部点是否落在直接挂载于本画布的工具条可见主体内（排除外部悬浮容器坐标错位与透明阴影区）
    private func isPointInOwnToolbar(_ point: CGPoint) -> Bool {
        guard let toolbar = toolbarHostingView,
              !toolbar.isHidden,
              toolbar.superview === self else { return false }
        let hitRect = toolbar.frame.insetBy(
            dx: Self.toolbarShadowCompensation,
            dy: Self.toolbarShadowCompensation
        )
        return hitRect.contains(point)
    }

    private func handlePointerMoved(to point: CGPoint) {
        lastPointerTopLeft = point

        if isPointInOwnToolbar(point) {
            magnifierView?.isHidden = true
            NSCursor.arrow.set()
            return
        }

        if stateMachine.phase == .idle {
            let activeWindows = isCommandKeyPressed ? [] : snapshot.windows
            stateMachine.updateHover(at: point, windows: activeWindows)
            updateHoveredElement(at: point)
            updateMagnifier(at: point, visible: isMagnifierEnabled)
            CursorFactory.precisionCrosshair.set()

            // 空闲态只有十字线、遮罩挖空与标签在变，全部是 GPU 图层，无需 CPU 重绘
            syncOverlayLayers()
            return
        }
        hoveredElement = nil

        updateMagnifier(at: point, visible: false)
        updateCursorForCurrentPoint()
    }

    /// 查询鼠标下的界面元素；元素级捕获关闭、按住 ⌘ 或权限不足时静默回退
    ///
    /// 性能要点：一次完整命中要遍历无障碍树，实测 8~36ms。若在 mouseMoved 里同步执行，
    /// 主线程会被持续占住，高亮表现为「闪一下、跟不上鼠标」。
    /// 这里改为后台查询：鼠标移动只登记「最新目标点」，同一时刻只跑一个查询，
    /// 查完立即用最新点继续，确保高亮始终贴着光标且不阻塞主线程。
    private func updateHoveredElement(at point: CGPoint) {
        guard preferences.enableElementSnap, !isCommandKeyPressed, !isDocumentMode else {
            pendingElementQuery = nil
            hoveredElement = nil
            return
        }
        let global = CGPoint(
            x: point.x + snapshot.screenFrameAppKit.minX,
            y: snapshot.screenFrameAppKit.maxY - point.y
        )
        pendingElementQuery = ElementQuery(
            globalPoint: global,
            screenFrame: snapshot.screenFrameAppKit,
            backingScale: snapshot.backingScaleFactor
        )
        launchElementQueryIfIdle()
    }

    /// 结构化的查询请求（后台线程需要，故打包成值类型）
    private struct ElementQuery: Sendable {
        let globalPoint: CGPoint
        let screenFrame: CGRect
        let backingScale: CGFloat
    }

    /// 没有查询在执行时，取最新的一次请求发出去
    private func launchElementQueryIfIdle() {
        guard !isElementQueryInFlight, let request = pendingElementQuery else { return }
        pendingElementQuery = nil
        isElementQueryInFlight = true

        Task.detached(priority: .userInitiated) { [weak self] in
            // AX API 是线程安全的 C 接口，可在后台线程调用
            let candidate = ElementSnapper.candidate(
                at: request.globalPoint,
                in: request.screenFrame,
                backingScale: request.backingScale
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isElementQueryInFlight = false
                if self.stateMachine.phase == .idle {
                    // 命中失败时保留上一次的高亮，不立刻清空。
                    // AX 查询偶发超时或目标 App 短暂无响应很常见，
                    // 一失败就清掉会让蓝框「闪一下就没了」，这正是用户抱怨的现象。
                    if let candidate {
                        self.hoveredElement = candidate
                        self.syncOverlayLayers()
                    }
                } else {
                    self.hoveredElement = nil
                }
                // 查询期间鼠标若又移动过，立刻用最新点续查
                self.launchElementQueryIfIdle()
            }
        }
    }

    /// 滚轮 / 触控板双指滚动实时微调当前工具的粗细、字号或打码强度（对标 Shottr / Snipaste 手感）
    override func scrollWheel(with event: NSEvent) {
        guard stateMachine.selection != nil, activeTextEditor == nil else {
            super.scrollWheel(with: event)
            return
        }
        // 文档模式：滚轮交给外层滚动视图滚动长图，按住 ⌥ 才调参数
        if isDocumentMode, !event.modifierFlags.contains(.option) {
            super.scrollWheel(with: event)
            if externalToolbarContainer == nil {
                refreshToolbarVisibilityAndPosition()
            }
            return
        }

        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.01 else { return }

        if event.hasPreciseScrollingDeltas {
            scrollAccumulator += delta
            guard abs(scrollAccumulator) >= 14.0 else { return }
            let positive = scrollAccumulator > 0
            scrollAccumulator = 0
            if let feedback = editorState.adjustParameterByScroll(stepPositive: positive) {
                showParameterOverlay(feedback)
            }
        } else {
            if let feedback = editorState.adjustParameterByScroll(stepPositive: delta > 0) {
                showParameterOverlay(feedback)
            }
        }
    }

    private func showParameterOverlay(_ text: String) {
        parameterOverlayText = text
        // 纯 GPU 胶囊图层提示，调参全程零 CPU 画布重绘
        syncOverlayLayers()
        parameterOverlayResetTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            self?.parameterOverlayText = nil
            self?.syncOverlayLayers()
        }
        parameterOverlayResetTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: task)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        lastPointerTopLeft = point

        if isPointInOwnToolbar(point) {
            super.mouseDown(with: event)
            return
        }

        if let editor = activeTextEditor {
            if editor.frame.contains(point) {
                super.mouseDown(with: event)
                return
            }
            commitActiveTextEditorIfNeeded()
            return
        }

        // 多屏切换框选时确保当前屏幕面板立即成为 keyWindow，防止快捷键继续发往旧屏
        if let window, !window.isKeyWindow {
            window.makeKey()
        }
        window?.makeFirstResponder(self)

        // 文档模式按住空格：进入手型抓手平移长图
        if isDocumentMode, isSpaceKeyPressed, let scrollView = enclosingScrollView {
            documentPanStart = (event.locationInWindow, scrollView.contentView.bounds.origin)
            NSCursor.closedHand.set()
            return
        }

        switch stateMachine.phase {
        case .idle:
            isSpaceKeyPressed = false
            onSelectionActivated?()
            stateMachine.beginSelection(at: point)
            updateMagnifier(at: point, visible: isMagnifierEnabled)
            refreshToolbarVisibilityAndPosition()
            invalidateCanvas()

        case .selected, .annotating:
            handleMouseDownWithSelection(at: point, event: event)

        case .selecting, .exporting:
            break
        }
    }

    private func handleMouseDownWithSelection(at point: CGPoint, event: NSEvent) {
        guard let selection = stateMachine.selection else { return }
        let pointInSelection = CoordinateSpace.displayTopLeftToSelection(point, selectionTopLeft: selection)

        // 1. 优先响应已选中标注的编辑手柄
        if let selectedID = selectedAnnotationID,
           let selected = undoStack.current.items.first(where: { $0.id == selectedID }),
           let handle = AnnotationHitTester.hitTestHandle(at: pointInSelection, for: selected) {
            annotationInteraction = .resizing(id: selectedID, initialAnnotation: selected, handle: handle)
            return
        }

        // 2. 响应选区的 8 个缩放手柄（随时微调选区边界）；文档模式选区固定
        if !isDocumentMode, let selectionHandle = stateMachine.hitTestHandle(at: point) {
            stateMachine.beginResizingSelection(handle: selectionHandle, at: point)
            updateMagnifier(at: point, visible: isMagnifierEnabled)
            refreshToolbarVisibilityAndPosition()
            invalidateCanvas()
            return
        }

        // 3. 若选区内部激活了标注工具
        if let activeTool = editorState.activeTool, selection.contains(point) {
            if event.clickCount == 2,
               let hitID = AnnotationHitTester.hitTest(at: pointInSelection, in: undoStack.current.items),
               let hitItem = undoStack.current.items.first(where: { $0.id == hitID }),
               hitItem.kind == .text {
                beginEditingExistingText(hitItem)
                return
            }

            if let selectedID = selectedAnnotationID,
               let selected = undoStack.current.items.first(where: { $0.id == selectedID }),
               AnnotationHitTester.isPoint(pointInSelection, hitting: selected) {
                annotationInteraction = .moving(
                    id: selectedID,
                    initialAnnotation: selected,
                    startInSelection: pointInSelection
                )
                NSCursor.closedHand.set()
                return
            }

            beginDrawingAnnotation(tool: activeTool, at: pointInSelection)
            return
        }

        // 4. 未激活标注工具时，优先检测是否点击了已有标注
        if selection.contains(point) {
            if let hitID = AnnotationHitTester.hitTest(at: pointInSelection, in: undoStack.current.items),
               let hitItem = undoStack.current.items.first(where: { $0.id == hitID }) {
                if event.clickCount == 2 && hitItem.kind == .text {
                    beginEditingExistingText(hitItem)
                    return
                }
                selectAnnotation(hitID)
                annotationInteraction = .moving(
                    id: hitID,
                    initialAnnotation: hitItem,
                    startInSelection: pointInSelection
                )
                NSCursor.closedHand.set()
                invalidateCanvas()
                return
            }

            // 文档模式禁止双击空白直接导出关闭，防止双击编辑文字点偏 2px 意外关闭整个长图窗口
            if !isDocumentMode, event.clickCount == 2 {
                triggerConfirm()
                return
            }

            selectAnnotation(nil)
            guard !isDocumentMode else {
                // 文档模式：点空白处只取消选中，选区不能拖动
                invalidateCanvas()
                return
            }
            stateMachine.beginMovingSelection(at: point)
            NSCursor.closedHand.set()
            refreshToolbarVisibilityAndPosition()
            invalidateCanvas()
            return
        }

        // 5. 点击选区外部空白处：无标注且未激活绘制工具时可直接重拉新选区；否则仅取消当前选中防误毁选区
        if !isDocumentMode, undoStack.current.items.isEmpty && editorState.activeTool == nil {
            selectAnnotation(nil)
            stateMachine.beginSelection(at: point)
            updateMagnifier(at: point, visible: isMagnifierEnabled)
            refreshToolbarVisibilityAndPosition()
            invalidateCanvas()
        } else {
            selectAnnotation(nil)
            invalidateCanvas()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if let pan = documentPanStart, let scrollView = enclosingScrollView {
            let dx = event.locationInWindow.x - pan.mouseInWindow.x
            // 窗口坐标 y 向上，flipped 文档视图 y 向下：向上拖内容应向下滚动（origin.y 增大）
            let dy = event.locationInWindow.y - pan.mouseInWindow.y
            let docSize = scrollView.documentView?.frame.size ?? bounds.size
            let clipSize = scrollView.contentView.bounds.size
            let maxX = max(0, docSize.width - clipSize.width)
            let maxY = max(0, docSize.height - clipSize.height)
            let target = CGPoint(
                x: min(max(0, pan.clipOrigin.x - dx), maxX),
                y: min(max(0, pan.clipOrigin.y + dy), maxY)
            )
            scrollView.contentView.scroll(to: target)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            return
        }

        let point = convert(event.locationInWindow, from: nil)
        lastPointerTopLeft = point
        let shiftPressed = event.modifierFlags.contains(.shift)
        let optionPressed = event.modifierFlags.contains(.option)

        if stateMachine.dragMode != .none {
            stateMachine.updateDrag(
                to: point,
                lockSquare: shiftPressed,
                panOrigin: isSpaceKeyPressed,
                fromCenter: optionPressed
            )
            if let sel = stateMachine.selection {
                var doc = undoStack.current
                doc.updateSelection(sel)
                undoStack.replaceCurrentWithoutRecording(doc)
            }
            let showMag = isMagnifierEnabled && stateMachine.dragMode != .none
            if case .moving = stateMachine.dragMode {
                updateMagnifier(at: point, visible: false)
            } else {
                updateMagnifier(at: point, visible: showMag)
            }
            refreshToolbarVisibilityAndPosition()
            invalidateCanvas()
            return
        }

        guard let selection = stateMachine.selection else { return }
        let clampedDisplayPoint = GeometryHelpers.clampPoint(point, inside: selection)
        let pointInSelection = CoordinateSpace.displayTopLeftToSelection(
            clampedDisplayPoint,
            selectionTopLeft: selection
        )

        switch annotationInteraction {
        case .none:
            return

        case .drawing(let kind, let start, var draft):
            if kind == .eraser {
                // 橡皮擦拖动连续擦除；同一标注多次命中由合并键折叠为一步撤销
                eraseAnnotation(at: pointInSelection)
            } else {
                updateDraft(&draft, kind: kind, start: start, current: pointInSelection, shiftPressed: shiftPressed)
                annotationInteraction = .drawing(kind: kind, startInSelection: start, draft: draft)
            }
            invalidateCanvas()

        case .moving(_, let initial, let start):
            let dx = pointInSelection.x - start.x
            let dy = pointInSelection.y - start.y
            var moved = initial.translated(dx: dx, dy: dy)
            // 水印钳制在图片范围内，避免拖出边界后看不见也找不回来
            if initial.kind == .watermark {
                moved.frame = AnnotationFlowPolicy.clampToImage(
                    moved.frame,
                    imageSize: stateMachine.selection?.size ?? .zero
                )
            }
            var doc = undoStack.current
            doc.update(moved)
            undoStack.replaceCurrentWithoutRecording(doc)
            invalidateCanvas()

        case .resizing(_, let initial, let handle):
            let updated: Annotation
            switch handle {
            case .arrowStart:
                updated = initial.movingArrowEndpoint(index: 0, to: pointInSelection, snap45: shiftPressed)
            case .arrowEnd:
                updated = initial.movingArrowEndpoint(index: 1, to: pointInSelection, snap45: shiftPressed)
            default:
                let newRect = AnnotationHitTester.resizedFrame(
                    initial: initial.effectiveBounds,
                    handle: handle,
                    to: pointInSelection,
                    lockSquare: shiftPressed
                )
                updated = initial.scaled(to: newRect)
            }
            var doc = undoStack.current
            doc.update(updated)
            undoStack.replaceCurrentWithoutRecording(doc)
            invalidateCanvas()
        }
    }

    override func mouseUp(with event: NSEvent) {
        if documentPanStart != nil {
            documentPanStart = nil
            updateCursorForCurrentPoint()
            return
        }

        let point = convert(event.locationInWindow, from: nil)
        lastPointerTopLeft = point

        if stateMachine.dragMode != .none {
            let dragBefore = stateMachine.dragMode
            let wasCreating: Bool
            if case .creating = dragBefore {
                wasCreating = true
            } else {
                wasCreating = false
            }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            stateMachine.endDrag(
                at: point,
                windows: snapshot.windows,
                ignoreWindowSnap: flags.contains(.command),
                elementSnapRect: wasCreating ? hoveredElement?.frame : nil
            )
            isSpaceKeyPressed = false
            if let sel = stateMachine.selection {
                // 移动或缩放已有选区结束后记入撤销栈，按 ⌘Z 回到原选区而不是误删上一步标注
                switch dragBefore {
                case .moving(let initialRect, _), .resizing(_, let initialRect, _):
                    if initialRect != sel {
                        var beforeDoc = undoStack.current
                        beforeDoc.updateSelection(initialRect)
                        undoStack.replaceCurrentWithoutRecording(beforeDoc)
                        var afterDoc = beforeDoc
                        afterDoc.updateSelection(sel)
                        undoStack.record(afterDoc)
                        syncUndoRedoState()
                    }
                case .creating, .none:
                    var doc = undoStack.current
                    doc.updateSelection(sel)
                    undoStack.replaceCurrentWithoutRecording(doc)
                }
            }
            updateMagnifier(at: point, visible: false)

            // 智能双轨工作流判断：
            // 1. 极速复制模式下，首次框选/单击吸附松手即立刻复制（按住 ⌥ 松手或强制标注模式可留下来原地标注）；
            // 2. 原地标注模式下，框选松手弹出工具条（按住 ⌘ 松手可跳过工具条直接复制）。
            if wasCreating, stateMachine.phase == .selected, stateMachine.selection != nil {
                // 长截图快捷键发起的框选：松手直接开始滚动拼接
                if launchesScrollCapture, onLongCaptureExport != nil {
                    triggerLongCapture()
                    return
                }
                let effectiveQuickCopy = !forceAnnotateInPlace && preferences.workflowMode == .quickCopy
                let shouldAutoConfirm: Bool
                if effectiveQuickCopy {
                    shouldAutoConfirm = !flags.contains(.option)
                } else {
                    shouldAutoConfirm = flags.contains(.command)
                }
                if shouldAutoConfirm {
                    triggerConfirm()
                    return
                }
            }

            refreshToolbarVisibilityAndPosition()
            updateCursorForCurrentPoint()
            invalidateCanvas()
            return
        }

        switch annotationInteraction {
        case .none:
            return

        case .drawing(let kind, let start, var draft):
            annotationInteraction = .none
            // 画笔 / 高亮笔松手时补入最终落点，防止快速收笔少一截尾巴
            if (kind == .pen || kind == .highlight), let selection = stateMachine.selection {
                let clamped = GeometryHelpers.clampPoint(point, inside: selection)
                let endInSelection = CoordinateSpace.displayTopLeftToSelection(clamped, selectionTopLeft: selection)
                if let last = draft.points.last, GeometryHelpers.distance(last, endInSelection) > 0.5 {
                    let shiftPressed = event.modifierFlags.contains(.shift)
                    if kind == .highlight && shiftPressed {
                        updateDraft(&draft, kind: kind, start: start, current: endInSelection, shiftPressed: true)
                    } else {
                        draft.points.append(endInSelection)
                        draft.frame = GeometryHelpers.boundingBox(of: draft.points)
                    }
                }
            }
            if isDraftValid(draft, kind: kind) {
                var doc = undoStack.current
                doc.append(draft)
                undoStack.record(doc)
                syncUndoRedoState()
                // 画完立刻回选择模式并选中，标注可直接拖动/缩放
                afterAnnotationCreated(kind: kind, id: draft.id)
            }
            invalidateCanvas()

        case .moving(let id, let initial, _):
            annotationInteraction = .none
            let finalDoc = undoStack.current
            if let finalItem = finalDoc.items.first(where: { $0.id == id }), finalItem != initial {
                var beforeDoc = finalDoc
                beforeDoc.update(initial)
                undoStack.replaceCurrentWithoutRecording(beforeDoc)
                undoStack.record(finalDoc)
                syncUndoRedoState()
            }
            updateCursorForCurrentPoint()
            invalidateCanvas()

        case .resizing(let id, let initial, _):
            annotationInteraction = .none
            let finalDoc = undoStack.current
            if let finalItem = finalDoc.items.first(where: { $0.id == id }), finalItem != initial {
                var beforeDoc = finalDoc
                beforeDoc.update(initial)
                undoStack.replaceCurrentWithoutRecording(beforeDoc)
                undoStack.record(finalDoc)
                syncUndoRedoState()
            }
            updateCursorForCurrentPoint()
            invalidateCanvas()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        // 文档模式独立窗口与工具条区域不响应右键退出，防止误触关闭窗口或丢失标注
        let point = convert(event.locationInWindow, from: nil)
        if isDocumentMode || isPointInOwnToolbar(point) {
            super.rightMouseDown(with: event)
            return
        }
        handleEscapeAction()
    }

    // MARK: - 标注绘制与内联文字

    private func beginDrawingAnnotation(tool: AnnotationKind, at pointInSelection: CGPoint) {
        let style = editorState.style
        // 橡皮擦：按下即删除命中标注，并进入 drawing 交互以便拖动连续擦除
        if tool == .eraser {
            let draft = Annotation(
                kind: .eraser,
                frame: CGRect(origin: pointInSelection, size: .zero),
                style: style
            )
            annotationInteraction = .drawing(kind: .eraser, startInSelection: pointInSelection, draft: draft)
            eraseAnnotation(at: pointInSelection)
            return
        }
        selectAnnotation(nil)

        switch tool {
        case .text:
            beginNewTextEditor(at: pointInSelection, kind: .text)

        case .watermark:
            // 水印默认大字号（未调过时设为 32），复用原地文字输入
            if editorState.style.fontSize < 28 {
                editorState.updateFontSize(32)
            }
            beginNewTextEditor(at: pointInSelection, kind: .watermark)

        case .counter:
            let radius = Annotation.counterRadius
            var doc = undoStack.current
            let counter = Annotation(
                kind: .counter,
                frame: CGRect(
                    x: pointInSelection.x - radius,
                    y: pointInSelection.y - radius,
                    width: radius * 2,
                    height: radius * 2
                ),
                style: style,
                number: doc.nextCounterNumber()
            )
            doc.append(counter)
            undoStack.record(doc)
            syncUndoRedoState()
            invalidateCanvas()

        case .arrow, .line:
            let draft = Annotation(
                kind: tool,
                frame: CGRect(origin: pointInSelection, size: .zero),
                points: [pointInSelection, pointInSelection],
                style: style
            )
            annotationInteraction = .drawing(kind: tool, startInSelection: pointInSelection, draft: draft)

        case .pen, .highlight:
            let draft = Annotation(
                kind: tool,
                frame: CGRect(origin: pointInSelection, size: .zero),
                points: [pointInSelection],
                style: style
            )
            annotationInteraction = .drawing(kind: tool, startInSelection: pointInSelection, draft: draft)

        case .rect, .ellipse, .mosaic, .spotlight:
            let draft = Annotation(
                kind: tool,
                frame: CGRect(origin: pointInSelection, size: .zero),
                style: style
            )
            annotationInteraction = .drawing(kind: tool, startInSelection: pointInSelection, draft: draft)

        case .eraser:
            // 已在上方提前处理并 return；此处仅为 switch 穷尽性
            break
        }
    }

    private func updateDraft(
        _ draft: inout Annotation,
        kind: AnnotationKind,
        start: CGPoint,
        current: CGPoint,
        shiftPressed: Bool
    ) {
        switch kind {
        case .rect, .ellipse, .mosaic, .spotlight, .watermark:
            let lockSquare = shiftPressed && (kind == .rect || kind == .ellipse)
            draft.frame = GeometryHelpers.makeRect(from: start, to: current, lockSquare: lockSquare)

        case .arrow, .line:
            let endPoint = shiftPressed
                ? GeometryHelpers.snapEndpointTo45Degrees(from: start, to: current)
                : current
            draft.points = [start, endPoint]
            draft.frame = GeometryHelpers.boundingBox(of: draft.points)

        case .pen:
            if let last = draft.points.last, GeometryHelpers.distance(last, current) < 2.2 {
                return
            }
            draft.points.append(current)
            draft.frame = GeometryHelpers.boundingBox(of: draft.points)

        case .highlight:
            if shiftPressed {
                let dx = abs(current.x - start.x)
                let dy = abs(current.y - start.y)
                let snapped = dx >= dy
                    ? CGPoint(x: current.x, y: start.y)
                    : CGPoint(x: start.x, y: current.y)
                draft.points = [start, snapped]
            } else {
                if let last = draft.points.last, GeometryHelpers.distance(last, current) < 2.5 {
                    return
                }
                draft.points.append(current)
            }
            draft.frame = GeometryHelpers.boundingBox(of: draft.points)

        case .text, .counter, .eraser:
            break
        }
    }

    private func isDraftValid(_ draft: Annotation, kind: AnnotationKind) -> Bool {
        switch kind {
        case .rect, .ellipse, .mosaic, .spotlight, .watermark:
            return draft.frame.width >= 4 && draft.frame.height >= 4
        case .arrow, .line:
            guard draft.points.count >= 2 else { return false }
            return GeometryHelpers.distance(draft.points[0], draft.points[1]) >= 8
        case .pen, .highlight:
            return draft.points.count >= 2
        case .text, .counter:
            return true
        case .eraser:
            return false
        }
    }

    /// 橡皮擦：删除命中的标注并写入撤销栈（整条标注为粒度，data-model.md）
    private func eraseAnnotation(at pointInSelection: CGPoint) {
        guard let hitID = AnnotationHitTester.hitTest(
            at: pointInSelection,
            in: undoStack.current.items
        ) else { return }
        var doc = undoStack.current
        doc.items.removeAll { $0.id == hitID }
        undoStack.record(doc, coalescingKey: "eraser-\(hitID.uuidString)")
        if selectedAnnotationID == hitID { selectedAnnotationID = nil }
        syncUndoRedoState()
        refreshToolbarVisibilityAndPosition()
        invalidateCanvas()
    }

    private func beginNewTextEditor(at pointInSelection: CGPoint, kind: AnnotationKind = .text) {
        guard let selection = stateMachine.selection else { return }
        editingExistingTextID = nil
        pendingTextKind = kind

        let displayPoint = CoordinateSpace.selectionToDisplayTopLeft(pointInSelection, selectionTopLeft: selection)
        // 按当前字号预留足够高度，避免 32pt 等大字号在选区底边被直接裁切
        let estimatedHeight = max(36, ceil(editorState.style.fontSize * 1.45) + 16)
        let estimatedWidth = min(118, max(56, selection.width - 8))
        let clampedX = min(displayPoint.x, max(selection.minX + 4, selection.maxX - estimatedWidth))
        let clampedY = min(displayPoint.y, max(selection.minY + 4, selection.maxY - estimatedHeight))
        let initialFrame = CGRect(x: clampedX, y: clampedY, width: max(56, estimatedWidth - 8), height: estimatedHeight)

        mountTextEditor(frame: initialFrame, style: editorState.style, initialText: "")
    }

    private func beginEditingExistingText(_ annotation: Annotation) {
        guard let selection = stateMachine.selection else { return }
        // 编辑已有文字时先清除选中态，防止编辑期间点工具条改色/字号直接覆写 undoStack 破坏 Esc 还原
        selectedAnnotationID = nil
        editingExistingTextID = annotation.id
        editorState.syncSelectedAnnotation(annotation)

        let displayFrame = CoordinateSpace.selectionRectToDisplayTopLeft(
            annotation.frame.insetBy(dx: -InlineTextEditor.horizontalInset, dy: -InlineTextEditor.verticalInset),
            selectionTopLeft: selection
        )
        mountTextEditor(frame: displayFrame, style: annotation.style, initialText: annotation.text ?? "")
        invalidateCanvas()
    }

    private func mountTextEditor(frame: CGRect, style: AnnotationStyle, initialText: String) {
        guard let selection = stateMachine.selection else { return }
        activeTextEditor?.removeFromSuperview()

        let editor = InlineTextEditor(
            frame: frame,
            constrainingBounds: selection,
            style: style,
            initialText: initialText
        )
        editor.onCommit = { [weak self] text, finalDisplayFrame in
            self?.finishTextEditing(text: text, displayFrame: finalDisplayFrame)
        }
        editor.onCancel = { [weak self] in
            self?.cancelTextEditing()
        }
        addSubview(editor)
        activeTextEditor = editor

        // 激活窗口文本输入上下文，保障中文 IME 候选框稳定弹出
        if let overlayWindow = window as? OverlayWindow {
            overlayWindow.prepareForTextInput(editor: editor)
        } else {
            window?.makeFirstResponder(editor)
        }
    }

    private func commitActiveTextEditorIfNeeded() {
        activeTextEditor?.commitIfNeeded()
    }

    private func finishTextEditing(text: String, displayFrame: CGRect) {
        guard let selection = stateMachine.selection else {
            cancelTextEditing()
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var doc = undoStack.current

        if trimmed.isEmpty {
            // 编辑已有文字时清空内容并确认 → 删除该标注；新建文字为空 → 直接取消
            if let existingID = editingExistingTextID, doc.remove(id: existingID) {
                undoStack.record(doc)
                if selectedAnnotationID == existingID {
                    selectAnnotation(nil)
                }
                syncUndoRedoState()
            }
            cleanupTextEditor()
            return
        }

        let rawLocalFrame = CoordinateSpace.displayTopLeftRectToSelection(
            displayFrame.insetBy(dx: InlineTextEditor.horizontalInset, dy: InlineTextEditor.verticalInset),
            selectionTopLeft: selection
        )
        let coreTextSize = AnnotationRenderer.measureTextSize(
            text: text,
            fontSize: editorState.style.fontSize,
            maxWidth: max(24, rawLocalFrame.width)
        )
        let localFrame = CGRect(
            origin: rawLocalFrame.origin,
            size: CGSize(
                width: max(rawLocalFrame.width, coreTextSize.width),
                height: max(rawLocalFrame.height, coreTextSize.height)
            )
        )

        if let existingID = editingExistingTextID,
           let index = doc.items.firstIndex(where: { $0.id == existingID }) {
            let original = doc.items[index]
            let frameAlmostSame = abs(original.frame.origin.x - localFrame.origin.x) < 1
                && abs(original.frame.origin.y - localFrame.origin.y) < 1
                && abs(original.frame.width - localFrame.width) < 1
                && abs(original.frame.height - localFrame.height) < 1
            if original.text == text && original.style == editorState.style && frameAlmostSame {
                // 未发生实质修改时不产生多余的撤销步
                cleanupTextEditor()
                return
            }
            var updated = original
            updated.text = text
            updated.frame = localFrame
            updated.style = editorState.style
            doc.items[index] = updated
        } else {
            let item = Annotation(
                kind: pendingTextKind,
                frame: localFrame,
                style: editorState.style,
                text: text
            )
            doc.append(item)
            let kind = pendingTextKind
            cleanupTextEditor()
            afterAnnotationCreated(kind: kind, id: item.id)
            undoStack.record(doc)
            syncUndoRedoState()
            return
        }

        undoStack.record(doc)
        syncUndoRedoState()
        cleanupTextEditor()
    }

    /// 标注创建完成后的统一收尾：按策略切回选择模式并选中新标注，
    /// 让用户松手/回车后立刻能拖动与拖手柄缩放（spec 003 核心）。
    private func afterAnnotationCreated(kind: AnnotationKind, id: UUID) {
        guard AnnotationFlowPolicy.shouldReturnToSelectionAfterDrawing(
            kind: kind,
            continuousDrawing: false
        ) else { return }
        editorState.syncActiveTool(nil)
        stateMachine.setAnnotating(false)
        selectAnnotation(id)
        refreshToolbarVisibilityAndPosition()
        updateCursorForCurrentPoint()
        invalidateCanvas()
    }

    private func cancelTextEditing() {
        cleanupTextEditor()
    }

    private func cleanupTextEditor() {
        editingExistingTextID = nil
        activeTextEditor?.removeFromSuperview()
        activeTextEditor = nil
        window?.makeFirstResponder(self)
        invalidateCanvas()
    }

    // MARK: - 键盘交互（全套高效快捷键）

    override func keyDown(with event: NSEvent) {
        let rawModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // 只保留真正参与快捷键判定的修饰键，避免开启 Caps Lock 或使用小键盘数字键时所有单键快捷键失效
        let modifiers = rawModifiers.intersection([.command, .option, .control, .shift])

        // 1. Esc 分级退出
        if event.keyCode == 53 {
            handleEscapeAction()
            return
        }

        // 已交给导出 / 长截图（长截图准备阶段覆盖层还在）：除 Esc 外一律忽略，
        // 否则回车、⌘C 等会把冻结画面再导出一次，而长截图会话还在后台运行
        if stateMachine.phase == .exporting {
            return
        }

        // 2. 空格按住：框选过程中实时平移选区锚点；文档模式下切换为抓手平移长图
        if event.keyCode == 49 {
            if !isSpaceKeyPressed {
                isSpaceKeyPressed = true
                if isDocumentMode {
                    updateCursorForCurrentPoint()
                }
            }
            return
        }

        // 3. 回车 / 小键盘回车：确认完成
        if event.keyCode == 36 || event.keyCode == 76 {
            if stateMachine.selection != nil {
                triggerConfirm()
                return
            }
        }

        // 4. Delete / ForwardDelete：删除当前选中标注
        if event.keyCode == 51 || event.keyCode == 117 {
            if let selectedID = selectedAnnotationID {
                deleteAnnotation(id: selectedID)
                return
            }
        }

        // 5. Tab / Shift+Tab：在已有标注间循环切换选中
        if event.keyCode == 48, !undoStack.current.items.isEmpty {
            cycleSelectedAnnotation(reverse: modifiers.contains(.shift))
            return
        }

        // 6. 方向键：选中标注时微调标注位置；文档模式未选中标注时滚动长图；覆盖层模式微调选区
        if let direction = arrowDirection(for: event.keyCode), stateMachine.selection != nil {
            let step: CGFloat = modifiers.contains(.shift) ? 10.0 : 1.0
            if let selectedID = selectedAnnotationID {
                nudgeSelectedAnnotation(id: selectedID, direction: direction, step: step)
                return
            }
            if isDocumentMode {
                let scrollStep: CGFloat = modifiers.contains(.shift) ? 180.0 : 64.0
                switch direction {
                case .up: scrollDocument(dx: 0, dy: -scrollStep)
                case .down: scrollDocument(dx: 0, dy: scrollStep)
                case .left: scrollDocument(dx: -scrollStep, dy: 0)
                case .right: scrollDocument(dx: scrollStep, dy: 0)
                }
                return
            }
            if modifiers.contains(.option) {
                resizeSelectionByArrow(direction: direction, step: step)
            } else {
                let before = stateMachine.selection
                stateMachine.nudgeSelection(direction: direction, step: step)
                if let sel = stateMachine.selection, sel != before {
                    var doc = undoStack.current
                    doc.updateSelection(sel)
                    undoStack.record(doc, coalescingKey: coalescingKey(kind: "sel-nudge", id: Self.selectionCoalescingID))
                    syncUndoRedoState()
                }
            }
            refreshToolbarVisibilityAndPosition()
            invalidateCanvas()
            return
        }

        // 文档模式翻页键（PageUp / PageDown / Home / End）
        if isDocumentMode, modifiers.isDisjoint(with: [.command, .option, .control]) {
            let page = max(60, (enclosingScrollView?.contentView.bounds.height ?? 400) - 64)
            switch event.keyCode {
            case 116: scrollDocument(dx: 0, dy: -page); return                    // PageUp
            case 121: scrollDocument(dx: 0, dy: page); return                     // PageDown
            case 115: scrollDocument(dx: 0, dy: -.greatestFiniteMagnitude); return // Home
            case 119: scrollDocument(dx: 0, dy: .greatestFiniteMagnitude); return  // End
            default: break
            }
        }

        // 7. Command 组合键：⌘A 全屏选区 / ⌘D 复制标注 / ⌘Z 撤销 / ⇧⌘Z 重做 / ⌘C 复制 / ⌘S 保存 / ⌘P 贴图 / ⌘L 长截图 / ⌘. 退出
        if modifiers.contains(.command) {
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            switch chars {
            case "a":
                if !isDocumentMode {
                    selectFullScreen()
                }
                return
            case "d":
                if let selectedID = selectedAnnotationID {
                    duplicateSelectedAnnotation(id: selectedID)
                    return
                }
            case "z":
                if modifiers.contains(.shift) {
                    performRedo()
                } else {
                    performUndo()
                }
                return
            case "c":
                if stateMachine.selection != nil {
                    triggerCopy()
                    return
                }
            case "s":
                if stateMachine.selection != nil {
                    triggerSave()
                    return
                }
            case "p":
                if stateMachine.selection != nil {
                    triggerPin()
                    return
                }
            case "l":
                if stateMachine.selection != nil, onLongCaptureExport != nil {
                    triggerLongCapture()
                    return
                }
            case "w":
                if isDocumentMode {
                    onCancelAll?()
                    return
                }
            case "=", "+":
                if isDocumentMode, let scrollView = enclosingScrollView {
                    let next = min(scrollView.maxMagnification, scrollView.magnification * 1.2)
                    scrollView.animator().magnification = next
                    showParameterOverlay("缩放 \(Int((next * 100).rounded()))%")
                    return
                }
            case "-":
                if isDocumentMode, let scrollView = enclosingScrollView {
                    let next = max(scrollView.minMagnification, scrollView.magnification / 1.2)
                    scrollView.animator().magnification = next
                    showParameterOverlay("缩放 \(Int((next * 100).rounded()))%")
                    return
                }
            case "0":
                if isDocumentMode, let scrollView = enclosingScrollView {
                    scrollView.animator().magnification = 1.0
                    showParameterOverlay("缩放 100%")
                    return
                }
            case ".":
                onCancelAll?()
                return
            default:
                break
            }
        }

        // 8. 放大镜快捷键：L 随时开关放大镜（空闲 / 框选 / 拖拽调整选区手柄期间均可用）；放大镜可见时 C 复制 HEX，⇧C 复制 RGB
        if let chars = event.charactersIgnoringModifiers?.lowercased() {
            let canToggleMagnifier: Bool
            if stateMachine.phase == .idle || stateMachine.phase == .selecting {
                canToggleMagnifier = true
            } else if case .resizing = stateMachine.dragMode {
                canToggleMagnifier = true
            } else {
                canToggleMagnifier = false
            }
            if modifiers.isEmpty && chars == "l" && canToggleMagnifier {
                isMagnifierEnabled.toggle()
                updateMagnifier(at: lastPointerTopLeft, visible: isMagnifierEnabled)
                return
            }

            if let mag = magnifierView, !mag.isHidden, chars == "c" {
                if modifiers == .shift {
                    let rgb = mag.currentRGBColor
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(rgb, forType: .string)
                    mag.flashCopiedHint(label: "已复制 RGB")
                    return
                } else if modifiers.isEmpty {
                    let hex = mag.currentHexColor
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(hex, forType: .string)
                    mag.flashCopiedHint(label: "已复制 HEX")
                    return
                }
            }
        }

        // 9. 无修饰键的单键快捷键
        if modifiers.isEmpty, let chars = event.charactersIgnoringModifiers, chars.count == 1 {
            if stateMachine.selection != nil {
                // B 键：一键开关 macOS 外观美化面板
                if chars.lowercased() == "b" {
                    editorState.toggleBeautifyPanel()
                    return
                }

                // 字母键（R/O/A/P/H/T/M/N/S）或数字键（1~9）切换标注工具
                if let tool = AnnotationKind.fromShortcut(chars) {
                    editorState.toggleTool(tool)
                    return
                }

                // V 键快速回到选择/调整模式
                if chars.lowercased() == "v" {
                    editorState.syncActiveTool(nil)
                    editorState.isBeautifyPanelOpen = false
                    stateMachine.setAnnotating(false)
                    refreshToolbarVisibilityAndPosition()
                    updateCursorForCurrentPoint()
                    invalidateCanvas()
                    return
                }
            }
        }

        super.keyDown(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let cmdNow = flags.contains(.command)
        if cmdNow != isCommandKeyPressed {
            isCommandKeyPressed = cmdNow
            if stateMachine.phase == .idle && isPointerInside {
                stateMachine.updateHover(
                    at: lastPointerTopLeft,
                    windows: isCommandKeyPressed ? [] : snapshot.windows
                )
                // 按住 ⌘ 临时关闭元素吸附，松手恢复（FR-003）
                updateHoveredElement(at: lastPointerTopLeft)
                syncOverlayLayers()
            }
        }

        // 拖拽选区或标注过程中按下 / 松开 Shift / Option 立即实时响应（无需等待鼠标挪动才跳变）
        let shiftPressed = flags.contains(.shift)
        let optionPressed = flags.contains(.option)
        if stateMachine.dragMode != .none {
            stateMachine.updateDrag(
                to: lastPointerTopLeft,
                lockSquare: shiftPressed,
                panOrigin: isSpaceKeyPressed,
                fromCenter: optionPressed
            )
            if let sel = stateMachine.selection {
                var doc = undoStack.current
                doc.updateSelection(sel)
                undoStack.replaceCurrentWithoutRecording(doc)
            }
            refreshToolbarVisibilityAndPosition()
            invalidateCanvas()
        } else if let selection = stateMachine.selection {
            let clampedDisplayPoint = GeometryHelpers.clampPoint(lastPointerTopLeft, inside: selection)
            let pointInSelection = CoordinateSpace.displayTopLeftToSelection(
                clampedDisplayPoint,
                selectionTopLeft: selection
            )
            switch annotationInteraction {
            case .drawing(let kind, let start, var draft):
                updateDraft(&draft, kind: kind, start: start, current: pointInSelection, shiftPressed: shiftPressed)
                annotationInteraction = .drawing(kind: kind, startInSelection: start, draft: draft)
                invalidateCanvas()
            case .resizing(_, let initial, let handle):
                let updated: Annotation
                switch handle {
                case .arrowStart:
                    updated = initial.movingArrowEndpoint(index: 0, to: pointInSelection, snap45: shiftPressed)
                case .arrowEnd:
                    updated = initial.movingArrowEndpoint(index: 1, to: pointInSelection, snap45: shiftPressed)
                default:
                    let newRect = AnnotationHitTester.resizedFrame(
                        initial: initial.effectiveBounds,
                        handle: handle,
                        to: pointInSelection,
                        lockSquare: shiftPressed
                    )
                    updated = initial.scaled(to: newRect)
                }
                var doc = undoStack.current
                doc.update(updated)
                undoStack.replaceCurrentWithoutRecording(doc)
                invalidateCanvas()
            case .moving, .none:
                break
            }
        }
        super.flagsChanged(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            isSpaceKeyPressed = false
            documentPanStart = nil
            if isDocumentMode {
                updateCursorForCurrentPoint()
            }
            return
        }
        super.keyUp(with: event)
    }

    /// 文档模式下平滑滚动外层滚动视图（用于方向键、翻页键与 Home/End）
    private func scrollDocument(dx: CGFloat, dy: CGFloat) {
        guard let scrollView = enclosingScrollView else { return }
        let clip = scrollView.contentView
        let docSize = scrollView.documentView?.frame.size ?? bounds.size
        let maxX = max(0, docSize.width - clip.bounds.width)
        let maxY = max(0, docSize.height - clip.bounds.height)
        let nextX: CGFloat
        if dx == .greatestFiniteMagnitude {
            nextX = maxX
        } else if dx == -.greatestFiniteMagnitude {
            nextX = 0
        } else {
            nextX = min(max(0, clip.bounds.origin.x + dx), maxX)
        }
        let nextY: CGFloat
        if dy == .greatestFiniteMagnitude {
            nextY = maxY
        } else if dy == -.greatestFiniteMagnitude {
            nextY = 0
        } else {
            nextY = min(max(0, clip.bounds.origin.y + dy), maxY)
        }
        clip.scroll(to: CGPoint(x: nextX, y: nextY))
        scrollView.reflectScrolledClipView(clip)
    }

    private func arrowDirection(for keyCode: UInt16) -> ArrowDirection? {
        switch keyCode {
        case 123: return .left
        case 124: return .right
        case 125: return .down
        case 126: return .up
        default: return nil
        }
    }

    private func selectFullScreen() {
        onSelectionActivated?()
        stateMachine.setSelection(bounds)
        var doc = undoStack.current
        doc.updateSelection(bounds)
        undoStack.replaceCurrentWithoutRecording(doc)
        updateMagnifier(at: lastPointerTopLeft, visible: false)
        refreshToolbarVisibilityAndPosition()
        invalidateCanvas()
    }

    private func resizeSelectionByArrow(direction: ArrowDirection, step: CGFloat) {
        guard let current = stateMachine.selection else { return }
        var updated = current
        switch direction {
        case .right: updated.size.width += step
        case .left: updated.size.width = max(SelectionStateMachine.minimumSelectionSize, updated.size.width - step)
        case .down: updated.size.height += step
        case .up: updated.size.height = max(SelectionStateMachine.minimumSelectionSize, updated.size.height - step)
        }
        let clipped = GeometryHelpers.clipRect(updated, to: bounds)
        stateMachine.updateSelectionPreservingPhase(clipped)
        if clipped != current {
            var doc = undoStack.current
            doc.updateSelection(clipped)
            undoStack.record(doc, coalescingKey: coalescingKey(kind: "sel-resize", id: Self.selectionCoalescingID))
            syncUndoRedoState()
        }
    }

    private static let selectionCoalescingID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    private func nudgeSelectedAnnotation(id: UUID, direction: ArrowDirection, step: CGFloat) {
        var doc = undoStack.current
        guard let index = doc.items.firstIndex(where: { $0.id == id }) else { return }
        let dx: CGFloat
        let dy: CGFloat
        switch direction {
        case .left: (dx, dy) = (-step, 0)
        case .right: (dx, dy) = (step, 0)
        case .up: (dx, dy) = (0, -step)
        case .down: (dx, dy) = (0, step)
        }
        doc.items[index] = doc.items[index].translated(dx: dx, dy: dy)
        // 按住方向键连续微调只算一步撤销
        undoStack.record(doc, coalescingKey: coalescingKey(kind: "nudge", id: id))
        syncUndoRedoState()
        invalidateCanvas()
    }

    /// 只有数值型参数（粗细 / 字号 / 打码强度）变化才算“连续调节”
    private static func isContinuousStyleChange(from old: AnnotationStyle, to new: AnnotationStyle) -> Bool {
        old.color == new.color
            && old.isFilled == new.isFilled
            && old.textBackground == new.textBackground
            && old.mosaicMode == new.mosaicMode
    }

    /// 生成撤销合并组标识：与上一次是同一标注的同类操作且间隔足够短时沿用同一组
    private func coalescingKey(kind: String, id: UUID) -> String {
        let now = ContinuousClock.now
        if let group = coalescingGroup, group.kind == kind, group.id == id,
           group.last.duration(to: now) <= Self.coalescingWindow {
            coalescingGroup = (kind, id, group.serial, now)
            return "\(kind)-\(group.serial)"
        }
        coalescingSerial += 1
        coalescingGroup = (kind, id, coalescingSerial, now)
        return "\(kind)-\(coalescingSerial)"
    }

    private func duplicateSelectedAnnotation(id: UUID) {
        var doc = undoStack.current
        guard let newID = doc.duplicate(id: id) else { return }
        undoStack.record(doc)
        syncUndoRedoState()
        selectAnnotation(newID)
        invalidateCanvas()
    }

    private func cycleSelectedAnnotation(reverse: Bool) {
        let items = undoStack.current.items
        guard !items.isEmpty else { return }
        editorState.syncActiveTool(nil)
        stateMachine.setAnnotating(false)

        if let currentID = selectedAnnotationID,
           let idx = items.firstIndex(where: { $0.id == currentID }) {
            let nextIdx = reverse
                ? (idx - 1 + items.count) % items.count
                : (idx + 1) % items.count
            selectAnnotation(items[nextIdx].id)
        } else {
            selectAnnotation(reverse ? items.last?.id : items.first?.id)
        }
        // 文档模式下 Tab 选中了视口外的标注时自动滚入视野，避免盲编
        if isDocumentMode,
           let targetID = selectedAnnotationID,
           let target = items.first(where: { $0.id == targetID }),
           let selection = stateMachine.selection {
            let targetRect = CoordinateSpace.selectionRectToDisplayTopLeft(target.effectiveBounds, selectionTopLeft: selection)
            scrollToVisible(targetRect.insetBy(dx: -48, dy: -64))
        }
        invalidateCanvas()
    }

    // MARK: - 动作响应

    func handleEscapeAction() {
        isSpaceKeyPressed = false
        documentPanStart = nil
        if activeTextEditor != nil {
            cancelTextEditing()
            return
        }
        switch annotationInteraction {
        case .drawing:
            annotationInteraction = .none
            invalidateCanvas()
            return
        case .moving(_, let initial, _), .resizing(_, let initial, _):
            // 拖动 / 缩放标注途中按 Esc：撤回本次拖动，标注回到按下前的位置（macOS 通用习惯）
            annotationInteraction = .none
            var doc = undoStack.current
            doc.update(initial)
            undoStack.replaceCurrentWithoutRecording(doc)
            updateCursorForCurrentPoint()
            invalidateCanvas()
            return
        case .none:
            break
        }
        // 拖动或缩放选区途中按 Esc：撤回本次选区移动/缩放，恢复原位（绝不误关整个标注会话）
        if stateMachine.cancelActiveDrag() {
            if let restoredSel = stateMachine.selection {
                var doc = undoStack.current
                doc.updateSelection(restoredSel)
                undoStack.replaceCurrentWithoutRecording(doc)
            }
            updateMagnifier(at: lastPointerTopLeft, visible: false)
            refreshToolbarVisibilityAndPosition()
            updateCursorForCurrentPoint()
            invalidateCanvas()
            return
        }
        if editorState.isBeautifyPanelOpen {
            editorState.isBeautifyPanelOpen = false
            refreshToolbarVisibilityAndPosition()
            return
        }
        if selectedAnnotationID != nil {
            selectAnnotation(nil)
            invalidateCanvas()
            return
        }

        let shouldDismiss = stateMachine.handleEscape(
            hasActiveTool: editorState.activeTool != nil,
            hasSelectedAnnotation: false
        )
        if shouldDismiss {
            onCancelAll?()
        } else {
            editorState.syncActiveTool(nil)
            refreshToolbarVisibilityAndPosition()
            updateCursorForCurrentPoint()
            invalidateCanvas()
        }
    }

    private func selectAnnotation(_ id: UUID?) {
        selectedAnnotationID = id
        let item = id.flatMap { targetID in
            undoStack.current.items.first(where: { $0.id == targetID })
        }
        editorState.syncSelectedAnnotation(item)
        refreshToolbarVisibilityAndPosition()
    }

    private func deleteAnnotation(id: UUID) {
        var doc = undoStack.current
        guard doc.remove(id: id) else { return }
        undoStack.record(doc)
        selectAnnotation(nil)
        syncUndoRedoState()
        invalidateCanvas()
    }

    private func performUndo() {
        commitActiveTextEditorIfNeeded()
        guard let restored = undoStack.undo() else { return }
        syncStateAfterUndoRedo(restored)
    }

    private func performRedo() {
        commitActiveTextEditorIfNeeded()
        guard let restored = undoStack.redo() else { return }
        syncStateAfterUndoRedo(restored)
    }

    /// 撤销/重做后统一同步选区几何、美化配置、选中标注与工具条，避免选区与标注相对坐标错位
    private func syncStateAfterUndoRedo(_ restored: AnnotationDocument) {
        if restored.selection.width >= SelectionStateMachine.minimumSelectionSize,
           restored.selection.height >= SelectionStateMachine.minimumSelectionSize,
           stateMachine.selection != restored.selection {
            stateMachine.updateSelectionPreservingPhase(restored.selection)
        }
        editorState.beautify = restored.beautify
        if let selectedID = selectedAnnotationID,
           !restored.items.contains(where: { $0.id == selectedID }) {
            selectAnnotation(nil)
        } else if let selectedID = selectedAnnotationID,
                  let updated = restored.items.first(where: { $0.id == selectedID }) {
            editorState.syncSelectedAnnotation(updated)
        }
        syncUndoRedoState()
        refreshToolbarVisibilityAndPosition()
        invalidateCanvas()
    }

    private func syncUndoRedoState() {
        editorState.canUndo = undoStack.canUndo
        editorState.canRedo = undoStack.canRedo
        editorState.hasAnnotations = !undoStack.current.items.isEmpty
    }

    private func triggerConfirm() {
        if launchesScrollCapture, onLongCaptureExport != nil {
            triggerLongCapture()
            return
        }
        commitActiveTextEditorIfNeeded()
        guard let selection = stateMachine.selection else { return }
        var finalDoc = undoStack.current
        finalDoc.selection = selection
        finalDoc.beautify = editorState.beautify
        stateMachine.beginExporting()
        onConfirmExport?(finalDoc)
    }

    /// 显式按 ⌘C 复制：优先走独立复制回调，无独立回调时回退到默认确认
    private func triggerCopy() {
        if launchesScrollCapture, onLongCaptureExport != nil {
            triggerLongCapture()
            return
        }
        commitActiveTextEditorIfNeeded()
        guard let selection = stateMachine.selection else { return }
        var finalDoc = undoStack.current
        finalDoc.selection = selection
        finalDoc.beautify = editorState.beautify
        stateMachine.beginExporting()
        if let onCopyExport {
            onCopyExport(finalDoc)
        } else {
            onConfirmExport?(finalDoc)
        }
    }

    private func triggerSave() {
        commitActiveTextEditorIfNeeded()
        guard let selection = stateMachine.selection else { return }
        var finalDoc = undoStack.current
        finalDoc.selection = selection
        finalDoc.beautify = editorState.beautify
        stateMachine.beginExporting()
        onSaveExport?(finalDoc)
    }

    /// 另存为：弹出面板一次指定路径与格式，不修改全局默认设置
    private func triggerSaveAs() {
        commitActiveTextEditorIfNeeded()
        guard let selection = stateMachine.selection else { return }
        var finalDoc = undoStack.current
        finalDoc.selection = selection
        finalDoc.beautify = editorState.beautify
        stateMachine.beginExporting()
        onSaveAsExport?(finalDoc)
    }

    private func triggerPin() {
        commitActiveTextEditorIfNeeded()
        guard let selection = stateMachine.selection else { return }
        var finalDoc = undoStack.current
        finalDoc.selection = selection
        finalDoc.beautify = editorState.beautify
        stateMachine.beginExporting()
        onPinExport?(finalDoc)
    }

    /// 进入长截图：选区交给长截图会话，覆盖层在拿到第一帧实时画面后才淡出
    ///
    /// 长截图得到的是新的实时画面，已画的标注不会带过去（长图标注见路线图）。
    private func triggerLongCapture() {
        commitActiveTextEditorIfNeeded()
        guard let selection = stateMachine.selection, let handler = onLongCaptureExport else { return }
        var finalDoc = undoStack.current
        finalDoc.selection = selection
        finalDoc.beautify = editorState.beautify
        stateMachine.beginExporting()
        // 工具条与放大镜先收起，只留选区边框，与长截图的边框原位衔接
        toolbarHostingView?.isHidden = true
        magnifierView?.isHidden = true
        invalidateCanvas()
        handler(finalDoc)
    }

    // MARK: - 工具条、放大镜与光标布局

    private func updateMagnifier(at point: CGPoint, visible: Bool) {
        guard visible && isPointerInside else {
            magnifierView?.isHidden = true
            return
        }
        let mag = ensureMagnifierMounted()
        mag.isHidden = false
        mag.update(cursorTopLeft: point, in: bounds)
    }

    /// 二级面板切换或打码模式增减滑块时，在下一主循环补算一次 SwiftUI `fittingSize` 避免动画期间裁切
    private func scheduleToolbarRelayout() {
        DispatchQueue.main.async { [weak self] in
            self?.refreshToolbarVisibilityAndPosition()
        }
    }

    func refreshToolbarVisibilityAndPosition() {
        let shouldShow = (stateMachine.phase == .selected || stateMachine.phase == .annotating)
            && stateMachine.dragMode == .none
            && stateMachine.selection != nil

        guard shouldShow, let selection = stateMachine.selection else {
            toolbarHostingView?.isHidden = true
            return
        }

        ensureToolbarMounted()
        guard let hosting = toolbarHostingView else { return }
        let shadowPad = Self.toolbarShadowCompensation

        // 长图标注窗口：工具条悬浮固定在窗口底部外层容器上，滚动零抖动，且窄长图不会裁切工具条
        if let container = externalToolbarContainer {
            if !editorState.secondaryBarAbove {
                editorState.secondaryBarAbove = true
            }
            hosting.layoutSubtreeIfNeeded()
            let exactSize = hosting.fittingSize
            let containerBounds = container.bounds
            let bottomMargin: CGFloat = 14 - shadowPad
            let x = ((containerBounds.width - exactSize.width) / 2).rounded()
            let y: CGFloat
            if container.isFlipped {
                // 工具栏容器现在是图片下方的独立区域：在区内垂直居中，
                // 并允许少量溢出阴影补偿（NSView 默认不裁剪），确保工具条完整可见
                let centered = (containerBounds.height - exactSize.height) / 2
                y = centered.rounded()
            } else {
                y = bottomMargin
            }
            let toolbarFrame = CGRect(
                x: max(4 - shadowPad, x),
                y: y,
                width: exactSize.width,
                height: exactSize.height
            )
            let wasHidden = hosting.isHidden
            hosting.frame = toolbarFrame
            if wasHidden {
                hosting.isHidden = false
                hosting.alphaValue = 1
                animateToolbarEntrance(hosting, fromAbove: false)
            }
            return
        }

        // 若开启了 macOS 外观美化，工具条以整个壁纸衬垫外框（钳制在屏幕内）作为停靠锚点，绝不遮挡壁纸或标题栏
        let rawAnchor = editorState.beautify.isEnabled
            ? editorState.beautify.previewFrameRect(for: selection)
            : selection
        // 文档模式：画布比窗口长得多，工具条以当前可见区域为「屏幕」停靠，滚动时跟着可见区域走
        let dockingBounds = isDocumentMode ? visibleRect : bounds
        let layoutAnchorSelection = GeometryHelpers.clipRect(rawAnchor, to: dockingBounds)
        // ToolbarLayout 以屏幕原点为 (0, 0) 计算：先平移到停靠区域自己的坐标系，算完再移回来
        let dockingOrigin = dockingBounds.origin
        let anchorInDocking = layoutAnchorSelection.offsetBy(dx: -dockingOrigin.x, dy: -dockingOrigin.y)

        hosting.layoutSubtreeIfNeeded()
        let rawFirstSize = hosting.fittingSize
        let firstVisualSize = CGSize(
            width: max(1, rawFirstSize.width - shadowPad * 2),
            height: max(1, rawFirstSize.height - shadowPad * 2)
        )
        let probe = ToolbarLayout.position(
            selection: anchorInDocking,
            screenBounds: dockingBounds,
            toolbarSize: firstVisualSize
        )
        if editorState.secondaryBarAbove != probe.secondaryBarAbove {
            editorState.secondaryBarAbove = probe.secondaryBarAbove
            hosting.layoutSubtreeIfNeeded()
        }
        let rawExactSize = hosting.fittingSize
        let exactVisualSize = CGSize(
            width: max(1, rawExactSize.width - shadowPad * 2),
            height: max(1, rawExactSize.height - shadowPad * 2)
        )
        let layout = ToolbarLayout.position(
            selection: anchorInDocking,
            screenBounds: dockingBounds,
            toolbarSize: exactVisualSize
        )
        let visualFrame = layout.frame.offsetBy(dx: dockingOrigin.x, dy: dockingOrigin.y)
        let toolbarFrame = visualFrame.insetBy(dx: -shadowPad, dy: -shadowPad)

        let wasHidden = hosting.isHidden
        hosting.frame = toolbarFrame
        if wasHidden {
            hosting.isHidden = false
            hosting.alphaValue = 1
            // 工具条在选区下方时从选区方向（上方）滑入，在上方时从下方滑入
            let isBelowSelection = visualFrame.minY >= layoutAnchorSelection.maxY - 1
            animateToolbarEntrance(hosting, fromAbove: isBelowSelection)
        }
    }

    /// 工具条每次出现：120ms 淡入 + 6pt 弹簧滑入，像是从选区边缘“长”出来
    private func animateToolbarEntrance(_ view: NSView, fromAbove: Bool) {
        guard let layer = view.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.12
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: "toolbarFade")

        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        // 画布为 flipped 坐标，y 负值表示偏上
        let slide = CASpringAnimation(keyPath: "transform.translation.y")
        slide.fromValue = fromAbove ? -6 : 6
        slide.toValue = 0
        slide.mass = 1
        slide.stiffness = 420
        slide.damping = 32
        slide.duration = slide.settlingDuration
        layer.add(slide, forKey: "toolbarSlide")
    }

    private func updateCursorForCurrentPoint() {
        // 文档模式按住空格时显示抓手光标
        if isDocumentMode, isSpaceKeyPressed {
            (documentPanStart != nil ? NSCursor.closedHand : NSCursor.openHand).set()
            return
        }
        let point = lastPointerTopLeft
        guard let selection = stateMachine.selection else {
            CursorFactory.precisionCrosshair.set()
            return
        }

        // 1. 优先检查已选中标注手柄
        if let selectedID = selectedAnnotationID,
           let selected = undoStack.current.items.first(where: { $0.id == selectedID }) {
            let localPt = CoordinateSpace.displayTopLeftToSelection(point, selectionTopLeft: selection)
            if let annHandle = AnnotationHitTester.hitTestHandle(at: localPt, for: selected) {
                CursorFactory.cursor(for: annHandle).set()
                return
            }
        }

        // 2. 选区 8 方向缩放手柄（含精准 45° 斜向光标）
        if !isDocumentMode, let handle = stateMachine.hitTestHandle(at: point) {
            CursorFactory.cursor(for: handle).set()
            return
        }

        // 3. 选区内部根据当前模式切换光标
        if selection.contains(point) {
            if let tool = editorState.activeTool {
                if tool == .text {
                    NSCursor.iBeam.set()
                } else {
                    CursorFactory.precisionCrosshair.set()
                }
            } else {
                // 文档模式选区不能拖动，用普通箭头
                (isDocumentMode ? NSCursor.arrow : NSCursor.openHand).set()
            }
        } else {
            CursorFactory.precisionCrosshair.set()
        }
    }

    // MARK: - 高性能 Core Graphics 绘制

    /// 状态变化后的统一入口：先同步 GPU 图层，再按需仅重绘标注所在区域
    ///
    /// 当画布无任何标注、无绘制草稿、无滚轮提示且上次也无脏区域时，
    /// 完全跳过 `setNeedsDisplay`，拖动框选全程纯 GPU 合成、120fps 零 CPU 绘屏开销！
    func invalidateCanvas() {
        syncOverlayLayers()
        updateScrollModeBadge()
        let hasCanvasContent = hasDrawableCanvasContent()
        let region = hasCanvasContent ? annotationRegion() : .null
        let dirty = region.union(lastDirtyRegion)
        if !dirty.isNull && !dirty.isEmpty {
            // 不再把标脏区域暴力截断到 visibleRect：AppKit 瓦片缓存会保留滚出视口的旧画布，
            // 若视口外发生撤销/删除/聚光灯变更却不标脏，滚回时会永久残留幽灵图形；
            // draw(_ dirtyRect:) 已内置 dirtyRect 相交剔除，标脏实际变动区域不会拖慢滚动帧率
            let target = dirty.intersection(bounds)
            if !target.isEmpty {
                setNeedsDisplay(target)
            }
        }
        lastDirtyRegion = region
    }

    private func hasDrawableCanvasContent() -> Bool {
        if !undoStack.current.items.isEmpty { return true }
        if case .drawing = annotationInteraction { return true }
        return false
    }

    private func annotationRegion() -> CGRect {
        guard let selection = stateMachine.selection, selection.width >= 1, selection.height >= 1 else {
            return .null
        }
        let fullRegion = selection.insetBy(dx: -28, dy: -28).integral

        // 若当前选中标注被拖出选区外超过 28pt，把其控制框并入脏区，避免选区外留残影
        var expandedFull = fullRegion
        if let selectedID = selectedAnnotationID,
           let selected = undoStack.current.items.first(where: { $0.id == selectedID }) {
            let selBox = CoordinateSpace.selectionRectToDisplayTopLeft(
                selected.effectiveBounds,
                selectionTopLeft: selection
            ).insetBy(dx: -16, dy: -16).integral
            expandedFull = expandedFull.union(selBox)
        }

        // 拖动中只重绘“正在交互的那一个标注”的包围盒：配合 invalidateCanvas 里与上一帧区域取并集，
        // 新旧位置都会被重绘、不留残影。以前每帧整块重绘“选区 + 28pt”，5K 全屏选区拖动标注会掉帧
        let interactive: Annotation?
        switch annotationInteraction {
        case .none:
            interactive = nil
        case .drawing(_, _, let draft):
            interactive = draft
        case .moving(let id, _, _), .resizing(let id, _, _):
            interactive = undoStack.current.items.first(where: { $0.id == id })
        }
        guard let item = interactive, item.kind != .spotlight else {
            // 聚光灯会压暗整个选区，仍整块重绘
            return expandedFull
        }
        // 余量覆盖描边、箭头翼、荧光笔宽度（线宽 × 4.5 的一半）、文字底卡、投影与选中手柄
        let margin = 16 + item.style.lineWidth * 5
        let bounds = CoordinateSpace.selectionRectToDisplayTopLeft(
            item.effectiveBounds,
            selectionTopLeft: selection
        )
        return bounds.insetBy(dx: -margin, dy: -margin).integral.intersection(expandedFull)
    }

    /// 同步所有 GPU 图层：遮罩挖空、macOS 外观实时预览、悬停描边、十字线、选区边框与标签
    private func syncOverlayLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        syncChrome()
        CATransaction.commit()
        syncBackdrop()
    }

    /// 元素级捕获：按下鼠标但还没拖动时，直接把元素边界作为待选区
    private var pendingElementSnapRect: CGRect? {
        guard stateMachine.phase == .selecting,
              case .creating(let anchor) = stateMachine.dragMode,
              !isCommandKeyPressed,
              let element = hoveredElement,
              GeometryHelpers.distance(anchor, lastPointerTopLeft) < SelectionStateMachine.clickDragThreshold
        else { return nil }
        let rect = GeometryHelpers.clipRect(element.frame, to: bounds)
        return rect.width >= 1 && rect.height >= 1 ? rect : nil
    }

    /// 在窗口上按下鼠标、但还没拖出距离时，预览“松手将吸附选中的窗口”
    ///
    /// 以前按下瞬间整屏压暗、松手才挖出窗口，画面会闪一下；现在按下即挖出窗口，
    /// 一旦拖动超过阈值立即切换为手动框选。
    private var pendingWindowSnapRect: CGRect? {
        guard stateMachine.phase == .selecting,
              case .creating(let anchor) = stateMachine.dragMode,
              !isCommandKeyPressed,
              let window = stateMachine.hoveredWindow,
              GeometryHelpers.distance(anchor, lastPointerTopLeft) < SelectionStateMachine.clickDragThreshold
        else { return nil }
        let rect = GeometryHelpers.clipRect(window.localFrameTopLeft, to: bounds)
        return rect.width >= 1 && rect.height >= 1 ? rect : nil
    }

    private func syncChrome() {
        let pendingSnap = pendingWindowSnapRect
        let selection = pendingSnap ?? stateMachine.selection.flatMap { $0.width >= 1 && $0.height >= 1 ? $0 : nil }
        let isIdle = stateMachine.phase == .idle
        let isSelecting = stateMachine.phase == .selecting

        // Shottr 式：只在空闲态显示全屏虚线十字参考线；一旦按下开始框选立即收起，画面只剩选区本身
        if preferences.showCrosshairGuides && isPointerInside && isIdle {
            backdrop?.updateCrosshair(at: lastPointerTopLeft)
        } else {
            backdrop?.updateCrosshair(at: nil)
        }

        let isBeautifyActive = editorState.beautify.isEnabled
        chromeLayer.updateSelection(
            isDocumentMode ? nil : selection,
            showHandles: !isSelecting,
            isBeautifyActive: isBeautifyActive
        )

        if let selection, !isDocumentMode {
            let finalSize = editorState.beautify.finalCanvasSize(for: selection.size)
            let pxW = Int((finalSize.width * snapshot.backingScaleFactor).rounded())
            let pxH = Int((finalSize.height * snapshot.backingScaleFactor).rounded())
            let text = isBeautifyActive
                ? "\(pxW) × \(pxH) · macOS 外观"
                : "\(pxW) × \(pxH)"
            if case .creating = stateMachine.dragMode, pendingSnap == nil {
                // 拖动新建选区：尺寸标签跟随光标，视线不必离开正在拖动的角
                // 放大镜同样贴在光标旁，标签需避开它，否则尺寸被面板盖住
                let magnifierFrame = magnifierView.flatMap { $0.isHidden ? nil : $0.frame }
                chromeLayer.updateSizeBadge(
                    text: text, following: lastPointerTopLeft, selection: selection, avoiding: magnifierFrame
                )
            } else {
                let rawAnchor = isBeautifyActive
                    ? editorState.beautify.previewFrameRect(for: selection)
                    : selection
                let anchor = GeometryHelpers.clipRect(rawAnchor, to: bounds)
                chromeLayer.updateSizeBadge(text: text, anchor: anchor)
            }
        } else {
            chromeLayer.updateSizeBadge(text: nil, anchor: .zero)
        }

        // 空闲态保持画面干净：悬停窗口只用细描边提示，不再弹应用名标签
        chromeLayer.updateHoverBadge(text: nil, anchor: nil)
        // 文档模式下参数气泡居中于当前可见区域，避免 ⌥ + 滚轮调参数时气泡落在屏幕外
        chromeLayer.updateParameterBadge(text: parameterOverlayText, selection: isDocumentMode ? visibleRect : selection)
    }

    private func syncBackdrop() {
        guard let backdrop else { return }
        // 元素级捕获高亮与窗口吸附互斥：元素优先
        if stateMachine.phase == .idle, let element = hoveredElement {
            backdrop.updateElementHighlight(element.frame)
        } else {
            backdrop.updateElementHighlight(nil)
        }
        if let snap = pendingElementSnapRect {
            backdrop.update(cutout: snap, dimmed: true, hover: nil)
            backdrop.updateBeautify(selection: nil, config: editorState.beautify)
        } else if let snap = pendingWindowSnapRect {
            backdrop.update(cutout: snap, dimmed: true, hover: nil)
            backdrop.updateBeautify(selection: nil, config: editorState.beautify)
        } else if let selection = stateMachine.selection, selection.width >= 1, selection.height >= 1 {
            let cutout: CGRect
            if editorState.beautify.isEnabled {
                cutout = GeometryHelpers.clipRect(
                    editorState.beautify.previewFrameRect(for: selection),
                    to: bounds
                )
            } else {
                cutout = selection
            }
            backdrop.update(cutout: cutout, dimmed: true, hover: nil)
            backdrop.updateBeautify(selection: selection, config: editorState.beautify)
        } else if stateMachine.phase == .idle {
            // 空闲态不压暗（画面与桌面一致），悬停元素只用蓝框标出，避免整屏闪烁
            let hover = isPointerInside ? stateMachine.hoveredWindow?.localFrameTopLeft : nil
            backdrop.update(cutout: nil, dimmed: false, hover: hover)
            backdrop.updateBeautify(selection: nil, config: editorState.beautify)
        } else {
            // 刚按下尚未拖出面积：整屏压暗，随拖动挖出选区
            backdrop.update(cutout: nil, dimmed: true, hover: nil)
            backdrop.updateBeautify(selection: nil, config: editorState.beautify)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 遮罩、十字线、macOS 外观实时预览、悬停描边、选区边框与标签均为 GPU 图层；这里只画标注与微浮标
        if stateMachine.phase == .idle {
            return
        }

        guard let selection = stateMachine.selection, selection.width >= 1, selection.height >= 1 else {
            return
        }

        // 3.1 标注渲染（与导出 100% 共用 AnnotationRenderer）
        let draft: Annotation?
        if case .drawing(_, _, let currentDraft) = annotationInteraction {
            draft = currentDraft
        } else {
            draft = nil
        }

        if !undoStack.current.items.isEmpty || draft != nil {
            ctx.saveGState()
            // 若开启 macOS 外观圆角，将标注同样裁切在圆角卡片内部，确保所见即所得
            if editorState.beautify.isEnabled && editorState.beautify.cornerRadius > 0.1 {
                let cardRect = editorState.beautify.cardRect(for: selection)
                let radius = min(editorState.beautify.cornerRadius, min(cardRect.width, cardRect.height) * 0.5)
                ctx.addPath(CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.clip()
            }
            ctx.translateBy(x: selection.minX, y: selection.minY)

            let env = AnnotationRenderer.RenderEnvironment(
                frozenImage: snapshot.image,
                screenSizePt: snapshot.logicalSize,
                selectionInDisplayTopLeft: selection,
                mosaicCache: mosaicCache
            )
            let dirtyInSelection = CoordinateSpace.displayTopLeftRectToSelection(dirtyRect, selectionTopLeft: selection)
            AnnotationRenderer.render(
                items: undoStack.current.items,
                draft: draft,
                selectionSize: selection.size,
                in: ctx,
                environment: env,
                hiddenAnnotationID: editingExistingTextID,
                dirtyRect: dirtyInSelection
            )

            if let selectedID = selectedAnnotationID,
               selectedID != editingExistingTextID,
               let selectedItem = undoStack.current.items.first(where: { $0.id == selectedID }) {
                AnnotationRenderer.drawSelectionChrome(for: selectedItem, in: ctx)
            }
            ctx.restoreGState()
        }
    }
}

/// 不接收鼠标的磨砂视图：覆盖层上的提示不能挡住从它下面开始的框选
private final class PassthroughEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
