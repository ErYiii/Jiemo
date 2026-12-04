import AppKit
import CoreGraphics
import SwiftUI
import UniformTypeIdentifiers

/// 悬浮快捷预览卡片内容载体
struct QuickPreviewPayload {
    let image: CGImage
    let pngData: Data
    let backingScale: CGFloat
    let pixelSize: CGSize
    let statusBadge: String
    let savedFileURL: URL?
    let fileNameTemplate: String
    let canAnnotate: Bool
    /// 可选后台预生成的高清缩略图（避免在主线程同步缩放 4K/5K 截图）
    let preRenderedThumbnail: CGImage?
    /// 长截图：卡片只展示顶部一段，状态栏仍显示完整尺寸
    let isLongImage: Bool

    init(
        image: CGImage,
        pngData: Data,
        backingScale: CGFloat,
        pixelSize: CGSize,
        statusBadge: String,
        savedFileURL: URL?,
        fileNameTemplate: String,
        canAnnotate: Bool,
        preRenderedThumbnail: CGImage? = nil,
        isLongImage: Bool = false
    ) {
        self.image = image
        self.pngData = pngData
        self.backingScale = backingScale
        self.pixelSize = pixelSize
        self.statusBadge = statusBadge
        self.savedFileURL = savedFileURL
        self.fileNameTemplate = fileNameTemplate
        self.canAnnotate = canAnnotate
        self.preRenderedThumbnail = preRenderedThumbnail
        self.isLongImage = isLongImage
    }

    /// 卡片里实际展示的像素尺寸（长截图裁成顶部一段）
    var displayPixelSize: CGSize {
        isLongImage ? QuickPreviewGeometry.longImageVisiblePixelSize(pixelSize) : pixelSize
    }

    /// 卡片里实际展示的图像（长截图为顶部裁切，零拷贝）
    var displayImage: CGImage {
        guard isLongImage else { return image }
        return QuickPreviewGeometry.topCrop(image, to: displayPixelSize)
    }
}

// MARK: - 卡片几何（纯函数，便于单元测试）

/// 预览卡片尺寸与停靠位置计算
///
/// 卡片本身就是截图缩略图（按原图比例），不再套一层带按钮的大容器：
/// 静止时只有图 + 一行状态说明，悬停才浮出操作。
enum QuickPreviewGeometry {

    /// 缩略图最大尺寸（pt）：足够辨认内容，又不会挡住太多桌面
    static let maxThumbnail = CGSize(width: 240, height: 150)
    /// 卡片最小尺寸：保证极窄 / 极扁截图时悬停操作仍能放下
    static let minCard = CGSize(width: 132, height: 80)
    /// 卡片距屏幕可见区域边缘的距离
    static let edgeMargin: CGFloat = 14
    /// 窗口四周为投影预留的透明边距
    static let shadowInset: CGFloat = 22
    static let cornerRadius: CGFloat = 10

    /// 等比缩放进框内
    static func aspectFit(_ size: CGSize, in box: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return box }
        let scale = min(box.width / size.width, box.height / size.height, 1_000)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    /// 长截图在卡片中最多展示的高宽比（纵向）：再长的部分不展示，卡片不会变成一根细条。
    /// 取略横的比例，卡片宽度足够放下「已保存 1280 × 10152」这样的状态文字
    static let longImageMaxAspect: CGFloat = 0.9
    /// 横向长截图在卡片中最多展示的宽高比：再宽的部分只展示左侧一段，避免卡片压成细横条
    static let longImageMaxWideAspect: CGFloat = 1.8

    /// 长截图在卡片中展示的像素尺寸：
    /// - 纵向超长图：宽度不变，高度最多为宽度的 `longImageMaxAspect` 倍（展示顶部）
    /// - 横向超宽图：高度不变，宽度最多为高度的 `longImageMaxWideAspect` 倍（展示左侧）
    static func longImageVisiblePixelSize(_ pixelSize: CGSize) -> CGSize {
        guard pixelSize.width > 0, pixelSize.height > 0 else { return pixelSize }
        let maxHeight = (pixelSize.width * longImageMaxAspect).rounded()
        if pixelSize.height > maxHeight {
            return CGSize(width: pixelSize.width, height: maxHeight)
        }
        let maxWidth = (pixelSize.height * longImageMaxWideAspect).rounded()
        if pixelSize.width > maxWidth {
            return CGSize(width: maxWidth, height: pixelSize.height)
        }
        return pixelSize
    }

