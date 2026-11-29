import AppKit
import CoreGraphics
import CoreText
import Foundation

/// 截墨唯一标注渲染引擎（覆盖层实时显示与 PNG 高清导出 100% 共用同一套绘制代码）
enum AnnotationRenderer {

    /// 渲染上下文所需的底图与缓存参数（用于马赛克与高斯模糊采样）
    struct RenderEnvironment {
        let frozenImage: CGImage
        let screenSizePt: CGSize
        let selectionInDisplayTopLeft: CGRect
        let mosaicCache: MosaicFilterCache
    }

    /// 渲染整个标注列表（可选附加正在绘制中的临时草稿标注）
    static func render(
        items: [Annotation],
        draft: Annotation? = nil,
        selectionSize: CGSize,
        in ctx: CGContext,
        environment: RenderEnvironment,
        hiddenAnnotationID: UUID? = nil
    ) {
        var allItems = items
        if let draft {
            allItems.append(draft)
        }
        if let hiddenID = hiddenAnnotationID {
            allItems.removeAll { $0.id == hiddenID }
        }
        guard !allItems.isEmpty else { return }

        let draftID = draft?.id

        ctx.saveGState()
        // 严格将所有标注裁切在选区范围内，防止笔触越出选区边界
        ctx.clip(to: CGRect(origin: .zero, size: selectionSize))

        // 第 1 层：打码层（马赛克 / 模糊 / 安全遮挡）
        for item in allItems where item.kind == .mosaic {
            drawMosaic(item, isDraft: item.id == draftID, in: ctx, environment: environment)
        }

        // 第 2 层：聚光灯（多个聚光灯区域合并为一个高亮并集，其余选区统一优雅压暗）
        let spotlights = allItems.filter { $0.kind == .spotlight }
        if !spotlights.isEmpty {
            drawSpotlights(spotlights, selectionSize: selectionSize, in: ctx)
        }

        // 第 3 层：荧光高亮笔（半透明宽笔触，置于普通矢量图形之下）
        for item in allItems where item.kind == .highlight {
            drawHighlight(item, in: ctx)
        }

        // 第 4 层：常规矢量标注（按用户绘制先后顺次绘制）
        for item in allItems {
            switch item.kind {
            case .rect:
                drawRect(item, in: ctx)
            case .ellipse:
                drawEllipse(item, in: ctx)
            case .arrow:
                drawArrow(item, in: ctx)
            case .pen:
                drawPen(item, in: ctx)
            case .text:
                drawText(item, in: ctx)
            case .counter:
                drawCounter(item, in: ctx)
            case .mosaic, .spotlight, .highlight:
                break
            }
        }

        ctx.restoreGState()
    }

    /// 仅在交互画布上绘制选中标注的控制框与可拖拽手柄（导出时不调用）
    static func drawSelectionChrome(for annotation: Annotation, in ctx: CGContext) {
        ctx.saveGState()

        if annotation.kind != .arrow {
            let bounds = annotation.effectiveBounds.insetBy(dx: -3, dy: -3)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(2.2)
            ctx.stroke(bounds)

            ctx.setStrokeColor(NSColor.systemBlue.cgColor)
            ctx.setLineWidth(1.2)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.stroke(bounds)
            ctx.setLineDash(phase: 0, lengths: [])
        }

        let handles = AnnotationHitTester.handles(for: annotation)
        let radius: CGFloat = 4.5
        for entry in handles {
            let handleRect = CGRect(
                x: entry.point.x - radius,
                y: entry.point.y - radius,
                width: radius * 2,
                height: radius * 2
            )
            ctx.setShadow(
                offset: CGSize(width: 0, height: 1),
                blur: 3,
                color: NSColor.black.withAlphaComponent(0.35).cgColor
            )
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: handleRect)
            ctx.setShadow(offset: .zero, blur: 0, color: nil)

            ctx.setStrokeColor(NSColor.systemBlue.cgColor)
            ctx.setLineWidth(1.6)
            ctx.strokeEllipse(in: handleRect)
        }

