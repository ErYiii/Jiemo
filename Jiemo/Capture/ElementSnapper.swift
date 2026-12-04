import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// 元素级捕获候选（data-model.md: ElementCandidate）
struct ElementCandidate: Equatable, Sendable {
    /// 截图快照坐标系下的元素矩形（AppKit 左下原点）
    let frame: CGRect
    /// 无障碍角色，如 AXButton
    let role: String?
    /// 所属进程，用于排除截墨自身
    let pid: pid_t
}

/// 系统级界面元素命中器（FR-002 / FR-004）
///
/// 用 AXUIElementCopyElementAtPosition 做 z-order 命中，再读 kAXFrameAttribute 得到控件真实边界。
/// 该 API 使用「左上角原点」的屏幕坐标，AppKit 事件坐标是「左下角原点」，因此必须翻转 Y。
/// 任何失败（无权限、App 不支持、画布无控件）都返回 nil，由调用方静默回退到窗口吸附 / 自由框选。
enum ElementSnapper {

    /// AX 调用超时（秒）：无响应的 App 不应卡住覆盖层鼠标移动
    static let messagingTimeout: Float = 0.1

    /// 元素候选的最小边长：小于 1pt 的矩形没有框选意义
    static let minimumSide: CGFloat = 1.0

    /// 当前进程是否有辅助功能权限
    static var isAuthorized: Bool {
        AXIsProcessTrusted()
    }

    /// 请求辅助功能权限（只在用户主动启用元素捕获时调用）
    static func requestAuthorizationIfNeeded() -> Bool {
        if AXIsProcessTrusted() { return true }
        // kAXTrustedCheckOptionPrompt 在 Swift 6 中是并发不安全的全局变量，
        // 它的键名字符串是固定公开契约，直接用字面量避免访问该符号。
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// AppKit 左下原点全局坐标 → AX 左上角原点坐标（纯函数，可单测）
    static func toAXPoint(_ appKitPoint: CGPoint, in screenFrame: CGRect) -> CGPoint {
        CGPoint(
            x: appKitPoint.x - screenFrame.minX,
            y: screenFrame.height - (appKitPoint.y - screenFrame.minY)
        )
    }

    /// AX 左上角原点矩形 → AppKit 左下原点、相对屏幕快照的矩形（纯函数，可单测）
    static func toAppKitFrame(_ axRect: CGRect, in screenFrame: CGRect) -> CGRect {
        CGRect(
            x: axRect.origin.x - screenFrame.minX,
            y: screenFrame.height - axRect.origin.y - axRect.height,
            width: axRect.width,
            height: axRect.height
        ).integral
    }

    /// 查找屏幕坐标下的界面元素候选
    ///
    /// - Parameters:
    ///   - globalAppKitPoint: AppKit 左下原点全局坐标
    ///   - snapshotFrame: 当前截图快照对应的屏幕 frame（AppKit 坐标）
    ///   - backingScale: 屏幕倍率，仅用于过滤过小候选
    /// - Returns: 命中的元素候选；找不到时返回 nil
    static func candidate(
        at globalAppKitPoint: CGPoint,
        in snapshotFrame: CGRect,
        backingScale: CGFloat = 2.0
    ) -> ElementCandidate? {
        guard isAuthorized else { return nil }
        guard snapshotFrame.contains(globalAppKitPoint) else { return nil }

        let axPoint = Self.toAXPoint(globalAppKitPoint, in: snapshotFrame)

        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, messagingTimeout)

        var hitElement: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(
            systemWide,
            Float(axPoint.x),
            Float(axPoint.y),
            &hitElement
        )
        guard status == .success, let element = hitElement else { return nil }

        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid != getpid() else {
            return nil
        }

        // 回溯：AXGroup 往往没有可见边界或边界等于整个窗口，向上找第一个有合理 frame 的祖先
        var current: AXUIElement? = element
        for _ in 0..<6 {
            guard let candidate = current else { break }
            if let frame = frame(of: candidate, screenFrame: snapshotFrame),
               frame.width >= minimumSide, frame.height >= minimumSide,
               frame.width < snapshotFrame.width, frame.height < snapshotFrame.height {
                return ElementCandidate(
                    frame: frame,
                    role: role(of: candidate),
                    pid: pid
                )
            }
            var parentValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                candidate,
                kAXParentAttribute as CFString,
                &parentValue
            ) == .success,
            let parentValue,
            CFGetTypeID(parentValue) == AXUIElementGetTypeID()
            else { break }
            current = (parentValue as! AXUIElement)
        }

        // 命中元素本身若是窗口级（frame 等于整屏），退回窗口吸附即可，这里不返回候选
        return nil
    }

    /// 读取元素矩形并转换为 AppKit 左下原点坐标
    ///
    /// macOS 的无障碍 API 没有 `kAXFrameAttribute`，位置与尺寸分两个属性：
    /// `kAXPositionAttribute`（CGPoint）与 `kAXSizeAttribute`（CGSize），需要分别取出再拼成矩形。
    static func frame(of element: AXUIElement, screenFrame: CGRect) -> CGRect? {
        guard let position = axPoint(element, attribute: kAXPositionAttribute as CFString),
              let size = axSize(element, attribute: kAXSizeAttribute as CFString),
              size.width >= minimumSide, size.height >= minimumSide else {
            return nil
        }
        let axRect = CGRect(origin: position, size: size)
        // AX 返回左上角原点坐标：转成相对于 snapshotFrame 的 AppKit 坐标
        return toAppKitFrame(axRect, in: screenFrame)
    }

    private static func axPoint(_ element: AXUIElement, attribute: CFString) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let raw = value, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(raw as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    private static func axSize(_ element: AXUIElement, attribute: CFString) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let raw = value, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(raw as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    /// 读取元素角色（用于日志与调试，不参与功能判断）
    static func role(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXRoleAttribute as CFString,
            &value
        ) == .success else { return nil }
        return value as? String
    }
}
