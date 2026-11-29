import AppKit
import CoreGraphics

/// 截图会话协调器：负责权限校验、并发抓屏、覆盖层呈现、导出、悬浮快捷卡片、贴图置顶与二次标注
@MainActor
final class CaptureCoordinator {

    private let preferences: PreferencesStore
    private let overlayController = OverlayController()
    private var isCapturing: Bool = false
    /// 最近一次截图的可重新标注会话（空闲后自动压缩为无损 PNG，不长期占用整屏位图内存）
    private var lastEditableSession: ReopenableCapture?
    /// 刚截完时保留位图的时长：这段时间内二次标注 / 贴图秒开，之后压缩
    private static let lastSessionBitmapLifetime: TimeInterval = 45
    private static let pinSessionBitmapLifetime: TimeInterval = 8

    var onRequestPermissionGuide: (() -> Void)?

    /// 是否存在可供二次标注或贴图的最近一次截图
    var hasLastEditableSession: Bool { lastEditableSession != nil }

    init(preferences: PreferencesStore) {
        self.preferences = preferences
    }

    /// 菜单栏点击触发时等待系统菜单淡出的时间，避免把半透明下拉菜单截进画面
    private static let menuDismissDelayMilliseconds: Int = 180

    /// 开始区域截图（可选带预设选区，或强制直接进入原地标注模式）
    func startRegionCapture(
        preselectedRegion: LastCaptureRegion? = nil,
        forceAnnotateInPlace: Bool = false,
        waitForMenuDismiss: Bool = false
    ) {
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
                        self.handleExport(
                            snapshot: snapshot,
                            document: document,
                            overrideAction: nil
                        )
                    },
                    onSave: { snapshot, document in
                        self.handleExport(
                            snapshot: snapshot,
                            document: document,
                            overrideAction: .saveOnly
                        )
                    },
                    onPin: { snapshot, document in
                        self.handlePin(snapshot: snapshot, document: document)
                    },
                    onCancel: {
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

    /// 立即取消正在进行的截图会话（显示器拔插 / 分辨率变化 / 睡眠 / 锁屏时调用）
    ///
    /// 覆盖层是 `.screenSaver` 级别的全屏窗口，屏幕几何一变它就与真实屏幕错位，
    /// 留着只会挡住桌面；直接关闭最安全，用户重新按快捷键即可。
    func cancelActiveSession(reason: String) {
        guard overlayController.isActive else { return }
        AppLogger.overlay.info("\(reason, privacy: .public)，自动关闭截图覆盖层")
        overlayController.dismissAll()
    }

    /// 重新打开最近一次截图进入原地标注与 macOS 外观美化
    func annotateLastCapture() {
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
    func pinLastCapture() {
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
        guard let snapshot = session.snapshot() else {
            showSessionUnavailableToast()
            return
        }
        // 外接显示器拔出后原坐标已落在屏幕外，若强行创建全屏覆盖层会出现看不见的幽灵面板
        let activeDisplayIDs: Set<CGDirectDisplayID> = Set(
            NSScreen.screens.compactMap { screen in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                    .map { CGDirectDisplayID($0.uint32Value) }
            }
        )
        guard activeDisplayIDs.contains(snapshot.id) else {
            HUDToastPresenter.shared.show(
                icon: "exclamationmark.triangle.fill",
                title: "原显示器已断开",
                subtitle: "无法在原位置继续标注，请重新截图",
                duration: 2.4
            )
            return
        }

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
            onSave: { snap, doc in
                self.handleExport(snapshot: snap, document: doc, overrideAction: .saveOnly)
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

    // MARK: - 全异步零卡顿导出、快捷卡片与桌面贴图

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

                // 贴图默认出现在选区所在物理位置，视觉无缝衔接
                let cardTopLeft = document.beautify.isEnabled
                    ? document.beautify.previewFrameRect(for: document.selection)
                    : document.selection
                let appKitOrigin = CGPoint(
                    x: snapshot.screenFrameAppKit.minX + cardTopLeft.minX,
                    y: snapshot.screenFrameAppKit.maxY - cardTopLeft.maxY
                )

                PinWindowManager.shared.pin(
                    image: prepared.image,
                    pngData: prepared.pngData,
                    backingScale: snapshot.backingScaleFactor,
                    initialOrigin: appKitOrigin,
                    onReannotate: { [weak self] in
                        self?.reopenForAnnotation(session: session)
                    },
                    onSave: { image, data in
                        Self.saveWithFeedback(
                            pngData: data,
                            directory: saveDirectory,
                            template: fileNameTemplate,
                            pixelSize: CGSize(width: image.width, height: image.height)
                        )
                    }
                )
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
        overrideAction: DefaultExportAction?
    ) {
        // 记住本次选区与可编辑会话，供“重截上次区域”与“二次标注/贴图”使用
        preferences.lastCaptureRegion = LastCaptureRegion(
            displayID: snapshot.id,
            rect: document.selection
        )
        let session = ReopenableCapture(
            snapshot: snapshot,
            document: document,
            compressAfter: Self.lastSessionBitmapLifetime
        )
        lastEditableSession = session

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
        let sourceRectGlobal = CGRect(
            x: screenFrame.minX + localSourceRect.minX,
            y: screenFrame.maxY - localSourceRect.maxY,
            width: localSourceRect.width,
            height: localSourceRect.height
        )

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

                if playSound {
                    NSSound(named: NSSound.Name("Pop"))?.play()
                }

                if showQuickCard {
                    let badge: String
                    switch (outcome.copiedToClipboard, outcome.savedFileURL) {
                    case (true, .some): badge = "已复制并保存"
                    case (true, nil): badge = "已复制"
                    case (false, .some): badge = "已保存"
                    case (false, nil): badge = "已完成"
                    }

                    // 后台预生成卡片缩略图，避免主线程同步高质量缩放 4K/5K 大图影响飞入起手帧
                    let cardSize = QuickPreviewGeometry.cardSize(for: outcome.pixelSize)
                    let thumbMaxPx = CGSize(
                        width: cardSize.width * max(outcome.backingScale, 2.0),
                        height: cardSize.height * max(outcome.backingScale, 2.0)
                    )
                    let outcomeImage = outcome.image
                    let preRenderedThumb = await Task.detached(priority: .userInitiated) {
                        QuickPreviewPresenter.makeThumbnail(outcomeImage, maxPixelSize: thumbMaxPx)
                    }.value

                    let payload = QuickPreviewPayload(
                        image: outcome.image,
                        pngData: outcome.pngData,
                        backingScale: outcome.backingScale,
                        pixelSize: outcome.pixelSize,
                        statusBadge: badge,
                        savedFileURL: outcome.savedFileURL,
                        fileNameTemplate: fileNameTemplate,
                        canAnnotate: true,
                        preRenderedThumbnail: preRenderedThumb
                    )

                    QuickPreviewPresenter.shared.show(
                        payload: payload,
                        sourceRectGlobal: sourceRectGlobal,
                        corner: previewCorner,
                        onAnnotate: { [weak self] in
                            self?.reopenForAnnotation(session: session)
                        },
                        onPin: { [weak self] in
                            guard let self else { return }
                            guard let snap = session.snapshot() else {
                                self.showSessionUnavailableToast()
                                return
                            }
                            self.handlePin(snapshot: snap, document: session.document)
                        },
                        onSave: {
                            Self.saveWithFeedback(
                                pngData: outcome.pngData,
                                directory: saveDirectory,
                                template: fileNameTemplate,
                                pixelSize: outcome.pixelSize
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
                AppLogger.export.error("导出截图失败：\(error.localizedDescription, privacy: .public)")
                HUDToastPresenter.shared.show(
                    icon: "exclamationmark.triangle.fill",
                    title: "导出失败",
                    subtitle: error.localizedDescription
                )
            }
        }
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

    /// 从预览卡片 / 贴图保存文件；失败时弹出提示（以前静默失败，用户以为已保存）
    private static func saveWithFeedback(
        pngData: Data,
        directory: URL,
        template: String,
        pixelSize: CGSize
    ) -> URL? {
        do {
            return try ExportService.saveToFile(
                pngData: pngData,
                directory: directory,
                template: template,
                pixelSize: pixelSize
            )
        } catch {
            AppLogger.export.error("保存截图失败：\(error.localizedDescription, privacy: .public)")
            HUDToastPresenter.shared.show(
                icon: "exclamationmark.triangle.fill",
                title: "保存失败",
                subtitle: error.localizedDescription
            )
            return nil
        }
    }
}
