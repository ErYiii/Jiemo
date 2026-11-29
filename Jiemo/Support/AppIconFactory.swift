import AppKit
import CoreGraphics

/// 截墨菜单栏图标
///
/// 与 App 图标同一造型的单色模板版：四角取景框框住一笔向右收锋的墨（截 + 墨），
/// 框外的起笔段以半透明呈现，对应截图时选区外被压暗。
/// 模板图标（`isTemplate`）由系统着色，自动适配深浅色菜单栏、点击高亮与灰显状态。
enum AppIconFactory {

    /// 菜单栏图标尺寸（pt），与系统状态栏图标一致
    static let menuBarIconSize = NSSize(width: 18, height: 18)

    /// 生成菜单栏模板图标
    @MainActor
    static func makeMenuBarIcon() -> NSImage {
        // 绘制闭包按当前屏幕倍率即时栅格化，1x / 2x 下线条都落在像素网格上
        let image = NSImage(size: menuBarIconSize, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            drawMenuBarGlyph(in: ctx, rect: rect)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "截墨"
        return image
    }

    /// 在左下原点坐标系中绘制菜单栏字形（单独拆出便于测试与预览）
    static func drawMenuBarGlyph(in ctx: CGContext, rect: CGRect) {
        let s = rect.width / 18
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.minY)
        ctx.scaleBy(x: s, y: s)

        // 1. 取景框四角（截）
        let frame = CGRect(x: 5.1, y: 3.1, width: 11.8, height: 11.8)
        let arm: CGFloat = 3.0
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.setLineWidth(1.2)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let corners: [(CGPoint, CGFloat, CGFloat)] = [
            (CGPoint(x: frame.minX, y: frame.maxY), 1, -1),
            (CGPoint(x: frame.maxX, y: frame.maxY), -1, -1),
            (CGPoint(x: frame.minX, y: frame.minY), 1, 1),
            (CGPoint(x: frame.maxX, y: frame.minY), -1, 1)
        ]
        for (p, sx, sy) in corners {
            ctx.move(to: CGPoint(x: p.x, y: p.y + sy * arm))
            ctx.addLine(to: p)
            ctx.addLine(to: CGPoint(x: p.x + sx * arm, y: p.y))
        }
        ctx.strokePath()

        // 2. 一笔墨：起笔在框外（半透明，如被压暗），行笔进入框内并向右收锋
        let stroke = brushPath()
        ctx.saveGState()
        ctx.addPath(stroke)
        ctx.clip()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.38).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: frame.minX + 0.6, height: 18))
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(CGRect(x: frame.minX + 0.6, y: 0, width: 18, height: 18))
        ctx.restoreGState()

        // 3. 收笔处两道飞白细缝（笔毛分叉），让它读起来是“毛笔”而不是“色块”
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.setLineWidth(0.6)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: 11.0, y: 9.9))
        ctx.addQuadCurve(to: CGPoint(x: 16.6, y: 10.1), control: CGPoint(x: 13.8, y: 10.1))
        ctx.move(to: CGPoint(x: 12.2, y: 8.2))
        ctx.addQuadCurve(to: CGPoint(x: 16.2, y: 8.3), control: CGPoint(x: 14.2, y: 8.35))
        ctx.strokePath()
        ctx.restoreGState()

        ctx.restoreGState()
    }

    /// 笔画轮廓：左侧圆润起笔，笔身饱满，右端斜切收笔（毛笔提笔时的斜口，而不是尖头）
    private static func brushPath() -> CGPath {
        let path = CGMutablePath()
        // 上沿：起笔 → 行笔微微上扬 → 收笔右上角
        path.move(to: CGPoint(x: 2.6, y: 11.1))
        path.addCurve(
            to: CGPoint(x: 15.9, y: 11.2),
            control1: CGPoint(x: 6.4, y: 11.7),
            control2: CGPoint(x: 11.8, y: 11.8)
        )
        // 斜切收笔：从右上斜向左下
        path.addCurve(
            to: CGPoint(x: 13.4, y: 6.7),
            control1: CGPoint(x: 15.4, y: 9.6),
            control2: CGPoint(x: 14.4, y: 7.6)
        )
        // 下沿：回到起笔
        path.addCurve(
            to: CGPoint(x: 2.8, y: 6.5),
            control1: CGPoint(x: 9.6, y: 6.3),
            control2: CGPoint(x: 5.2, y: 6.2)
        )
        // 起笔：圆润顿笔
        path.addCurve(
            to: CGPoint(x: 2.6, y: 11.1),
            control1: CGPoint(x: 0.8, y: 6.9),
            control2: CGPoint(x: 0.7, y: 10.7)
        )
        path.closeSubpath()
        return path
    }
}
