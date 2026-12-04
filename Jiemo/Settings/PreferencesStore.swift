import AppKit
import Foundation
import Observation
import ServiceManagement

/// 应用外观主题模式（控制工具条、设置页、HUD 与引导页）
enum AppAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    @MainActor
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// 截图完成后预览卡片停靠的屏幕角落
enum QuickPreviewCorner: String, CaseIterable, Identifiable, Sendable {
    case bottomRight
    case bottomLeft
    case topRight
    case topLeft

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bottomRight: return "右下角"
        case .bottomLeft: return "左下角"
        case .topRight: return "右上角"
        case .topLeft: return "左上角"
        }
    }

    var isRight: Bool { self == .bottomRight || self == .topRight }
    var isBottom: Bool { self == .bottomRight || self == .bottomLeft }
}

/// 框选松手后的默认交互工作流
enum CaptureWorkflowMode: String, CaseIterable, Identifiable, Sendable {
    /// 极速复制模式：松手立刻复制到剪贴板并弹出悬浮快捷卡片，随时一键二次标注或贴图
    case quickCopy
    /// 原地标注模式：松手停留在选区并弹出标注工具条，回车或双击立即完成
    case annotateInPlace

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quickCopy: return "松手立即复制（极速模式）"
        case .annotateInPlace: return "框选后原地标注"
        }
    }

    var shortTitle: String {
        switch self {
        case .quickCopy: return "极速复制"
        case .annotateInPlace: return "原地标注"
        }
    }

    var summary: String {
        switch self {
        case .quickCopy:
            return "框选松手瞬间复制并关闭覆盖层；按住 ⌥ 松手或点右下角悬浮卡片可随时标注。"
        case .annotateInPlace:
            return "框选松手即弹出工具条原地标注；按住 ⌘ 松手可跳过工具条直接复制。"
        }
    }
}

/// 截图完成后（回车 / 双击 / 点击完成）的默认输出行为
enum DefaultExportAction: String, CaseIterable, Identifiable, Sendable {
    case copyOnly
    case saveOnly
    case copyAndSave

    var id: String { rawValue }

    var title: String {
        switch self {
        case .copyOnly: return "仅复制到剪贴板"
        case .saveOnly: return "仅保存到文件"
        case .copyAndSave: return "同时复制并保存"
        }
    }

    var confirmButtonTitle: String {
        switch self {
        case .copyOnly: return "复制"
        case .saveOnly: return "保存"
        case .copyAndSave: return "复制并存"
        }
    }
}

/// 导出图片的色彩配置
///
/// MacBook 内建屏等广色域屏幕的截图原生是 Display P3。发到微信、Windows、部分浏览器等
/// 不做色彩管理的环境时，P3 数值会被当成 sRGB 解读，颜色明显发灰、偏淡。
/// 默认转换为通用的 sRGB，保证到哪里看都和屏幕上一致。
enum ExportColorProfile: String, CaseIterable, Identifiable, Sendable {
    /// 转换为 sRGB（推荐，跨设备、跨软件颜色一致）
    case sRGB
    /// 保留显示器原生色彩（如 Display P3，适合设计取色等专业场景）
    case native

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sRGB: return "sRGB（推荐）"
        case .native: return "显示器原生"
        }
    }

    var summary: String {
        switch self {
        case .sRGB: return "转换为通用 sRGB，发到微信、Windows、网页时颜色与屏幕一致。"
        case .native: return "保留显示器色彩配置（如 Display P3），不做转换；部分软件里可能发灰。"
        }
    }

    /// 导出目标色彩空间（nil 表示沿用截图原生色彩空间）
    var outputColorSpace: CGColorSpace? {
        switch self {
        case .sRGB: return ExportService.sRGBColorSpace
        case .native: return nil
        }
    }
}

    /// 是否启用元素级捕获（AXUIElement 命中界面元素；失败时自动回退）
    var enableElementSnap: Bool {
        didSet { defaults.set(enableElementSnap, forKey: Keys.enableElementSnap) }
    }

    /// 截图历史保留条数（1...500，默认 50）
    var historyLimit: Int {
        didSet { defaults.set(historyLimit, forKey: Keys.historyLimit) }
    }

    /// 默认保存/另存为的图片格式
    var exportFormat: ExportFormat {
        didSet { defaults.set(exportFormat.rawValue, forKey: Keys.exportFormat) }
    }

    /// 有损格式的质量档位（0.5...1.0）
    var exportQuality: Double {
        didSet { defaults.set(exportQuality, forKey: Keys.exportQuality) }
    }

    /// 延时截图的倒计时秒数（3 / 5 / 10）
    var delayedCaptureDuration: TimeInterval {
        didSet { defaults.set(delayedCaptureDuration, forKey: Keys.delayedCaptureDuration) }
    }

    /// 是否跨应用重启恢复贴图
    var persistPins: Bool {
        didSet { defaults.set(persistPins, forKey: Keys.persistPins) }
    }

    /// 上次截图区域的持久化快照，用于“重截上次区域”
    struct LastCaptureRegion: Codable, Equatable, Sendable {
    let displayID: UInt32
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    var rect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    init(displayID: UInt32, rect: CGRect) {
        self.displayID = displayID
        self.x = rect.origin.x
        self.y = rect.origin.y
        self.width = rect.size.width
        self.height = rect.size.height
    }
}