    /// 裁出图像起始段（纵向取顶部、横向取左侧；CGImage 裁切原点在左上，共享原始像素，不复制）
    static func topCrop(_ image: CGImage, to size: CGSize) -> CGImage {
        let rect = CGRect(x: 0, y: 0, width: min(CGFloat(image.width), size.width), height: min(CGFloat(image.height), size.height))
        return image.cropping(to: rect) ?? image
    }

    /// 卡片尺寸：按截图比例缩放，并不小于最小尺寸
    static func cardSize(for pixelSize: CGSize) -> CGSize {
        let fit = aspectFit(pixelSize, in: maxThumbnail)
        return CGSize(
            width: max(minCard.width, fit.width.rounded()),
            height: max(minCard.height, fit.height.rounded())
        )
    }

    /// 卡片内图片实际显示区域（等比居中）；`card` 为任意坐标系下的卡片矩形
    static func imageRect(in card: CGRect, pixelSize: CGSize) -> CGRect {
        let fit = aspectFit(pixelSize, in: card.size)
        return CGRect(
            x: card.midX - fit.width / 2,
            y: card.midY - fit.height / 2,
            width: fit.width,
            height: fit.height
        )
    }

    /// 卡片在屏幕可见区域（AppKit 左下原点，已扣除菜单栏与程序坞）内的停靠矩形
    static func cardRect(size: CGSize, corner: QuickPreviewCorner, visibleFrame: CGRect) -> CGRect {
        let x = corner.isRight
            ? visibleFrame.maxX - edgeMargin - size.width
            : visibleFrame.minX + edgeMargin
        let y = corner.isBottom
            ? visibleFrame.minY + edgeMargin
            : visibleFrame.maxY - edgeMargin - size.height
        return CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }
}

// MARK: - 呈现器

/// 截图完成后的预览卡片
///
/// 体验设计：
/// - **飞入**：截图从它在屏幕上的原位置缩小飞向角落，直接告诉用户“截到了什么、去哪了”；
///   开启「减少动态效果」时改为轻柔滑入。
/// - **安静**：静止时只有缩略图与一行状态；底部细进度条提示剩余停留时间，悬停即暂停。
/// - **悬停浮出操作**：标注 / 贴图 / 保存三个圆形按钮 + 左上角关闭；单击缩略图直接标注；
///   拖动缩略图可把 PNG 拖进任何 App；触控板横扫即可收起。
@MainActor
final class QuickPreviewPresenter {

    static let shared = QuickPreviewPresenter()

    private static let autoDismissDelay: TimeInterval = 4.5
    private static let resumeDelay: TimeInterval = 2.0

    private var activePanel: NSPanel?
    private var exitingPanels: [NSPanel] = []
    private var activeState: QuickPreviewState?
    private var activeCorner: QuickPreviewCorner = .bottomRight
    private var flight: CaptureFlightAnimator?
    private var autoDismissWorkItem: DispatchWorkItem?
    private var isHovered: Bool = false
    private var isDragging: Bool = false

