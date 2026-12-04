import AppKit
import ImageIO
import KeyboardShortcuts
import SwiftUI

/// 截墨应用委托：管理菜单栏常驻、全局快捷键、权限引导与设置窗口
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private let preferences = PreferencesStore.shared
    private var menuController: StatusBarMenuController?
    private var captureCoordinator: CaptureCoordinator?
    private var settingsWindow: NSWindow?
    private var permissionWindow: NSWindow?
    private var historyWindow: NSWindow?
    private var defaultCenterObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var permissionWindowCloseObserver: NSObjectProtocol?

    /// 避免在单元测试宿主启动时触发菜单栏、全局快捷键或系统弹窗副作用
    private var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !isRunningTests else {
            AppLogger.app.debug("检测到单元测试环境，跳过常驻 UI 与全局快捷键初始化")
            return
        }

        // 记录启动时的授权状态：运行中才授权时需要重启才能生效
        _ = PermissionService.grantedAtLaunch

        // 确保作为纯菜单栏常驻应用运行，不占用 Dock 图标，并同步外观主题
        NSApp.setActivationPolicy(.accessory)
        preferences.applyAppearance()

        // 安装位置与多副本检查必须在注册快捷键之前：
        // 从 DMG / 下载文件夹运行时引导移到「应用程序」；已有实例在运行时避免两个进程抢快捷键
        if InstallLocationService.moveToApplicationsIfNeeded() {
            return
        }
        if InstallLocationService.resolveDuplicateInstance() {
            NSApp.terminate(nil)
            return
        }

        let coordinator = CaptureCoordinator(preferences: preferences)
        coordinator.onRequestPermissionGuide = { [weak self] in
            self?.showPermissionGuideWindow()
        }
        captureCoordinator = coordinator

        setupMenuBar(coordinator: coordinator)
        registerGlobalShortcuts(coordinator: coordinator)
        observeDisplayChanges(coordinator: coordinator)

        // 本地数据维护：历史失效记录清理 + 贴图跨重启恢复
        if preferences.persistPins {
            restorePinnedSnapshots()
        }

        // 后台预热 ScreenCaptureKit 元数据，降低首次按快捷键延迟
        Task {
            await CaptureService.shared.prewarm()
        }

        // 首次启动无屏幕录制权限时主动弹出清晰引导；已授权则提示一次“已就绪”
        if !PermissionService.hasScreenCapturePermission() {
            showPermissionGuideWindow()
        } else {
            showReadyHintOnce()
        }

        // 元素级捕获已开启但缺辅助功能权限时，启动即发起一次系统登记，
        // 让「辅助功能」列表里出现当前这个签名版本的截墨，而不是只有历史条目。
        if preferences.enableElementSnap, !ElementSnapper.isAuthorized {
            _ = ElementSnapper.requestAuthorizationIfNeeded()
            AppLogger.capture.info("启动时请求辅助功能授权（元素级捕获已开启）")
        }

        AppLogger.app.info("截墨（Jiemo）启动完成")
    }

    /// 截墨已在运行时再次从访达或启动台打开：打开设置窗口
    ///
    /// 刘海屏或菜单栏图标过多时，截墨的图标可能被系统隐藏，这是用户找回入口的唯一途径。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !isRunningTests else { return false }
        showSettingsWindow()
        return false
    }

    /// 首次在已授权状态下启动（通常是刚授权并重启）时提示一次，告诉用户怎么开始
    private func showReadyHintOnce() {
        let key = "onboarding.didShowReadyHint"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        let shortcut = KeyboardShortcuts.Name.captureRegionDisplay
        HUDToastPresenter.shared.show(
            icon: "checkmark.circle.fill",
            title: "截墨已就绪",
            subtitle: shortcut.map { "按 \($0) 开始截图" } ?? "从菜单栏图标开始截图",
            duration: 3.5
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 刚复制的截图若仍以“承诺”形式挂在剪贴板上，退出前换成实际数据
        PromisedPasteboardWriter.resolveAllBeforeTermination()
        for token in defaultCenterObservers {
            NotificationCenter.default.removeObserver(token)
        }
        defaultCenterObservers.removeAll()
        if let closeToken = permissionWindowCloseObserver {
            NotificationCenter.default.removeObserver(closeToken)
            permissionWindowCloseObserver = nil
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            workspaceCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()
    }

    private func setupMenuBar(coordinator: CaptureCoordinator) {
        let controller = StatusBarMenuController(preferences: preferences)
        controller.onCaptureRegion = { [weak coordinator] in
            coordinator?.startRegionCapture(waitForMenuDismiss: true)
        }
        controller.onCaptureRegionAndAnnotate = { [weak coordinator] in
            coordinator?.startRegionCapture(forceAnnotateInPlace: true, waitForMenuDismiss: true)
        }
        controller.onCaptureFullScreen = { [weak coordinator] in
            coordinator?.startFullScreenCapture(waitForMenuDismiss: true)
        }
        controller.onCaptureLastRegion = { [weak coordinator] in
            coordinator?.startLastRegionCapture(waitForMenuDismiss: true)
        }
        controller.onCaptureScrolling = { [weak coordinator] in
            coordinator?.startScrollCapture(waitForMenuDismiss: true)
        }
        controller.onCancelScrollCapture = { [weak coordinator] in
            coordinator?.cancelScrollCapture()
        }
        controller.isScrollCapturing = { [weak coordinator] in
            coordinator?.isScrollCapturing ?? false
        }
        controller.onAnnotateLastCapture = { [weak coordinator] in
            coordinator?.annotateLastCapture()
        }
        controller.onPinLastCapture = { [weak coordinator] in
            coordinator?.pinLastCapture()
        }
        controller.hasLastEditableSession = { [weak coordinator] in
            coordinator?.hasLastEditableSession ?? false
        }
        controller.onCaptureAndPin = { [weak coordinator] in
            coordinator?.startRegionCapture(pinAfterSelection: true)
        }
        controller.onDelayedCapture = { [weak coordinator] in
            coordinator?.startDelayedCapture()
        }
        controller.onPinClipboardImage = { [weak coordinator] in
            coordinator?.pinClipboardImage()
        }
        controller.onOpenHistory = { [weak self] in
            self?.showHistoryWindow()
        }
        controller.onOpenPermissionGuide = { [weak self] in
            self?.showPermissionGuideWindow()
        }
        controller.onOpenSettings = { [weak self] in
            self?.showSettingsWindow()
        }
        controller.onQuit = {
            NSApp.terminate(nil)
        }
        menuController = controller
    }

    /// 注册全局快捷键：按下即触发
    ///
    /// 以前用 onKeyUp，要等手指松开才开始截屏，白白多出一次按键停留（通常 80~120ms）；
    /// Carbon 全局热键按住不会连发，按下触发是安全的。
    private func registerGlobalShortcuts(coordinator: CaptureCoordinator) {
        KeyboardShortcuts.onKeyDown(for: .captureRegion) { [weak coordinator] in
            AppLogger.app.info("全局快捷键触发：区域截图")
            coordinator?.startRegionCapture()
        }

        KeyboardShortcuts.onKeyDown(for: .captureRegionAndAnnotate) { [weak coordinator] in
            AppLogger.app.info("全局快捷键触发：区域截图并标注")
            coordinator?.startRegionCapture(forceAnnotateInPlace: true)
        }

        KeyboardShortcuts.onKeyDown(for: .captureFullScreen) { [weak coordinator] in
            AppLogger.app.info("全局快捷键触发：全屏截图")
            coordinator?.startFullScreenCapture()
        }

        KeyboardShortcuts.onKeyDown(for: .captureLastRegion) { [weak coordinator] in
            AppLogger.app.info("全局快捷键触发：重截上次区域")
            coordinator?.startLastRegionCapture()
        }

        KeyboardShortcuts.onKeyDown(for: .captureScrolling) { [weak coordinator] in
            AppLogger.app.info("全局快捷键触发：长截图")
            coordinator?.startScrollCapture()
        }

        KeyboardShortcuts.onKeyDown(for: .captureAndPin) { [weak coordinator] in
            AppLogger.app.info("全局快捷键触发：截图并钉图")
            coordinator?.startRegionCapture(pinAfterSelection: true)
        }

        KeyboardShortcuts.onKeyDown(for: .pinLastCapture) { [weak coordinator] in
            AppLogger.app.info("全局快捷键触发：贴图上次截图")
            coordinator?.pinLastCapture()
        }

        KeyboardShortcuts.onKeyDown(for: .delayedCapture) { [weak coordinator] in
            AppLogger.app.info("全局快捷键触发：延时截图")
            coordinator?.startDelayedCapture()
        }
    }

    private func observeDisplayChanges(coordinator: CaptureCoordinator) {
        let displayObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak coordinator] _ in
            AppLogger.capture.info("检测到显示器参数变化，刷新截屏缓存")
            MainActor.assumeIsolated {
                DelayedCaptureService.shared.cancel()
                coordinator?.cancelActiveSession(reason: "显示器配置变化")
            }
            Task {
                await CaptureService.shared.invalidateCache()
                await CaptureService.shared.prewarm()
            }
        }
        defaultCenterObservers.append(displayObserver)

        // 睡眠 / 锁屏 / 切换用户：关闭覆盖层，避免唤醒后一块冻结的旧画面挡在桌面上
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ] {
            let token = workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak coordinator] _ in
                MainActor.assumeIsolated {
                    DelayedCaptureService.shared.cancel()
                    coordinator?.cancelActiveSession(reason: "系统睡眠或锁屏")
                }
            }
            workspaceObservers.append(token)
        }

        // 唤醒后重新预热：顺带让到期的系统隐私提醒在此刻弹出，而不是截图时
        let wakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task {
                await CaptureService.shared.invalidateCache()
                await CaptureService.shared.prewarm()
            }
        }
        workspaceObservers.append(wakeObserver)
    }

    // MARK: - 本地数据恢复

    /// 启动时恢复上次退出前的贴图（FR-015）
    private func restorePinnedSnapshots() {
        let store = PinPersistenceStore.shared
        for snapshot in store.validSnapshots() {
            guard let data = try? Data(contentsOf: store.imageURL(for: snapshot)),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                store.remove(id: snapshot.id)
                continue
            }
            let panel = PinnedScreenshotWindow(
                id: snapshot.id,
                image: image,
                pngData: data,
                backingScale: 2.0,
                initialOrigin: snapshot.origin,
                anchorRect: nil,
                onReannotate: { [weak self] in
                    self?.captureCoordinator?.pinLastCapture()
                },
                onSave: { [weak self] _, saveData, completion in
                    guard let self else { completion(nil); return }
                    let url = self.preferences.saveDirectoryURL.appendingPathComponent(
                        ExportService.makeFileName(
                            template: self.preferences.fileNameTemplate,
                            pixelSize: CGSize(width: image.width, height: image.height)
                        )
                    )
                    do {
                        try saveData.write(to: url, options: .atomic)
                        completion(url)
                    } catch {
                        completion(nil)
                    }
                },
                onClose: {
                    // 恢复出来的贴图必须真正能关：以前这里传空闭包，
                    // 导致双击 / Esc 都走 onCloseCallback 却什么都不做，窗口永远消不掉。
                    // close(id:) 内部会 teardown(notifyClosed: true)，进而触发 onClosed 清理持久化记录。
                    PinWindowManager.shared.close(id: snapshot.id)
                },
                onCloseAll: {
                    PinWindowManager.shared.closeAll()
                },
                onClosed: { [weak self] in
                    self?.captureCoordinator?.removePinPersistence(id: snapshot.id)
                }
            )
            // 恢复到退出前的精确尺寸与位置（init 的默认 72% 适配只用于新贴图）
            panel.setFrame(NSRect(origin: snapshot.origin, size: snapshot.size), display: false)
            panel.alphaValue = CGFloat(snapshot.opacity)
            panel.ignoresMouseEvents = snapshot.ignoresMouseEvents
            panel.orderFrontRegardless()
            // 通过 PinWindowManager 统一托管，保证「关闭全部贴图」能覆盖恢复出来的窗口
            PinWindowManager.shared.adopt(panel)
        }
    }

    // MARK: - 独立窗口管理（设置页、历史与权限引导）

    /// 打开截图历史面板
    func showHistoryWindow() {
        if let existing = historyWindow {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }
        guard let coordinator = captureCoordinator else { return }
        let store = CaptureHistoryStore.shared
        let view = HistoryWindow(
            store: store,
            onAnnotate: { coordinator.annotateHistoryEntry($0) },
            onPin: { coordinator.pinHistoryEntry($0) },
            onCopy: { coordinator.copyHistoryEntry($0) },
            onSave: { coordinator.saveHistoryEntry($0) }
        )
        let hosting = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hosting)
        window.title = "截图历史"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        centerOnActiveScreen(window)
        historyWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func showSettingsWindow() {
        preferences.refreshLaunchAtLogin()
        if let existing = settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let hosting = NSHostingController(rootView: SettingsView(preferences: preferences))
        let window = NSWindow(contentViewController: hosting)
        window.title = "截墨设置"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        centerOnActiveScreen(window)

        settingsWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func showPermissionGuideWindow() {
        // 状态可能已变化（如从“未授权”变为“需要重启”），每次都按当前状态重建内容
        releasePermissionWindow()

        let view = PermissionGuideView { [weak self] in
            self?.releasePermissionWindow()
        }
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = .preferredContentSize

        let window = NSWindow(contentViewController: hosting)
        window.title = "截墨"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true

        // 先按 SwiftUI 实际尺寸定窗口大小，再居中，避免用初始尺寸计算导致偏上
        window.setContentSize(hosting.view.fittingSize)
        centerOnActiveScreen(window)

        // 用户点击红叉关闭时立即释放窗口与视图树，避免权限轮询任务在后台持续运行
        permissionWindowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.releasePermissionWindow(alreadyClosing: true)
            }
        }

        permissionWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func releasePermissionWindow(alreadyClosing: Bool = false) {
        if let token = permissionWindowCloseObserver {
            NotificationCenter.default.removeObserver(token)
            permissionWindowCloseObserver = nil
        }
        guard let existing = permissionWindow else { return }
        permissionWindow = nil
        if !alreadyClosing {
            existing.close()
        }
        existing.contentViewController = nil
    }

    /// 在鼠标所在屏幕的可见区域内精确居中（AppKit 的 center() 会刻意偏上）
    private func centerOnActiveScreen(_ window: NSWindow) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else {
            window.center()
            return
        }
        let size = window.frame.size
        let origin = NSPoint(
            x: (visible.midX - size.width / 2).rounded(),
            y: (visible.midY - size.height / 2).rounded()
        )
        window.setFrameOrigin(origin)
    }
}
