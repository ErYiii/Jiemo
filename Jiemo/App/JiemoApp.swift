import SwiftUI

/// 截墨（Jiemo）应用入口
///
/// 采用菜单栏常驻模式（`LSUIElement = true`），所有生命周期、覆盖层与设置窗口由 `AppDelegate` 统一调度。
@main
struct JiemoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // 设置窗口由 AppDelegate.showSettingsWindow() 统一管理，不再重复声明 SwiftUI Settings Scene，
        // 避免在设置窗口内按 ⌘, 时弹出第二个冲突窗口
        Settings {
            EmptyView()
                .frame(width: 0, height: 0)
                .onAppear {
                    appDelegate.showSettingsWindow()
                }
        }
    }
}