    /// 展示预览卡片
    ///
    /// - Parameters:
    ///   - sourceRectGlobal: 截图在屏幕上的原位置（AppKit 全局坐标），用于飞入动画；nil 时直接滑入
    ///   - corner: 停靠角落
    func show(
        payload: QuickPreviewPayload,
        sourceRectGlobal: CGRect?,
        corner: QuickPreviewCorner,
        onAnnotate: @escaping () -> Void,
        onPin: @escaping () -> Void,
        onSave: @escaping (@escaping @MainActor (URL?) -> Void) -> Void,
        onRevealInFinder: @escaping (URL) -> Void
    ) {
        dismissImmediately()
        activeCorner = corner

        let screen = Self.targetScreen(for: sourceRectGlobal)
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let displayPixelSize = payload.displayPixelSize
        let displayImage = payload.displayImage
        let cardSize = QuickPreviewGeometry.cardSize(for: displayPixelSize)
        let cardRect = QuickPreviewGeometry.cardRect(size: cardSize, corner: corner, visibleFrame: visible)
        let inset = QuickPreviewGeometry.shadowInset
        let panelFrame = cardRect.insetBy(dx: -inset, dy: -inset)

        let thumbScale = screen?.backingScaleFactor ?? 2
        let thumbnail = payload.preRenderedThumbnail
            ?? Self.makeThumbnail(
                displayImage,
                maxPixelSize: CGSize(width: cardSize.width * thumbScale, height: cardSize.height * thumbScale)
            )
            ?? displayImage

        let state = QuickPreviewState(
            payload: payload,
            thumbnail: thumbnail,
            cardSize: cardSize,
            onHoverChanged: { [weak self] hovering in
                self?.handleHoverChanged(hovering)
            },
            onDragStateChanged: { [weak self] dragging in
                self?.handleDragStateChanged(dragging)
            },
            onAnnotate: { [weak self] in
                self?.dismissImmediately()
                onAnnotate()
            },
            onPin: { [weak self] in
                self?.dismissImmediately()
                onPin()
            },
            onSave: onSave,
            onRevealInFinder: { [weak self] url in
                self?.dismissAnimated()
                onRevealInFinder(url)
            },
            onClose: { [weak self] in
                self?.dismissAnimated()
            }
        )

        let hosting = NSHostingView(rootView: QuickPreviewCardView(state: state))
        hosting.frame = CGRect(origin: .zero, size: panelFrame.size)

        let panel = NSPanel(
            contentRect: panelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.contentView = hosting
        panel.alphaValue = 0
        // 先以透明状态上屏，让 SwiftUI 在动画期间完成首帧渲染，落位瞬间无闪烁
        panel.orderFrontRegardless()
        hosting.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()

        activePanel = panel
        activeState = state
        isHovered = false
        isDragging = false

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if let source = sourceRectGlobal, let screen, !reduceMotion,
           source.width >= 8, source.height >= 8 {
            let target = QuickPreviewGeometry.imageRect(in: cardRect, pixelSize: displayPixelSize)
            let animator = CaptureFlightAnimator()
            flight = animator
            animator.fly(
                image: displayImage,
                from: source,
                to: target,
                screen: screen,
                endCornerRadius: QuickPreviewGeometry.cornerRadius
            ) { [weak self, weak panel, weak animator] in
                guard let self, let panel, self.activePanel === panel else {
                    animator?.finish()
                    return
                }
                panel.alphaValue = 1
                // 卡片先就位，下一帧再撤掉飞行层，两者像素重合，交接无缝
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                    animator?.finish()
                    if self.flight === animator { self.flight = nil }
                }
                self.scheduleAutoDismiss(after: Self.autoDismissDelay)
            }
        } else {
            slideIn(panel, to: panelFrame.origin)
            scheduleAutoDismiss(after: Self.autoDismissDelay)
        }
    }

    /// 是否有预览卡片（或飞入 / 退场动画）正在屏幕上
    var isVisible: Bool { activePanel != nil || flight != nil || !exitingPanels.isEmpty }

    func dismissImmediately() {
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil
        flight?.finish()
        flight = nil
        activePanel?.orderOut(nil)
        activePanel?.contentView = nil
        activePanel = nil
        for panel in exitingPanels {
            panel.orderOut(nil)
            panel.contentView = nil
        }
        exitingPanels.removeAll()
        activeState = nil
        isHovered = false
        isDragging = false
    }

    // MARK: 动画