/// 截墨全局偏好存储（本地 UserDefaults，完全离线）
@Observable
@MainActor
final class PreferencesStore {

    static let shared = PreferencesStore()

    /// 常用保存文件命名模板预设
    static let fileNameTemplatePresets: [(title: String, template: String)] = [
        ("截墨 + 时间", "截墨_{datetime}"),
        ("英文 + 时间", "Screenshot_{datetime}"),
        ("日期 + 尺寸", "{date}_{time}_{width}x{height}")
    ]

    private enum Keys {
        static let saveDirectoryPath = "jiemo.saveDirectoryPath"
        static let fileNameTemplate = "jiemo.fileNameTemplate"
        static let workflowMode = "jiemo.workflowMode"
        static let showQuickPreviewCard = "jiemo.showQuickPreviewCard"
        static let quickPreviewCorner = "jiemo.quickPreviewCorner"
        static let defaultExportAction = "jiemo.defaultExportAction"
        static let appearanceMode = "jiemo.appearanceMode"
        static let showMagnifier = "jiemo.showMagnifier"
        static let showCrosshairGuides = "jiemo.showCrosshairGuides"
        static let showToastFeedback = "jiemo.showToastFeedback"
        static let playCaptureSound = "jiemo.playCaptureSound"
        static let defaultColorHex = "jiemo.defaultColorHex"
        static let defaultLineWidth = "jiemo.defaultLineWidth"
        static let defaultFontSize = "jiemo.defaultFontSize"
        static let defaultMosaicIntensity = "jiemo.defaultMosaicIntensity"
        static let defaultBeautifyEnabled = "jiemo.defaultBeautifyEnabled"
        static let defaultBeautifyBackground = "jiemo.defaultBeautifyBackground"
        static let defaultBeautifyHeader = "jiemo.defaultBeautifyHeader"
        static let defaultBeautifyDarkHeader = "jiemo.defaultBeautifyDarkHeader"
        static let defaultBeautifyShadowEnabled = "jiemo.defaultBeautifyShadowEnabled"
        static let defaultBeautifyCornerRadius = "jiemo.defaultBeautifyCornerRadius"
        static let defaultBeautifyPadding = "jiemo.defaultBeautifyPadding"
        static let lastCaptureRegion = "jiemo.lastCaptureRegion"
        static let exportColorProfile = "jiemo.exportColorProfile"
        // 易用性与捕获增强（spec 001）
        static let enableElementSnap = "jiemo.enableElementSnap"
        static let historyLimit = "jiemo.historyLimit"
        static let exportFormat = "jiemo.exportFormat"
        static let exportQuality = "jiemo.exportQuality"
        static let delayedCaptureDuration = "jiemo.delayedCaptureDuration"
        static let persistPins = "jiemo.persistPins"
    }

    private let defaults: UserDefaults

    /// 默认保存目录路径
    var saveDirectoryPath: String {
        didSet { defaults.set(saveDirectoryPath, forKey: Keys.saveDirectoryPath) }
    }

    /// 保存文件命名模板（支持 {date} / {time} / {datetime} / {width} / {height}）
    var fileNameTemplate: String {
        didSet { defaults.set(fileNameTemplate, forKey: Keys.fileNameTemplate) }
    }

