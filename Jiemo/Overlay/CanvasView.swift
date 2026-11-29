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
    var onSaveExport: ((AnnotationDocument) -> Void)?
    var onPinExport: ((AnnotationDocument) -> Void)?
    var onCancelAll: (() -> Void)?

    // MARK: - 核心状态与依赖

    let snapshot: CaptureSnapshot
    let preferences: PreferencesStore
    let editorState: EditorState
    /// 是否强制进入原地标注模式（例如由「区域截图并标注」快捷键或二次标注触发）
    let forceAnnotateInPlace: Bool

    /// 下层底座（底图 + 遮罩 + macOS 外观预览 + 悬停描边），由 OverlayController 组装注入
    weak var backdrop: OverlayBackdropView?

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

    private var lastPointerTopLeft: CGPoint = .zero
    private var isPointerInside: Bool = false
    private var isSpaceKeyPressed: Bool = false
    private var isCommandKeyPressed: Bool = false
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

    var currentDocument: AnnotationDocument {
        undoStack.current
    }

    // MARK: - 初始化

    init(
        snapshot: CaptureSnapshot,
        preferences: PreferencesStore,
        initialSelection: CGRect? = nil,
        initialDocument: AnnotationDocument? = nil,
        forceAnnotateInPlace: Bool = false
    ) {
        self.snapshot = snapshot
        self.preferences = preferences
        self.forceAnnotateInPlace = forceAnnotateInPlace
        self.isMagnifierEnabled = preferences.showMagnifier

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
        addSubview(hosting)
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
                // 点击工具条修改颜色/字号后立即把输入焦点还给文字框，避免打字中断
                self.window?.makeFirstResponder(textEditor)
            }
            if let selectedID = self.selectedAnnotationID {
                var doc = self.undoStack.current
                if let index = doc.items.firstIndex(where: { $0.id == selectedID }) {
                    var updated = doc.items[index]
                    // 滚轮 / 滑块连续调粗细、字号、打码强度合并为一步撤销；换颜色等离散操作仍各占一步
                    let key = Self.isContinuousStyleChange(from: updated.style, to: newStyle)
                        ? self.coalescingKey(kind: "style", id: selectedID)
                        : nil
                    updated.style = newStyle
                    doc.items[index] = updated
                    self.undoStack.record(doc, coalescingKey: key)
                    self.syncUndoRedoState()
                    self.invalidateCanvas()
                }
            }
            // 打码模式切换（马赛克/模糊 ↔ 安全遮挡）会动态增减强度滑块，同步更新工具条外框防裁剪
            self.refreshToolbarVisibilityAndPosition()
        }

        editorState.onBeautifyUpdated = { [weak self] newBeautify in
            guard let self else { return }
            var doc = self.undoStack.current
            doc.beautify = newBeautify
            self.undoStack.record(doc)
            self.syncUndoRedoState()
            self.refreshToolbarVisibilityAndPosition()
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
            self?.refreshToolbarVisibilityAndPosition()
        }

        editorState.onUndo = { [weak self] in self?.performUndo() }
        editorState.onRedo = { [weak self] in self?.performRedo() }
        editorState.onPin = { [weak self] in self?.triggerPin() }
        editorState.onSave = { [weak self] in self?.triggerSave() }
        editorState.onCancel = { [weak self] in self?.onCancelAll?() }
        editorState.onConfirm = { [weak self] in self?.triggerConfirm() }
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
        onSaveExport = nil
        onPinExport = nil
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

    private func handlePointerMoved(to point: CGPoint) {
        lastPointerTopLeft = point

        if let toolbar = toolbarHostingView, !toolbar.isHidden, toolbar.frame.contains(point) {
            magnifierView?.isHidden = true
            NSCursor.arrow.set()
            return
        }

        if stateMachine.phase == .idle {
            let activeWindows = isCommandKeyPressed ? [] : snapshot.windows
            stateMachine.updateHover(at: point, windows: activeWindows)
            updateMagnifier(at: point, visible: isMagnifierEnabled)
            CursorFactory.precisionCrosshair.set()

            // 空闲态只有十字线、遮罩挖空与标签在变，全部是 GPU 图层，无需 CPU 重绘
            syncOverlayLayers()
            return
        }

        updateMagnifier(at: point, visible: false)
        updateCursorForCurrentPoint()
    }

    /// 滚轮 / 触控板双指滚动实时微调当前工具的粗细、字号或打码强度（对标 Shottr / Snipaste 手感）
    override func scrollWheel(with event: NSEvent) {
        guard stateMachine.selection != nil, activeTextEditor == nil else {
            super.scrollWheel(with: event)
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

        if let toolbar = toolbarHostingView, !toolbar.isHidden, toolbar.frame.contains(point) {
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

        window?.makeFirstResponder(self)

        switch stateMachine.phase {
        case .idle:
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

        // 2. 响应选区的 8 个缩放手柄（随时微调选区边界）
        if let selectionHandle = stateMachine.hitTestHandle(at: point) {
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

            if event.clickCount == 2 {
                triggerConfirm()
                return
            }

            selectAnnotation(nil)
            stateMachine.beginMovingSelection(at: point)
            NSCursor.closedHand.set()
            refreshToolbarVisibilityAndPosition()
            invalidateCanvas()
            return
        }

        // 5. 点击选区外部空白处：无标注且未激活绘制工具时可直接重拉新选区；否则仅取消当前选中防误毁选区
        if undoStack.current.items.isEmpty && editorState.activeTool == nil {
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
            updateDraft(&draft, kind: kind, start: start, current: pointInSelection, shiftPressed: shiftPressed)
            annotationInteraction = .drawing(kind: kind, startInSelection: start, draft: draft)
            invalidateCanvas()

        case .moving(_, let initial, let start):
            let dx = pointInSelection.x - start.x
            let dy = pointInSelection.y - start.y
            let moved = initial.translated(dx: dx, dy: dy)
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
        let point = convert(event.locationInWindow, from: nil)
        lastPointerTopLeft = point

        if stateMachine.dragMode != .none {
            let wasCreating: Bool
            if case .creating = stateMachine.dragMode {
                wasCreating = true
            } else {
                wasCreating = false
            }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            stateMachine.endDrag(
                at: point,
                windows: snapshot.windows,
                ignoreWindowSnap: flags.contains(.command)
            )
            if let sel = stateMachine.selection {
                var doc = undoStack.current
                doc.updateSelection(sel)
                undoStack.replaceCurrentWithoutRecording(doc)
            }
            updateMagnifier(at: point, visible: false)

            // 智能双轨工作流判断：
            // 1. 极速复制模式下，首次框选/单击吸附松手即立刻复制（按住 ⌥ 松手或强制标注模式可留下来原地标注）；
            // 2. 原地标注模式下，框选松手弹出工具条（按住 ⌘ 松手可跳过工具条直接复制）。
            if wasCreating, stateMachine.phase == .selected, stateMachine.selection != nil {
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

        case .drawing(let kind, _, let draft):
            annotationInteraction = .none
            if isDraftValid(draft, kind: kind) {
                var doc = undoStack.current
                doc.append(draft)
                undoStack.record(doc)
                syncUndoRedoState()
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
        handleEscapeAction()
    }

    // MARK: - 标注绘制与内联文字

    private func beginDrawingAnnotation(tool: AnnotationKind, at pointInSelection: CGPoint) {
        selectAnnotation(nil)
        let style = editorState.style

        switch tool {
        case .text:
            beginNewTextEditor(at: pointInSelection)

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

        case .arrow:
            let draft = Annotation(
                kind: .arrow,
                frame: CGRect(origin: pointInSelection, size: .zero),
                points: [pointInSelection, pointInSelection],
                style: style
            )
            annotationInteraction = .drawing(kind: .arrow, startInSelection: pointInSelection, draft: draft)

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
        case .rect, .ellipse, .mosaic, .spotlight:
            let lockSquare = shiftPressed && (kind == .rect || kind == .ellipse)
            draft.frame = GeometryHelpers.makeRect(from: start, to: current, lockSquare: lockSquare)

        case .arrow:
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

        case .text, .counter:
            break
        }
    }

    private func isDraftValid(_ draft: Annotation, kind: AnnotationKind) -> Bool {
        switch kind {
        case .rect, .ellipse, .mosaic, .spotlight:
            return draft.frame.width >= 4 && draft.frame.height >= 4
        case .arrow:
            guard draft.points.count >= 2 else { return false }
            return GeometryHelpers.distance(draft.points[0], draft.points[1]) >= 8
        case .pen, .highlight:
            return draft.points.count >= 2
        case .text, .counter:
            return true
        }
    }

    private func beginNewTextEditor(at pointInSelection: CGPoint) {
        guard let selection = stateMachine.selection else { return }
        editingExistingTextID = nil

        let displayPoint = CoordinateSpace.selectionToDisplayTopLeft(pointInSelection, selectionTopLeft: selection)
        let clampedX = min(displayPoint.x, max(selection.minX + 4, selection.maxX - 118))
        let clampedY = min(displayPoint.y, max(selection.minY + 4, selection.maxY - 36))
        let initialFrame = CGRect(x: clampedX, y: clampedY, width: 110, height: 34)

        mountTextEditor(frame: initialFrame, style: editorState.style, initialText: "")
    }

    private func beginEditingExistingText(_ annotation: Annotation) {
        guard let selection = stateMachine.selection else { return }
        editingExistingTextID = annotation.id
        editorState.syncSelectedAnnotation(annotation)

        let displayFrame = CoordinateSpace.selectionRectToDisplayTopLeft(
            annotation.frame.insetBy(dx: -6, dy: -5),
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

        let localFrame = CoordinateSpace.displayTopLeftRectToSelection(
            displayFrame.insetBy(dx: 6, dy: 5),
            selectionTopLeft: selection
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
                kind: .text,
                frame: localFrame,
                style: editorState.style,
                text: text
            )
            doc.append(item)
        }

        undoStack.record(doc)
        syncUndoRedoState()
        cleanupTextEditor()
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
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // 1. Esc 分级退出
        if event.keyCode == 53 {
            handleEscapeAction()
            return
        }

        // 2. 空格按住：框选过程中实时平移选区锚点
        if event.keyCode == 49 {
            isSpaceKeyPressed = true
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

        // 6. 方向键：选中标注时微调标注位置；否则微调选区（Option+方向键微调选区宽高）
        if let direction = arrowDirection(for: event.keyCode), stateMachine.selection != nil {
            let step: CGFloat = modifiers.contains(.shift) ? 10.0 : 1.0
            if let selectedID = selectedAnnotationID {
                nudgeSelectedAnnotation(id: selectedID, direction: direction, step: step)
                return
            }
            if modifiers.contains(.option) {
                resizeSelectionByArrow(direction: direction, step: step)
            } else {
                stateMachine.nudgeSelection(direction: direction, step: step)
                if let sel = stateMachine.selection {
                    var doc = undoStack.current
                    doc.updateSelection(sel)
                    undoStack.replaceCurrentWithoutRecording(doc)
                }
            }
            refreshToolbarVisibilityAndPosition()
            invalidateCanvas()
            return
        }

        // 7. Command 组合键：⌘A 全屏选区 / ⌘D 复制标注 / ⌘Z 撤销 / ⇧⌘Z 重做 / ⌘C 复制 / ⌘S 保存 / ⌘. 退出
        if modifiers.contains(.command) {
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            switch chars {
            case "a":
                selectFullScreen()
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
                    triggerConfirm()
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
            return
        }
        super.keyUp(with: event)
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
        var doc = undoStack.current
        doc.updateSelection(clipped)
        undoStack.replaceCurrentWithoutRecording(doc)
    }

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
        invalidateCanvas()
    }

    // MARK: - 动作响应

    func handleEscapeAction() {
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
        commitActiveTextEditorIfNeeded()
        guard let selection = stateMachine.selection else { return }
        var finalDoc = undoStack.current
        finalDoc.selection = selection
        finalDoc.beautify = editorState.beautify
        stateMachine.beginExporting()
        onConfirmExport?(finalDoc)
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

    private func triggerPin() {
        commitActiveTextEditorIfNeeded()
        guard let selection = stateMachine.selection else { return }
        var finalDoc = undoStack.current
        finalDoc.selection = selection
        finalDoc.beautify = editorState.beautify
        stateMachine.beginExporting()
        onPinExport?(finalDoc)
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

        // 若开启了 macOS 外观美化，工具条以整个壁纸衬垫外框（钳制在屏幕内）作为停靠锚点，绝不遮挡壁纸或标题栏
        let rawAnchor = editorState.beautify.isEnabled
            ? editorState.beautify.previewFrameRect(for: selection)
            : selection
        let layoutAnchorSelection = GeometryHelpers.clipRect(rawAnchor, to: bounds)

        hosting.layoutSubtreeIfNeeded()
        let firstSize = hosting.fittingSize
        let probe = ToolbarLayout.position(
            selection: layoutAnchorSelection,
            screenBounds: bounds,
            toolbarSize: firstSize
        )
        if editorState.secondaryBarAbove != probe.secondaryBarAbove {
            editorState.secondaryBarAbove = probe.secondaryBarAbove
            hosting.layoutSubtreeIfNeeded()
        }
        let exactSize = hosting.fittingSize
        let layout = ToolbarLayout.position(
            selection: layoutAnchorSelection,
            screenBounds: bounds,
            toolbarSize: exactSize
        )

        let wasHidden = hosting.isHidden
        hosting.frame = layout.frame
        if wasHidden {
            hosting.isHidden = false
            hosting.alphaValue = 1
            // 工具条在选区下方时从选区方向（上方）滑入，在上方时从下方滑入
            let isBelowSelection = layout.frame.minY >= layoutAnchorSelection.maxY - 1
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
        if let handle = stateMachine.hitTestHandle(at: point) {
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
                NSCursor.openHand.set()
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
        let hasCanvasContent = hasDrawableCanvasContent()
        let region = hasCanvasContent ? annotationRegion() : .null
        let dirty = region.union(lastDirtyRegion)
        if !dirty.isNull && !dirty.isEmpty {
            setNeedsDisplay(dirty.intersection(bounds))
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
            return fullRegion
        }
        // 余量覆盖描边、箭头翼、荧光笔宽度（线宽 × 4.5 的一半）、文字底卡、投影与选中手柄
        let margin = 16 + item.style.lineWidth * 5
        let bounds = CoordinateSpace.selectionRectToDisplayTopLeft(
            item.effectiveBounds,
            selectionTopLeft: selection
        )
        return bounds.insetBy(dx: -margin, dy: -margin).integral.intersection(fullRegion)
    }

    /// 同步所有 GPU 图层：遮罩挖空、macOS 外观实时预览、悬停描边、十字线、选区边框与标签
    private func syncOverlayLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        syncChrome()
        CATransaction.commit()
        syncBackdrop()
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
            selection,
            showHandles: !isSelecting,
            isBeautifyActive: isBeautifyActive
        )

        if let selection {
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
        chromeLayer.updateParameterBadge(text: parameterOverlayText, selection: selection)
    }

    private func syncBackdrop() {
        guard let backdrop else { return }
        if let snap = pendingWindowSnapRect {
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
            // 空闲态不压暗（画面与桌面一致），悬停窗口只显示细描边，单击即可吸附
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
            AnnotationRenderer.render(
                items: undoStack.current.items,
                draft: draft,
                selectionSize: selection.size,
                in: ctx,
                environment: env,
                hiddenAnnotationID: editingExistingTextID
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