        ctx.restoreGState()
    }

    // MARK: - 各工具独立渲染实现

    private static func drawRect(_ item: Annotation, in ctx: CGContext) {
        let rect = item.frame.standardized
        guard rect.width >= 1, rect.height >= 1 else { return }

        ctx.saveGState()
        let corner = min(5.0, min(rect.width, rect.height) * 0.18)
        let path = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)

        if item.style.isFilled {
            ctx.setFillColor(item.style.color.withAlpha(0.22).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
        }

        ctx.setStrokeColor(item.style.color.cgColor)
        ctx.setLineWidth(item.style.lineWidth)
        ctx.setLineJoin(.round)
        ctx.setShadow(
            offset: CGSize(width: 0, height: 1),
            blur: 2.5,
            color: NSColor.black.withAlphaComponent(0.22).cgColor
        )
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawEllipse(_ item: Annotation, in ctx: CGContext) {
        let rect = item.frame.standardized
        guard rect.width >= 1, rect.height >= 1 else { return }

        ctx.saveGState()
        if item.style.isFilled {
            ctx.setFillColor(item.style.color.withAlpha(0.22).cgColor)
            ctx.fillEllipse(in: rect)
        }

        ctx.setStrokeColor(item.style.color.cgColor)
        ctx.setLineWidth(item.style.lineWidth)
        ctx.setShadow(
            offset: CGSize(width: 0, height: 1),
            blur: 2.5,
            color: NSColor.black.withAlphaComponent(0.22).cgColor
        )
        ctx.strokeEllipse(in: rect)
        ctx.restoreGState()
    }

    /// 专业锥形现代矢量箭头：尾细头粗的流畅箭身 + 优雅微凹燕尾箭翼
    private static func drawArrow(_ item: Annotation, in ctx: CGContext) {
        guard item.points.count >= 2 else { return }
        let start = item.points[0]
        let end = item.points[1]
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length >= 3.0 else { return }

        let ux = dx / length
        let uy = dy / length
        let px = -uy
        let py = ux

        let stroke = item.style.lineWidth
        let headLength = min(length * 0.58, max(14.0, stroke * 4.8))
        let headHalfWidth = max(6.5, stroke * 2.35)
        let neckHalfWidth = max(1.6, stroke * 0.72)
        let tailHalfWidth = max(0.9, stroke * 0.34)
        let neckDistFromTip = headLength * 0.80

        let baseCenter = CGPoint(x: end.x - ux * headLength, y: end.y - uy * headLength)
        let neckCenter = CGPoint(x: end.x - ux * neckDistFromTip, y: end.y - uy * neckDistFromTip)

        let leftWing = CGPoint(x: baseCenter.x + px * headHalfWidth, y: baseCenter.y + py * headHalfWidth)
        let rightWing = CGPoint(x: baseCenter.x - px * headHalfWidth, y: baseCenter.y - py * headHalfWidth)
        let leftNeck = CGPoint(x: neckCenter.x + px * neckHalfWidth, y: neckCenter.y + py * neckHalfWidth)
        let rightNeck = CGPoint(x: neckCenter.x - px * neckHalfWidth, y: neckCenter.y - py * neckHalfWidth)
        let leftTail = CGPoint(x: start.x + px * tailHalfWidth, y: start.y + py * tailHalfWidth)
        let rightTail = CGPoint(x: start.x - px * tailHalfWidth, y: start.y - py * tailHalfWidth)

        let path = CGMutablePath()
        path.move(to: end)
        path.addLine(to: leftWing)
        path.addLine(to: leftNeck)
        path.addLine(to: leftTail)
        path.addQuadCurve(
            to: rightTail,
            control: CGPoint(x: start.x - ux * tailHalfWidth * 1.4, y: start.y - uy * tailHalfWidth * 1.4)
        )
        path.addLine(to: rightNeck)
        path.addLine(to: rightWing)
        path.closeSubpath()

        ctx.saveGState()
        ctx.setFillColor(item.style.color.cgColor)
        ctx.setShadow(
            offset: CGSize(width: 0, height: 1.5),
            blur: 3.0,
            color: NSColor.black.withAlphaComponent(0.26).cgColor
        )
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func drawPen(_ item: Annotation, in ctx: CGContext) {
        guard !item.points.isEmpty else { return }
        let path = GeometryHelpers.buildSmoothedPath(from: item.points)

        ctx.saveGState()
        ctx.setStrokeColor(item.style.color.cgColor)
        ctx.setLineWidth(item.style.lineWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawHighlight(_ item: Annotation, in ctx: CGContext) {
        guard !item.points.isEmpty else { return }
        let path = GeometryHelpers.buildSmoothedPath(from: item.points)
        let highlightWidth = max(14.0, item.style.lineWidth * 4.5)

        ctx.saveGState()
        ctx.setStrokeColor(item.style.color.withAlpha(0.36).cgColor)
        ctx.setLineWidth(highlightWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawText(_ item: Annotation, in ctx: CGContext) {
        guard let text = item.text, !text.isEmpty else { return }

        let drawRect = item.frame.standardized
        guard drawRect.width >= 1, drawRect.height >= 1 else { return }

        let ctFont = NSFont.systemFont(ofSize: item.style.fontSize, weight: .semibold) as CTFont

        ctx.saveGState()

        let textCGColor: CGColor
        let needsTextShadow: Bool

        switch item.style.textBackground {
        case .none:
            textCGColor = item.style.color.cgColor
            needsTextShadow = true

        case .solidBadge:
            let bgRect = drawRect.insetBy(dx: -8, dy: -5)
            let corner = min(9.0, bgRect.height * 0.32)
            let badgePath = CGPath(roundedRect: bgRect, cornerWidth: corner, cornerHeight: corner, transform: nil)
            ctx.setShadow(
                offset: CGSize(width: 0, height: 2),
                blur: 6,
                color: NSColor.black.withAlphaComponent(0.24).cgColor
            )
            ctx.setFillColor(item.style.color.cgColor)
            ctx.addPath(badgePath)
            ctx.fillPath()
            ctx.setShadow(offset: .zero, blur: 0, color: nil)

            textCGColor = item.style.color.relativeLuminance > 0.72
                ? CGColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1.0)
                : CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
            needsTextShadow = false

        case .frostedCard:
            let bgRect = drawRect.insetBy(dx: -8, dy: -5)
            let corner = min(9.0, bgRect.height * 0.32)
            let cardPath = CGPath(roundedRect: bgRect, cornerWidth: corner, cornerHeight: corner, transform: nil)
            let isDarkText = item.style.color.relativeLuminance < 0.28
            let cardFill = isDarkText
                ? NSColor(white: 0.97, alpha: 0.88).cgColor
                : NSColor(white: 0.09, alpha: 0.78).cgColor
            let borderStroke = isDarkText
                ? NSColor.black.withAlphaComponent(0.12).cgColor
                : NSColor.white.withAlphaComponent(0.18).cgColor

            ctx.setShadow(
                offset: CGSize(width: 0, height: 2),
                blur: 6,
                color: NSColor.black.withAlphaComponent(0.25).cgColor
            )
            ctx.setFillColor(cardFill)
            ctx.addPath(cardPath)
            ctx.fillPath()
            ctx.setShadow(offset: .zero, blur: 0, color: nil)

            ctx.setStrokeColor(borderStroke)
            ctx.setLineWidth(0.9)
            ctx.addPath(cardPath)
            ctx.strokePath()

            textCGColor = item.style.color.cgColor
            needsTextShadow = false
        }

        // 使用纯 CoreText 在 CGContext 上绘制多行文字，100% 线程安全（导出在后台线程调用），
        // 避免后台线程操作 AppKit NSGraphicsContext / TextKit 引起的竞态或偶发崩溃
        var lineBreak = CTLineBreakMode.byWordWrapping
        var lineSpacing: CGFloat = 2.0
        let paragraphStyle = withUnsafePointer(to: &lineBreak) { breakPtr in
            withUnsafePointer(to: &lineSpacing) { spacingPtr in
                let settings = [
                    CTParagraphStyleSetting(
                        spec: .lineBreakMode,
                        valueSize: MemoryLayout<CTLineBreakMode>.size,
                        value: breakPtr
                    ),
                    CTParagraphStyleSetting(
                        spec: .minimumLineSpacing,
                        valueSize: MemoryLayout<CGFloat>.size,
                        value: spacingPtr
                    ),
                    CTParagraphStyleSetting(
                        spec: .maximumLineSpacing,
                        valueSize: MemoryLayout<CGFloat>.size,
                        value: spacingPtr
                    )
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            }
        }

        let attributes: [CFString: Any] = [
            kCTFontAttributeName: ctFont,
            kCTForegroundColorAttributeName: textCGColor,
            kCTParagraphStyleAttributeName: paragraphStyle
        ]
        let attributed = CFAttributedStringCreate(
            kCFAllocatorDefault,
            text as CFString,
            attributes as CFDictionary
        )!
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)

        // 切入局部 y 向上坐标系（左下为原点，顶部对应 drawRect.minY），使 CoreText 正向绘制
        ctx.translateBy(x: drawRect.minX, y: drawRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity

        if needsTextShadow {
            ctx.setShadow(
                offset: CGSize(width: 0, height: 1.0),
                blur: 2.8,
                color: NSColor.black.withAlphaComponent(0.40).cgColor
            )
        }

        let framePath = CGPath(rect: CGRect(origin: .zero, size: drawRect.size), transform: nil)
        let ctFrame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), framePath, nil)
        CTFrameDraw(ctFrame, ctx)
        ctx.restoreGState()
    }

    private static func drawMosaic(
        _ item: Annotation,
        isDraft: Bool,
        in ctx: CGContext,
        environment: RenderEnvironment
    ) {
        let localRect = item.frame.standardized
        guard localRect.width >= 2, localRect.height >= 2 else { return }

        ctx.saveGState()
        if item.style.mosaicMode == .solidRedact {
            // 不可逆安全黑条遮挡（防马赛克还原攻击），带极微弱斜纹质感
            let corner = min(4.0, min(localRect.width, localRect.height) * 0.16)
            let path = CGPath(roundedRect: localRect, cornerWidth: corner, cornerHeight: corner, transform: nil)
            ctx.addPath(path)
            ctx.clip()

            ctx.setFillColor(NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 1.0).cgColor)
            ctx.fill(localRect)

            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.06).cgColor)
            ctx.setLineWidth(1.0)
            let step: CGFloat = 10
            var offset = -localRect.height
            while offset < localRect.width + localRect.height {
                ctx.move(to: CGPoint(x: localRect.minX + offset, y: localRect.minY))
                ctx.addLine(to: CGPoint(x: localRect.minX + offset - localRect.height, y: localRect.maxY))
                offset += step
            }
            ctx.strokePath()
        } else {
            let displayRectTopLeft = CoordinateSpace.selectionRectToDisplayTopLeft(
                localRect,
                selectionTopLeft: environment.selectionInDisplayTopLeft
            )
            if let tile = environment.mosaicCache.filteredTile(
                from: environment.frozenImage,
                displayRectTopLeft: displayRectTopLeft,
                screenSizePt: environment.screenSizePt,
                mode: item.style.mosaicMode,
                intensity: item.style.mosaicIntensity
            ), environment.screenSizePt.width > 0 {
                // 结果图覆盖的区域（截图像素）→ 选区内点坐标；按色块网格 / 采样边距可能比打码框略大，裁回打码框
                let pxPerPt = CGFloat(environment.frozenImage.width) / environment.screenSizePt.width
                let coverDisplay = CGRect(
                    x: tile.coveredPixelRect.minX / pxPerPt,
                    y: tile.coveredPixelRect.minY / pxPerPt,
                    width: tile.coveredPixelRect.width / pxPerPt,
                    height: tile.coveredPixelRect.height / pxPerPt
                )
                let coverLocal = CoordinateSpace.displayTopLeftRectToSelection(
                    coverDisplay,
                    selectionTopLeft: environment.selectionInDisplayTopLeft
                )
                ctx.clip(to: localRect)
                ctx.translateBy(x: 0, y: coverLocal.minY + coverLocal.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.interpolationQuality = tile.usesNearestNeighbor ? .none : .high
                ctx.draw(tile.image, in: coverLocal)
            }
        }
        ctx.restoreGState()

        // 正在拖动打码框时叠加清晰虚线轮廓，浅色背景上也能精准看清打码范围
        if isDraft {
            ctx.saveGState()
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(localRect)
            ctx.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(1.0)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.stroke(localRect)
            ctx.restoreGState()
        }
    }

    /// 聚光灯：合并全部聚光灯区域为非压暗洞口，其余选区优雅压暗 55%
    private static func drawSpotlights(
        _ spotlights: [Annotation],
        selectionSize: CGSize,
        in ctx: CGContext
    ) {
        let fullSelection = CGRect(origin: .zero, size: selectionSize)

        ctx.saveGState()
        // 依次叠加“聚光灯外侧”的奇偶裁剪：多次裁剪取交集 = 所有聚光灯之外的区域，重叠的聚光灯自然融合。
        // 以前用透明图层 + clear 混合挖洞，每次绘制都要分配一整张选区大小的离屏缓冲（4K 约 33MB），
        // 拖动聚光灯时每帧一次，既卡手又让 CoreGraphics 常驻缓存几十 MB
        ctx.saveGState()
        for spot in spotlights {
            let rect = spot.frame.standardized
            guard rect.width >= 2, rect.height >= 2 else { continue }
            let corner = min(6.0, min(rect.width, rect.height) * 0.2)
            let outside = CGMutablePath()
            outside.addRect(fullSelection.insetBy(dx: -1, dy: -1))
            outside.addPath(CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil))
            ctx.addPath(outside)
            ctx.clip(using: .evenOdd)
        }
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.55).cgColor)
        ctx.fill(fullSelection)
        ctx.restoreGState()

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.42).cgColor)
        ctx.setLineWidth(1.0)
        for spot in spotlights {
            let rect = spot.frame.standardized
            guard rect.width >= 2, rect.height >= 2 else { continue }
            let corner = min(6.0, min(rect.width, rect.height) * 0.2)
            let path = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
            ctx.addPath(path)
            ctx.strokePath()
        }

        ctx.restoreGState()
    }

    /// 高清矢量序号徽章（带白边与微阴影，自动按亮暗背景选黑/白字色）
    private static func drawCounter(_ item: Annotation, in ctx: CGContext) {
        let number = item.number ?? 1
        let radius = Annotation.counterRadius
        let center = CGPoint(x: item.frame.midX, y: item.frame.midY)
        let circleRect = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: 1.5),
            blur: 3.5,
            color: NSColor.black.withAlphaComponent(0.32).cgColor
        )
        ctx.setFillColor(item.style.color.cgColor)
        ctx.fillEllipse(in: circleRect)
        ctx.setShadow(offset: .zero, blur: 0, color: nil)

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(2.0)
        ctx.strokeEllipse(in: circleRect)

        let textCGColor = item.style.color.relativeLuminance > 0.72
            ? CGColor(srgbRed: 0.12, green: 0.12, blue: 0.12, alpha: 1.0)
            : CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        let fontSize: CGFloat = number >= 10 ? 12.5 : 14.5
        let ctFont = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold) as CTFont

        let attrs: [CFString: Any] = [
            kCTFontAttributeName: ctFont,
            kCTForegroundColorAttributeName: textCGColor
        ]
        let attributed = CFAttributedStringCreate(
            kCFAllocatorDefault,
            "\(number)" as CFString,
            attrs as CFDictionary
        )!
        let line = CTLineCreateWithAttributedString(attributed)
        let glyphBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)

        // 纯 CoreText 绘制，100% 线程安全，按字形视觉包围盒精确居中于圆心
        ctx.translateBy(x: center.x, y: center.y)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(
            x: -glyphBounds.midX,
            y: -glyphBounds.midY
        )
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