    /// 框选松手后的工作流模式（极速复制 / 原地标注）
    var workflowMode: CaptureWorkflowMode {
        didSet { defaults.set(workflowMode.rawValue, forKey: Keys.workflowMode) }
    }

    /// 导出后是否弹出右下角悬浮快捷预览卡片（支持二次标注 / 贴图 / 拖拽分享）
    var showQuickPreviewCard: Bool {
        didSet { defaults.set(showQuickPreviewCard, forKey: Keys.showQuickPreviewCard) }
    }

    /// 预览卡片停靠角落（默认右下角：与 macOS 系统截图缩略图位置一致，不与通知横幅冲突）
    var quickPreviewCorner: QuickPreviewCorner {
        didSet { defaults.set(quickPreviewCorner.rawValue, forKey: Keys.quickPreviewCorner) }
    }

    /// 默认完成动作（复制 / 保存 / 两者）
    var defaultExportAction: DefaultExportAction {
        didSet { defaults.set(defaultExportAction.rawValue, forKey: Keys.defaultExportAction) }
    }

    /// 导出图片色彩配置（默认转换为 sRGB）
    var exportColorProfile: ExportColorProfile {
        didSet { defaults.set(exportColorProfile.rawValue, forKey: Keys.exportColorProfile) }
    }

    /// 应用外观主题（跟随系统 / 浅色 / 深色）
    var appearanceMode: AppAppearanceMode {
        didSet {
            defaults.set(appearanceMode.rawValue, forKey: Keys.appearanceMode)
            applyAppearance()
        }
    }

    /// 是否在框选时显示像素放大镜
    var showMagnifier: Bool {
        didSet { defaults.set(showMagnifier, forKey: Keys.showMagnifier) }
    }

    /// 是否在框选前显示全屏像素对齐十字参考线
    var showCrosshairGuides: Bool {
        didSet { defaults.set(showCrosshairGuides, forKey: Keys.showCrosshairGuides) }
    }

    /// 导出后是否显示轻量浮窗提示
    var showToastFeedback: Bool {
        didSet { defaults.set(showToastFeedback, forKey: Keys.showToastFeedback) }
    }

    /// 复制/保存成功是否播放轻柔反馈音
    var playCaptureSound: Bool {
        didSet { defaults.set(playCaptureSound, forKey: Keys.playCaptureSound) }
    }

    /// 标注默认颜色 HEX（如 #FF3B30）
    var defaultColorHex: String {
        didSet { defaults.set(defaultColorHex, forKey: Keys.defaultColorHex) }
    }

    /// 标注默认线条粗细（pt）
    var defaultLineWidth: Double {
        didSet { defaults.set(defaultLineWidth, forKey: Keys.defaultLineWidth) }
    }

    /// 标注默认文字字号（pt）
    var defaultFontSize: Double {
        didSet { defaults.set(defaultFontSize, forKey: Keys.defaultFontSize) }
    }

    /// 打码默认强度（1 ~ 5）
    var defaultMosaicIntensity: Double {
        didSet { defaults.set(defaultMosaicIntensity, forKey: Keys.defaultMosaicIntensity) }
    }

    /// 是否默认开启 macOS 外观美化
    var defaultBeautifyEnabled: Bool {
        didSet { defaults.set(defaultBeautifyEnabled, forKey: Keys.defaultBeautifyEnabled) }
    }

    /// 默认 macOS 外观渐变背景
    var defaultBeautifyBackground: BeautifyBackgroundPreset {
        didSet { defaults.set(defaultBeautifyBackground.rawValue, forKey: Keys.defaultBeautifyBackground) }
    }

    /// 默认 macOS 外观是否包含红黄绿窗口标题栏
    var defaultBeautifyHeader: Bool {
        didSet { defaults.set(defaultBeautifyHeader, forKey: Keys.defaultBeautifyHeader) }
    }

    /// 默认 macOS 外观标题栏是否为深色
    var defaultBeautifyDarkHeader: Bool {
        didSet { defaults.set(defaultBeautifyDarkHeader, forKey: Keys.defaultBeautifyDarkHeader) }
    }

    /// 默认 macOS 外观是否启用投影
    var defaultBeautifyShadowEnabled: Bool {
        didSet { defaults.set(defaultBeautifyShadowEnabled, forKey: Keys.defaultBeautifyShadowEnabled) }
    }

