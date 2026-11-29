import AppKit

/// 高精度 macOS 缩放与交互光标工厂（优先使用 macOS 15+ 原生对角光标，macOS 14 无缝回退矢量自绘）
@MainActor
enum CursorFactory {

    private static let nwseFallback: NSCursor = makeDiagonalCursor(angleDegrees: -45)
    private static let neswFallback: NSCursor = makeDiagonalCursor(angleDegrees: 45)

    /// Shottr 式精细十字光标：1pt 白色细线 + 半透明暗色描边，深浅背景都清晰、比系统十字更轻盈精准
    ///
    /// 使用绘制闭包构造 NSImage，系统按当前屏幕倍率（1x / 2x / 3x）即时栅格化，Retina 下边缘锐利。
    static let precisionCrosshair: NSCursor = makePrecisionCrosshair()

    /// 根据选区 8 方向控制点返回精准 macOS 缩放光标
    static func cursor(for handle: SelectionResizeHandle) -> NSCursor {
        switch handle {
        case .left, .right:
            return .resizeLeftRight
        case .top, .bottom:
            return .resizeUpDown
        case .topLeft, .bottomRight:
            if #available(macOS 15.0, *) {
                return .frameResize(position: .topLeft, directions: .all)
            }
            return nwseFallback
        case .topRight, .bottomLeft:
            if #available(macOS 15.0, *) {
                return .frameResize(position: .topRight, directions: .all)
            }
            return neswFallback
        }
    }

    /// 根据选中标注手柄返回精准光标
    static func cursor(for handle: AnnotationHandle) -> NSCursor {
        switch handle {
        case .topLeft, .bottomRight:
            if #available(macOS 15.0, *) {
                return .frameResize(position: .topLeft, directions: .all)
            }
            return nwseFallback
        case .topRight, .bottomLeft:
            if #available(macOS 15.0, *) {
                return .frameResize(position: .topRight, directions: .all)
            }
            return neswFallback
        case .arrowStart, .arrowEnd:
            return precisionCrosshair
        }
    }

    private static func makePrecisionCrosshair() -> NSCursor {
        // 25pt 画布，中心 12.5pt：1pt 线条恰好落在 1x / 2x 像素网格上
        let side: CGFloat = 25
        let center = side / 2
        let arm: CGFloat = 11
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let path = CGMutablePath()
            path.move(to: CGPoint(x: center - arm, y: center))
            path.addLine(to: CGPoint(x: center + arm, y: center))
            path.move(to: CGPoint(x: center, y: center - arm))
            path.addLine(to: CGPoint(x: center, y: center + arm))

            // 先画暗色描边形成细窄外沿，再叠 1pt 白芯
            ctx.setLineCap(.square)
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.55).cgColor)
            ctx.setLineWidth(2.5)
            ctx.addPath(path)
            ctx.strokePath()

            ctx.setLineCap(.butt)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(1)
            ctx.addPath(path)
            ctx.strokePath()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: center, y: center))
    }

    /// 绘制 macOS 风格白边黑芯 45° 双箭头缩放光标（兼容 macOS 14）
    private static func makeDiagonalCursor(angleDegrees: CGFloat) -> NSCursor {
        let size = NSSize(width: 22, height: 22)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.saveGState()
            ctx.translateBy(x: rect.midX, y: rect.midY)
            ctx.rotate(by: angleDegrees * .pi / 180.0)

            let arrowPath = CGMutablePath()
            arrowPath.move(to: CGPoint(x: -7.5, y: 0))
            arrowPath.addLine(to: CGPoint(x: -3.5, y: 3.8))
            arrowPath.addLine(to: CGPoint(x: -3.5, y: 1.4))
            arrowPath.addLine(to: CGPoint(x: 3.5, y: 1.4))
            arrowPath.addLine(to: CGPoint(x: 3.5, y: 3.8))
            arrowPath.addLine(to: CGPoint(x: 7.5, y: 0))
            arrowPath.addLine(to: CGPoint(x: 3.5, y: -3.8))
            arrowPath.addLine(to: CGPoint(x: 3.5, y: -1.4))
            arrowPath.addLine(to: CGPoint(x: -3.5, y: -1.4))
            arrowPath.addLine(to: CGPoint(x: -3.5, y: -3.8))
            arrowPath.closeSubpath()

            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(2.4)
            ctx.setLineJoin(.round)
            ctx.addPath(arrowPath)
            ctx.strokePath()

            ctx.setFillColor(NSColor.black.cgColor)
            ctx.addPath(arrowPath)
            ctx.fillPath()
            ctx.restoreGState()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 11, y: 11))
    }
}
