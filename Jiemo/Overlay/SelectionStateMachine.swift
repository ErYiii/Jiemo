import CoreGraphics
import Foundation

/// 选区 8 个调整手柄方向（顶左坐标系：top 为最小 y，bottom 为最大 y）
enum SelectionResizeHandle: CaseIterable, Equatable, Sendable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left

    /// 返回该手柄在选区矩形上的中心点（顶左坐标系）
    func position(in rect: CGRect) -> CGPoint {
        switch self {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .top: return CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }
}

/// 键盘方向键枚举
enum ArrowDirection: Equatable, Sendable {
    case left
    case right
    case up
    case down
}

/// 选区交互阶段
enum SelectionPhase: Equatable, Sendable {
    /// 尚未框选（鼠标悬停自动吸附窗口）
    case idle
    /// 正在拖动拉取新选区
    case selecting
    /// 选区已确定，可拖动移动、调整 8 个手柄或进入标注
    case selected
    /// 已选中标注工具，在选区内原地标注
    case annotating
    /// 正在合成导出
    case exporting
}

/// 拖动调整的活跃意图
enum SelectionDragMode: Equatable, Sendable {
    case none
    case creating(anchor: CGPoint)
    case moving(initialRect: CGRect, startPoint: CGPoint)
    case resizing(handle: SelectionResizeHandle, initialRect: CGRect, startPoint: CGPoint)
}

/// 选区状态机（纯值类型逻辑，坐标统一采用屏幕顶左点坐标，完整支持单元测试）
struct SelectionStateMachine: Equatable, Sendable {

    /// 最小有效选区边长（pt）
    static let minimumSelectionSize: CGFloat = 8.0
    /// 单击与拖动的移动距离阈值（pt）
    static let clickDragThreshold: CGFloat = 4.0

    /// 当前屏幕逻辑边界（原点 .zero，大小为屏幕逻辑尺寸）
    let screenBounds: CGRect
    /// 当前阶段
    private(set) var phase: SelectionPhase = .idle
    /// 当前选区矩形（顶左坐标，无选区时为 nil）
    private(set) var selection: CGRect?
    /// 空闲状态下鼠标悬停命中的窗口矩形（顶左坐标）
    private(set) var hoveredWindow: WindowInfo?
    /// 当前拖动操作模式
    private(set) var dragMode: SelectionDragMode = .none
    /// 记录按住空格平移新建选区时的上次指针位置
    private var lastSpacePanPoint: CGPoint?
    /// 标记本次新建框选是否曾超过单击阈值（拖出后再拖回原点时不应误触发单击吸附整窗）
    private var hasExceededClickThreshold: Bool = false

    init(screenBounds: CGRect, initialSelection: CGRect? = nil) {
        self.screenBounds = CGRect(origin: .zero, size: screenBounds.size)
        if let initial = initialSelection {
            let clamped = GeometryHelpers.clipRect(Self.snapped(initial), to: self.screenBounds)
            if clamped.width >= Self.minimumSelectionSize, clamped.height >= Self.minimumSelectionSize {
                self.selection = clamped
                self.phase = .selected
            }
        }
    }

    // MARK: - 悬停吸附

    /// 在空闲状态下根据指针位置匹配最靠前的窗口
    mutating func updateHover(at point: CGPoint, windows: [WindowInfo]) {
        guard phase == .idle else {
            hoveredWindow = nil
            return
        }
        hoveredWindow = windows.first(where: { $0.localFrameTopLeft.contains(point) })
    }

    // MARK: - 鼠标框选 / 调整 / 移动

    /// 开始一次框选（在 idle 状态按下鼠标）
    mutating func beginSelection(at point: CGPoint) {
        let clamped = GeometryHelpers.clampPoint(point, inside: screenBounds)
        phase = .selecting
        dragMode = .creating(anchor: clamped)
        selection = CGRect(origin: clamped, size: .zero)
        lastSpacePanPoint = nil
        hasExceededClickThreshold = false
    }

    /// 开始移动已有选区
    mutating func beginMovingSelection(at point: CGPoint) {
        guard let current = selection, phase == .selected else { return }
        dragMode = .moving(initialRect: current, startPoint: point)
    }

    /// 开始通过控制点缩放选区
    mutating func beginResizingSelection(handle: SelectionResizeHandle, at point: CGPoint) {
        guard let current = selection, phase == .selected || phase == .annotating else { return }
        dragMode = .resizing(handle: handle, initialRect: current, startPoint: point)
    }