    /// 无飞入时：从屏幕边缘方向轻柔滑入（ease-out-quint，前快后稳）
    private func slideIn(_ panel: NSPanel, to origin: CGPoint) {
        let dx: CGFloat = activeCorner.isRight ? 28 : -28
        panel.setFrameOrigin(CGPoint(x: origin.x + dx, y: origin.y))
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.32
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
            panel.animator().alphaValue = 1
            panel.animator().setFrameOrigin(origin)
        }
    }

    /// 收起：朝所在屏幕边缘滑出并淡出
    private func dismissAnimated() {
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil
        guard let panel = activePanel else { return }
        activePanel = nil
        activeState = nil
        exitingPanels.append(panel)
        let dx: CGFloat = activeCorner.isRight ? 36 : -36
        let exitOrigin = CGPoint(x: panel.frame.origin.x + dx, y: panel.frame.origin.y)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.5, 0, 0.75, 0)
            panel.animator().alphaValue = 0
            panel.animator().setFrameOrigin(exitOrigin)
        } completionHandler: { [weak self, weak panel] in
            Task { @MainActor in
                panel?.orderOut(nil)
                panel?.contentView = nil
                if let panel {
                    self?.exitingPanels.removeAll { $0 === panel }
                }
            }
        }
    }

    // MARK: 自动收起

    private func handleHoverChanged(_ hovering: Bool) {
        isHovered = hovering
        if hovering {
            autoDismissWorkItem?.cancel()
            autoDismissWorkItem = nil
            activeState?.resetCountdown()
        } else if !isDragging {
            scheduleAutoDismiss(after: Self.resumeDelay)
        }
    }

    private func handleDragStateChanged(_ dragging: Bool) {
        isDragging = dragging
        if dragging {
            autoDismissWorkItem?.cancel()
            autoDismissWorkItem = nil
            activeState?.resetCountdown()
        } else if !isHovered {
            scheduleAutoDismiss(after: Self.resumeDelay)
        }
    }

    private func scheduleAutoDismiss(after seconds: TimeInterval) {
        autoDismissWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.dismissAnimated()
        }
        autoDismissWorkItem = work
        activeState?.runCountdown(duration: seconds)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    // MARK: 工具

    private static func targetScreen(for source: CGRect?) -> NSScreen? {
        if let source {
            let center = CGPoint(x: source.midX, y: source.midY)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return screen
            }
        }
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// 生成卡片尺寸的高质量缩略图（纯函数，可在后台线程调用；HDR/XDR 色空间自动安全降级）
    nonisolated static func makeThumbnail(_ image: CGImage, maxPixelSize: CGSize) -> CGImage? {
        let src = CGSize(width: image.width, height: image.height)
        let fit = QuickPreviewGeometry.aspectFit(src, in: maxPixelSize)
        let w = Int(fit.width.rounded())
        let h = Int(fit.height.rounded())
        guard w > 0, h > 0, w < image.width || h < image.height else { return image }
        guard let ctx = ExportService.makeBitmapContext(
            width: w,
            height: h,
            preferredColorSpace: image.colorSpace
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}

// MARK: - 飞入动画

/// 截图“飞入”角落的过场动画
///
/// 用一个透明、不接收鼠标的全屏面板承载单个图片图层，由 Core Animation 弹簧动画驱动
/// 位置与尺寸，整个过程纯 GPU 合成；结束后由呈现器撤掉。
@MainActor
final class CaptureFlightAnimator {

    private var panel: NSPanel?

    func fly(
        image: CGImage,
        from source: CGRect,
        to target: CGRect,
        screen: NSScreen,
        endCornerRadius: CGFloat,
        completion: @escaping @MainActor () -> Void
    ) {
        let frame = screen.frame
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none

        let host = NSView(frame: CGRect(origin: .zero, size: frame.size))
        let root = CALayer()
        host.layer = root
        host.wantsLayer = true
        panel.contentView = host

        let scale = screen.backingScaleFactor
        let from = source.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let to = target.offsetBy(dx: -frame.minX, dy: -frame.minY)

        // 投影层：纯色圆角矩形 + 投影，藏在图片下面，只贡献阴影
        let shadowLayer = CALayer()
        shadowLayer.backgroundColor = NSColor.black.cgColor
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.32
        shadowLayer.shadowRadius = 16
        shadowLayer.shadowOffset = CGSize(width: 0, height: -6)
        shadowLayer.contentsScale = scale

        let imageLayer = CALayer()
        imageLayer.contents = image
        imageLayer.contentsGravity = .resize
        imageLayer.minificationFilter = .trilinear
        imageLayer.masksToBounds = true
        imageLayer.contentsScale = scale
        imageLayer.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        imageLayer.borderWidth = 0.5

        for layer in [shadowLayer, imageLayer] {
            layer.bounds = CGRect(origin: .zero, size: to.size)
            layer.position = CGPoint(x: to.midX, y: to.midY)
            layer.cornerRadius = endCornerRadius
            root.addSublayer(layer)
        }

        panel.orderFrontRegardless()
        self.panel = panel

        // 临界阻尼附近的弹簧：起步干脆、落位柔和、几乎不回弹
        let spring = { (keyPath: String, fromValue: Any, toValue: Any) -> CASpringAnimation in
            let anim = CASpringAnimation(keyPath: keyPath)
            anim.mass = 1
            anim.stiffness = 300
            anim.damping = 32
            anim.fromValue = fromValue
            anim.toValue = toValue
            anim.duration = anim.settlingDuration
            return anim
        }
        let position = spring(
            "position",
            NSValue(point: CGPoint(x: from.midX, y: from.midY)),
            NSValue(point: CGPoint(x: to.midX, y: to.midY))
        )
        let bounds = spring(
            "bounds",
            NSValue(rect: CGRect(origin: .zero, size: from.size)),
            NSValue(rect: CGRect(origin: .zero, size: to.size))
        )
        let corner = CABasicAnimation(keyPath: "cornerRadius")
        corner.fromValue = 0
        corner.toValue = endCornerRadius
        corner.duration = 0.25
        let shadowFade = CABasicAnimation(keyPath: "shadowOpacity")
        shadowFade.fromValue = 0
        shadowFade.toValue = 0.32
        shadowFade.duration = 0.2

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            MainActor.assumeIsolated {
                completion()
            }
        }
        for layer in [shadowLayer, imageLayer] {
            layer.add(position, forKey: "flyPosition")
            layer.add(bounds, forKey: "flyBounds")
            layer.add(corner, forKey: "flyCorner")
        }
        shadowLayer.add(shadowFade, forKey: "flyShadow")
        CATransaction.commit()
    }

    func finish() {
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }
}

