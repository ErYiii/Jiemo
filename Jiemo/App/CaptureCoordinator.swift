import AppKit
import CoreGraphics
import ImageIO
@preconcurrency import ScreenCaptureKit

/// 截图会话协调器：负责权限校验、并发抓屏、覆盖层呈现、导出、悬浮快捷卡片、贴图置顶与二次标注
@MainActor
final class CaptureCoordinator {

    private let preferences: PreferencesStore
    private let historyStore = CaptureHistoryStore.shared
    private let overlayController = OverlayController()
    private var isCapturing: Bool = false
    /// 进行中的长截图会话（同一时间最多一个）
    private var scrollSession: ScrollCaptureSession?
    /// 当前打开的长图标注窗口（同一时间只开一个）
    private var longImageEditor: LongImageEditor?
    /// 长截图选区的最小边长（pt）：太小的选区既滚不动也拼不出有意义的长图
    private static let minimumScrollSelectionSide: CGFloat = 48
    /// 最近一次截图的可重新标注会话（空闲后自动压缩为无损 PNG，不长期占用整屏位图内存）
    private var lastEditableSession: ReopenableCapture?
    /// 刚截完时保留位图的时长：这段时间内二次标注 / 贴图秒开，之后压缩
    private static let lastSessionBitmapLifetime: TimeInterval = 45
    private static let pinSessionBitmapLifetime: TimeInterval = 8

    var onRequestPermissionGuide: (() -> Void)?

    /// 是否存在可供二次标注或贴图的最近一次截图
    var hasLastEditableSession: Bool { lastEditableSession != nil }

    /// 是否正在长截图
    var isScrollCapturing: Bool { scrollSession != nil }

    init(preferences: PreferencesStore) {
        self.preferences = preferences
    }

    /// 菜单栏点击触发时等待系统菜单淡出的时间，避免把半透明下拉菜单截进画面
    private static let menuDismissDelayMilliseconds: Int = 180