// MARK: - macOS 外观美化渲染器（标题栏交通灯 + 真实多层阴影 + 渐变壁纸）

enum BeautifyRenderer {

    /// 在顶左坐标系（pt）下绘制渐变背景壁纸
    static func drawBackground(
        preset: BeautifyBackgroundPreset,
        in rect: CGRect,
        context ctx: CGContext
    ) {
        let colors = preset.gradientColors
        guard colors.count >= 2 else { return }

        ctx.saveGState()
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let cgColors = colors.map(\.cgColor) as CFArray
        let locations: [CGFloat] = colors.enumerated().map { idx, _ in
            CGFloat(idx) / CGFloat(colors.count - 1)
        }
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: cgColors, locations: locations) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.minX, y: rect.minY),
                end: CGPoint(x: rect.maxX, y: rect.maxY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        ctx.restoreGState()
    }

    /// 绘制 macOS 窗口悬浮卡片框架（圆角投影 + 可选原生红黄绿标题栏 + 细腻发丝高光边框）
    ///
    /// - Parameters:
    ///   - contentImage: 已合成标注的选区图像
    ///   - cardRect: 整个窗口卡片（含标题栏与内容区）在顶左坐标系中的矩形（pt）
    ///   - config: 美化配置
    ///   - ctx: 顶左坐标系 CGContext
    static func drawWindowCard(
        contentImage: CGImage,
        cardRect: CGRect,
        config: BeautifyConfig,
        in ctx: CGContext
    ) {
        let radius = max(0, min(config.cornerRadius, min(cardRect.width, cardRect.height) * 0.5))
        let cardPath = radius > 0.1
            ? CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            : CGPath(rect: cardRect, transform: nil)
        let headerHeight = config.effectiveHeaderHeight

        // 1. 真实 macOS 柔和投影：只画在卡片外侧
        //
        // 不能先在卡片下面填一层底色再投影：截图叠在底色上，圆角与边缘抗锯齿的半透明像素
        // 会透出底色，成品出现一圈白边。这里用奇偶裁剪把卡片内部挖掉，
        // 投影形状本身被裁掉、只留外侧阴影，卡片下方没有任何底色。
        if config.shadowEnabled && config.effectivePadding > 0 {
            ctx.saveGState()
            let outside = CGMutablePath()
            outside.addRect(cardRect.insetBy(dx: -200, dy: -200))
            outside.addPath(cardPath)
            ctx.addPath(outside)
            ctx.clip(using: .evenOdd)
            ctx.setShadow(
                offset: CGSize(width: 0, height: 14),
                blur: 28,
                color: NSColor.black.withAlphaComponent(0.32).cgColor
            )
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.addPath(cardPath)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // 2. 裁切至连续圆角区域，绘制标题栏与内容图
        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.clip()

        if headerHeight > 0 {
            let headerRect = CGRect(
                x: cardRect.minX,
                y: cardRect.minY,
                width: cardRect.width,
                height: headerHeight
            )
            drawMacOSWindowHeader(in: headerRect, isDark: config.darkWindowHeader, context: ctx)
        }

        let imageRect = CGRect(
            x: cardRect.minX,
            y: cardRect.minY + headerHeight,
            width: cardRect.width,
            height: max(1, cardRect.height - headerHeight)
        )
        ctx.saveGState()
        ctx.translateBy(x: 0, y: imageRect.minY + imageRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(contentImage, in: imageRect)
        ctx.restoreGState()

        ctx.restoreGState()

        // 3. 内侧发丝描边：只画在卡片内部（裁剪到卡片路径），不向外溢出到壁纸上形成亮边
        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.clip()
        // 一律用暗色发丝线：亮色描边叠在截图内容边缘上，在深色内容上就是一圈白边
        let borderColor = config.darkWindowHeader
            ? NSColor.black.withAlphaComponent(0.35).cgColor
            : NSColor.black.withAlphaComponent(0.12).cgColor
        ctx.setStrokeColor(borderColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(cardPath)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// 仅绘制 macOS 窗口标题栏（含原生红/黄/绿三色交通灯按钮与底部分割线），供画布预览与导出共用
    static func drawMacOSWindowHeader(
        in headerRect: CGRect,
        isDark: Bool,
        context ctx: CGContext
    ) {
        ctx.saveGState()

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let topColor = isDark
            ? CGColor(srgbRed: 0.22, green: 0.22, blue: 0.24, alpha: 1.0)
            : CGColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1.0)
        let bottomColor = isDark
            ? CGColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 1.0)
            : CGColor(srgbRed: 0.91, green: 0.91, blue: 0.93, alpha: 1.0)

        if let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [topColor, bottomColor] as CFArray,
            locations: [0, 1]
        ) {
            ctx.saveGState()
            ctx.clip(to: headerRect)
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: headerRect.midX, y: headerRect.minY),
                end: CGPoint(x: headerRect.midX, y: headerRect.maxY),
                options: []
            )
            ctx.restoreGState()
        }

        // 原生红 / 黄 / 绿交通灯按钮（直径 11.5pt，间距 8pt）
        let lights: [(fill: CGColor, stroke: CGColor)] = [
            (
                CGColor(srgbRed: 1.00, green: 0.37, blue: 0.34, alpha: 1.0),
                CGColor(srgbRed: 0.88, green: 0.26, blue: 0.24, alpha: 0.9)
            ),
            (
                CGColor(srgbRed: 1.00, green: 0.74, blue: 0.18, alpha: 1.0),
                CGColor(srgbRed: 0.88, green: 0.62, blue: 0.10, alpha: 0.9)
            ),
            (
                CGColor(srgbRed: 0.15, green: 0.79, blue: 0.25, alpha: 1.0),
                CGColor(srgbRed: 0.10, green: 0.65, blue: 0.18, alpha: 0.9)
            )
        ]

        let diameter: CGFloat = 11.5
        let startX = headerRect.minX + 12.0
        let centerY = headerRect.midY
        let pitch: CGFloat = 19.5

        for (index, light) in lights.enumerated() {
            let dotRect = CGRect(
                x: startX + CGFloat(index) * pitch,
                y: centerY - diameter * 0.5,
                width: diameter,
                height: diameter
            )
            ctx.setFillColor(light.fill)
            ctx.fillEllipse(in: dotRect)
            ctx.setStrokeColor(light.stroke)
            ctx.setLineWidth(0.6)
            ctx.strokeEllipse(in: dotRect)
        }

        // 底部分割发丝线
        let separator = isDark
            ? NSColor.black.withAlphaComponent(0.45).cgColor
            : NSColor.black.withAlphaComponent(0.10).cgColor
        ctx.setFillColor(separator)
        ctx.fill(CGRect(x: headerRect.minX, y: headerRect.maxY - 0.5, width: headerRect.width, height: 0.5))

        ctx.restoreGState()
    }
}