    /// 拖动过程中更新选区
    ///
    /// - Parameters:
    ///   - point: 当前鼠标位置（屏幕顶左坐标）
    ///   - lockSquare: 是否按住 Shift 锁定正方形
    ///   - panOrigin: 是否按住 Space 平移正在拉取选区的锚点
    ///   - fromCenter: 是否按住 Option 从起点中心向四周对称缩放
    mutating func updateDrag(
        to point: CGPoint,
        lockSquare: Bool = false,
        panOrigin: Bool = false,
        fromCenter: Bool = false
    ) {
        let clampedPoint = GeometryHelpers.clampPoint(point, inside: screenBounds)

        switch dragMode {
        case .none:
            return

        case .creating(var anchor):
            if GeometryHelpers.distance(anchor, clampedPoint) >= Self.clickDragThreshold {
                hasExceededClickThreshold = true
            }
            if panOrigin {
                hasExceededClickThreshold = true
                if let last = lastSpacePanPoint, let currentRect = selection,
                   currentRect.width >= 1, currentRect.height >= 1 {
                    let dx = clampedPoint.x - last.x
                    let dy = clampedPoint.y - last.y
                    // 整体平移当前选区并钳制在屏幕内，再按实际平移量更新锚点，撞边时保持选区尺寸不变形
                    let shifted = GeometryHelpers.clampRect(
                        Self.snapped(currentRect.offsetBy(dx: dx, dy: dy)),
                        inside: screenBounds
                    )
                    let actualDx = shifted.minX - currentRect.minX
                    let actualDy = shifted.minY - currentRect.minY
                    anchor = CGPoint(x: anchor.x + actualDx, y: anchor.y + actualDy)
                    dragMode = .creating(anchor: anchor)
                    selection = shifted
                    lastSpacePanPoint = clampedPoint
                    return
                }
                lastSpacePanPoint = clampedPoint
            } else {
                lastSpacePanPoint = nil
            }
            let raw: CGRect
            if fromCenter {
                var halfW = abs(clampedPoint.x - anchor.x)
                var halfH = abs(clampedPoint.y - anchor.y)
                if lockSquare {
                    let side = max(halfW, halfH)
                    halfW = side
                    halfH = side
                }
                raw = CGRect(
                    x: anchor.x - halfW,
                    y: anchor.y - halfH,
                    width: halfW * 2,
                    height: halfH * 2
                )
            } else {
                raw = GeometryHelpers.makeRect(from: anchor, to: clampedPoint, lockSquare: lockSquare)
            }
            selection = GeometryHelpers.clipRect(Self.snapped(raw), to: screenBounds)

        case .moving(let initialRect, let startPoint):
            let dx = clampedPoint.x - startPoint.x
            let dy = clampedPoint.y - startPoint.y
            let moved = initialRect.offsetBy(dx: dx, dy: dy)
            selection = GeometryHelpers.clampRect(Self.snapped(moved), inside: screenBounds)

        case .resizing(let handle, let initialRect, let startPoint):
            let dx = clampedPoint.x - startPoint.x
            let dy = clampedPoint.y - startPoint.y
            let updated = Self.resizedRect(
                initial: initialRect,
                handle: handle,
                dx: dx,
                dy: dy,
                lockSquare: lockSquare,
                bounds: screenBounds
            )
            selection = Self.snapped(updated)
        }
    }

    /// 结束当前拖拽交互
    ///
    /// 若在 `creating` 阶段拖动距离极小（视为单击），且悬停有吸附窗口且未禁用吸附，则自动选中该窗口！
    mutating func endDrag(
        at point: CGPoint,
        windows: [WindowInfo],
        ignoreWindowSnap: Bool = false,
        elementSnapRect: CGRect? = nil
    ) {
        defer {
            dragMode = .none
            lastSpacePanPoint = nil
            hasExceededClickThreshold = false
        }

        switch dragMode {
        case .none:
            return

        case .creating(let anchor):
            let dragDist = GeometryHelpers.distance(anchor, point)
            if !hasExceededClickThreshold && dragDist < Self.clickDragThreshold {
                // 单击：元素级捕获优先，其次窗口吸附，最后回退自由框选
                if !ignoreWindowSnap, let elementRect = elementSnapRect {
                    selection = GeometryHelpers.clipRect(Self.snapped(elementRect), to: screenBounds)
                    phase = .selected
                    hoveredWindow = nil
                } else if !ignoreWindowSnap,
                          let window = hoveredWindow ?? windows.first(where: { $0.localFrameTopLeft.contains(point) }) {
                    selection = GeometryHelpers.clipRect(Self.snapped(window.localFrameTopLeft), to: screenBounds)
                    phase = .selected
                    hoveredWindow = nil
                } else {
                    selection = nil
                    phase = .idle
                }
            } else if let current = selection,
                      current.width >= Self.minimumSelectionSize,
                      current.height >= Self.minimumSelectionSize {
                phase = .selected
                hoveredWindow = nil
            } else {
                selection = nil
                phase = .idle
            }

        case .moving, .resizing:
            if let current = selection,
               current.width >= Self.minimumSelectionSize,
               current.height >= Self.minimumSelectionSize {
                // 保持当前阶段（selected 或 annotating）
                return
            } else {
                selection = nil
                phase = .idle
            }
        }
    }

