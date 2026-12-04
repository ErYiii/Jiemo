import AppKit
import ApplicationServices

/// 一次长截图会话：管理采集、边框、预览列、提示条与结束流程
///
/// 状态流转：
/// ```
/// 准备（覆盖层仍在）──首帧到达──▶ 拼接中 ──⏎ / 完成──▶ 生成成品 ──▶ 结束（成品交给协调器）
///        │                         │
///        └──失败 / 超时──▶ 结束      └──Esc / 取消──▶ 结束（丢弃）
/// ```
/// 任何状态下 Esc 都能退出，不会留下挡住桌面的窗口。
@MainActor
final class ScrollCaptureSession {

    enum EndReason {
        /// 完成：成品长图，以及预览列中图片的位置（AppKit 全局坐标，用于飞入预览卡片）
        case finished(image: CGImage, previewRectGlobal: CGRect?)
        case cancelled
        case failed(Error)
    }

    let context: ScrollCaptureContext
    /// 会话结束回调（只调用一次）
    var onEnd: ((EndReason) -> Void)?

    /// 首帧超时：ScreenCaptureKit 偶尔不回调，不能让边框一直挂在屏幕上
    private static let firstFrameTimeout: Duration = .seconds(3)
    /// 往下滚却持续这么久没有新内容，就提示「到底了」
    private static let bottomDetectionDelay: Duration = .milliseconds(550)
    /// 滚轮事件间隔超过这个时长，算作新的一次滚动手势
    private static let scrollGestureGap: Duration = .milliseconds(350)

    private let model = ScrollCaptureHUDModel()
    private var stream: ScrollFrameStream?
    private var chrome: ScrollRegionChromeWindow?
    private var preview: ScrollPreviewPanel?
    private var hud: ScrollCaptureHUDPanel?
    /// 线程安全的全局事件监听器托管槽：即使会话意外释放也能在 deinit 中干净卸载，杜绝监听器泄漏
    private let monitorSlot = EventMonitorSlot()
    private var autoScroller: AutoScroller?
    /// 预览与到头检测使用的方向：开始时按纵向，帧流识别出横向后切换
    private(set) var axis: ScrollAxis = .vertical
    /// 本轮自动滚动是否拼到过新内容：没有的话说明推不动页面，到时不能当作「到底」自动完成
    private var autoScrollMadeProgress = false
    private var timeoutTask: Task<Void, Never>?
    private var accessibilityPollTask: Task<Void, Never>?

    private var onLive: (() -> Void)?
    private var isLive = false
    private var isFinishing = false
    private var isCancelled = false
    private var isEnding: Bool { isFinishing || isCancelled }
    private var hasScrolled = false
    /// 最近一次检测到画面实际发生滚动（追加或已拼范围内移动）的时刻，用于防误报到底
    private var lastMotionAt: ContinuousClock.Instant = .now
    private var didSignalBottom = false
    /// 当前这次滚动手势的开始时刻与最近一个滚轮事件的时刻（到底检测用）
    private var scrollGestureStart: ContinuousClock.Instant = .now
    private var lastScrollEventAt: ContinuousClock.Instant?
    /// 拼接器当前是否处于「对不上」状态：此时停滞不代表到底，不能自动完成
    private var isTrackLost = false

    // 界面刷新合并：采集可达 120fps，预览与提示条每个主循环最多刷新一次，主线程不排队
    private var pendingTiles: [StitchTile] = []
    private var pendingPixelHeight = 0
    private var pendingAnimated = true
    private var isRefreshScheduled = false
    /// 提示条上的像素数字节流：数字滚动动画每秒最多重启约 10 次，读得清、也不白白重排
    private static let hudNumberInterval: Duration = .milliseconds(100)
    private var lastHUDNumberAt: ContinuousClock.Instant?
    private var hudNumberTask: Task<Void, Never>?

    var isActive: Bool { !isEnding }

    init(context: ScrollCaptureContext) {
        self.context = context
    }

    deinit {
        monitorSlot.removeAll()
    }