// MARK: - 卡片状态模型

@Observable
@MainActor
private final class QuickPreviewState {
    let payload: QuickPreviewPayload
    let thumbnail: CGImage
    let cardSize: CGSize
    var savedURL: URL?
    var statusText: String
    /// 剩余停留时间进度（1 → 0），驱动底部细进度条
    var countdownProgress: CGFloat = 1
    private var countdownToken = 0

    let onHoverChanged: (Bool) -> Void
    let onDragStateChanged: (Bool) -> Void
    let onAnnotate: () -> Void
    let onPin: () -> Void
    let onSaveAction: (@escaping @MainActor (URL?) -> Void) -> Void
    let onRevealInFinder: (URL) -> Void
    let onClose: () -> Void
    private var isSaving = false

    init(
        payload: QuickPreviewPayload,
        thumbnail: CGImage,
        cardSize: CGSize,
        onHoverChanged: @escaping (Bool) -> Void,
        onDragStateChanged: @escaping (Bool) -> Void,
        onAnnotate: @escaping () -> Void,
        onPin: @escaping () -> Void,
        onSave: @escaping (@escaping @MainActor (URL?) -> Void) -> Void,
        onRevealInFinder: @escaping (URL) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.payload = payload
        self.thumbnail = thumbnail
        self.cardSize = cardSize
        self.savedURL = payload.savedFileURL
        self.statusText = payload.statusBadge
        self.onHoverChanged = onHoverChanged
        self.onDragStateChanged = onDragStateChanged
        self.onAnnotate = onAnnotate
        self.onPin = onPin
        self.onSaveAction = onSave
        self.onRevealInFinder = onRevealInFinder
        self.onClose = onClose
    }

    var dimensionText: String {
        "\(Int(payload.pixelSize.width)) × \(Int(payload.pixelSize.height))"
    }

