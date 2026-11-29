import CoreGraphics
import Foundation

/// 单个可吸附窗口的轻量快照（坐标已转换为目标屏幕的顶左局部点坐标）
struct WindowInfo: Identifiable, Equatable, Sendable {
    let id: CGWindowID
    let ownerName: String
    let title: String
    /// 该窗口在对应屏幕上的顶左局部矩形（原点左上角，单位 pt，已裁切至屏幕内）
    let localFrameTopLeft: CGRect
    /// 窗口层级（数值越大越靠前，同层按列表顺序判定前后）
    let windowLayer: Int
}

/// 单块显示器的冻结截图快照
struct CaptureSnapshot: Identifiable, Sendable {
    let id: CGDirectDisplayID
    /// 显示器在 AppKit 全局坐标系中的 frame（原点为主屏左下角）
    let screenFrameAppKit: CGRect
    /// 显示器在 CG 全局坐标系中的边界（原点为主屏左上角）
    let displayBoundsTopLeft: CGRect
    /// 显示器逻辑尺寸（pt）
    var logicalSize: CGSize { screenFrameAppKit.size }
    /// 显示器缩放因子（Retina 屏为 2.0）
    let backingScaleFactor: CGFloat
    /// 静止冻结屏幕图像（全分辨率物理像素）
    let image: CGImage
    /// 当前屏幕上可见且按 Z-order 从前到后排序的窗口列表
    let windows: [WindowInfo]
}

/// 屏幕截取过程中可能遇到的错误
enum CaptureError: LocalizedError, Sendable {
    case permissionDenied
    case noDisplaysFound
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得屏幕录制权限，请在系统设置中授权并重启截墨。"
        case .noDisplaysFound:
            return "未检测到可用的显示器。"
        case .captureFailed(let detail):
            return "屏幕截取失败：\(detail)"
        }
    }
}
