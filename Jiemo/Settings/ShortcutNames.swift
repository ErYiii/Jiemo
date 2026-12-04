import KeyboardShortcuts

/// 截墨全局快捷键定义
extension KeyboardShortcuts.Name {
    /// 区域截图（默认 ⌃⇧A）
    static let captureRegion = Self(
        "captureRegion",
        default: .init(.a, modifiers: [.control, .shift])
    )

    /// 区域截图并直接进入原地标注（默认 ⌃⇧E，适合极速复制模式下随时直达标注）
    static let captureRegionAndAnnotate = Self(
        "captureRegionAndAnnotate",
        default: .init(.e, modifiers: [.control, .shift])
    )

    /// 全屏截图（默认 ⌃⇧F）
    static let captureFullScreen = Self(
        "captureFullScreen",
        default: .init(.f, modifiers: [.control, .shift])
    )

    /// 重截上次区域（默认 ⌃⇧R）
    static let captureLastRegion = Self(
        "captureLastRegion",
        default: .init(.r, modifiers: [.control, .shift])
    )

    /// 长截图（默认 ⌃⇧L）：框选后滚动页面自动拼接；长截图进行中再按一次即完成
    static let captureScrolling = Self(
        "captureScrolling",
        default: .init(.l, modifiers: [.control, .shift])
    )

    /// 截图并钉图（默认 ⌃⇧P）：一键启动截图，框选松手后直接贴图（FR-005）
    static let captureAndPin = Self(
        "captureAndPin",
        default: .init(.p, modifiers: [.control, .shift])
    )

    /// 贴图上次截图（默认 ⌃⇧V）：不打开菜单栏，直接把最近一次截图钉到屏幕（FR-006）
    static let pinLastCapture = Self(
        "pinLastCapture",
        default: .init(.v, modifiers: [.control, .shift])
    )

    /// 延时截图（默认 ⌃⇧D）：倒计时结束后自动截图（FR-019）
    static let delayedCapture = Self(
        "delayedCapture",
        default: .init(.d, modifiers: [.control, .shift])
    )

    /// 当前区域截图快捷键的显示文本（如 “⌃⇧A”），未设置时为 nil
    @MainActor
    static var captureRegionDisplay: String? {
        KeyboardShortcuts.getShortcut(for: .captureRegion)?.description
    }
}