    func handleSaveOrReveal() {
        if let existing = savedURL {
            onRevealInFinder(existing)
            return
        }
        guard !isSaving else { return }
        isSaving = true
        onSaveAction { [weak self] newURL in
            guard let self else { return }
            self.isSaving = false
            if let newURL {
                self.savedURL = newURL
                self.statusText = "已保存"
            }
        }
    }

    /// 进度条从满格线性走空
    func runCountdown(duration: TimeInterval) {
        countdownToken += 1
        let token = countdownToken
        var reset = Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) { countdownProgress = 1 }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.countdownToken == token else { return }
            withAnimation(.linear(duration: duration)) {
                self.countdownProgress = 0
            }
        }
    }

    /// 悬停 / 拖动时暂停：进度回满
    func resetCountdown() {
        countdownToken += 1
        var reset = Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) { countdownProgress = 1 }
    }
}

// MARK: - 卡片视图

private struct QuickPreviewCardView: View {

    @Bindable var state: QuickPreviewState
    @State private var isHovered = false

    private let radius = QuickPreviewGeometry.cornerRadius

    var body: some View {
        ZStack {
            // 极窄 / 极扁截图的留边底色
            Color(white: 0.13)

            DraggablePreviewThumbnail(
                image: state.thumbnail,
                pngData: state.payload.pngData,
                savedFileURL: state.savedURL,
                fileNameTemplate: state.payload.fileNameTemplate,
                pixelSize: state.payload.pixelSize,
                onClick: {
                    if state.payload.canAnnotate { state.onAnnotate() }
                },
                onSwipeDismiss: state.onClose,
                onDragStateChanged: state.onDragStateChanged
            )

            statusCaption
                .opacity(isHovered ? 0 : 1)
                .allowsHitTesting(false)

            if isHovered {
                hoverActions
                    .transition(.opacity)
            }

            countdownBar
                .opacity(isHovered ? 0 : 1)
                .allowsHitTesting(false)
        }
        .frame(width: state.cardSize.width, height: state.cardSize.height)
        .clipShape(.rect(cornerRadius: radius, style: .continuous))
        .overlay {
            // 内侧高光发丝线 + 外侧暗色发丝线：深色、浅色桌面上卡片边缘都清晰
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(.white.opacity(0.22), lineWidth: 0.5)
        }
        .background {
            RoundedRectangle(cornerRadius: radius + 0.5, style: .continuous)
                .stroke(.black.opacity(0.28), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.30), radius: 14, x: 0, y: 6)
        .shadow(color: .black.opacity(0.14), radius: 1.5, x: 0, y: 0.5)
        // 悬停热区严格限定在卡片本体内（位于透明阴影 padding 之前），避免鼠标离卡片 20pt 就提前触发遮罩
        .onHover { hovering in
            isHovered = hovering
            state.onHoverChanged(hovering)
        }
        .padding(QuickPreviewGeometry.shadowInset)
        .environment(\.colorScheme, .dark)
        .animation(.easeOut(duration: 0.14), value: isHovered)
    }

