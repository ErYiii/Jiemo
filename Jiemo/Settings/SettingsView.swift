import AppKit
import KeyboardShortcuts
import SwiftUI

/// 截墨偏好设置窗口（常规 / 快捷键 / 外观与速查 / 关于）
struct SettingsView: View {

    @Bindable var preferences: PreferencesStore

    var body: some View {
        TabView {
            GeneralSettingsTab(preferences: preferences)
                .tabItem {
                    Label("常规", systemImage: "gearshape")
                }

            ShortcutsSettingsTab()
                .tabItem {
                    Label("快捷键", systemImage: "command")
                }

            StyleAndCheatsheetTab(preferences: preferences)
                .tabItem {
                    Label("外观与速查", systemImage: "sparkles")
                }

            AboutSettingsTab()
                .tabItem {
                    Label("关于", systemImage: "info.circle")
                }
        }
        .frame(width: 520, height: 470)
    }
}

// MARK: - 常规设置（精简聚焦高频核心选项）

private struct GeneralSettingsTab: View {

    @Bindable var preferences: PreferencesStore

    private var fileNamePreview: String {
        ExportService.makeFileName(
            template: preferences.fileNameTemplate,
            pixelSize: CGSize(width: 1440, height: 900)
        )
    }

    var body: some View {
        Form {
            Section("截图体验") {
                Picker("框选松手后", selection: $preferences.workflowMode) {
                    ForEach(CaptureWorkflowMode.allCases) { mode in
                        Text(mode.shortTitle).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text(preferences.workflowMode.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("截图后显示预览卡片（悬停可标注 / 贴图 / 保存，可直接拖出）", isOn: $preferences.showQuickPreviewCard)

                if preferences.showQuickPreviewCard {
                    Picker("卡片位置", selection: $preferences.quickPreviewCorner) {
                        ForEach(QuickPreviewCorner.allCases) { corner in
                            Text(corner.title).tag(corner)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                if !preferences.showQuickPreviewCard {
                    Toggle("完成时显示轻量底部提示胶囊", isOn: $preferences.showToastFeedback)
                }

                Toggle("默认显示像素放大镜（平时按 L 可随时开关）", isOn: $preferences.showMagnifier)

                Toggle("元素级捕获：悬停高亮按钮等控件，单击精确截取", isOn: $preferences.enableElementSnap)
                    .onChange(of: preferences.enableElementSnap) { _, enabled in
                        // 打开开关时立刻申请辅助功能权限，避免用户以为功能失效
                        if enabled { _ = ElementSnapper.requestAuthorizationIfNeeded() }
                    }

                if preferences.enableElementSnap {
                    // 授权状态会被系统随时改变（用户去系统设置里勾选/取消），
                    // 只在 body 里读一次会一直显示旧状态，必须监听激活通知实时刷新。
                    AccessibilityStatusRow()
                }

                Text("元素级捕获需要「辅助功能」权限；不可用时自动回退到窗口吸附。按住 ⌘ 可临时关闭。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("截图历史与贴图") {
                Picker("历史保留张数", selection: $preferences.historyLimit) {
                    Text("20 张").tag(20)
                    Text("50 张").tag(50)
                    Text("100 张").tag(100)
                    Text("200 张").tag(200)
                }

                Toggle("重启后恢复贴图位置与大小", isOn: $preferences.persistPins)

                Text("贴图右键可开启鼠标穿透；穿透后请用菜单栏「关闭全部贴图」收回。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("导出格式") {
                Picker("默认图片格式", selection: $preferences.exportFormat) {
                    ForEach(ExportFormat.allCases) { format in
                        Text(format.title).tag(format)
                    }
                }

                if preferences.exportFormat.supportsQuality {
                    Slider(
                        value: Binding(
                            get: { preferences.exportQuality },
                            set: { preferences.exportQuality = ExportFormat.clampQuality($0) }
                        ),
                        in: 0.5...1.0,
                        step: 0.05
                    ) {
                        Text("压缩质量")
                    }
                    Text("当前质量 \(Int((preferences.exportQuality * 100).rounded()))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let note = preferences.exportFormat.transparencyNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text("工具条上的「另存为…」可单次指定路径与格式，不改变这里的默认设置。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("延时截图") {
                Picker("倒计时", selection: $preferences.delayedCaptureDuration) {
                    ForEach(DelayedCaptureService.availableDurations, id: \.self) { seconds in
                        Text("\(Int(seconds)) 秒").tag(seconds)
                    }
                }
                Text("倒计时期间可移动鼠标摆好画面，按 Esc 取消。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("保存与文件命名") {
                Picker("默认输出", selection: $preferences.defaultExportAction) {
                    ForEach(DefaultExportAction.allCases) { action in
                        Text(action.title).tag(action)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Picker("图片色彩", selection: $preferences.exportColorProfile) {
                        ForEach(ExportColorProfile.allCases) { profile in
                            Text(profile.title).tag(profile)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(preferences.exportColorProfile.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                LabeledContent("保存目录") {
                    HStack(spacing: 6) {
                        Text(preferences.saveDirectoryURL.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 195, alignment: .trailing)

                        Button("更改…") {
                            preferences.chooseSaveDirectory()
                        }

                        Button {
                            NSWorkspace.shared.open(preferences.saveDirectoryURL)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .help("在访达中打开保存目录")
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("命名格式") {
                        TextField("截墨_{datetime}", text: $preferences.fileNameTemplate)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 240)
                    }

                    HStack(spacing: 6) {
                        ForEach(PreferencesStore.fileNameTemplatePresets, id: \.template) { preset in
                            Button(preset.title) {
                                preferences.fileNameTemplate = preset.template
                            }
                            .controlSize(.small)
                        }
                        Spacer()
                    }

                    Text("预览：\(fileNamePreview)    可用变量：{date} {time} {datetime} {width} {height}")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Section("应用") {
                Picker("界面主题", selection: $preferences.appearanceMode) {
                    ForEach(AppAppearanceMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                HStack(spacing: 20) {
                    Toggle("开机自动启动", isOn: Binding(
                        get: { preferences.launchAtLogin },
                        set: { preferences.setLaunchAtLogin($0) }
                    ))
                    Toggle("完成提示音", isOn: $preferences.playCaptureSound)
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 全局快捷键设置

private struct ShortcutsSettingsTab: View {
    var body: some View {
        Form {
            Section("全局截图快捷键") {
                KeyboardShortcuts.Recorder("区域截图（按默认工作流）", name: .captureRegion)
                KeyboardShortcuts.Recorder("区域截图并直接标注", name: .captureRegionAndAnnotate)
                KeyboardShortcuts.Recorder("全屏截图（当前鼠标屏）", name: .captureFullScreen)
                KeyboardShortcuts.Recorder("重截上次区域", name: .captureLastRegion)
                KeyboardShortcuts.Recorder("长截图（滚动拼接）", name: .captureScrolling)
                KeyboardShortcuts.Recorder("截图并钉图", name: .captureAndPin)
                KeyboardShortcuts.Recorder("贴图上次截图", name: .pinLastCapture)
                KeyboardShortcuts.Recorder("延时截图", name: .delayedCapture)
            }

            Section("一键切换顺手方案") {
                HStack(spacing: 8) {
                    Button("默认（⌃⇧A / E）") {
                        KeyboardShortcuts.reset(
                            .captureRegion,
                            .captureRegionAndAnnotate,
                            .captureFullScreen,
                            .captureLastRegion,
                            .captureScrolling,
                            .captureAndPin,
                            .pinLastCapture,
                            .delayedCapture
                        )
                    }

                    Button("轻快（⌥A / E）") {
                        KeyboardShortcuts.setShortcut(.init(.a, modifiers: [.option]), for: .captureRegion)
                        KeyboardShortcuts.setShortcut(.init(.e, modifiers: [.option]), for: .captureRegionAndAnnotate)
                        KeyboardShortcuts.setShortcut(.init(.f, modifiers: [.option]), for: .captureFullScreen)
                        KeyboardShortcuts.setShortcut(.init(.r, modifiers: [.option]), for: .captureLastRegion)
                        KeyboardShortcuts.setShortcut(.init(.l, modifiers: [.option]), for: .captureScrolling)
                        KeyboardShortcuts.setShortcut(.init(.p, modifiers: [.option]), for: .captureAndPin)
                        KeyboardShortcuts.setShortcut(.init(.v, modifiers: [.option]), for: .pinLastCapture)
                        KeyboardShortcuts.setShortcut(.init(.d, modifiers: [.option]), for: .delayedCapture)
                    }

                    Button("经典（⌥⌘A / E）") {
                        KeyboardShortcuts.setShortcut(.init(.a, modifiers: [.option, .command]), for: .captureRegion)
                        KeyboardShortcuts.setShortcut(.init(.e, modifiers: [.option, .command]), for: .captureRegionAndAnnotate)
                        KeyboardShortcuts.setShortcut(.init(.f, modifiers: [.option, .command]), for: .captureFullScreen)
                        KeyboardShortcuts.setShortcut(.init(.r, modifiers: [.option, .command]), for: .captureLastRegion)
                        KeyboardShortcuts.setShortcut(.init(.l, modifiers: [.option, .command]), for: .captureScrolling)
                        KeyboardShortcuts.setShortcut(.init(.p, modifiers: [.option, .command]), for: .captureAndPin)
                        KeyboardShortcuts.setShortcut(.init(.v, modifiers: [.option, .command]), for: .pinLastCapture)
                        KeyboardShortcuts.setShortcut(.init(.d, modifiers: [.option, .command]), for: .delayedCapture)
                    }
                }

                Text("小技巧：极速复制模式下按住 ⌥ 松手可直接进入原地标注；原地标注模式下按住 ⌘ 松手可直接复制。框好选区后按 ⌘L 可转为长截图。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 默认外观与高频快捷键速查

private struct StyleAndCheatsheetTab: View {

    @Bindable var preferences: PreferencesStore

    private let quickTips: [(keys: String, desc: String)] = [
        ("L / C / ⇧C", "随时开关放大镜 / 复制 HEX / 复制 RGB"),
        ("⇧ / ⌥ / 空格 + 拖动", "锁正方形 / 中心对称拉框 / 框选时平移选区"),
        ("方向键 / ⌥ + 方向键", "微调选区位置或宽高（加 ⇧ 每次 10pt）"),
        ("⌘A / ⌘D / Tab / ⌘Z", "全选屏幕 / 复制标注 / 切换标注 / 撤销"),
        ("R O A P H T M N S（或 1~9）", "原地切换 9 种标注工具（滚轮实时调粗细）"),
        ("B / ⌘P / ⌘S / 回车", "实时开关 macOS 外观 / 贴图置顶 / 保存 / 复制")
    ]

    var body: some View {
        Form {
            Section("默认标注画笔") {
                LabeledContent("主标色") {
                    HStack(spacing: 6) {
                        ForEach(AnnotationColor.palette, id: \.self) { color in
                            let selected = color.hexString.caseInsensitiveCompare(preferences.defaultColorHex) == .orderedSame
                            Button {
                                preferences.defaultColorHex = color.hexString
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(color.swiftUIColor)
                                        .frame(width: 16, height: 16)
                                        .overlay {
                                            Circle().strokeBorder(.primary.opacity(0.24), lineWidth: 0.75)
                                        }
                                    if selected {
                                        Circle()
                                            .strokeBorder(Color.accentColor, lineWidth: 2)
                                            .frame(width: 22, height: 22)
                                    }
                                }
                                .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                LabeledContent("线条粗细") {
                    Picker("", selection: $preferences.defaultLineWidth) {
                        ForEach(AnnotationStyle.lineWidthPresets, id: \.self) { width in
                            let label = width.truncatingRemainder(dividingBy: 1) == 0
                                ? "\(Int(width)) pt"
                                : String(format: "%.1f pt", width)
                            Text(label).tag(Double(width))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }
            }

            Section("macOS 外观默认值（截图时按 B 实时开关并可「设为默认」）") {
                HStack(spacing: 12) {
                    BeautifyCompactPreview(config: preferences.defaultBeautifyConfig)
                        .frame(width: 140, height: 84)

                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("默认开启外观", isOn: $preferences.defaultBeautifyEnabled)
                        Picker("壁纸", selection: $preferences.defaultBeautifyBackground) {
                            ForEach(BeautifyBackgroundPreset.allCases) { preset in
                                Text(preset.title).tag(preset)
                            }
                        }
                        .controlSize(.small)

                        HStack(spacing: 12) {
                            Toggle("标题栏", isOn: $preferences.defaultBeautifyHeader)
                            Toggle("投影", isOn: $preferences.defaultBeautifyShadowEnabled)
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section("高频快捷键速查") {
                ForEach(quickTips, id: \.keys) { tip in
                    HStack {
                        Text(tip.desc)
                            .font(.caption)
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(tip.keys)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.primary.opacity(0.07), in: .rect(cornerRadius: 4))
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// 紧凑型 macOS 外观迷你实时预览
private struct BeautifyCompactPreview: View {
    let config: BeautifyConfig

    var body: some View {
        ZStack {
            if config.background == .transparent {
                RoundedRectangle(cornerRadius: 8)
                    .fill(.quaternary.opacity(0.55))
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(
                        LinearGradient(
                            colors: config.background.gradientColors.map(\.swiftUIColor),
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            }

            VStack(spacing: 0) {
                if config.showWindowHeader {
                    HStack(spacing: 3) {
                        Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 5, height: 5)
                        Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 5, height: 5)
                        Circle().fill(Color(red: 0.15, green: 0.79, blue: 0.25)).frame(width: 5, height: 5)
                        Spacer()
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 12)
                    .background(config.darkWindowHeader ? Color(white: 0.18) : Color(white: 0.94))
                }

                Color(white: config.darkWindowHeader ? 0.13 : 0.99)
                    .frame(height: 36)
            }
            .frame(width: 96)
            .clipShape(.rect(cornerRadius: config.cornerRadius * 0.45))
            .shadow(
                color: config.shadowEnabled ? .black.opacity(0.32) : .clear,
                radius: config.shadowEnabled ? 7 : 0,
                x: 0,
                y: config.shadowEnabled ? 3 : 0
            )
            .padding(max(4, config.padding * 0.25))
        }
        .animation(.easeOut(duration: 0.14), value: config)
    }
}

// MARK: - 关于（版本、隐私、诊断、许可证）

private struct AboutSettingsTab: View {

    @State private var showsNotices = false
    @State private var didCopyDiagnostics = false

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("截墨 · Jiemo")
                            .font(.system(size: 15, weight: .semibold))
                        Text("版本 \(AppInfo.displayVersion)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text("免费开源 · MIT 许可证")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 6) {
                        Button("检查更新…") { AppInfo.open(AppInfo.releasesURL) }
                        Button("反馈问题…") { AppInfo.open(AppInfo.newIssueURL) }
                    }
                    .controlSize(.small)
                }
            }

            Section("隐私") {
                Label("不联网：没有任何网络请求，检查更新也只是在浏览器里打开发布页", systemImage: "wifi.slash")
                Label("不收集：没有统计、崩溃上报和账号，截图只在剪贴板和你选的文件夹里", systemImage: "hand.raised")
                Button("阅读完整隐私说明") { AppInfo.open(AppInfo.privacyURL) }
                    .buttonStyle(.link)
            }
            .font(.caption)

            Section("诊断信息") {
                Text(AppInfo.diagnosticsText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                HStack {
                    Text("反馈问题时附上这段信息，能更快定位原因（不包含任何截图内容）")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button(didCopyDiagnostics ? "已复制" : "复制") {
                        AppInfo.copyDiagnostics()
                        didCopyDiagnostics = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            didCopyDiagnostics = false
                        }
                    }
                    .controlSize(.small)
                }
            }

            Section("许可与声明") {
                HStack(spacing: 14) {
                    Button("MIT 许可证") { AppInfo.open(AppInfo.licenseURL) }
                    Button("第三方声明") { showsNotices = true }
                    Button("项目主页") { AppInfo.open(AppInfo.repositoryURL) }
                }
                .buttonStyle(.link)
                Text("本软件按“原样”提供，不附带任何明示或暗示的担保。截图与打码结果请在分享前自行核对；对截图内容的使用由使用者自行负责。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showsNotices) {
            ThirdPartyNoticesView { showsNotices = false }
        }
    }
}

/// 第三方开源软件版权声明（随 App 分发，满足 MIT 许可证的署名要求）
private struct ThirdPartyNoticesView: View {

    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                Text(AppInfo.thirdPartyNotices)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            Divider()
            HStack {
                Spacer()
                Button("完成", action: onClose)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 480, height: 380)
    }
}

// MARK: - 辅助功能授权状态

/// 实时反映「辅助功能」授权状态
///
/// 系统授权是在 App 之外变更的（用户去系统设置勾选），只读一次必然显示旧值。
/// 这里在窗口激活 / 定时器触发时重新检测，授权完成后无需重启 App 就能看到绿勾。
private struct AccessibilityStatusRow: View {

    @State private var isAuthorized = ElementSnapper.isAuthorized
    @State private var justGranted = false

    private let timer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: isAuthorized ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(isAuthorized ? .green : .orange)
            Text(isAuthorized
                 ? (justGranted ? "已授权，元素捕获即刻生效" : "辅助功能已授权")
                 : "尚未授权，元素捕获不会生效")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !isAuthorized {
                Button("去授权") {
                    _ = ElementSnapper.requestAuthorizationIfNeeded()
                    PermissionService.openAccessibilitySettings()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
        .onReceive(timer) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification
        )) { _ in refresh() }
        .task { refresh() }
    }

    private func refresh() {
        let now = ElementSnapper.isAuthorized
        guard now != isAuthorized else { return }
        isAuthorized = now
        if now {
            justGranted = true
            AppLogger.capture.info("辅助功能授权状态变化：已授权")
        }
    }
}
