import AppKit
import KeyboardShortcuts

/// 菜单栏状态项与菜单构建控制器
@MainActor
final class StatusBarMenuController: NSObject, NSMenuDelegate {

    var onCaptureRegion: (() -> Void)?
    var onCaptureRegionAndAnnotate: (() -> Void)?
    var onCaptureFullScreen: (() -> Void)?
    var onCaptureLastRegion: (() -> Void)?
    var onCaptureScrolling: (() -> Void)?
    var onCancelScrollCapture: (() -> Void)?
    var isScrollCapturing: (() -> Bool)?
    var onAnnotateLastCapture: (() -> Void)?
    var onPinLastCapture: (() -> Void)?
    var onPinClipboardImage: (() -> Void)?
    var onCaptureAndPin: (() -> Void)?
    var onDelayedCapture: (() -> Void)?
    var onOpenHistory: (() -> Void)?
    var hasLastEditableSession: (() -> Bool)?
    var onOpenPermissionGuide: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onQuit: (() -> Void)?

    private let preferences: PreferencesStore
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()

    init(preferences: PreferencesStore) {
        self.preferences = preferences
        super.init()
        setupStatusItem()
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = AppIconFactory.makeMenuBarIcon()
            button.toolTip = "截墨"
        }
        // 关闭自动启用：否则只要菜单项有响应方法就永远可点，isEnabled = false 不生效
        // （例如没有上次截图时“重截上次区域”“标注上次截图”仍可点击）
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        statusItem = item
        rebuildMenu()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        if !PermissionService.hasScreenCapturePermission() {
            menu.addItem(makeItem(
                "授予屏幕录制权限…",
                symbol: "exclamationmark.triangle.fill",
                action: #selector(handlePermissionGuide)
            ))
            menu.addItem(.separator())
        } else if PermissionService.needsRelaunchToApply {
            menu.addItem(makeItem(
                "重启截墨以启用截图",
                symbol: "arrow.clockwise",
                action: #selector(handleRelaunch)
            ))
            menu.addItem(.separator())
        }

        let scrolling = isScrollCapturing?() ?? false
        // 截图（长截图进行中禁用互斥入口，避免冻结画面打断正在滚动的页面）
        menu.addItem(makeItem(
            preferences.workflowMode == .quickCopy ? "区域截图" : "区域截图并标注",
            symbol: "viewfinder",
            action: #selector(handleCaptureRegion),
            shortcut: .captureRegion,
            enabled: !scrolling
        ))
        // 原地标注模式下“区域截图”本身就会进入标注，这一项与上面重复，隐藏
        menu.addItem(makeItem(
            "区域截图并标注",
            symbol: "pencil.tip.crop.circle",
            action: #selector(handleCaptureRegionAndAnnotate),
            shortcut: .captureRegionAndAnnotate,
            enabled: !scrolling,
            hidden: preferences.workflowMode != .quickCopy
        ))
        menu.addItem(makeItem(
            "全屏截图",
            symbol: "macwindow",
            action: #selector(handleCaptureFullScreen),
            shortcut: .captureFullScreen,
            enabled: !scrolling
        ))
        menu.addItem(makeItem(
            "重截上次区域",
            symbol: "arrow.counterclockwise",
            action: #selector(handleCaptureLastRegion),
            shortcut: .captureLastRegion,
            enabled: !scrolling && preferences.lastCaptureRegion != nil
        ))
        menu.addItem(makeItem(
            scrolling ? "完成长截图" : "长截图",
            symbol: scrolling ? "checkmark.circle" : "rectangle.expand.vertical",
            action: #selector(handleCaptureScrolling),
            shortcut: .captureScrolling
        ))
        menu.addItem(makeItem(
            "截图并钉图",
            symbol: "pin.circle",
            action: #selector(handleCaptureAndPin),
            shortcut: .captureAndPin,
            enabled: !scrolling
        ))
        menu.addItem(makeItem(
            "延时截图",
            symbol: "timer",
            action: #selector(handleDelayedCapture),
            shortcut: .delayedCapture,
            enabled: !scrolling
        ))
        if scrolling {
            menu.addItem(makeItem(
                "取消长截图",
                symbol: "xmark.circle",
                action: #selector(handleCancelScrollCapture)
            ))
        }

        menu.addItem(.separator())

        // 最近一次截图
        let canEditLast = !scrolling && (hasLastEditableSession?() ?? false)
        menu.addItem(makeItem(
            "标注上次截图",
            symbol: "pencil.and.scribble",
            action: #selector(handleAnnotateLastCapture),
            enabled: canEditLast
        ))
        menu.addItem(makeItem(
            "贴图上次截图",
            symbol: "pin",
            action: #selector(handlePinLastCapture),
            shortcut: .pinLastCapture,
            enabled: canEditLast
        ))
        menu.addItem(makeItem(
            "剪贴板贴图",
            symbol: "paperclip",
            action: #selector(handlePinClipboardImage)
        ))
        menu.addItem(makeItem(
            "截图历史…",
            symbol: "clock.arrow.circlepath",
            action: #selector(handleOpenHistory)
        ))
        if PinWindowManager.shared.activeCount > 0 {
            menu.addItem(makeItem(
                "关闭全部贴图（\(PinWindowManager.shared.activeCount)）",
                symbol: "pin.slash",
                action: #selector(handleCloseAllPins)
            ))
        }