    /// 静止态：底部渐变压暗 + 一行状态（✓ 已复制 · 2880 × 1800）
    private var statusCaption: some View {
        VStack {
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white, Color.green)
                Text(state.statusText)
                    .font(.system(size: 11, weight: .semibold))
                Text(state.dimensionText)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.72))
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.45), radius: 1.5, y: 0.5)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
            .background(alignment: .bottom) {
                // 浅色截图（文档、网页）上白字也要清楚：底部加深到 80%，渐变区拉高让过渡更柔和
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0), location: 0),
                        .init(color: .black.opacity(0.5), location: 0.5),
                        .init(color: .black.opacity(0.8), location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 52)
                .padding(.bottom, -8)
            }
        }
    }

    /// 悬停态：底部紧凑操作栏 + 左上角关闭，上半区完整留给「点击标注 / 拖拽发图」不遮挡拖拽手势
    private var hoverActions: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.18), location: 0),
                    .init(color: .black.opacity(0.22), location: 0.45),
                    .init(color: .black.opacity(0.68), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            VStack {
                HStack {
                    Button(action: state.onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 18, height: 18)
                            .background(.black.opacity(0.55), in: Circle())
                            .overlay { Circle().strokeBorder(.white.opacity(0.25), lineWidth: 0.5) }
                            .contentShape(Circle())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .help("关闭（触控板横扫也可收起）")
                    Spacer()
                }
                Spacer()
                HStack(spacing: 8) {
                    if state.payload.canAnnotate {
                        PreviewActionBubble(title: "标注", symbol: "pencil.tip", action: state.onAnnotate)
                    }
                    PreviewActionBubble(title: "贴图", symbol: "pin.fill", action: state.onPin)
                    PreviewActionBubble(
                        title: state.savedURL != nil ? "定位" : "保存",
                        symbol: state.savedURL != nil ? "folder.fill" : "arrow.down.to.line",
                        action: state.handleSaveOrReveal
                    )
                }
            }
            .padding(6)
        }
    }

    /// 剩余停留时间：底部 2pt 细进度条
    private var countdownBar: some View {
        VStack {
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                Capsule()
                    .fill(.white.opacity(0.5))
                    .frame(width: max(0, state.cardSize.width * state.countdownProgress), height: 2)
                Spacer(minLength: 0)
            }
        }
    }
}

/// 悬停操作按钮：半透明圆形 + 图标 + 小字说明
private struct PreviewActionBubble: View {
    let title: String
    let symbol: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .background(.white.opacity(isHovered ? 0.34 : 0.20), in: Circle())
                    .overlay { Circle().strokeBorder(.white.opacity(0.28), lineWidth: 0.5) }
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(.white)
            .contentShape(.rect)
        }
        .buttonStyle(PressableButtonStyle())
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.1), value: isHovered)
    }
}

// MARK: - 原生可拖出 PNG 文件的缩略图视图

private struct DraggablePreviewThumbnail: NSViewRepresentable {
    let image: CGImage
    let pngData: Data
    let savedFileURL: URL?
    let fileNameTemplate: String
    let pixelSize: CGSize
    let onClick: () -> Void
    let onSwipeDismiss: () -> Void
    let onDragStateChanged: (Bool) -> Void

    func makeNSView(context: Context) -> DraggableImageNSView {
        let view = DraggableImageNSView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: DraggableImageNSView, context: Context) {
        update(nsView)
    }

    private func update(_ view: DraggableImageNSView) {
        view.configure(
            image: image,
            pngData: pngData,
            savedFileURL: savedFileURL,
            fileNameTemplate: fileNameTemplate,
            pixelSize: pixelSize,
            onClick: onClick,
            onSwipeDismiss: onSwipeDismiss,
            onDragStateChanged: onDragStateChanged
        )
    }
}

@MainActor
private final class DraggableImageNSView: NSView, NSDraggingSource {

    private var cgImage: CGImage?
    private var pngData: Data = Data()
    private var savedFileURL: URL?
    /// 后台预写好的拖拽临时文件：拖拽起步零主线程写盘卡顿
    private var preparedDragURL: URL?
    private var prepareTask: Task<Void, Never>?
    private var fileNameTemplate: String = ExportService.defaultFileNameTemplate
    private var pixelSize: CGSize = .zero
    private var onClick: (() -> Void)?
    private var onSwipeDismiss: (() -> Void)?
    private var onDragStateChanged: ((Bool) -> Void)?
    private var dragStartPoint: NSPoint?
    private var swipeAccumulator: CGFloat = 0
    private var didSwipeDismiss = false

