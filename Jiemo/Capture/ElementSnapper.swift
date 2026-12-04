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
    ///
    /// 查询已放到后台线程，超时不再影响交互，因此可以给得宽一些。
    /// 0.1 秒对 Chrome 这类 AX 树巨大的应用偏紧——一旦超时，命中失败，
    /// 高亮就会闪一下消失。实测一次完整命中 4~36ms，给 0.5 秒足够宽裕。
    static let messagingTimeout: Float = 0.5

    /// 元素候选的最小边长：小于 1pt 的矩形没有框选意义
    static let minimumSide: CGFloat = 1.0

    /// 向下钻取的最大深度：足够穿透 Web 内容的多层容器，同时限制单次查询开销
    static let maxDepth = 8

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

    /// 主屏高度：AX / CG 全局坐标以主屏左上角为原点，换算必须用它而不是当前屏高度
    static var primaryScreenHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? 0
    }

    /// AppKit 左下原点全局坐标 → AX 左上角原点全局坐标（纯函数，可单测）
    ///
    /// AX 是**全局**坐标：原点在主屏左上角，y 向下增大。因此翻转用的是主屏高度，
    /// 不能用当前所在屏的高度——副屏上会整体偏移。
    static func toAXPoint(_ appKitPoint: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: appKitPoint.x, y: primaryHeight - appKitPoint.y)
    }

    /// AX 全局左上原点矩形 → 相对某屏的**顶左原点**局部矩形（纯函数，可单测）
    ///
    /// 覆盖层内部（选区、高亮、遮罩）统一使用顶左坐标，这里直接产出同一套坐标，
    /// 避免再翻转一次导致高亮框上下颠倒。
    static func toLocalTopLeftFrame(
        _ axRect: CGRect,
        in screenFrame: CGRect,
        primaryHeight: CGFloat
    ) -> CGRect {
        // 该屏顶边在 AX 全局坐标中的 y
        let screenTopInAX = primaryHeight - screenFrame.maxY
        return CGRect(
            x: axRect.origin.x - screenFrame.minX,
            y: axRect.origin.y - screenTopInAX,
            width: axRect.width,
            height: axRect.height
        ).integral
    }

    /// 查找屏幕坐标下的界面元素候选
    ///
    /// 命中策略与 Snipaste 一致：先用 `AXUIElementCopyElementAtPosition` 拿到 z-order 最上层元素，
    /// 再**向下钻**——在它的子树里找「仍然包含该点、且面积更小」的最深子元素。
    /// 若命中元素本身没有可用边界（如无 bounds 的 AXGroup），才向上退一级取容器。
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
        guard isAuthorized else {
            AppLogger.capture.info("元素命中跳过：无辅助功能权限")
            return nil
        }
        guard snapshotFrame.contains(globalAppKitPoint) else { return nil }

        let axPoint = Self.toAXPoint(globalAppKitPoint, primaryHeight: primaryScreenHeight)

        // 关键：截墨自己的覆盖层铺满整屏，系统级命中只会打到它自己，
        // 于是 pid == getpid() 被判定为无效，元素捕获永远不生效。
        // 正确做法是先从窗口栈确定光标下的目标 App，再到该 App 内部命中。
        guard let target = targetApplication(atAXPoint: axPoint) else {
            AppLogger.capture.info("元素命中跳过：光标下没有可用的目标窗口")
            return nil
        }

        let appElement = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(appElement, messagingTimeout)

        var hitElement: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(
            appElement,
            Float(axPoint.x),
            Float(axPoint.y),
            &hitElement
        )
        guard status == .success, let element = hitElement else { return nil }

        // 从命中元素出发向下钻，取包含该点的最小元素
        let deepest = deepestElement(
            from: element,
            containing: axPoint,
            depth: 0
        )

        // 目标元素自身的边界；不可用时向上取一层容器（AXGroup 常见无 bounds）
        if let resolved = resolveCandidate(deepest, screenFrame: snapshotFrame, pid: target.pid) {
            AppLogger.capture.info(
                "元素命中：role=\(resolved.role ?? "-") frame=\(Int(resolved.frame.width))x\(Int(resolved.frame.height))"
            )
            return resolved
        }
        if let parent = parentElement(of: deepest),
           let resolved = resolveCandidate(parent, screenFrame: snapshotFrame, pid: target.pid) {
            AppLogger.capture.info(
                "元素命中（退一级）：role=\(resolved.role ?? "-") frame=\(Int(resolved.frame.width))x\(Int(resolved.frame.height))"
            )
            return resolved
        }
        // 兜底：退到该窗口自身边界，用户至少能截到一个可用的区域
        let fallback = windowFallbackCandidate(target, screenFrame: snapshotFrame)
        AppLogger.capture.info("元素命中：退到窗口边界兜底")
        return fallback
    }

    /// 光标下最上层的「非截墨」窗口所属进程
    ///
    /// CGWindowList 已按 z 序从前到后排列，取第一个包含该点的窗口即可。
    /// 返回 pid，以及该窗口的 AX 全局矩形（左上原点），用作兜底候选。
    private static func targetApplication(
        atAXPoint axPoint: CGPoint
    ) -> (pid: pid_t, frame: CGRect)? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let ownPid = getpid()
        for window in list {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ownPid,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? CGFloat,
                  let y = bounds["Y"] as? CGFloat,
                  let width = bounds["Width"] as? CGFloat,
                  let height = bounds["Height"] as? CGFloat,
                  width >= minimumSide, height >= minimumSide
            else { continue }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            if rect.contains(axPoint) {
                return (pid, rect)
            }
        }
        return nil
    }

    /// 元素层面拿不到边界时，退回整个窗口的边界
    private static func windowFallbackCandidate(
        _ target: (pid: pid_t, frame: CGRect),
        screenFrame: CGRect
    ) -> ElementCandidate? {
        let local = toLocalTopLeftFrame(
            target.frame,
            in: screenFrame,
            primaryHeight: primaryScreenHeight
        )
        // 与整屏同尺寸说明就是桌面本身，交给窗口吸附
        guard local.width < screenFrame.width || local.height < screenFrame.height else {
            return nil
        }
        guard local.width >= minimumSide, local.height >= minimumSide else { return nil }
        return ElementCandidate(frame: local, role: nil, pid: target.pid)
    }

    /// 在候选矩形中选出「包含该点且面积最小」的一个（纯函数，可单测）
    ///
    /// 这是元素钻取的核心判据：面积越小说明越贴近用户想截的那个控件。
    /// 返回 nil 表示没有子元素包含该点，调用方应保留当前层。
    static func smallestContainingIndex(
        in rects: [CGRect],
        point: CGPoint
    ) -> Int? {
        var bestIndex: Int?
        var bestArea = CGFloat.greatestFiniteMagnitude
        for (index, rect) in rects.enumerated() {
            guard rect.width >= minimumSide, rect.height >= minimumSide else { continue }
            guard rect.contains(point) else { continue }
            let area = rect.width * rect.height
            if area < bestArea {
                bestArea = area
                bestIndex = index
            }
        }
        return bestIndex
    }

    /// 在子树中找「包含该点且面积最小」的元素
    ///
    /// - 只在子元素的边界确实包含该点时下钻，避免落到相邻控件上
    /// - 深度上限 8 层，防止异常深树拖慢鼠标移动
    /// - 子元素面积不小于父元素时不再下钻，避免零尺寸/异常边界导致死循环
    private static func deepestElement(
        from element: AXUIElement,
        containing axPoint: CGPoint,
        depth: Int
    ) -> AXUIElement {
        guard depth < maxDepth else { return element }
        guard let children = children(of: element), !children.isEmpty else { return element }

        let rects = children.map { axFrame(of: $0) ?? .null }
        guard let bestIndex = smallestContainingIndex(in: rects, point: axPoint) else {
            return element
        }
        return deepestElement(from: children[bestIndex], containing: axPoint, depth: depth + 1)
    }

    /// 把 AX 元素解析成截图坐标系下的候选；窗口级/整屏边界视为不可用
    private static func resolveCandidate(
        _ element: AXUIElement,
        screenFrame: CGRect,
        pid: pid_t
    ) -> ElementCandidate? {
        guard let frame = frame(of: element, screenFrame: screenFrame) else { return nil }
        guard frame.width >= minimumSide, frame.height >= minimumSide else { return nil }
        // 与整屏同尺寸说明拿到的其实是窗口，交给窗口吸附处理
        guard frame.width < screenFrame.width || frame.height < screenFrame.height else { return nil }
        return ElementCandidate(frame: frame, role: role(of: element), pid: pid)
    }

    /// 读取子元素列表（部分 App 会抛错，按空处理）
    private static func children(of element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXChildrenAttribute as CFString,
            &value
        ) == .success else { return nil }
        return value as? [AXUIElement]
    }

    private static func parentElement(of element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXParentAttribute as CFString,
            &value
        ) == .success,
        let value,
        CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// 读取元素在「左上角原点」坐标系下的原始矩形（给下钻用，不做翻转）
    private static func axFrame(of element: AXUIElement) -> CGRect? {
        guard let position = axPoint(element, attribute: kAXPositionAttribute as CFString),
              let size = axSize(element, attribute: kAXSizeAttribute as CFString) else {
            return nil
        }
        return CGRect(origin: position, size: size)
    }

    /// 读取元素矩形并转换为「该屏顶左原点」的局部坐标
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
        return toLocalTopLeftFrame(
            axRect,
            in: screenFrame,
            primaryHeight: primaryScreenHeight
        )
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
