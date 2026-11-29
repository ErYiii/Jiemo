import AppKit

/// 全屏无边框覆盖层面板（每块显示器独立一个实例）
///
/// 关键设计：
/// - 继承 `NSPanel` 并启用 `.nonactivatingPanel`，展示时不抢占其他全屏 App 的 Space。
/// - `level = .screenSaver` 确保压在菜单栏、Dock 及全屏应用之上。
/// - `canBecomeKey = true` 确保能第一时间接收键盘快捷键（Esc、方向键、工具单键、⌘Z 等）。
/// - 内置 `cancelOperation` 安全兜底，任何情况下按 Esc 都不会卡死桌面。
@MainActor
final class OverlayWindow: NSPanel {

    /// Esc 全局安全兜底回调（当子视图未消费 Esc 时触发）
    var onEscapeFallback: (() -> Void)?

    init(screenFrame: CGRect) {
        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .screenSaver
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        isOpaque = true
        hasShadow = false
        backgroundColor = .clear
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        isMovable = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 激活内联文字输入焦点，保证 macOS 中文输入法（IME）候选窗 100% 稳定弹出
    func prepareForTextInput(editor: NSView) {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(editor)
    }

    /// 兜底响应系统的 cancelOperation（通常是 Esc 或 ⌘.）
    override func cancelOperation(_ sender: Any?) {
        onEscapeFallback?()
    }
}