    func configure(
        image: CGImage,
        pngData: Data,
        savedFileURL: URL?,
        fileNameTemplate: String,
        pixelSize: CGSize,
        onClick: @escaping () -> Void,
        onSwipeDismiss: @escaping () -> Void,
        onDragStateChanged: @escaping (Bool) -> Void
    ) {
        let imageChanged = cgImage !== image
        if imageChanged {
            cgImage = image
            needsDisplay = true
        }
        self.pngData = pngData
        self.savedFileURL = savedFileURL
        self.fileNameTemplate = fileNameTemplate
        self.pixelSize = pixelSize
        self.onClick = onClick
        self.onSwipeDismiss = onSwipeDismiss
        self.onDragStateChanged = onDragStateChanged

        if imageChanged {
            preparedDragURL = nil
            prepareTask?.cancel()
            // 已有保存文件时拖拽直接复用；否则后台预写临时 PNG 并顺带清理陈旧临时文件
            if savedFileURL == nil, !pngData.isEmpty {
                let data = pngData
                let template = fileNameTemplate
                let size = pixelSize
                prepareTask = Task { [weak self] in
                    let url = await Task.detached(priority: .utility) {
                        Self.writeTempDragFile(pngData: data, template: template, pixelSize: size)
                    }.value
                    guard let self, !Task.isCancelled else { return }
                    self.preparedDragURL = url
                }
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let image = cgImage else { return }
        let drawRect = QuickPreviewGeometry.imageRect(
            in: bounds,
            pixelSize: CGSize(width: image.width, height: image.height)
        )
        ctx.interpolationQuality = .high
        ctx.draw(image, in: drawRect)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        dragStartPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartPoint, let cgImage else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - start.x, current.y - start.y) >= 4 else { return }
        dragStartPoint = nil

        // 优先使用已保存文件或后台预写好的临时文件；若极速起拖时尚未写完再兜底写入，写盘失败不发起无效拖拽
        let dragURL: URL?
        if let saved = savedFileURL, FileManager.default.fileExists(atPath: saved.path) {
            dragURL = saved
        } else if let prepared = preparedDragURL, FileManager.default.fileExists(atPath: prepared.path) {
            dragURL = prepared
        } else {
            let fallback = Self.writeTempDragFile(
                pngData: pngData,
                template: fileNameTemplate,
                pixelSize: pixelSize,
                cleanupOldFiles: false
            )
            preparedDragURL = fallback
            dragURL = fallback
        }
        guard let dragURL else { return }

        let draggingItem = NSDraggingItem(pasteboardWriter: dragURL as NSURL)
        let previewNSImage = NSImage(cgImage: cgImage, size: bounds.size)
        draggingItem.setDraggingFrame(bounds, contents: previewNSImage)

        onDragStateChanged?(true)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    /// 在后台准备拖拽临时 PNG（可选顺带清理超过 10 分钟的陈旧临时文件），写盘失败返回 nil
    private nonisolated static func writeTempDragFile(
        pngData: Data,
        template: String,
        pixelSize: CGSize,
        cleanupOldFiles: Bool = true
    ) -> URL? {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("jiemo-drag", isDirectory: true)
        do {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            if cleanupOldFiles {
                let expireBefore = Date().addingTimeInterval(-600)
                if let files = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for file in files {
                        let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        if modified < expireBefore {
                            try? fm.removeItem(at: file)
                        }
                    }
                }
            }
            let tempURL = ExportService.resolveUniqueFileURL(
                in: dir,
                template: template,
                pixelSize: pixelSize
            )
            try pngData.write(to: tempURL, options: .atomic)
            return tempURL
        } catch {
            AppLogger.export.error("准备拖拽临时 PNG 失败：\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// 单击（未发生拖动）即进入标注，与 macOS 系统截图缩略图的习惯一致
    override func mouseUp(with event: NSEvent) {
        defer { dragStartPoint = nil }
        guard dragStartPoint != nil, event.clickCount == 1 else { return }
        onClick?()
    }

    /// 触控板横向轻扫收起卡片
    override func scrollWheel(with event: NSEvent) {
        guard event.hasPreciseScrollingDeltas else {
            super.scrollWheel(with: event)
            return
        }
        if event.phase == .began {
            swipeAccumulator = 0
            didSwipeDismiss = false
        }
        guard abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) else { return }
        swipeAccumulator += event.scrollingDeltaX
        if !didSwipeDismiss, abs(swipeAccumulator) > 36 {
            didSwipeDismiss = true
            onSwipeDismiss?()
        }
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        onDragStateChanged?(false)
    }
}
