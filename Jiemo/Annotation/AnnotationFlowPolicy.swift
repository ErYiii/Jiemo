import CoreGraphics
import Foundation

/// 标注流程的纯策略判定（可单测，不依赖 UI）
///
/// 把「画完后怎么走」这类决策从 `CanvasView` 的鼠标事件里抽出来，
/// 这样入口体验的变化可以被单元测试覆盖（宪法 V）。
enum AnnotationFlowPolicy {

    /// 绘制完成后是否应自动切回选择模式
    ///
    /// - 普通标注（矩形/文字/打码/水印等）：切回选择模式并选中刚画的标注，
    ///   用户松手后立刻能拖动、拖手柄缩放，不必先按 V 退出工具。
    /// - 橡皮擦：保持激活，方便连续擦除。
    /// - 连续绘制模式：用户显式开启时保持工具激活，便于批量画同类标注。
    static func shouldReturnToSelectionAfterDrawing(
        kind: AnnotationKind,
        continuousDrawing: Bool
    ) -> Bool {
        if continuousDrawing { return false }
        if kind == .eraser { return false }
        return true
    }

    /// 水印文字是否有效（trim 后非空）
    static func isValidWatermarkText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 水印渲染透明度：不超过 0.35，避免遮挡下方内容
    static func watermarkAlpha(requested: CGFloat) -> CGFloat {
        min(max(requested, 0), 0.35)
    }

    /// 把标注矩形钳制在图片范围内，保持尺寸不变
    static func clampToImage(_ rect: CGRect, imageSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return rect }
        var origin = rect.origin
        origin.x = min(max(origin.x, 0), max(0, imageSize.width - rect.width))
        origin.y = min(max(origin.y, 0), max(0, imageSize.height - rect.height))
        return CGRect(origin: origin, size: rect.size)
    }
}