    /// 开始区域截图（可选带预设选区，或强制直接进入原地标注模式）
    func startRegionCapture(
        preselectedRegion: LastCaptureRegion? = nil,
        forceAnnotateInPlace: Bool = false,
        launchesScrollCapture: Bool = false,
        waitForMenuDismiss: Bool = false,
        pinAfterSelection: Bool = false
    ) {
        // 长截图进行中：其它截图快捷键一律忽略，避免冻结画面盖住正在滚动的页面
        guard scrollSession == nil else { return }
        // 如果覆盖层正在显示，再次按快捷键则先安全关闭
        if overlayController.isActive {
            overlayController.dismissAll()
            return
        }
        guard !isCapturing else { return }

        guard PermissionService.hasScreenCapturePermission() else {
            AppLogger.capture.warning("未获得屏幕录制权限，弹出权限引导")
            onRequestPermissionGuide?()
            return
        }

        let hadTransientUI = Self.dismissTransientUI()
        isCapturing = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isCapturing = false }
            do {
                if waitForMenuDismiss {
                    try? await Task.sleep(for: .milliseconds(Self.menuDismissDelayMilliseconds))
                } else if hadTransientUI {
                    try? await Task.sleep(for: .milliseconds(34))
                }
                let snapshots = try await CaptureService.shared.captureAllDisplays()
                let effectivePreselected: LastCaptureRegion?
                if let preset = preselectedRegion {
                    if snapshots.contains(where: { $0.id == preset.displayID }) {
                        effectivePreselected = preset
                    } else {
                        effectivePreselected = nil
                        HUDToastPresenter.shared.show(
                            icon: "info.circle.fill",
                            title: "上次截图的显示器已断开",
                            subtitle: "请在当前屏幕重新框选",
                            duration: 2.0
                        )
                    }
                } else {
                    effectivePreselected = nil
                }
                self.overlayController.present(
                    snapshots: snapshots,
                    preferences: self.preferences,
                    preselectedRegion: effectivePreselected,
                    forceAnnotateInPlace: forceAnnotateInPlace && (effectivePreselected != nil || preselectedRegion == nil),
                    onConfirm: { snapshot, document in
                        if pinAfterSelection {
                            self.handlePin(snapshot: snapshot, document: document)
                        } else {
                            self.handleExport(
                                snapshot: snapshot,
                                document: document,
                                overrideAction: nil
                            )
                        }
                    },
                    onCopy: { snapshot, document in
                        if pinAfterSelection {
                            self.handlePin(snapshot: snapshot, document: document)
                        } else {
                            self.handleExport(
                                snapshot: snapshot,
                                document: document,
                                overrideAction: .copyOnly
                            )
                        }
                    },
                    onSave: { snapshot, document in
                        self.handleExport(
                            snapshot: snapshot,
                            document: document,
                            overrideAction: .saveOnly
                        )
                    },
                    onSaveAs: { snapshot, document in
                        self.handleSaveAs(snapshot: snapshot, document: document)
                    },
                    onPin: { snapshot, document in
                        self.handlePin(snapshot: snapshot, document: document)
                    },
                    launchesScrollCapture: launchesScrollCapture,
                    onLongCapture: { snapshot, document in
                        self.beginScrollCapture(snapshot: snapshot, document: document)
                    },
                    onCancel: {
                        // 长截图启动阶段（覆盖层还在）按 Esc：一并取消
                        self.scrollSession?.cancel()
                        AppLogger.overlay.debug("用户取消了本次截图")
                    }
                )
            } catch CaptureError.permissionDenied {
                PermissionService.recordCaptureDenied()
                self.onRequestPermissionGuide?()
            } catch {
                AppLogger.capture.error("触发区域截图失败：\(error.localizedDescription, privacy: .public)")
                HUDToastPresenter.shared.show(
                    icon: "exclamationmark.triangle.fill",
                    title: "截屏失败",
                    subtitle: error.localizedDescription
                )
            }
        }
    }

    // MARK: - 截图历史操作（FR-013）

    /// 从历史记录构造可重开会话：把成品图当作整屏快照，选区覆盖全图
    private func sessionForHistoryEntry(_ entry: HistoryEntry) -> ReopenableCapture? {
        guard let data = historyStore.imageData(for: entry),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let size = CGSize(width: image.width, height: image.height)
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                .map { CGDirectDisplayID($0.uint32Value) == entry.displayID } ?? false
        } ?? NSScreen.main
        let frame = screen?.frame ?? CGRect(origin: .zero, size: size)
        let snapshot = CaptureSnapshot(
            id: entry.displayID,
            screenFrameAppKit: frame,
            displayBoundsTopLeft: CGRect(origin: .zero, size: size),
            backingScaleFactor: 2.0,
            image: image,
            windows: []
        )
        let document = AnnotationDocument(
            selection: CGRect(origin: .zero, size: size),
            items: [],
            beautify: BeautifyConfig()
        )
        return ReopenableCapture(snapshot: snapshot, document: document, compressAfter: Self.pinSessionBitmapLifetime)
    }

    /// 标注历史截图
    func annotateHistoryEntry(_ entry: HistoryEntry) {
        guard let session = sessionForHistoryEntry(entry) else {
            showSessionUnavailableToast()
            return
        }
        reopenForAnnotation(session: session)
    }

    /// 贴图历史截图
    func pinHistoryEntry(_ entry: HistoryEntry) {
        guard let session = sessionForHistoryEntry(entry),
              let snapshot = session.snapshot() else {
            showSessionUnavailableToast()
            return
        }
        handlePin(snapshot: snapshot, document: session.document)
    }

    /// 复制历史截图到剪贴板
    func copyHistoryEntry(_ entry: HistoryEntry) {
        guard let data = historyStore.imageData(for: entry) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: .png)
        HUDToastPresenter.shared.show(
            icon: "checkmark.circle.fill",
            title: "已复制到剪贴板",
            subtitle: "截图历史"
        )
    }

    /// 保存历史截图到默认目录
    func saveHistoryEntry(_ entry: HistoryEntry) {
        guard let data = historyStore.imageData(for: entry) else { return }
        let url = preferences.saveDirectoryURL.appendingPathComponent(
            ExportService.makeFileName(
                template: preferences.fileNameTemplate,
                pixelSize: CGSize(width: entry.pixelWidth, height: entry.pixelHeight)
            )
        )
        do {
            try data.write(to: url, options: .atomic)
            HUDToastPresenter.shared.show(
                icon: "checkmark.circle.fill",
                title: "已保存截图",
                subtitle: url.lastPathComponent
            )
        } catch {
            HUDToastPresenter.shared.show(
                icon: "exclamationmark.triangle.fill",
                title: "保存失败",
                subtitle: error.localizedDescription
            )
        }
    }

    /// 另存为：用户一次指定路径、文件名与格式（FR-008）
    func handleSaveAs(snapshot: CaptureSnapshot, document: AnnotationDocument) {
        let panel = NSSavePanel()
        panel.title = "另存为截图"
        // makeFileName 返回值自带 .png 后缀；这里按当前默认格式替换后缀，避免内容与后缀不一致
        let baseName = (ExportService.makeFileName(
            template: preferences.fileNameTemplate,
            pixelSize: CGSize(
                width: CGFloat(snapshot.image.width),
                height: CGFloat(snapshot.image.height)
            )
        ) as NSString).deletingPathExtension
        let defaultFormat = preferences.exportFormat
        panel.nameFieldStringValue = "\(baseName).\(defaultFormat.fileExtension)"
        panel.directoryURL = preferences.saveDirectoryURL
        panel.allowedContentTypes = ExportFormat.allCases.map(\.utType)
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        // 以用户实际输入/选择的后缀为准；无后缀时补默认格式
        let ext = url.pathExtension.lowercased()
        let format = ExportFormat.fromFileExtension(ext) ?? defaultFormat
        let targetURL: URL
        if ext.isEmpty {
            targetURL = url.appendingPathExtension(format.fileExtension)
        } else if ExportFormat.fromFileExtension(ext) == nil {
            // 未知后缀：保留用户文件名但改用所选格式的后缀，防止写出错误扩展名
            targetURL = url.deletingPathExtension().appendingPathExtension(defaultFormat.fileExtension)
        } else {
            targetURL = url
        }

        // 合成与编码放后台；主线程相关状态先取值，避免跨 actor 访问
        let outputColorSpace = preferences.exportColorProfile.outputColorSpace
        let quality = preferences.exportQuality
        Task.detached(priority: .userInitiated) {
            do {
                let composed = try ExportService.composeImage(
                    snapshot: snapshot,
                    document: document,
                    outputColorSpace: outputColorSpace
                )
                let data = try ExportService.encode(
                    image: composed,
                    format: format,
                    quality: quality,
                    backingScale: snapshot.backingScaleFactor
                )
                try data.write(to: targetURL, options: .atomic)
                await MainActor.run {
                    HUDToastPresenter.shared.show(
                        icon: "checkmark.circle.fill",
                        title: "已另存为",
                        subtitle: targetURL.lastPathComponent
                    )
                }
            } catch {
                await MainActor.run {
                    HUDToastPresenter.shared.show(
                        icon: "exclamationmark.triangle.fill",
                        title: "另存为失败",
                        subtitle: error.localizedDescription
                    )
                }
            }
        }
    }

    /// 延时截图：倒计时结束后自动截取全屏（FR-019）
    func startDelayedCapture() {
        guard scrollSession == nil else { return }
        guard !DelayedCaptureService.shared.isCounting else {
            DelayedCaptureService.shared.cancel()
            return
        }
        guard PermissionService.hasScreenCapturePermission() else {
            onRequestPermissionGuide?()
            return
        }

        let duration = preferences.delayedCaptureDuration
        DelayedCaptureService.shared.start(
            duration: duration,
            onTick: { remaining in
                HUDToastPresenter.shared.show(
                    icon: "timer",
                    title: "延时截图 \(remaining) 秒",
                    subtitle: "把鼠标移到要截取的位置 · Esc 取消",
                    duration: 1.05
                )
            },
            onFire: { [weak self] in
                self?.startFullScreenCapture()
            }
        )
    }

    /// 剪贴板文字贴图：把规范化后的文字渲染成白底黑字位图并钉到屏幕（spec 002）
    ///
    /// 与 `pinClipboardImage()` 共用同一套持久化、保存与关闭回调，
    /// 保证文字图具备普通贴图的全部交互能力（宪法 I / IV）。
    private func pinClipboardText(_ text: String) {
        // 最大高度取当前屏幕高度的 2 倍，避免极长文本生成无法拖动的巨图
        let screenForLimit = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let maxHeight = max((screenForLimit?.frame.height ?? 900) * 2, 600)

        let layout: TextImageLayout
        do {
            layout = try ClipboardTextRenderer.layout(
                for: text,
                font: ClipboardTextRenderer.defaultFont(),
                maxWidth: ClipboardTextRenderer.maxContentWidth,
                padding: ClipboardTextRenderer.padding,
                maxHeight: maxHeight
            )
        } catch {
            HUDToastPresenter.shared.show(
                icon: "exclamationmark.triangle.fill",
                title: "文字太长了",
                subtitle: "请复制短一些的文字再试"
            )
            return
        }

        guard let cgImage = ClipboardTextRenderer.render(layout: layout) else {
            HUDToastPresenter.shared.show(
                icon: "exclamationmark.triangle.fill",
                title: "文字图生成失败",
                subtitle: "请稍后重试"
            )
            return
        }
        let scale = ClipboardTextRenderer.backingScale
        let id = UUID()
        guard let pngData = try? ExportService.encodePNG(from: cgImage, backingScale: scale),
              let fileName = PinPersistenceStore.shared.saveImage(pngData, id: id) else {
            HUDToastPresenter.shared.show(
                icon: "exclamationmark.triangle.fill",
                title: "贴图失败",
                subtitle: "无法保存图片数据"
            )
            return
        }

        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) } ?? 0
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let logicalW = CGFloat(cgImage.width) / scale
        let logicalH = CGFloat(cgImage.height) / scale
        let origin = CGPoint(
            x: visible.midX - logicalW / 2,
            y: visible.midY - logicalH / 2
        )
        let snapshot = PinnedSnapshot(
            id: id,
            imageFileName: fileName,
            originX: Double(origin.x), originY: Double(origin.y),
            width: Double(logicalW), height: Double(logicalH),
            zoom: 1, opacity: 1, ignoresMouseEvents: false, displayID: displayID
        )
        PinWindowManager.shared.pin(
            image: cgImage,
            pngData: pngData,
            backingScale: scale,
            anchorRect: CGRect(origin: origin, size: snapshot.size),
            id: id,
            onReannotate: nil,
            onSave: { [weak self] image, data, completion in
                guard let self else { completion(nil); return }
                Self.saveWithFeedbackAsync(
                    pngData: data,
                    directory: self.preferences.saveDirectoryURL,
                    template: self.preferences.fileNameTemplate,
                    pixelSize: CGSize(width: image.width, height: image.height),
                    completion: completion
                )
            },
            onClosed: { [weak self] in
                self?.removePinPersistence(id: id)
            }
        )
        if preferences.persistPins {
            PinPersistenceStore.shared.upsert(snapshot)
        }
    }

    /// 剪贴板贴图：把剪贴板中的图片直接钉到屏幕（FR-017）
    func pinClipboardImage() {
        guard let image = NSPasteboard.general.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage else {
            HUDToastPresenter.shared.show(
                icon: "info.circle.fill",
                title: "剪贴板里没有图片",
                subtitle: "先复制一张图片再试"
            )
            return
        }
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            HUDToastPresenter.shared.show(
                icon: "exclamationmark.triangle.fill",
                title: "无法读取剪贴板图片",
                subtitle: "该图片格式暂不支持贴图"
            )
            return
        }
        let id = UUID()
        guard let pngData = try? ExportService.encodePNG(from: cgImage, backingScale: 2.0),
              let fileName = PinPersistenceStore.shared.saveImage(pngData, id: id) else {
            HUDToastPresenter.shared.show(
                icon: "exclamationmark.triangle.fill",
                title: "贴图失败",
                subtitle: "无法保存图片数据"
            )
            return
        }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) } ?? 0
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let logicalW = CGFloat(cgImage.width) / 2.0
        let logicalH = CGFloat(cgImage.height) / 2.0
        let origin = CGPoint(
            x: visible.midX - logicalW / 2,
            y: visible.midY - logicalH / 2
        )
        let snapshot = PinnedSnapshot(
            id: id,
            imageFileName: fileName,
            originX: Double(origin.x), originY: Double(origin.y),
            width: Double(logicalW), height: Double(logicalH),
            zoom: 1, opacity: 1, ignoresMouseEvents: false, displayID: displayID
        )
        PinWindowManager.shared.pin(
            image: cgImage,
            pngData: pngData,
            backingScale: 2.0,
            anchorRect: CGRect(origin: origin, size: snapshot.size),
            id: id,
            onReannotate: nil,
            onSave: { [weak self] image, data, completion in
                guard let self else { completion(nil); return }
                Self.saveWithFeedbackAsync(
                    pngData: data,
                    directory: self.preferences.saveDirectoryURL,
                    template: self.preferences.fileNameTemplate,
                    pixelSize: CGSize(width: image.width, height: image.height),
                    completion: completion
                )
            },
            onClosed: { [weak self] in
                self?.removePinPersistence(id: id)
            }
        )
        if preferences.persistPins {
            PinPersistenceStore.shared.upsert(snapshot)
        }
    }

    /// 贴图关闭时移除持久化快照与图片文件
    func removePinPersistence(id: UUID) {
        guard let snapshot = PinPersistenceStore.shared.snapshots.first(where: { $0.id == id }) else { return }
        PinPersistenceStore.shared.removeImage(fileName: snapshot.imageFileName)
        PinPersistenceStore.shared.remove(id: id)
    }

    /// 立即取消正在进行的截图会话（显示器拔插 / 分辨率变化 / 睡眠 / 锁屏时调用）
    ///
    /// 覆盖层是 `.screenSaver` 级别的全屏窗口，屏幕几何一变它就与真实屏幕错位，
    /// 留着只会挡住桌面；直接关闭最安全，用户重新按快捷键即可。
    func cancelActiveSession(reason: String) {
        if let scrollSession {
            AppLogger.capture.info("\(reason, privacy: .public)，取消长截图")
            scrollSession.cancel()
        }
        guard overlayController.isActive else { return }
        AppLogger.overlay.info("\(reason, privacy: .public)，自动关闭截图覆盖层")
        overlayController.dismissAll()
    }

    /// 重新打开最近一次截图进入原地标注与 macOS 外观美化
    func annotateLastCapture() {
        guard scrollSession == nil else { return }
        guard let session = lastEditableSession else {
            HUDToastPresenter.shared.show(
                icon: "info.circle.fill",
                title: "尚无最近截图可标注",
                subtitle: "先截取任意画面即可随时二次标注"
            )
            return
        }
        reopenForAnnotation(session: session)
    }

    /// 将最近一次截图直接贴图置顶到桌面
    ///
    /// 剪贴板有非空纯文字时，改为贴出一张白底黑字文字图（对标 Snipaste），
    /// 其余情况保持原有「贴图上次截图」行为不变。
    func pinLastCapture() {
        guard scrollSession == nil else { return }
        if let text = NSPasteboard.general.string(forType: .string),
           let normalized = ClipboardTextRenderer.normalizedText(from: text) {
            pinClipboardText(normalized)
            return
        }
        guard let session = lastEditableSession else {
            HUDToastPresenter.shared.show(
                icon: "info.circle.fill",
                title: "尚无最近截图可贴图",
                subtitle: "先截取任意画面即可一键贴图置顶"
            )
            return
        }
        guard let snapshot = session.snapshot() else {
            showSessionUnavailableToast()
            return
        }
        handlePin(snapshot: snapshot, document: session.document)
    }

    private func showSessionUnavailableToast() {
        HUDToastPresenter.shared.show(
            icon: "exclamationmark.triangle.fill",
            title: "无法打开这张截图",
            subtitle: "请重新截图"
        )
    }

    private func reopenForAnnotation(session: ReopenableCapture) {
        guard let rawSnapshot = session.snapshot() else {
            showSessionUnavailableToast()
            return
        }
        // 核查原显示器当前是否仍在且分辨率未变；若仅显示器排列位移则按当前 screen.frame 适配
        let currentScreen = NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                .map { CGDirectDisplayID($0.uint32Value) == rawSnapshot.id } ?? false
        }
        guard let currentScreen else {
            HUDToastPresenter.shared.show(
                icon: "exclamationmark.triangle.fill",
                title: "原显示器已断开",
                subtitle: "无法在原位置继续标注，请重新截图",
                duration: 2.4
            )
            return
        }
        guard abs(currentScreen.frame.width - rawSnapshot.screenFrameAppKit.width) < 1,
              abs(currentScreen.frame.height - rawSnapshot.screenFrameAppKit.height) < 1 else {
            HUDToastPresenter.shared.show(
                icon: "exclamationmark.triangle.fill",
                title: "显示器分辨率已变化",
                subtitle: "原截图尺寸与当前屏幕不一致，请重新截图",
                duration: 2.4
            )
            return
        }
        let snapshot = CaptureSnapshot(
            id: rawSnapshot.id,
            screenFrameAppKit: currentScreen.frame,
            displayBoundsTopLeft: CGDisplayBounds(rawSnapshot.id),
            backingScaleFactor: rawSnapshot.backingScaleFactor,
            image: rawSnapshot.image,
            windows: rawSnapshot.windows
        )

        let document = session.document
        QuickPreviewPresenter.shared.dismissImmediately()
        overlayController.present(
            snapshots: [snapshot],
            preferences: preferences,
            initialDocument: document,
            initialDocumentDisplayID: snapshot.id,
            forceAnnotateInPlace: true,
            onConfirm: { snap, doc in
                self.handleExport(snapshot: snap, document: doc, overrideAction: nil)
            },
            onCopy: { snap, doc in
                self.handleExport(snapshot: snap, document: doc, overrideAction: .copyOnly)
            },
            onSave: { snap, doc in
                self.handleExport(snapshot: snap, document: doc, overrideAction: .saveOnly)
            },
            onSaveAs: { snap, doc in
                self.handleSaveAs(snapshot: snap, document: doc)
            },
            onPin: { snap, doc in
                self.handlePin(snapshot: snap, document: doc)
            },
            onCancel: {
                AppLogger.overlay.debug("用户取消了二次标注")
            }
        )
    }

    /// 截取当前鼠标所在显示器的全屏画面并按默认动作导出
    func startFullScreenCapture(waitForMenuDismiss: Bool = false) {
        // 长截图进行中：忽略其它截图入口，避免打断当前滚动采集
        guard scrollSession == nil else { return }
        let hadOverlay = overlayController.isActive
        if hadOverlay {
            overlayController.dismissAll()
        }
        guard !isCapturing else { return }

        guard PermissionService.hasScreenCapturePermission() else {
            onRequestPermissionGuide?()
            return
        }

        let hadTransientUI = Self.dismissTransientUI() || hadOverlay
        isCapturing = true
        let mouseLocation = NSEvent.mouseLocation
        Task {
            defer { self.isCapturing = false }
            do {
                if waitForMenuDismiss {
                    try? await Task.sleep(for: .milliseconds(Self.menuDismissDelayMilliseconds))
                } else if hadTransientUI {
                    try? await Task.sleep(for: .milliseconds(34))
                }
                let snapshots = try await CaptureService.shared.captureAllDisplays(containingPoint: mouseLocation)
                let target = snapshots.first(where: { $0.screenFrameAppKit.contains(mouseLocation) })
                    ?? snapshots.first
                guard let snapshot = target else { return }

                let fullRect = CGRect(origin: .zero, size: snapshot.logicalSize)
                let doc = AnnotationDocument(
                    selection: fullRect,
                    items: [],
                    beautify: self.preferences.defaultBeautifyConfig
                )
                self.handleExport(snapshot: snapshot, document: doc, overrideAction: nil)
            } catch CaptureError.permissionDenied {
                PermissionService.recordCaptureDenied()
                self.onRequestPermissionGuide?()
            } catch {
                AppLogger.capture.error("全屏截图失败：\(error.localizedDescription, privacy: .public)")
                HUDToastPresenter.shared.show(
                    icon: "exclamationmark.triangle.fill",
                    title: "截屏失败",
                    subtitle: error.localizedDescription
                )
            }
        }
    }

    /// 重截上次区域（保留选区位置并允许直接回车导出或追加标注）
    func startLastRegionCapture(waitForMenuDismiss: Bool = false) {
        guard let last = preferences.lastCaptureRegion else {
            HUDToastPresenter.shared.show(
                icon: "info.circle.fill",
                title: "尚无上次截图区域",
                subtitle: "请先进行一次区域截图"
            )
            return
        }
        startRegionCapture(
            preselectedRegion: last,
            forceAnnotateInPlace: true,
            waitForMenuDismiss: waitForMenuDismiss
        )
    }

    // MARK: - 长截图

    /// 长截图入口（快捷键 / 菜单栏）：先框选，松手即开始滚动拼接；正在长截图时再按一次则完成
    func startScrollCapture(waitForMenuDismiss: Bool = false) {
        if let scrollSession {
            scrollSession.finish()
            return
        }
        startRegionCapture(launchesScrollCapture: true, waitForMenuDismiss: waitForMenuDismiss)
    }

    /// 菜单栏直接取消进行中的长截图
    func cancelScrollCapture() {
        scrollSession?.cancel()
    }

    /// 从覆盖层选区进入长截图
    ///
    /// 覆盖层此时仍盖在屏幕上：长截图会话先在它下面摆好选区边框并启动采集（采集排除截墨自己的窗口），
    /// 拿到第一帧实时画面后才让覆盖层淡出，冻结画面「溶解」成真实桌面，中间没有跳变。
    private func beginScrollCapture(snapshot: CaptureSnapshot, document: AnnotationDocument) {
        guard scrollSession == nil else { return }

        let scale = max(snapshot.backingScaleFactor, 1)
        let selection = Self.pixelAligned(document.selection.standardized, scale: scale)
        guard selection.width >= Self.minimumScrollSelectionSide,
              selection.height >= Self.minimumScrollSelectionSide else {
            overlayController.dismissAll()
            HUDToastPresenter.shared.show(
                icon: "info.circle.fill",
                title: "选区太小，无法长截图",
                subtitle: "请框选要滚动的页面区域"
            )
            return
        }

        // 若用户选择「保留屏幕原色」且目标屏幕为广色域（如 Display P3），则按 P3 采集，与普通截图色彩保持一致
        let wantsNativeColor = preferences.exportColorProfile.outputColorSpace == nil
        let usesDisplayP3 = wantsNativeColor && CGDisplayCopyColorSpace(snapshot.id).isWideGamutRGB

        let context = ScrollCaptureContext(
            displayID: snapshot.id,
            screenFrameAppKit: snapshot.screenFrameAppKit,
            backingScale: scale,
            selection: selection,
            usesDisplayP3: usesDisplayP3,
            frameRate: Self.maximumFrameRate(displayID: snapshot.id)
        )
        // 长截图固定关闭外观美化：长图编辑器不支持美化预览，且超长图离屏阴影耗时极长
        let beautify = BeautifyConfig()
        let session = ScrollCaptureSession(context: context)
        scrollSession = session
        session.onEnd = { [weak self, weak session] (reason: ScrollCaptureSession.EndReason) in
            guard let self else { return }
            if self.scrollSession === session {
                self.scrollSession = nil
            }
            switch reason {
            case .finished(let image, let previewRect):
                self.exportScrollCapture(
                    image: image,
                    context: context,
                    beautify: beautify,
                    previewRectGlobal: previewRect,
                    axis: session?.axis ?? .vertical,
                    session: session
                )
            case .cancelled:
                self.overlayController.dismissAll()
                AppLogger.capture.debug("用户取消了长截图")
            case .failed(let error):
                self.overlayController.dismissAll()
                // 采集被系统拒绝（授权被撤销、签名变化导致授权记录失效）：与其它截图入口一样走权限引导
                let isUserDeclined = (error as? SCStreamError)?.code == .userDeclined
                guard !isUserDeclined, PermissionService.hasScreenCapturePermission() else {
                    PermissionService.recordCaptureDenied()
                    self.onRequestPermissionGuide?()
                    return
                }
                HUDToastPresenter.shared.show(
                    icon: "exclamationmark.triangle.fill",
                    title: "长截图失败",
                    subtitle: error.localizedDescription
                )
            }
        }
        session.start(onLive: { [weak self] in
            self?.overlayController.dismissAll(fadeDuration: 0.2)
        })
    }

    /// 把长图包装成一张「虚拟屏幕」快照，直接复用现有导出链路（美化、剪贴板、保存、预览卡片）
    private func exportScrollCapture(
        image: CGImage,
        context: ScrollCaptureContext,
        beautify: BeautifyConfig,
        previewRectGlobal: CGRect?,
        axis: ScrollAxis,
        session: ScrollCaptureSession?
    ) {
        let scale = context.backingScale
        let sizePt = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        let snapshot = CaptureSnapshot(
            id: context.displayID,
            screenFrameAppKit: CGRect(origin: context.screenFrameAppKit.origin, size: sizePt),
            displayBoundsTopLeft: CGRect(origin: .zero, size: sizePt),
            backingScaleFactor: scale,
            image: image,
            windows: []
        )
        let document = AnnotationDocument(
            selection: CGRect(origin: .zero, size: sizePt),
            items: [],
            beautify: beautify
        )

        // 飞入动画的起点：纵向取预览列顶部一段，横向取预览带左侧一段，与卡片展示区域严格同比例
        var flightSource: CGRect?
        if let rect = previewRectGlobal, rect.width > 0, rect.height > 0 {
            let visible = QuickPreviewGeometry.longImageVisiblePixelSize(
                CGSize(width: image.width, height: image.height)
            )
            if axis == .horizontal {
                let width = min(rect.width, rect.height * visible.width / max(visible.height, 1))
                flightSource = CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height)
            } else {
                let height = min(rect.height, rect.width * visible.height / max(visible.width, 1))
                flightSource = CGRect(x: rect.minX, y: rect.maxY - height, width: rect.width, height: height)
            }
        }

        handleExport(
            snapshot: snapshot,
            document: document,
            overrideAction: nil,
            longCapture: LongCaptureExport(
                sourceRectGlobal: beautify.isEnabled ? nil : flightSource,
                onExportSucceeded: { [weak session] in
                    session?.closeRemainingUI()
                },
                onExportFailed: { [weak session] in
                    session?.closeRemainingUI()
                }
            )
        )
    }

    /// 显示器的最高刷新率（ProMotion 为 120），找不到时按 60
    private static func maximumFrameRate(displayID: CGDirectDisplayID) -> Int {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
        return screen?.maximumFramesPerSecond ?? 60
    }

    /// 选区对齐到整像素：采集输出尺寸必须是整数像素，否则首帧和后续帧会有亚像素偏差
    private static func pixelAligned(_ rect: CGRect, scale: CGFloat) -> CGRect {
        let minX = (rect.minX * scale).rounded() / scale
        let minY = (rect.minY * scale).rounded() / scale
        let maxX = (rect.maxX * scale).rounded() / scale
        let maxY = (rect.maxY * scale).rounded() / scale
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    // MARK: - 全异步零卡顿导出、快捷卡片与桌面贴图

    /// 长截图导出与普通截图的差异
    private struct LongCaptureExport {
        /// 飞入预览卡片的起点（预览列位置）；nil 时卡片直接滑入
        let sourceRectGlobal: CGRect?
        /// 导出成功、即将展示预览卡片或提示时调用（收起预览列或关闭长图编辑器）
        let onExportSucceeded: () -> Void
        /// 导出失败时调用（收起预览列或恢复长图编辑器，绝不丢弃用户标注）
        let onExportFailed: () -> Void
    }

    private func handlePin(snapshot: CaptureSnapshot, document: AnnotationDocument) {
        preferences.lastCaptureRegion = LastCaptureRegion(
            displayID: snapshot.id,
            rect: document.selection
        )
        let session = ReopenableCapture(
            snapshot: snapshot,
            document: document,
            compressAfter: Self.pinSessionBitmapLifetime
        )
        lastEditableSession = session

        let saveDirectory = preferences.saveDirectoryURL
        let fileNameTemplate = preferences.fileNameTemplate
        let outputColorSpace = preferences.exportColorProfile.outputColorSpace

        Task { [weak self] in
            guard let self else { return }
            do {
                let prepared: (image: CGImage, pngData: Data) = try await Task.detached(
                    priority: .userInitiated
                ) {
                    let composed = try ExportService.composeImage(
                        snapshot: snapshot,
                        document: document,
                        outputColorSpace: outputColorSpace
                    )
                    let pngData = try ExportService.encodePNG(
                        from: composed,
                        backingScale: snapshot.backingScaleFactor
                    )
                    return (composed, pngData)
                }.value

                // 用选区/卡片在 AppKit 全局坐标中的完整矩形定位屏幕与中心，防止美化负边距飞去副屏
                let cardTopLeft = document.beautify.isEnabled
                    ? document.beautify.previewFrameRect(for: document.selection)
                    : document.selection
                let anchorRectAppKit = CGRect(
                    x: snapshot.screenFrameAppKit.minX + cardTopLeft.minX,
                    y: snapshot.screenFrameAppKit.maxY - cardTopLeft.maxY,
                    width: cardTopLeft.width,
                    height: cardTopLeft.height
                )

                let pinID = UUID()
                PinWindowManager.shared.pin(
                    image: prepared.image,
                    pngData: prepared.pngData,
                    backingScale: snapshot.backingScaleFactor,
                    anchorRect: anchorRectAppKit,
                    id: pinID,
                    onReannotate: { [weak self] in
                        self?.reopenForAnnotation(session: session)
                    },
                    onSave: { image, data, completion in
                        Self.saveWithFeedbackAsync(
                            pngData: data,
                            directory: saveDirectory,
                            template: fileNameTemplate,
                            pixelSize: CGSize(width: image.width, height: image.height),
                            completion: completion
                        )
                    },
                    onClosed: { [weak self] in
                        self?.removePinPersistence(id: pinID)
                        if self?.lastEditableSession !== session {
                            session.discard()
                        }
                    }
                )
                if self.preferences.persistPins,
                   let fileName = PinPersistenceStore.shared.saveImage(prepared.pngData, id: pinID) {
                    let displayID = (NSScreen.screens.first { $0.frame.contains(anchorRectAppKit) }
                        .flatMap { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber })
                        .map { CGDirectDisplayID($0.uint32Value) } ?? snapshot.id
                    PinPersistenceStore.shared.upsert(PinnedSnapshot(
                        id: pinID,
                        imageFileName: fileName,
                        originX: Double(anchorRectAppKit.origin.x),
                        originY: Double(anchorRectAppKit.origin.y),
                        width: Double(anchorRectAppKit.width),
                        height: Double(anchorRectAppKit.height),
                        zoom: 1, opacity: 1, ignoresMouseEvents: false,
                        displayID: displayID
                    ))
                }
            } catch {
                AppLogger.export.error("贴图置顶失败：\(error.localizedDescription, privacy: .public)")
                HUDToastPresenter.shared.show(
                    icon: "exclamationmark.triangle.fill",
                    title: "贴图失败",
                    subtitle: error.localizedDescription
                )
            }
        }
    }

    private func handleExport(
        snapshot: CaptureSnapshot,
        document: AnnotationDocument,
        overrideAction: DefaultExportAction?,
        longCapture: LongCaptureExport? = nil
    ) {
        // 记住本次选区与可编辑会话，供“重截上次区域”与“二次标注/贴图”使用。
        // 长截图不记录，且不应覆盖清空上一次普通截图的可编辑会话
        let session: ReopenableCapture?
        if longCapture == nil {
            preferences.lastCaptureRegion = LastCaptureRegion(
                displayID: snapshot.id,
                rect: document.selection
            )
            let created = ReopenableCapture(
                snapshot: snapshot,
                document: document,
                compressAfter: Self.lastSessionBitmapLifetime
            )
            session = created
            lastEditableSession = created
        } else {
            session = nil
        }

        let action = overrideAction ?? preferences.defaultExportAction
        let saveDirectory = preferences.saveDirectoryURL
        let fileNameTemplate = preferences.fileNameTemplate
        let playSound = preferences.playCaptureSound
        let showQuickCard = preferences.showQuickPreviewCard
        let showToast = preferences.showToastFeedback
        let previewCorner = preferences.quickPreviewCorner
        let outputColorSpace = preferences.exportColorProfile.outputColorSpace
        // 截图在屏幕上的原位置（AppKit 全局坐标），预览卡片从这里“飞入”角落
        let localSourceRect = document.beautify.isEnabled
            ? GeometryHelpers.clipRect(
                document.beautify.previewFrameRect(for: document.selection),
                to: CGRect(origin: .zero, size: snapshot.logicalSize)
            )
            : document.selection
        let screenFrame = snapshot.screenFrameAppKit
        let sourceRectGlobal: CGRect?
        if let longCapture {
            sourceRectGlobal = longCapture.sourceRectGlobal
        } else {
            sourceRectGlobal = CGRect(
                x: screenFrame.minX + localSourceRect.minX,
                y: screenFrame.maxY - localSourceRect.maxY,
                width: localSourceRect.width,
                height: localSourceRect.height
            )
        }
        let isLongImage = longCapture != nil
        let onExportSucceeded = longCapture?.onExportSucceeded
        let onExportFailed = longCapture?.onExportFailed
        // 长图二次标注同样用 ReopenableCapture 延时无损压缩，避免预览/贴图闭包常驻数百 MB 原始位图
        let longSession: ReopenableCapture? = isLongImage
            ? ReopenableCapture(snapshot: snapshot, document: document, compressAfter: Self.pinSessionBitmapLifetime)
            : nil

        // 图像合成、PNG 压缩与磁盘写入全在后台线程完成，覆盖层关闭后主线程 0ms 零阻塞
        Task { [weak self] in
            guard let self else { return }
            do {
                let outcome = try await ExportService.exportAsync(
                    snapshot: snapshot,
                    document: document,
                    action: action,
                    saveDirectory: saveDirectory,
                    fileNameTemplate: fileNameTemplate,
                    outputColorSpace: outputColorSpace
                )

                // 截图历史：每次导出成功后落盘一条，失败不影响主流程（FR-012）
                if longCapture == nil {
                    self.historyStore.add(
                        pngData: outcome.pngData,
                        pixelSize: outcome.pixelSize,
                        displayID: snapshot.id,
                        isLongCapture: false,
                        limit: self.preferences.historyLimit
                    )
                }

                if playSound {
                    NSSound(named: NSSound.Name("Pop"))?.play()
                }
                onExportSucceeded?()

                if showQuickCard {
                    let badge: String
                    switch (outcome.copiedToClipboard, outcome.savedFileURL) {
                    case (true, .some): badge = "已复制并保存"
                    case (true, nil): badge = "已复制"
                    case (false, .some): badge = "已保存"
                    case (false, nil): badge = "已完成"
                    }

                    // 后台预生成卡片缩略图，避免主线程同步高质量缩放 4K/5K 大图影响飞入起手帧
                    let displayPixelSize = isLongImage
                        ? QuickPreviewGeometry.longImageVisiblePixelSize(outcome.pixelSize)
                        : outcome.pixelSize
                    let cardSize = QuickPreviewGeometry.cardSize(for: displayPixelSize)
                    let thumbMaxPx = CGSize(
                        width: cardSize.width * max(outcome.backingScale, 2.0),
                        height: cardSize.height * max(outcome.backingScale, 2.0)
                    )
                    let thumbSource = isLongImage
                        ? QuickPreviewGeometry.topCrop(outcome.image, to: displayPixelSize)
                        : outcome.image
                    let preRenderedThumb = await Task.detached(priority: .userInitiated) {
                        QuickPreviewPresenter.makeThumbnail(thumbSource, maxPixelSize: thumbMaxPx)
                    }.value

                    let payload = QuickPreviewPayload(
                        image: outcome.image,
                        pngData: outcome.pngData,
                        backingScale: outcome.backingScale,
                        pixelSize: outcome.pixelSize,
                        statusBadge: badge,
                        savedFileURL: outcome.savedFileURL,
                        fileNameTemplate: fileNameTemplate,
                        canAnnotate: session != nil || longSession != nil,
                        preRenderedThumbnail: preRenderedThumb,
                        isLongImage: isLongImage
                    )

                    QuickPreviewPresenter.shared.show(
                        payload: payload,
                        sourceRectGlobal: sourceRectGlobal,
                        corner: previewCorner,
                        onAnnotate: { [weak self] in
                            guard let self else { return }
                            if let session {
                                self.reopenForAnnotation(session: session)
                            } else if let longSession {
                                self.reopenLongImageEditor(session: longSession)
                            }
                        },
                        onPin: { [weak self] in
                            guard let self else { return }
                            // 直接复用已合成与编码好的成品实现 0ms 秒出贴图，无需二次解码重合成
                            if let session {
                                Self.pinFinishedImage(
                                    outcome: outcome,
                                    anchorRect: sourceRectGlobal,
                                    saveDirectory: saveDirectory,
                                    fileNameTemplate: fileNameTemplate,
                                    onReannotate: { [weak self] in
                                        self?.reopenForAnnotation(session: session)
                                    },
                                    onClosed: { [weak self] in
                                        if self?.lastEditableSession !== session {
                                            session.discard()
                                        }
                                    }
                                )
                            } else {
                                Self.pinFinishedImage(
                                    outcome: outcome,
                                    anchorRect: nil,
                                    saveDirectory: saveDirectory,
                                    fileNameTemplate: fileNameTemplate,
                                    onReannotate: longSession.map { captured in
                                        { [weak self] in self?.reopenLongImageEditor(session: captured) }
                                    },
                                    onClosed: {
                                        longSession?.discard()
                                    }
                                )
                            }
                        },
                        onSave: { completion in
                            Self.saveWithFeedbackAsync(
                                pngData: outcome.pngData,
                                directory: saveDirectory,
                                template: fileNameTemplate,
                                pixelSize: outcome.pixelSize,
                                completion: completion
                            )
                        },
                        onRevealInFinder: { url in
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    )
                } else if showToast {
                    let dim = "\(Int(outcome.pixelSize.width)) × \(Int(outcome.pixelSize.height)) px"
                    switch (outcome.copiedToClipboard, outcome.savedFileURL) {
                    case (true, let url?):
                        HUDToastPresenter.shared.show(
                            icon: "checkmark.circle.fill",
                            title: "已复制并保存",
                            subtitle: "\(url.lastPathComponent) · \(dim)"
                        )
                    case (true, nil):
                        HUDToastPresenter.shared.show(
                            icon: "checkmark.circle.fill",
                            title: "已复制到剪贴板",
                            subtitle: dim
                        )
                    case (false, let url?):
                        HUDToastPresenter.shared.show(
                            icon: "checkmark.circle.fill",
                            title: "已保存截图",
                            subtitle: "\(url.lastPathComponent) · \(dim)"
                        )
                    case (false, nil):
                        break
                    }
                }
            } catch {
                onExportFailed?()
                AppLogger.export.error("导出截图失败：\(error.localizedDescription, privacy: .public)")
                HUDToastPresenter.shared.show(
                    icon: "exclamationmark.triangle.fill",
                    title: "导出失败",
                    subtitle: error.localizedDescription
                )
            }
        }
    }

    // MARK: - 长图标注

    private func reopenLongImageEditor(session: ReopenableCapture) {
        guard let snapshot = session.snapshot() else {
            showSessionUnavailableToast()
            return
        }
        openLongImageEditor(snapshot: snapshot, document: session.document)
    }

    /// 打开长图标注窗口
    ///
    /// 已经开着一个时：旧窗口里有未保存的标注就先确认（选「继续编辑」则不打开新的），
    /// 绝不静默关掉丢标注；旧窗口正在导出时只把它提到前面
    func openLongImageEditor(snapshot: CaptureSnapshot, document: AnnotationDocument) {
        if let existing = longImageEditor, !existing.isClosed {
            existing.bringToFront()
            existing.requestClose { [weak self] in
                self?.presentLongImageEditor(snapshot: snapshot, document: document)
            }
            return
        }
        presentLongImageEditor(snapshot: snapshot, document: document)
    }

    private func presentLongImageEditor(snapshot: CaptureSnapshot, document: AnnotationDocument) {
        let editor = LongImageEditor(snapshot: snapshot, document: document, preferences: preferences)
        editor.onConfirm = { [weak self, weak editor] doc in
            self?.exportFromLongImageEditor(editor, document: doc, overrideAction: nil)
        }
        editor.onCopy = { [weak self, weak editor] doc in
            self?.exportFromLongImageEditor(editor, document: doc, overrideAction: .copyOnly)
        }
        editor.onSave = { [weak self, weak editor] doc in
            self?.exportFromLongImageEditor(editor, document: doc, overrideAction: .saveOnly)
        }
        editor.onPin = { [weak self, weak editor] doc in
            guard let self, let editor else { return }
            self.pinLongImage(editor: editor, document: doc)
        }
        editor.onClose = { [weak self, weak editor] in
            guard let self, self.longImageEditor === editor else { return }
            self.longImageEditor = nil
        }
        longImageEditor = editor
        editor.show()
    }

    private func exportFromLongImageEditor(
        _ editor: LongImageEditor?,
        document: AnnotationDocument,
        overrideAction: DefaultExportAction?
    ) {
        guard let editor else { return }
        let snapshot = editor.snapshot
        // 预览卡片从窗口当前可见的那一段飞出；仅导出成功时关闭窗口，失败时恢复编辑态绝不丢标注
        handleExport(
            snapshot: snapshot,
            document: document,
            overrideAction: overrideAction,
            longCapture: LongCaptureExport(
                sourceRectGlobal: document.beautify.isEnabled ? nil : editor.visibleImageRectGlobal,
                onExportSucceeded: { [weak editor] in editor?.close() },
                onExportFailed: { [weak editor] in editor?.restoreAfterFailedExport() }
            )
        )
    }

    /// 长图贴图：后台合成带标注的成品成功后再关闭编辑窗口，失败时保留窗口与标注；
    /// 贴图上的「继续标注」通过 ReopenableCapture 延时无损压缩，避免常驻数百 MB 原图
    private func pinLongImage(editor: LongImageEditor, document: AnnotationDocument) {
        let snapshot = editor.snapshot
        let saveDirectory = preferences.saveDirectoryURL
        let fileNameTemplate = preferences.fileNameTemplate
        let outputColorSpace = preferences.exportColorProfile.outputColorSpace
        let reopenSession = ReopenableCapture(
            snapshot: snapshot,
            document: document,
            compressAfter: Self.pinSessionBitmapLifetime
        )
        Task { [weak self, weak editor] in
            do {
                let prepared: (image: CGImage, pngData: Data) = try await Task.detached(priority: .userInitiated) {
                    let composed = try ExportService.composeImage(
                        snapshot: snapshot, document: document, outputColorSpace: outputColorSpace
                    )
                    return (composed, try ExportService.encodePNG(from: composed, backingScale: snapshot.backingScaleFactor))
                }.value
                editor?.close()
                PinWindowManager.shared.pin(
                    image: prepared.image,
                    pngData: prepared.pngData,
                    backingScale: snapshot.backingScaleFactor,
                    onReannotate: { [weak self] in
                        self?.reopenLongImageEditor(session: reopenSession)
                    },
                    onSave: { image, data, completion in
                        Self.saveWithFeedbackAsync(
                            pngData: data,
                            directory: saveDirectory,
                            template: fileNameTemplate,
                            pixelSize: CGSize(width: image.width, height: image.height),
                            completion: completion
                        )
                    },
                    onClosed: {
                        reopenSession.discard()
                    }
                )
            } catch {
                reopenSession.discard()
                editor?.restoreAfterFailedExport()
                AppLogger.export.error("长图贴图失败：\(error.localizedDescription, privacy: .public)")
                HUDToastPresenter.shared.show(
                    icon: "exclamationmark.triangle.fill",
                    title: "贴图失败",
                    subtitle: error.localizedDescription
                )
            }
        }
    }

    /// 把已导出的成品直接贴到桌面（0ms 秒出贴图，不重复合成编码）
    private static func pinFinishedImage(
        outcome: ExportOutcome,
        anchorRect: CGRect?,
        saveDirectory: URL,
        fileNameTemplate: String,
        onReannotate: (() -> Void)? = nil,
        onClosed: (() -> Void)? = nil
    ) {
        PinWindowManager.shared.pin(
            image: outcome.image,
            pngData: outcome.pngData,
            backingScale: outcome.backingScale,
            anchorRect: anchorRect,
            onReannotate: onReannotate,
            onSave: { image, data, completion in
                Self.saveWithFeedbackAsync(
                    pngData: data,
                    directory: saveDirectory,
                    template: fileNameTemplate,
                    pixelSize: CGSize(width: image.width, height: image.height),
                    completion: completion
                )
            },
            onClosed: onClosed
        )
    }

    /// 截图前撤下预览卡片与提示胶囊，返回之前是否有浮窗在屏幕上
    ///
    /// 窗口撤下后要等合成器刷新一帧（约 2 个 60Hz 帧）再截图，否则残影会被截进去；
    /// 屏幕上本来就没有浮窗时不等待，保证快捷键响应零额外延迟。
    private static func dismissTransientUI() -> Bool {
        let hadUI = QuickPreviewPresenter.shared.isVisible || HUDToastPresenter.shared.isVisible
        QuickPreviewPresenter.shared.dismissImmediately()
        HUDToastPresenter.shared.dismissImmediately()
        return hadUI
    }

    /// 从预览卡片 / 贴图异步后台保存文件，主线程零阻塞；失败时弹出提示
    private static func saveWithFeedbackAsync(
        pngData: Data,
        directory: URL,
        template: String,
        pixelSize: CGSize,
        completion: @escaping @MainActor (URL?) -> Void
    ) {
        Task.detached(priority: .userInitiated) {
            do {
                let url = try ExportService.saveToFile(
                    pngData: pngData,
                    directory: directory,
                    template: template,
                    pixelSize: pixelSize
                )
                await MainActor.run {
                    completion(url)
                }
            } catch {
                AppLogger.export.error("保存截图失败：\(error.localizedDescription, privacy: .public)")
                await MainActor.run {
                    HUDToastPresenter.shared.show(
                        icon: "exclamationmark.triangle.fill",
                        title: "保存失败",
                        subtitle: error.localizedDescription
                    )
                    completion(nil)
                }
            }
        }
    }
}

