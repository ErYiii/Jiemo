import CoreGraphics
import Foundation

/// 工具条相对选区的停靠区域
enum ToolbarPlacement: Equatable, Sendable {
    /// 停靠在选区下方（默认首选），二级栏位于主栏下方
    case belowSelection
    /// 选区下方空间不足，翻转至选区上方，二级栏位于主栏上方
    case aboveSelection
    /// 上下空间均不足（如全屏选区），嵌入选区内部底部，二级栏位于主栏上方
    case insideBottom
}

/// 工具条最终布局结果（顶左坐标系，原点为屏幕左上角）
struct ToolbarLayoutResult: Equatable, Sendable {
    let origin: CGPoint
    let size: CGSize
    let placement: ToolbarPlacement
    /// 二级样式栏是否应排布在一级工具条的上方
    let secondaryBarAbove: Bool

    var frame: CGRect {
        CGRect(origin: origin, size: size)
    }
}

/// 选区工具条位置计算算法（纯函数，覆盖多屏防越界）
enum ToolbarLayout: Sendable {

    /// 工具条与选区边缘之间的间距（pt）
    static let selectionGap: CGFloat = 10.0
    /// 工具条距离屏幕四周的最小安全边距（pt）
    static let screenMargin: CGFloat = 10.0

    /// 计算选区工具条在屏幕顶左坐标系中的最佳位置与二级栏展开方向
    ///
    /// 规则：
    /// 1. 优先放在选区下方、右对齐；
    /// 2. 下方空间不足时，放到选区上方、右对齐（且二级栏放主栏上方避免挡选区）；
    /// 3. 上下都不够时，嵌入选区内部底端右对齐（且二级栏放主栏上方）；
    /// 4. 水平方向自动钳制在屏幕安全边距内，不溢出左右边缘。
    static func position(
        selection: CGRect,
        screenBounds: CGRect,
        toolbarSize: CGSize
    ) -> ToolbarLayoutResult {
        let sel = selection.standardized
        let screen = CGRect(origin: .zero, size: screenBounds.size)

        // 水平方向默认与选区右对齐，并限制在屏幕安全边距内
        let preferredX = sel.maxX - toolbarSize.width
        let maxX = max(screen.minX + screenMargin, screen.maxX - screenMargin - toolbarSize.width)
        let clampedX = min(max(preferredX, screen.minX + screenMargin), maxX)

        // 候选 1：选区下方
        let belowY = sel.maxY + selectionGap
        if belowY + toolbarSize.height + screenMargin <= screen.maxY {
            return ToolbarLayoutResult(
                origin: CGPoint(x: clampedX.rounded(), y: belowY.rounded()),
                size: toolbarSize,
                placement: .belowSelection,
                secondaryBarAbove: false
            )
        }

        // 候选 2：选区上方
        let aboveY = sel.minY - selectionGap - toolbarSize.height
        if aboveY >= screen.minY + screenMargin {
            return ToolbarLayoutResult(
                origin: CGPoint(x: clampedX.rounded(), y: aboveY.rounded()),
                size: toolbarSize,
                placement: .aboveSelection,
                secondaryBarAbove: true
            )
        }

        // 候选 3：上下空间均不足，放入选区内部底端
        let insidePreferredX = sel.maxX - toolbarSize.width - selectionGap
        let insideX = min(
            max(insidePreferredX, screen.minX + screenMargin),
            maxX
        )
        let insideY = min(
            max(sel.maxY - toolbarSize.height - selectionGap, screen.minY + screenMargin),
            max(screen.minY + screenMargin, screen.maxY - toolbarSize.height - screenMargin)
        )

        return ToolbarLayoutResult(
            origin: CGPoint(x: insideX.rounded(), y: insideY.rounded()),
            size: toolbarSize,
            placement: .insideBottom,
            secondaryBarAbove: true
        )
    }
}
