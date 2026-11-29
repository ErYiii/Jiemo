import SwiftUI

/// 截墨（Jiemo）应用入口
///
/// 采用菜单栏常驻模式（`LSUIElement = true`），所有生命周期、覆盖层与设置窗口由 `AppDelegate` 统一调度。
@main
struct JiemoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            SettingsView(preferences: PreferencesStore.shared)
        }
    }
}