    /// 默认 macOS 外观圆角半径（pt）
    var defaultBeautifyCornerRadius: Double {
        didSet { defaults.set(defaultBeautifyCornerRadius, forKey: Keys.defaultBeautifyCornerRadius) }
    }

    /// 默认 macOS 外观留白内边距（pt）
    var defaultBeautifyPadding: Double {
        didSet { defaults.set(defaultBeautifyPadding, forKey: Keys.defaultBeautifyPadding) }
    }

    /// 开机自启状态（映射自 SMAppService.mainApp）
    var launchAtLogin: Bool = false

    /// 上次选区记录
    var lastCaptureRegion: LastCaptureRegion? {
        didSet {
            if let value = lastCaptureRegion, let data = try? JSONEncoder().encode(value) {
                defaults.set(data, forKey: Keys.lastCaptureRegion)
            } else {
                defaults.removeObject(forKey: Keys.lastCaptureRegion)
            }
        }
    }

    /// 解析后的默认保存目录 URL（若目录不存在则回退到桌面）
    var saveDirectoryURL: URL {
        let url = URL(fileURLWithPath: saveDirectoryPath, isDirectory: true)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            return url
        }
        return Self.defaultDesktopURL()
    }

    /// 根据当前偏好生成默认美化配置
    var defaultBeautifyConfig: BeautifyConfig {
        BeautifyConfig(
            isEnabled: defaultBeautifyEnabled,
            background: defaultBeautifyBackground,
            showWindowHeader: defaultBeautifyHeader,
            darkWindowHeader: defaultBeautifyDarkHeader,
            shadowEnabled: defaultBeautifyShadowEnabled,
            cornerRadius: CGFloat(defaultBeautifyCornerRadius),
            padding: CGFloat(defaultBeautifyPadding)
        )
    }

    /// 将当前在覆盖层调好的 macOS 外观配置一键保存为全局默认
    func saveBeautifyAsDefault(_ config: BeautifyConfig) {
        defaultBeautifyEnabled = config.isEnabled
        defaultBeautifyBackground = config.background
        defaultBeautifyHeader = config.showWindowHeader
        defaultBeautifyDarkHeader = config.darkWindowHeader
        defaultBeautifyShadowEnabled = config.shadowEnabled
        defaultBeautifyCornerRadius = Double(config.cornerRadius)
        defaultBeautifyPadding = Double(config.padding)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let desktopPath = Self.defaultDesktopURL().path

        self.saveDirectoryPath = defaults.string(forKey: Keys.saveDirectoryPath) ?? desktopPath
        self.fileNameTemplate = defaults.string(forKey: Keys.fileNameTemplate) ?? "截墨_{datetime}"
        if let rawWorkflow = defaults.string(forKey: Keys.workflowMode),
           let mode = CaptureWorkflowMode(rawValue: rawWorkflow) {
            self.workflowMode = mode
        } else {
            self.workflowMode = .quickCopy
        }
        self.showQuickPreviewCard = defaults.object(forKey: Keys.showQuickPreviewCard) as? Bool ?? true
        self.quickPreviewCorner = defaults.string(forKey: Keys.quickPreviewCorner)
            .flatMap(QuickPreviewCorner.init(rawValue:)) ?? .bottomRight
        if let raw = defaults.string(forKey: Keys.defaultExportAction),
           let action = DefaultExportAction(rawValue: raw) {
            self.defaultExportAction = action
        } else {
            self.defaultExportAction = .copyOnly
        }
        self.exportColorProfile = defaults.string(forKey: Keys.exportColorProfile)
            .flatMap(ExportColorProfile.init(rawValue:)) ?? .sRGB
        if let raw = defaults.string(forKey: Keys.appearanceMode),
           let mode = AppAppearanceMode(rawValue: raw) {
            self.appearanceMode = mode
        } else {
            self.appearanceMode = .system
        }
        // 易用性增强：放大镜默认开启，让取色能力首次截图即可被发现；用户可关闭并持久化
        self.showMagnifier = defaults.object(forKey: Keys.showMagnifier) as? Bool ?? true
        // 默认关闭横贯全屏的十字参考线；保留跟随鼠标的小十字光标（spec 001 US1）
        self.showCrosshairGuides = defaults.object(forKey: Keys.showCrosshairGuides) as? Bool ?? false
        self.enableElementSnap = defaults.object(forKey: Keys.enableElementSnap) as? Bool ?? true
        let storedLimit = defaults.integer(forKey: Keys.historyLimit)
        self.historyLimit = storedLimit > 0 ? storedLimit : CaptureHistoryStore.defaultLimit
        self.exportFormat = defaults.string(forKey: Keys.exportFormat)
            .flatMap(ExportFormat.init(rawValue:)) ?? .png
        let storedQuality = defaults.object(forKey: Keys.exportQuality) as? Double ?? 0.9
        self.exportQuality = ExportFormat.clampQuality(storedQuality)
        let storedDuration = defaults.double(forKey: Keys.delayedCaptureDuration)
        self.delayedCaptureDuration = DelayedCaptureService.availableDurations.contains(storedDuration)
            ? storedDuration : 3
        self.persistPins = defaults.object(forKey: Keys.persistPins) as? Bool ?? true
        self.showToastFeedback = defaults.object(forKey: Keys.showToastFeedback) as? Bool ?? true
        self.playCaptureSound = defaults.object(forKey: Keys.playCaptureSound) as? Bool ?? false
        self.defaultColorHex = defaults.string(forKey: Keys.defaultColorHex) ?? "#FF3B30"
        self.defaultLineWidth = defaults.object(forKey: Keys.defaultLineWidth) as? Double ?? 3.5
        self.defaultFontSize = defaults.object(forKey: Keys.defaultFontSize) as? Double ?? 18.0
        self.defaultMosaicIntensity = defaults.object(forKey: Keys.defaultMosaicIntensity) as? Double ?? 3.0
        self.defaultBeautifyEnabled = defaults.object(forKey: Keys.defaultBeautifyEnabled) as? Bool ?? false
        if let rawBg = defaults.string(forKey: Keys.defaultBeautifyBackground),
           let bg = BeautifyBackgroundPreset(rawValue: rawBg) {
            self.defaultBeautifyBackground = bg
        } else {
            self.defaultBeautifyBackground = .midnightOcean
        }
        self.defaultBeautifyHeader = defaults.object(forKey: Keys.defaultBeautifyHeader) as? Bool ?? true
        self.defaultBeautifyDarkHeader = defaults.object(forKey: Keys.defaultBeautifyDarkHeader) as? Bool ?? false
        self.defaultBeautifyShadowEnabled = defaults.object(forKey: Keys.defaultBeautifyShadowEnabled) as? Bool ?? true
        self.defaultBeautifyCornerRadius = defaults.object(forKey: Keys.defaultBeautifyCornerRadius) as? Double ?? 12.0
        self.defaultBeautifyPadding = defaults.object(forKey: Keys.defaultBeautifyPadding) as? Double ?? 32.0

        if let data = defaults.data(forKey: Keys.lastCaptureRegion),
           let region = try? JSONDecoder().decode(LastCaptureRegion.self, from: data) {
            self.lastCaptureRegion = region
        }

        self.launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// 将外观设置同步至整个 App 窗口体系
    func applyAppearance() {
        NSApp?.appearance = appearanceMode.nsAppearance
    }

    /// 切换开机自启状态（通过系统 SMAppService）
    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            AppLogger.settings.info("开机自启已更新：\(enabled, privacy: .public)")
        } catch {
            AppLogger.settings.error("更新开机自启失败：\(error.localizedDescription, privacy: .public)")
        }
        // 系统要求用户在「登录项」中批准时，开关会无声弹回；直接带用户去批准页面
        if enabled, SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
        refreshLaunchAtLogin()
    }

    /// 重新读取系统中的真实状态：用户可能在「系统设置 → 登录项」里手动关掉了截墨
    func refreshLaunchAtLogin() {
        let enabled = SMAppService.mainApp.status == .enabled
        if launchAtLogin != enabled {
            launchAtLogin = enabled
        }
    }

    /// 弹出文件夹选择器更新默认保存目录
    func chooseSaveDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择截图默认保存目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = saveDirectoryURL

        if panel.runModal() == .OK, let selected = panel.url {
            saveDirectoryPath = selected.path
        }
    }

    static func defaultDesktopURL() -> URL {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop", isDirectory: true)
    }
}