    // MARK: - 键盘微调与状态流转

    /// 方向键微调选区位置（默认 1pt，按住 Shift 10pt）
    mutating func nudgeSelection(direction: ArrowDirection, step: CGFloat) {
        guard let current = selection, phase == .selected || phase == .annotating else { return }
        let dx: CGFloat
        let dy: CGFloat
        switch direction {
        case .left: (dx, dy) = (-step, 0)
        case .right: (dx, dy) = (step, 0)
        case .up: (dx, dy) = (0, -step)
        case .down: (dx, dy) = (0, step)
        }
        selection = GeometryHelpers.clampRect(Self.snapped(current.offsetBy(dx: dx, dy: dy)), inside: screenBounds)
    }

    /// 撤销正在进行的选区平移或缩放，恢复到按下前的矩形（Esc 误触保护）
    ///
    /// - Returns: 若确实取消了一次移动/缩放拖拽则返回 `true`；否则返回 `false`。
    @discardableResult
    mutating func cancelActiveDrag() -> Bool {
        switch dragMode {
        case .moving(let initialRect, _), .resizing(_, let initialRect, _):
            selection = initialRect
            dragMode = .none
            lastSpacePanPoint = nil
            return true
        case .creating, .none:
            return false
        }
    }

    /// 直接设置选区（如全屏截图或重截上次区域）
    mutating func setSelection(_ rect: CGRect) {
        let clamped = GeometryHelpers.clipRect(Self.snapped(rect), to: screenBounds)
        guard clamped.width >= Self.minimumSelectionSize,
              clamped.height >= Self.minimumSelectionSize else {
            return
        }
        selection = clamped
        hoveredWindow = nil
        dragMode = .none
        phase = .selected
    }

    /// 更新选区矩形同时保留当前阶段（如处于 `.annotating` 时按方向键微调或撤销恢复选区）
    mutating func updateSelectionPreservingPhase(_ rect: CGRect) {
        let clamped = GeometryHelpers.clipRect(Self.snapped(rect), to: screenBounds)
        guard clamped.width >= Self.minimumSelectionSize,
              clamped.height >= Self.minimumSelectionSize else {
            return
        }
        selection = clamped
        hoveredWindow = nil
        dragMode = .none
        if phase == .idle || phase == .selecting {
            phase = .selected
        }
    }

    /// 清空选区回到空闲态（另一块屏开始新框选时，撤掉本屏未标注的旧选区）
    mutating func clearSelection() {
        selection = nil
        hoveredWindow = nil
        dragMode = .none
        lastSpacePanPoint = nil
        phase = .idle
    }

    /// 进入或退出标注阶段
    mutating func setAnnotating(_ active: Bool) {
        guard selection != nil else { return }
        if active {
            phase = .annotating
        } else if phase == .annotating {
            phase = .selected
        }
    }

    /// 标记进入导出阶段
    mutating func beginExporting() {
        guard selection != nil else { return }
        phase = .exporting
    }

    /// 导出失败后退出导出阶段，恢复到可选区/标注状态
    mutating func cancelExporting(hasActiveTool: Bool) {
        guard phase == .exporting, selection != nil else { return }
        phase = hasActiveTool ? .annotating : .selected
    }

