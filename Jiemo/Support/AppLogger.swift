import Foundation
import os

/// 截墨统一日志分类，基于 Apple Unified Logging（os.Logger）
enum AppLogger {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "io.github.r0exper.jiemo"

    /// 应用生命周期、菜单栏与快捷键
    static let app = Logger(subsystem: subsystem, category: "app")
    /// 屏幕截取、权限与窗口列表
    static let capture = Logger(subsystem: subsystem, category: "capture")
    /// 覆盖层窗口、选区状态机与交互画布
    static let overlay = Logger(subsystem: subsystem, category: "overlay")
    /// 标注模型、渲染与打码缓存
    static let annotation = Logger(subsystem: subsystem, category: "annotation")
    /// 图像合成、剪贴板与文件保存
    static let export = Logger(subsystem: subsystem, category: "export")
    /// 偏好设置与开机自启
    static let settings = Logger(subsystem: subsystem, category: "settings")
}