        menu.addItem(.separator())

        // 常用开关
        let quickCopyToggle = makeItem(
            "松手即复制",
            symbol: "bolt",
            action: #selector(handleToggleQuickCopy)
        )
        quickCopyToggle.state = preferences.workflowMode == .quickCopy ? .on : .off
        menu.addItem(quickCopyToggle)

        let previewCardToggle = makeItem(
            "截图后显示预览卡片",
            symbol: "rectangle.on.rectangle",
            action: #selector(handleToggleQuickPreviewCard)
        )
        previewCardToggle.state = preferences.showQuickPreviewCard ? .on : .off
        menu.addItem(previewCardToggle)

        menu.addItem(.separator())

        let settingsItem = makeItem("设置…", symbol: "gearshape", action: #selector(handleOpenSettings))
        settingsItem.keyEquivalent = ","
        menu.addItem(settingsItem)
        menu.addItem(makeItem("关于截墨", symbol: "info.circle", action: #selector(handleAbout)))
        // App 本身不联网，在浏览器中打开发布页由用户自行查看
        menu.addItem(makeItem("检查更新…", symbol: "arrow.down.circle", action: #selector(handleCheckForUpdates)))
        menu.addItem(makeItem("反馈问题…", symbol: "ladybug", action: #selector(handleReportIssue)))

        menu.addItem(.separator())

        let quitItem = makeItem("退出截墨", symbol: "power", action: #selector(handleQuit))
        quitItem.keyEquivalent = "q"
        menu.addItem(quitItem)
    }

    /// 构建带 SF Symbol 图标的菜单项；全局快捷键用系统原生方式右对齐显示，并随设置自动更新
    private func makeItem(
        _ title: String,
        symbol: String,
        action: Selector,
        shortcut: KeyboardShortcuts.Name? = nil,
        enabled: Bool = true,
        hidden: Bool = false
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        item.isEnabled = enabled
        item.isHidden = hidden
        if let shortcut {
            item.setShortcut(for: shortcut)
        }
        return item
    }

    @objc private func handleCaptureRegion() {
        onCaptureRegion?()
    }

    @objc private func handleCaptureRegionAndAnnotate() {
        onCaptureRegionAndAnnotate?()
    }

    @objc private func handleCaptureFullScreen() {
        onCaptureFullScreen?()
    }

    @objc private func handleCaptureLastRegion() {
        onCaptureLastRegion?()
    }

    @objc private func handleCaptureScrolling() {
        onCaptureScrolling?()
    }

    @objc private func handleCancelScrollCapture() {
        onCancelScrollCapture?()
    }

    @objc private func handleAnnotateLastCapture() {
        onAnnotateLastCapture?()
    }

    @objc private func handlePinLastCapture() {
        onPinLastCapture?()
    }

    @objc private func handleCaptureAndPin() { onCaptureAndPin?() }

    @objc private func handleDelayedCapture() { onDelayedCapture?() }

    @objc private func handlePinClipboardImage() { onPinClipboardImage?() }

    @objc private func handleOpenHistory() { onOpenHistory?() }

    @objc private func handleCloseAllPins() {
        PinWindowManager.shared.closeAll()
        PinPersistenceStore.shared.clearAll()
    }

    @objc private func handleToggleQuickCopy() {
        preferences.workflowMode = preferences.workflowMode == .quickCopy ? .annotateInPlace : .quickCopy
    }

    @objc private func handleToggleQuickPreviewCard() {
        preferences.showQuickPreviewCard.toggle()
    }

    @objc private func handleRelaunch() {
        PermissionService.relaunchApplication()
    }

    @objc private func handlePermissionGuide() {
        onOpenPermissionGuide?()
    }

    @objc private func handleOpenSettings() {
        onOpenSettings?()
    }

    @objc private func handleAbout() {
        NSApp.activate(ignoringOtherApps: true)
        let credits = NSMutableAttributedString(
            string: "macOS 截图与标注工具，完全离线运行。\n\n",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        let links: [(String, URL)] = [
            ("项目主页", AppInfo.repositoryURL),
            ("隐私说明", AppInfo.privacyURL),
            ("MIT 许可证", AppInfo.licenseURL)
        ]
        for (index, link) in links.enumerated() {
            if index > 0 {
                credits.append(NSAttributedString(string: "  ·  ", attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: NSColor.tertiaryLabelColor
                ]))
            }
            credits.append(NSAttributedString(string: link.0, attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .link: link.1
            ]))
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        credits.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: credits.length))

        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "截墨 · Jiemo",
            .applicationVersion: AppInfo.version,
            .version: AppInfo.build,
            .credits: credits
        ])
    }

    @objc private func handleCheckForUpdates() {
        AppInfo.open(AppInfo.releasesURL)
    }

    @objc private func handleReportIssue() {
        AppInfo.open(AppInfo.newIssueURL)
    }

    @objc private func handleQuit() {
        onQuit?()
    }
}
