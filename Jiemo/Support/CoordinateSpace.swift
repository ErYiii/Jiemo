import CoreGraphics
import Foundation

/// 截墨统一坐标转换工具
///
/// 约定：
/// - **AppKit 视图/窗口局部坐标**：原点在左下角（y 向上）
/// - **顶左局部坐标（TopLeft，与 CGImage / 选区标注模型一致）**：原点在左上角（y 向下）
/// - **标注模型坐标**：选区内的点坐标（pt，原点为选区左上角，y 向下）
/// - **像素坐标**：CGImage 内部物理像素坐标（原点左上角，= 顶左点坐标 × backingScale）
enum CoordinateSpace: Sendable {

    /// 将屏幕局部 AppKit 坐标点（左下原点）转换为屏幕顶左点坐标（左上原点）
    static func appKitPointToTopLeft(_ point: CGPoint, containerHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: containerHeight - point.y)
    }

    /// 将屏幕顶左点坐标（左上原点）转换为屏幕局部 AppKit 坐标点（左下原点）
    static func topLeftPointToAppKit(_ point: CGPoint, containerHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: containerHeight - point.y)
    }

    /// 将 AppKit 局部矩形（左下原点）转换为顶左局部矩形（左上原点）
    static func appKitRectToTopLeft(_ rect: CGRect, containerHeight: CGFloat) -> CGRect {
        let normalized = rect.standardized
        return CGRect(
            x: normalized.minX,
            y: containerHeight - normalized.maxY,
            width: normalized.width,
            height: normalized.height
        )
    }

    /// 将顶左局部矩形（左上原点）转换为 AppKit 局部矩形（左下原点）
    static func topLeftRectToAppKit(_ rect: CGRect, containerHeight: CGFloat) -> CGRect {
        let normalized = rect.standardized
        return CGRect(
            x: normalized.minX,
            y: containerHeight - normalized.maxY,
            width: normalized.width,
            height: normalized.height
        )
    }

    /// 将全局 CoreGraphics 显示坐标（如 SCWindow.frame，原点为主屏左上角，y 向下）
    /// 转换为某块屏幕的顶左局部坐标（原点为该屏幕左上角，y 向下）
    ///
    /// - Parameters:
    ///   - cgRect: SCWindow 或 CGDisplayBounds 返回的全局顶左坐标矩形
    ///   - displayBoundsTopLeft: 目标显示器在全局顶左坐标系下的边界（`CGDisplayBounds(displayID)`）
    static func globalTopLeftToDisplayLocal(
        _ cgRect: CGRect,
        displayBoundsTopLeft: CGRect
    ) -> CGRect {
        let normalized = cgRect.standardized
        return CGRect(
            x: normalized.minX - displayBoundsTopLeft.minX,
            y: normalized.minY - displayBoundsTopLeft.minY,
            width: normalized.width,
            height: normalized.height
        )
    }

    /// 将某块屏幕的顶左局部矩形转换为 CGImage 像素裁剪矩形
    ///
    /// 会根据图像实际像素尺寸与屏幕逻辑尺寸自动计算精确缩放比例，并钳制到图像边界内，
    /// 避免浮点舍入误差导致的越界或 1px 错位。
    static func localTopLeftRectToImagePixels(
        _ localRect: CGRect,
        screenSizePt: CGSize,
        imagePixelSize: CGSize
    ) -> CGRect {
        guard screenSizePt.width > 0, screenSizePt.height > 0 else { return .zero }
        let scaleX = imagePixelSize.width / screenSizePt.width
        let scaleY = imagePixelSize.height / screenSizePt.height
        let rect = localRect.standardized

        let minX = max(0, min(imagePixelSize.width, (rect.minX * scaleX).rounded()))
        let minY = max(0, min(imagePixelSize.height, (rect.minY * scaleY).rounded()))
        let maxX = max(minX, min(imagePixelSize.width, (rect.maxX * scaleX).rounded()))
        let maxY = max(minY, min(imagePixelSize.height, (rect.maxY * scaleY).rounded()))

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// 按显式 backingScale 将顶左点坐标矩形转换为物理像素矩形
    static func topLeftRectToPixels(_ rect: CGRect, scale: CGFloat) -> CGRect {
        let normalized = rect.standardized
        let safeScale = max(scale, 1.0)
        return CGRect(
            x: (normalized.minX * safeScale).rounded(),
            y: (normalized.minY * safeScale).rounded(),
            width: (normalized.width * safeScale).rounded(),
            height: (normalized.height * safeScale).rounded()
        )
    }

    /// 将屏幕顶左局部坐标点转换为选区内部点坐标（原点为选区左上角）
    static func displayTopLeftToSelection(_ point: CGPoint, selectionTopLeft: CGRect) -> CGPoint {
        CGPoint(x: point.x - selectionTopLeft.minX, y: point.y - selectionTopLeft.minY)
    }

    /// 将选区内部点坐标（原点为选区左上角）转换为屏幕顶左局部坐标点
    static func selectionToDisplayTopLeft(_ point: CGPoint, selectionTopLeft: CGRect) -> CGPoint {
        CGPoint(x: point.x + selectionTopLeft.minX, y: point.y + selectionTopLeft.minY)
    }

    /// 将选区内部点坐标矩形转换为屏幕顶左局部矩形
    static func selectionRectToDisplayTopLeft(_ rect: CGRect, selectionTopLeft: CGRect) -> CGRect {
        rect.standardized.offsetBy(dx: selectionTopLeft.minX, dy: selectionTopLeft.minY)
    }

    /// 将屏幕顶左局部矩形转换为选区内部点坐标矩形
    static func displayTopLeftRectToSelection(_ rect: CGRect, selectionTopLeft: CGRect) -> CGRect {
        rect.standardized.offsetBy(dx: -selectionTopLeft.minX, dy: -selectionTopLeft.minY)
    }
}