    /// 开始会话
    ///
    /// - Parameter onLive: 首帧到达、可以撤掉截图覆盖层时调用（覆盖层在此之前一直盖在上面，
    ///   采集排除了截墨自己的窗口，所以覆盖层不会被录进去）
    func start(onLive: @escaping () -> Void) {
        self.onLive = onLive

        let chrome = ScrollRegionChromeWindow(
            screenFrame: context.screenFrameAppKit,
            selection: context.selection,
            backingScale: context.backingScale
        )
        chrome.orderFrontRegardless()
        self.chrome = chrome

        model.onFinish = { [weak self] in self?.finish() }
        model.onCancel = { [weak self] in self?.cancel() }
        model.onToggleAutoScroll = { [weak self] in self?.toggleAutoScroll() }
        model.onRequestAccessibility = { AutoScroller.requestPermission() }

        let stream = ScrollFrameStream(
            context: context,
            onProgress: { [weak self] progress in
                // 用主队列而不是 Task：保证进度按采集顺序到达界面
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.apply(progress) }
                }
            },
            onFailure: { [weak self] error in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.fail(error) }
                }
            }
        )
        self.stream = stream

        Task { [weak self] in
            do {
                try await stream.start()
            } catch {
                self?.fail(error)
            }
        }

        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: Self.firstFrameTimeout)
            guard let self, !Task.isCancelled, !self.isLive, !self.isEnding else { return }
            self.fail(ScrollFrameStream.StreamError.firstFrameTimeout)
        }
    }

    /// 完成：停止采集、生成成品
    func finish() {
        guard isLive, !isEnding else { return }
        isFinishing = true
        stopAutoScroll()
        model.status = .finishing
        hudNumberTask?.cancel()
        hudNumberTask = nil
        if pendingPixelHeight > 0 { model.pixelHeight = pendingPixelHeight }
        removeScrollMonitor()
        chrome?.fadeOut()
        chrome = nil

        // 这里强引用 self：协调器在收到结束回调后就会放开会话，
        // 而预览列要一直留到预览卡片「飞」出来接手，不能随会话提前释放而突然消失
        Task {
            let image = await self.stream?.finish()
            self.stream = nil
            // 若在合成阶段发生显示器拔插/锁屏/手动取消，直接丢弃结果不再导出
            guard !self.isCancelled else { return }
            self.hud?.dismiss()
            self.hud = nil
            guard let image else {
                self.closeRemainingUI()
                self.end(.failed(CaptureError.captureFailed("没有拼接到任何画面")))
                return
            }
            AppLogger.capture.info("长截图完成：\(image.width, privacy: .public)×\(image.height, privacy: .public) px")
            let rect = self.preview?.imageRectGlobal
            self.end(.finished(image: image, previewRectGlobal: rect))
            // 协调器展示预览卡片时会主动收起预览列；兜底：超大长图编码或导出异常时最多再留 8 秒
            try? await Task.sleep(for: .seconds(8))
            self.closeRemainingUI()
        }
    }

    /// 取消：丢弃已拼接内容（即使已在合成成品阶段也能立即中止）
    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        let stream = self.stream
        self.stream = nil
        Task { await stream?.cancel() }
        tearDownAll(animated: true)
        end(.cancelled)
    }

    /// 收起预览列（成品已交接给预览卡片）
    func closeRemainingUI() {
        preview?.fadeOut(duration: 0.12)
        preview = nil
    }

    // MARK: - 进度

    private func apply(_ progress: ScrollCaptureProgress) {
        guard !isEnding else { return }
        if !isLive, progress.outcome == .first {
            goLive()
        }
        guard isLive else { return }

        hasScrolled = progress.hasScrolled
        let switchedToHorizontal = progress.axis == .horizontal && axis != .horizontal
        if switchedToHorizontal {
            switchToHorizontal()
        }
        switch progress.outcome {
        case .first, .appended:
            if switchedToHorizontal { pendingAnimated = false }
            scheduleVisualRefresh(progress)
        default:
            if switchedToHorizontal {
                pendingAnimated = false
                scheduleVisualRefresh(progress)
            }
        }

        let isAuto = autoScroller?.isActive ?? false
        isTrackLost = progress.outcome == .lostTrack
        // 滚丢后重新接上（往回滚，或在已拼范围内任意位置被重新对齐）：轻轻一下触觉反馈，告诉用户可以继续了
        if model.status == .tooFast, !isAuto {
            switch progress.outcome {
            case .appended, .moved:
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            default:
                break
            }
        }
        switch progress.outcome {
        case .first:
            model.status = .waitingForScroll
        case .appended(let rows):
            lastMotionAt = .now
            didSignalBottom = false
            autoScroller?.noteProgress(points: CGFloat(rows) / context.backingScale)
            if isAuto { autoScrollMadeProgress = true }
            if progress.isLimitReached {
                model.status = .limitReached
                // 自动滚动到上限：直接完成，与「到底自动完成」一致
                if isAuto { finishAutomatically() }
            } else if model.status != .pointerOutside,
                      model.status != .waitingForPointer {
                // 用户手动滚动已有新内容时，即使此前点过未授权按钮，也立刻恢复实时拼接进度显示
                model.status = .stitching
            }
        case .lostTrack:
            if isAuto {
                // 自动滚动自己会减速恢复，不提示「滚动太快」
                autoScroller?.noteLostTrack()
            } else if model.status != .tooFast {
                model.status = .tooFast
                // 手动滚丢的那一刻给一下触觉反馈：不用盯着提示条也知道该往回滚了
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            }
        case .limitReached:
            model.status = .limitReached
            if isAuto { finishAutomatically() }
        case .moved:
            lastMotionAt = .now
            autoScroller?.noteMotion()
            // 往回滚或在已拼范围内移动：解除「到底」「滚动太快」「无法自动滚动」等旧状态
            if model.status == .tooFast
                || model.status == .waitingForScroll
                || model.status == .reachedBottom
                || model.status == .autoScrollIneffective {
                didSignalBottom = false
                model.status = hasScrolled ? .stitching : .waitingForScroll
            }
        case .unchanged:
            if model.status == .tooFast || model.status == .waitingForScroll {
                model.status = hasScrolled ? .stitching : .waitingForScroll
            }
        }
        syncChromeVisualState()
    }

    // MARK: - 界面刷新

    /// 记下最新的拼接结果，本轮主循环结束前统一刷新一次预览列与提示条
    private func scheduleVisualRefresh(_ progress: ScrollCaptureProgress) {
        pendingTiles = progress.tiles
        pendingPixelHeight = progress.outputPixelHeight
        if progress.outcome == .first { pendingAnimated = false }
        guard !isRefreshScheduled else { return }
        isRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.flushVisualRefresh() }
        }
    }

    private func flushVisualRefresh() {
        isRefreshScheduled = false
        guard !isEnding else { return }
        preview?.update(
            tiles: pendingTiles,
            outputPixelHeight: pendingPixelHeight,
            animated: pendingAnimated
        )
        pendingAnimated = true
        updateHUDNumber()
    }

    /// 提示条上的像素数：距上次更新不足间隔时，延后到间隔结束再更新成最新值
    private func updateHUDNumber() {
        let now = ContinuousClock.now
        if let last = lastHUDNumberAt, last.duration(to: now) < Self.hudNumberInterval {
            guard hudNumberTask == nil else { return }
            let wait = Self.hudNumberInterval - last.duration(to: now)
            hudNumberTask = Task { [weak self] in
                try? await Task.sleep(for: wait)
                guard let self, !Task.isCancelled, !self.isEnding else { return }
                self.hudNumberTask = nil
                self.updateHUDNumber()
            }
            return
        }
        lastHUDNumberAt = now
        model.pixelHeight = pendingPixelHeight
    }

    /// 首帧到达：撤掉冻结覆盖层，露出真实桌面，浮出预览列与提示条
    private func goLive() {
        isLive = true
        timeoutTask?.cancel()
        timeoutTask = nil
        onLive?()
        onLive = nil
        chrome?.settleToLive()

        let screenSize = context.screenFrameAppKit.size
        let safeBounds = localSafeBounds()
        let hud = ScrollCaptureHUDPanel(model: model)
        hud.onReturn = { [weak self] in self?.finish() }
        hud.onEscape = { [weak self] in self?.cancel() }
        hud.onSpace = { [weak self] in self?.toggleAutoScroll() }
        let inset = ScrollCaptureHUDPanel.shadowInset
        let visualSize = CGSize(
            width: hud.frame.width - inset * 2,
            height: hud.frame.height - inset * 2
        )
        // 先平移到安全可见区坐标系（避开菜单栏、刘海和程序坞），计算完再移回显示器局部坐标
        let selectionInSafe = context.selection.offsetBy(dx: -safeBounds.minX, dy: -safeBounds.minY)
        let rawLayout = ToolbarLayout.position(
            selection: selectionInSafe,
            screenBounds: CGRect(origin: .zero, size: safeBounds.size),
            toolbarSize: visualSize
        )
        let hudVisualLocal = rawLayout.frame.offsetBy(dx: safeBounds.minX, dy: safeBounds.minY)
        let hudLocal = hudVisualLocal.insetBy(dx: -inset, dy: -inset)
        hud.setFrame(toGlobal(hudLocal), display: false)

        var column = ScrollCaptureLayout.previewColumn(
            selection: context.selection,
            screenSize: screenSize,
            safeBounds: safeBounds
        )
        // 无论预览列在选区内外，若与提示条相交则收紧底边，确保按钮永不被预览列遮挡
        if column.frame.intersects(hudVisualLocal) {
            let maxHeight = hudVisualLocal.minY - ScrollCaptureLayout.gap - column.frame.minY
            if maxHeight >= 120 {
                column.frame.size.height = maxHeight.rounded()
            }
        }
        let preview = ScrollPreviewPanel(
            columnFrame: toGlobal(column.frame),
            side: column.side,
            pixelWidth: context.pixelWidth,
            backingScale: context.backingScale
        )
        preview.fadeIn()
        self.preview = preview

        fadeInPanel(hud, offsetY: 6)
        hud.makeKey()
        self.hud = hud

        installScrollMonitor()
        installClickMonitor()
        installEscapeMonitor()
        syncChromeVisualState()
    }

    // MARK: - 横向

    /// 帧流识别出横向滚动：纵向预览列换成选区上方（或下方）的横向预览带
    private func switchToHorizontal() {
        axis = .horizontal
        model.isHorizontal = true
        // 自动滚动器按纵向创建的话换掉（下次按空格按横向重建）
        if autoScroller?.isActive == true { stopAutoScroll() }
        autoScroller = nil

        let screenSize = context.screenFrameAppKit.size
        let safeBounds = localSafeBounds()
        // 提示条在选区下方或上方时，预览带均需避让
        var reservedBelow: CGFloat = 0
        var reservedAbove: CGFloat = 0
        if let hud {
            let inset = ScrollCaptureHUDPanel.shadowInset
            let hudLocalTop = context.screenFrameAppKit.maxY - hud.frame.maxY + inset
            let hudLocalBottom = context.screenFrameAppKit.maxY - hud.frame.minY - inset
            if hudLocalTop >= context.selection.maxY - 1 {
                reservedBelow = hudLocalBottom - context.selection.maxY
            } else if hudLocalBottom <= context.selection.minY + 1 {
                reservedAbove = context.selection.minY - hudLocalTop
            }
        }
        let row = ScrollCaptureLayout.previewRow(
            selection: context.selection,
            screenSize: screenSize,
            reservedBelow: reservedBelow,
            reservedAbove: reservedAbove,
            safeBounds: safeBounds
        )
        let horizontal = ScrollPreviewPanel(
            columnFrame: toGlobal(row.frame),
            side: .right,
            pixelWidth: context.pixelHeight,
            backingScale: context.backingScale,
            axis: .horizontal,
            alignsToBottom: row.side == .above
        )
        preview?.fadeOut(duration: 0.12)
        preview = horizontal
        horizontal.fadeIn()
    }

    /// 目标显示器在顶左局部坐标系中的安全可见区域（扣除菜单栏、刘海与程序坞）
    private func localSafeBounds() -> CGRect {
        let full = context.screenFrameAppKit
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == context.displayID
        }
        guard let visible = screen?.visibleFrame else {
            return CGRect(origin: .zero, size: full.size)
        }
        let clipped = visible.intersection(full)
        guard !clipped.isNull, clipped.width >= 200, clipped.height >= 200 else {
            return CGRect(origin: .zero, size: full.size)
        }
        return CGRect(
            x: clipped.minX - full.minX,
            y: full.maxY - clipped.maxY,
            width: clipped.width,
            height: clipped.height
        )
    }

    // MARK: - 到底检测

    /// 监听全局滚轮（只读事件，不需要辅助功能权限）：往下滚却没有新内容，说明到底了
    private func installScrollMonitor() {
        let monitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let deltaY = event.scrollingDeltaY
            let deltaX = event.scrollingDeltaX
            let isMomentum = !event.momentumPhase.isEmpty
            MainActor.assumeIsolated {
                // 只认在选区里的滚动：在别的窗口里滚不代表页面到底了
                guard let self, self.context.selectionGlobalAppKit.contains(NSEvent.mouseLocation) else { return }
                // 截墨自己发出的自动滚动事件不算用户操作
                if AutoScroller.isOwnEvent(event) { return }
                // 用户自己动手滚：自动滚动让出控制权
                if self.autoScroller?.isActive == true {
                    self.stopAutoScroll()
                }
                // 触控板抬手后的惯性滚动不计入触底检测，避免页面懒加载时误报「似乎已经到底」
                guard !isMomentum else { return }
                self.handleScroll(delta: self.axis == .horizontal ? deltaX : deltaY)
            }
        }
        monitorSlot.setScroll(monitor)
    }

    // MARK: - 自动滚动

    private func toggleAutoScroll() {
        guard isLive, !isEnding else { return }
        if autoScroller?.isActive == true {
            stopAutoScroll()
            return
        }
        // 已到长度上限：没有可滚的余地，按空格不再启动
        guard model.status != .limitReached else { return }
        guard AutoScroller.isPermitted else {
            model.status = .needsAccessibility
            syncChromeVisualState()
            // 实时监听辅助功能权限变化：用户在系统设置勾选后立刻就绪并补装全局 Esc 监听
            accessibilityPollTask?.cancel()
            accessibilityPollTask = Task { [weak self] in
                for tick in 0..<25 {
                    try? await Task.sleep(for: .milliseconds(400))
                    guard let self, !Task.isCancelled, !self.isEnding else { return }
                    if AutoScroller.isPermitted {
                        if !self.monitorSlot.hasEscape {
                            self.installEscapeMonitor()
                        }
                        if self.model.status == .needsAccessibility {
                            self.model.status = self.hasScrolled ? .stitching : .waitingForScroll
                            self.syncChromeVisualState()
                        }
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                        return
                    }
                    // 5 秒后自动收起提示，避免一直挂在界面上（后台仍继续轻检 5 秒以补装 Esc 监听）
                    if tick == 12, self.model.status == .needsAccessibility {
                        self.model.status = self.hasScrolled ? .stitching : .waitingForScroll
                        self.syncChromeVisualState()
                    }
                }
            }
            return
        }
        let scroller = autoScroller ?? makeAutoScroller()
        autoScroller = scroller
        didSignalBottom = false
        autoScrollMadeProgress = false
        scroller.start()
    }

    private func makeAutoScroller() -> AutoScroller {
        let scroller = AutoScroller(selectionGlobal: context.selectionGlobalAppKit, axis: axis)
        scroller.isPointerBlocked = { [weak self] in
            guard let hud = self?.hud else { return false }
            let inset = ScrollCaptureHUDPanel.shadowInset
            let visualRect = hud.frame.insetBy(dx: inset, dy: inset)
            return visualRect.contains(NSEvent.mouseLocation)
        }
        scroller.isTrackLost = { [weak self] in
            self?.isTrackLost ?? false
        }
        scroller.onStateChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .waitingForPointer:
                self.model.isAutoScrolling = true
                self.model.status = .waitingForPointer
            case .running:
                self.model.isAutoScrolling = true
                self.model.status = self.hasScrolled ? .stitching : .waitingForScroll
            case .pointerOutside:
                self.model.isAutoScrolling = true
                self.model.status = .pointerOutside
            case .idle:
                self.model.isAutoScrolling = false
                if self.model.status == .pointerOutside
                    || self.model.status == .waitingForPointer
                    || self.model.status == .needsAccessibility {
                    self.model.status = self.hasScrolled ? .stitching : .waitingForScroll
                }
            }
            self.syncChromeVisualState()
        }
        scroller.onStalled = { [weak self] in
            guard let self else { return }
            // 停在「对不上」的状态：不是到底，而是自动滚动没能接上。停下来提示用户往回滚，
            // 不能把截断的长图当作完成交出去
            if self.isTrackLost {
                self.model.status = .tooFast
                self.syncChromeVisualState()
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                return
            }
            // 本轮拼到过新内容，或之前已经手动拼过一段：确实到底了，自动完成。
            // 一点都没拼到且只有一屏：页面不响应滚轮，不能把一屏截图当长图交出去
            if self.autoScrollMadeProgress || self.hasScrolled {
                self.finishAutomatically()
            } else {
                self.model.status = .autoScrollIneffective
                self.syncChromeVisualState()
            }
        }
        return scroller
    }

    /// 同步选区边框的周边视野状态反馈
    private func syncChromeVisualState() {
        let visual: ScrollRegionChromeWindow.VisualState
        switch model.status {
        case .tooFast, .pointerOutside, .needsAccessibility, .autoScrollIneffective:
            visual = .warning
        case .reachedBottom, .limitReached:
            visual = .complete
        default:
            visual = model.isAutoScrolling ? .autoScrolling : .normal
        }
        chrome?.setVisualState(visual)
    }

    private func stopAutoScroll() {
        autoScroller?.stop()
    }

    /// 自动滚动到底（或到上限）：给一下触觉反馈后自动完成
    private func finishAutomatically() {
        guard !isEnding else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        finish()
    }

    private func removeScrollMonitor() {
        monitorSlot.removeAll()
    }

    /// 提示条失去焦点时（焦点在别的 App），`Esc` 仍能取消长截图；正在自动滚动时 `空格` 也能暂停
    ///
    /// 全局按键监听需要辅助功能权限，没有权限时系统不投递，这里不额外申请。
    /// 焦点在提示条上时按键走提示条自己的 keyDown，全局监听收不到，不会重复触发。
    private func installEscapeMonitor() {
        guard AutoScroller.isPermitted else { return }
        let monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard !event.isARepeat else { return }
            let keyCode = event.keyCode
            guard keyCode == 53 || keyCode == 49 else { return }
            MainActor.assumeIsolated {
                guard let self, !self.isEnding else { return }
                if keyCode == 53 {
                    self.cancel()
                } else if keyCode == 49, self.autoScroller?.isActive == true {
                    self.stopAutoScroll()
                }
            }
        }
        monitorSlot.setEscape(monitor)
    }

    /// 在选区里左键点了页面（展开折叠内容、关掉弹窗）后，把键盘焦点还给提示条，⏎ / Esc 继续有效
    ///
    /// - 不监听右键，避免 80ms 后打断目标页面的右键菜单；
    /// - 仅在已授辅助功能权限时异步检查当前焦点控件，点的是输入框时绝不抢焦点；
    ///   且 AX 查询放到后台线程并同时给 system/element 设短超时，永不阻塞主线程。
    private func installClickMonitor() {
        let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.context.selectionGlobalAppKit.contains(NSEvent.mouseLocation) else { return }
                // 无辅助功能权限无法判断用户是否点进了输入框，避免粗暴抢焦点吞掉打字
                guard AutoScroller.isPermitted else { return }
                // 若点击落在了提示条自身区域，无需干预
                if let hud = self.hud, hud.frame.insetBy(dx: ScrollCaptureHUDPanel.shadowInset, dy: ScrollCaptureHUDPanel.shadowInset).contains(NSEvent.mouseLocation) {
                    return
                }
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(80))
                    guard let self, !self.isEnding else { return }
                    let acceptsText = await Task.detached(priority: .userInitiated) {
                        Self.focusedElementAcceptsText()
                    }.value
                    guard !self.isEnding, !acceptsText else { return }
                    self.hud?.makeKey()
                }
            }
        }
        monitorSlot.setClick(monitor)
    }

    /// 系统当前的键盘焦点是不是可输入文字的控件（在后台线程调用，双超时防目标 App 挂起）
    private nonisolated static func focusedElementAcceptsText() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.08)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, "AXFocusedUIElement" as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        let element = focused as! AXUIElement
        // 必须同时给 element 设置短超时，否则目标 App 挂起时默认等待 6 秒
        AXUIElementSetMessagingTimeout(element, 0.08)
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXRole" as CFString, &role) == .success,
              let role = role as? String else { return false }
        return ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role)
    }

    /// - Parameter delta: 拼接方向上的滚动量。纵向 scrollingDeltaY < 0 表示看到更下方，
    ///   横向 scrollingDeltaX < 0 表示看到更右边（都与「自然滚动」设置无关）
    private func handleScroll(delta: CGFloat) {
        let now = ContinuousClock.now
        if let last = lastScrollEventAt, last.duration(to: now) < Self.scrollGestureGap {
            // 同一次手势
        } else {
            scrollGestureStart = now
        }
        lastScrollEventAt = now
        guard delta < 0, hasScrolled, !didSignalBottom, !isEnding else { return }
        guard model.status == .stitching else { return }
        // 从「这次手势开始」和「画面最后一次移动」中较晚的那个算起，持续没有移动才判定到底：
        // 停下来看了一会儿再继续滚，第一下滚轮事件会先于画面移动到达，不能当作到底；
        // 在已拼范围内往回再往下滚时画面一直在动，也不会误报
        guard max(lastMotionAt, scrollGestureStart).duration(to: now) > Self.bottomDetectionDelay else { return }
        didSignalBottom = true
        model.status = .reachedBottom
        syncChromeVisualState()
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    // MARK: - 结束

    private func fail(_ error: Error) {
        guard !isEnding else { return }
        isCancelled = true
        AppLogger.capture.error("长截图失败：\(error.localizedDescription, privacy: .public)")
        let stream = self.stream
        self.stream = nil
        Task { await stream?.cancel() }
        tearDownAll(animated: false)
        end(.failed(error))
    }

    private func tearDownAll(animated: Bool) {
        stopAutoScroll()
        timeoutTask?.cancel()
        timeoutTask = nil
        accessibilityPollTask?.cancel()
        accessibilityPollTask = nil
        hudNumberTask?.cancel()
        hudNumberTask = nil
        removeScrollMonitor()
        onLive = nil
        let duration: TimeInterval = animated ? 0.16 : 0
        chrome?.fadeOut(duration: duration)
        preview?.fadeOut(duration: duration)
        hud?.dismiss(duration: duration)
        chrome = nil
        preview = nil
        hud = nil
    }

    private func end(_ reason: EndReason) {
        accessibilityPollTask?.cancel()
        accessibilityPollTask = nil
        model.onFinish = nil
        model.onCancel = nil
        model.onToggleAutoScroll = nil
        model.onRequestAccessibility = nil
        let handler = onEnd
        onEnd = nil
        handler?(reason)
    }

    /// 显示器局部顶左坐标 → AppKit 全局坐标
    private func toGlobal(_ rect: CGRect) -> CGRect {
        CGRect(
            x: context.screenFrameAppKit.minX + rect.minX,
            y: context.screenFrameAppKit.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }
}

private extension ScrollCaptureHUDPanel {
    func dismiss(duration: TimeInterval = 0.14) {
        onReturn = nil
        onEscape = nil
        onSpace = nil
        fadeOutPanel(self, duration: duration, completion: nil)
    }
}

/// 供 `ScrollCaptureSession` 在 `deinit` 中也能安全卸载全局 `NSEvent` 监听器的线程安全槽
private final class EventMonitorSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var scroll: Any?
    private var click: Any?
    private var escape: Any?

    var hasEscape: Bool {
        lock.lock()
        defer { lock.unlock() }
        return escape != nil
    }

    func setScroll(_ monitor: Any?) {
        replace(&scroll, with: monitor)
    }

    func setClick(_ monitor: Any?) {
        replace(&click, with: monitor)
    }

    func setEscape(_ monitor: Any?) {
        replace(&escape, with: monitor)
    }

    func removeAll() {
        lock.lock()
        let monitors = [scroll, click, escape].compactMap { $0 }
        scroll = nil
        click = nil
        escape = nil
        lock.unlock()
        for m in monitors {
            NSEvent.removeMonitor(m)
        }
    }

    private func replace(_ slot: inout Any?, with newValue: Any?) {
        lock.lock()
        let old = slot
        slot = newValue
        lock.unlock()
        if let old {
            NSEvent.removeMonitor(old)
        }
    }
}