    /// 处理 Esc 按键分级响应
    ///
    /// - Returns: 若返回 `true` 表示应直接关闭整个覆盖层；返回 `false` 表示已消费本次 Esc（回退上一状态）。
    mutating func handleEscape(hasActiveTool: Bool, hasSelectedAnnotation: Bool) -> Bool {
        switch phase {
        case .idle:
            return true
        case .selecting:
            dragMode = .none
            selection = nil
            phase = .idle
            return false
        case .annotating:
            if hasSelectedAnnotation || hasActiveTool {
                phase = .selected
                return false
            }
            return true
        case .selected:
            return true
        case .exporting:
            return true
        }
    }

    // MARK: - 整点吸附

    /// 将选区四条边吸附到整数 pt
    ///
    /// 鼠标坐标是小数（如 581.898pt），以前选区直接沿用小数坐标：预览遮罩与边框按整点取整、
    /// 导出按物理像素取整，两边最多差半个点，标注也会按 1.9997 这种非整数倍率缩放。
    /// 吸附后预览、尺寸标签、导出裁切与标注缩放完全一致（与窗口吸附得到的整点矩形同一网格）。
    static func snapped(_ rect: CGRect) -> CGRect {
        let std = rect.standardized
        let minX = std.minX.rounded()
        let minY = std.minY.rounded()
        let maxX = std.maxX.rounded()
        let maxY = std.maxY.rounded()
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    // MARK: - 控制点命中检测

    /// 判断点是否命中选区的某个缩放控制点（多个手柄容差重叠时按最近距离命中，避免小选区总偏向左上角）
    func hitTestHandle(at point: CGPoint, tolerance: CGFloat = 8.0) -> SelectionResizeHandle? {
        guard let rect = selection else { return nil }
        var best: (handle: SelectionResizeHandle, distSq: CGFloat)?
        for handle in SelectionResizeHandle.allCases {
            let center = handle.position(in: rect)
            let dx = point.x - center.x
            let dy = point.y - center.y
            guard abs(dx) <= tolerance && abs(dy) <= tolerance else { continue }
            let distSq = dx * dx + dy * dy
            if best == nil || distSq < best!.distSq {
                best = (handle, distSq)
            }
        }
        return best?.handle
    }

    // MARK: - 内部缩放几何计算

    private static func resizedRect(
        initial: CGRect,
        handle: SelectionResizeHandle,
        dx: CGFloat,
        dy: CGFloat,
        lockSquare: Bool,
        bounds: CGRect
    ) -> CGRect {
        var minX = initial.minX
        var maxX = initial.maxX
        var minY = initial.minY
        var maxY = initial.maxY
        let minSize = minimumSelectionSize

        switch handle {
        case .topLeft:
            minX = min(maxX - minSize, initial.minX + dx)
            minY = min(maxY - minSize, initial.minY + dy)
            if lockSquare {
                let maxSide = min(maxX - bounds.minX, maxY - bounds.minY)
                let side = min(maxSide, max(maxX - minX, maxY - minY))
                minX = maxX - side
                minY = maxY - side
            }
        case .top:
            minY = min(maxY - minSize, initial.minY + dy)
        case .topRight:
            maxX = max(minX + minSize, initial.maxX + dx)
            minY = min(maxY - minSize, initial.minY + dy)
            if lockSquare {
                let maxSide = min(bounds.maxX - minX, maxY - bounds.minY)
                let side = min(maxSide, max(maxX - minX, maxY - minY))
                maxX = minX + side
                minY = maxY - side
            }
        case .right:
            maxX = max(minX + minSize, initial.maxX + dx)
        case .bottomRight:
            maxX = max(minX + minSize, initial.maxX + dx)
            maxY = max(minY + minSize, initial.maxY + dy)
            if lockSquare {
                let maxSide = min(bounds.maxX - minX, bounds.maxY - minY)
                let side = min(maxSide, max(maxX - minX, maxY - minY))
                maxX = minX + side
                maxY = minY + side
            }
        case .bottom:
            maxY = max(minY + minSize, initial.maxY + dy)
        case .bottomLeft:
            minX = min(maxX - minSize, initial.minX + dx)
            maxY = max(minY + minSize, initial.maxY + dy)
            if lockSquare {
                let maxSide = min(maxX - bounds.minX, bounds.maxY - minY)
                let side = min(maxSide, max(maxX - minX, maxY - minY))
                minX = maxX - side
                maxY = minY + side
            }
        case .left:
            minX = min(maxX - minSize, initial.minX + dx)
        }

        let candidate = CGRect(
            x: minX,
            y: minY,
            width: max(minSize, maxX - minX),
            height: max(minSize, maxY - minY)
        )
        return GeometryHelpers.clipRect(candidate, to: bounds)
    }
}
