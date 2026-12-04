import CoreGraphics
import Foundation

/// 长截图界面元素的几何计算（纯函数，可单测）
///
/// 坐标系：显示器局部顶左坐标（pt），与选区一致。
enum ScrollCaptureLayout {

    /// 预览列宽度（含内边距）
    static let previewColumnWidth: CGFloat = 116
    /// 预览卡片内边距
    static let previewPadding: CGFloat = 5
    /// 预览列与选区的间距
    static let gap: CGFloat = 12
    /// 距屏幕边缘的安全距离
    static let screenMargin: CGFloat = 12
    /// 预览列最小高度
    static let minimumColumnHeight: CGFloat = 160

    /// 预览列放在哪一侧
    enum Side: Equatable, Sendable {
        case right
        case left
        /// 左右都放不下（选区几乎占满屏宽），贴着选区右边缘放在选区内部
        case inside
    }

    /// 预览列的最大可用区域：卡片从顶部开始向下生长，不超出安全可见区（避开刘海、菜单栏、程序坞）
    static func previewColumn(
        selection: CGRect,
        screenSize: CGSize,
        safeBounds: CGRect? = nil
    ) -> (frame: CGRect, side: Side) {
        let sel = selection.standardized
        let bounds = safeBounds ?? CGRect(origin: .zero, size: screenSize)
        let width = previewColumnWidth
        let minLeft = bounds.minX + screenMargin
        let maxRight = bounds.maxX - screenMargin
        let minTop = bounds.minY + screenMargin
        let maxBottom = bounds.maxY - screenMargin

        let side: Side
        let x: CGFloat
        if sel.maxX + gap + width <= maxRight {
            side = .right
            x = sel.maxX + gap
        } else if sel.minX - gap - width >= minLeft {
            side = .left
            x = sel.minX - gap - width
        } else {
            side = .inside
            x = min(max(minLeft, sel.maxX - gap - width), max(minLeft, maxRight - width))
        }

        // 顶部与选区对齐；离屏幕底部太近时上移，保证至少有最小高度
        var top = max(minTop, sel.minY)
        if maxBottom - top < minimumColumnHeight {
            top = max(minTop, maxBottom - minimumColumnHeight)
        }
        let frame = CGRect(x: x, y: top, width: width, height: max(0, maxBottom - top))
        return (frame.integral, side)
    }

    /// 横向预览带放在哪里
    enum RowSide: Equatable, Sendable {
        case above
        case below
        /// 上下都放不下，贴着选区顶边放在选区内部
        case inside
    }

    /// 横向长截图的预览带：高度与纵向预览列的宽度相同，从选区左侧开始向右生长
    ///
    /// 优先放在选区上方（下方通常是提示条）；上方放不下时放在 `reservedBelow` 之下，
    /// 都放不下就放在选区内部顶端。
    /// - Parameter reservedBelow: 选区下方已被占用的高度（提示条），预览带要放在它之后
    /// - Parameter reservedAbove: 选区上方已被占用的高度（例如提示条被放或拖到选区上方时）
    static func previewRow(
        selection: CGRect,
        screenSize: CGSize,
        reservedBelow: CGFloat = 0,
        reservedAbove: CGFloat = 0,
        safeBounds: CGRect? = nil
    ) -> (frame: CGRect, side: RowSide) {
        let sel = selection.standardized
        let bounds = safeBounds ?? CGRect(origin: .zero, size: screenSize)
        let height = previewColumnWidth
        let minLeft = bounds.minX + screenMargin
        let maxRight = bounds.maxX - screenMargin
        let minTop = bounds.minY + screenMargin
        let maxBottom = bounds.maxY - screenMargin

        // 左侧与选区对齐；离屏幕右边太近时左移，保证至少有最小长度
        var left = max(minLeft, sel.minX)
        if maxRight - left < minimumColumnHeight {
            left = max(minLeft, maxRight - minimumColumnHeight)
        }
        let width = max(0, maxRight - left)

        let aboveY = sel.minY - gap - reservedAbove - height
        if aboveY >= minTop {
            return (CGRect(x: left, y: aboveY, width: width, height: height).integral, .above)
        }
        let belowY = sel.maxY + gap + reservedBelow
        if belowY + height <= maxBottom {
            return (CGRect(x: left, y: belowY, width: width, height: height).integral, .below)
        }
        let insideY = max(minTop, sel.minY + gap)
        let insideLeft = max(minLeft, sel.minX + gap)
        return (CGRect(x: insideLeft, y: insideY, width: max(0, maxRight - insideLeft), height: height).integral, .inside)
    }

    /// 预览卡片尺寸与内容缩放
    ///
    /// 宽度优先贴满列宽；长图越来越长、超出可用高度后整体等比缩小，始终能看到全貌。
    /// - Returns: 卡片尺寸（含内边距）与内容缩放比（pt / 像素）
    static func previewCard(
        contentPixelSize: CGSize,
        columnSize: CGSize
    ) -> (size: CGSize, scale: CGFloat) {
        guard contentPixelSize.width > 0, contentPixelSize.height > 0 else {
            return (CGSize(width: columnSize.width, height: previewPadding * 2), 0)
        }
        let innerWidth = max(1, columnSize.width - previewPadding * 2)
        let innerHeight = max(1, columnSize.height - previewPadding * 2)
        let scale = min(innerWidth / contentPixelSize.width, innerHeight / contentPixelSize.height)
        let size = CGSize(
            width: (contentPixelSize.width * scale + previewPadding * 2).rounded(),
            height: (contentPixelSize.height * scale + previewPadding * 2).rounded()
        )
        return (size, scale)
    }
}
