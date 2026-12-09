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
    /// - Parameter dirtyRect: 可选脏区域（选区局部坐标系）。传入时仅渲染与该区域相交的标注，
    ///   使超长图滚动与局部交互跳过屏幕外数万像素的标注计算。
    static func render(
        items: [Annotation],
        draft: Annotation? = nil,
        selectionSize: CGSize,
        in ctx: CGContext,
        environment: RenderEnvironment,
        hiddenAnnotationID: UUID? = nil,
        dirtyRect: CGRect? = nil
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
            guard intersectsDirtyRect(item, dirtyRect: dirtyRect) else { continue }
            drawMosaic(item, isDraft: item.id == draftID, in: ctx, environment: environment)
        }

        // 第 2 层：聚光灯（多个聚光灯区域合并为一个高亮并集，其余选区统一优雅压暗）
        let spotlights = allItems.filter { $0.kind == .spotlight }
        if !spotlights.isEmpty {
            drawSpotlights(spotlights, selectionSize: selectionSize, in: ctx)
        }

        // 第 3 层：荧光高亮笔（半透明宽笔触，置于普通矢量图形之下）
        for item in allItems where item.kind == .highlight {
            guard intersectsDirtyRect(item, dirtyRect: dirtyRect) else { continue }
            drawHighlight(item, in: ctx)
        }

        // 第 4 层：常规矢量标注（按用户绘制先后顺次绘制）
        for item in allItems {
            guard item.kind != .mosaic, item.kind != .spotlight, item.kind != .highlight else { continue }
            guard intersectsDirtyRect(item, dirtyRect: dirtyRect) else { continue }
            switch item.kind {
            case .rect:
                drawRect(item, in: ctx)
            case .ellipse:
                drawEllipse(item, in: ctx)
            case .arrow:
                drawArrow(item, in: ctx)
            case .line:
                drawLine(item, in: ctx)
            case .pen:
                drawPen(item, in: ctx)
            case .text:
                drawText(item, in: ctx)
            case .counter:
                drawCounter(item, in: ctx)
            case .watermark:
                drawWatermark(item, in: ctx)
            case .mosaic, .spotlight, .highlight, .eraser:
                break
            }
        }

        ctx.restoreGState()
    }

    /// 判断标注视觉包围盒（含描边、箭头翼、文字底卡与投影余量）是否与当前绘制区域相交
    private static func intersectsDirtyRect(_ item: Annotation, dirtyRect: CGRect?) -> Bool {
        guard let dirtyRect else { return true }
        let margin: CGFloat
        switch item.kind {
        case .highlight:
            margin = max(16.0, item.style.lineWidth * 4.5) + 4
        case .arrow, .line:
            margin = max(20.0, item.style.lineWidth * 5.0)
        case .text:
            margin = 20.0
        default:
            margin = max(12.0, item.style.lineWidth * 2.5 + 8.0)
        }
        return item.effectiveBounds.insetBy(dx: -margin, dy: -margin).intersects(dirtyRect)
    }

    /// 纯 CoreText 线程安全系统字体（导出与剪贴板回调可能在后台线程调用，绝不依赖 AppKit NSFont）
    static func makeTextCTFont(size: CGFloat) -> CTFont {
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, size, nil)
        let traits: [CFString: Any] = [kCTFontWeightTrait: NSFont.Weight.semibold.rawValue]
        let descriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontTraitsAttribute: traits as CFDictionary
        ] as CFDictionary)
        return CTFontCreateCopyWithAttributes(base, size, nil, descriptor)
    }

    /// 纯 CoreText 线程安全等宽数字粗体（用于序号徽章）
    private static func makeCounterCTFont(size: CGFloat) -> CTFont {
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("HelveticaNeue-Bold" as CFString, size, nil)
        let traits: [CFString: Any] = [kCTFontWeightTrait: NSFont.Weight.bold.rawValue]
        let monoNumbers: [[CFString: Any]] = [[
            kCTFontFeatureTypeIdentifierKey: kNumberSpacingType,
            kCTFontFeatureSelectorIdentifierKey: kMonospacedNumbersSelector
        ]]
        let descriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontTraitsAttribute: traits as CFDictionary,
            kCTFontFeatureSettingsAttribute: monoNumbers as CFArray
        ] as CFDictionary)
        return CTFontCreateCopyWithAttributes(base, size, nil, descriptor)
    }

    /// 与 `drawText` 100% 同源的 CoreText 文本段落属性，确保测高与渲染完全一致
    private static func makeTextParagraphStyle() -> CTParagraphStyle {
        var lineBreak = CTLineBreakMode.byWordWrapping
        var lineSpacing: CGFloat = 2.0
        return withUnsafePointer(to: &lineBreak) { breakPtr in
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
    }

    /// 用与 `drawText` 相同的 CoreText 排版引擎计算多行文字所需尺寸（彻底消除中英文混排末行被裁切）
    static func measureTextSize(text: String, fontSize: CGFloat, maxWidth: CGFloat) -> CGSize {
        let safeMaxWidth = max(24, maxWidth)
        let ctFont = makeTextCTFont(size: fontSize)
        let paragraphStyle = makeTextParagraphStyle()
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: ctFont,
            kCTParagraphStyleAttributeName: paragraphStyle
        ]
        guard let attributed = CFAttributedStringCreate(
            kCFAllocatorDefault,
            text as CFString,
            attributes as CFDictionary
        ) else {
            return CGSize(width: safeMaxWidth, height: ceil(fontSize * 1.45))
        }
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let constraints = CGSize(width: safeMaxWidth, height: .greatestFiniteMagnitude)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),
            nil,
            constraints,
            nil
        )
        // CoreText 不计入末尾空换行符的最后一行，若以换行结尾则补足一行高度
        let trailingNewlineExtra: CGFloat = text.hasSuffix("\n") ? ceil(fontSize * 1.4) : 0
        return CGSize(
            width: min(safeMaxWidth, max(16, ceil(suggested.width) + 2)),
            height: max(ceil(fontSize * 1.4), ceil(suggested.height + trailingNewlineExtra) + 2)
        )
    }

    private static let blackCGColor = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    private static let whiteCGColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    private static func srgbGray(_ white: CGFloat, alpha: CGFloat) -> CGColor {
        CGColor(srgbRed: white, green: white, blue: white, alpha: alpha)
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
            color: srgbGray(0, alpha: 0.22)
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
            color: srgbGray(0, alpha: 0.22)
        )
        ctx.strokeEllipse(in: rect)
        ctx.restoreGState()
    }

    /// 专业锥形现代矢量箭头：尾细头粗的流畅箭身 + 优雅微凹燕尾箭翼
    /// 直线：无箭头的两点线段，颜色与线宽沿用当前样式（FR-020）
    private static func drawLine(_ item: Annotation, in ctx: CGContext) {
        guard item.points.count >= 2 else { return }
        let start = item.points[0]
        let end = item.points[1]
        ctx.saveGState()
        ctx.setStrokeColor(item.style.color.nsColor.cgColor)
        ctx.setLineWidth(item.style.lineWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.beginPath()
        ctx.move(to: start)
        ctx.addLine(to: end)
        ctx.strokePath()
        ctx.restoreGState()
    }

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
            color: srgbGray(0, alpha: 0.26)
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

        let ctFont = makeTextCTFont(size: item.style.fontSize)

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
                color: srgbGray(0, alpha: 0.24)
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
                ? srgbGray(0.97, alpha: 0.88)
                : srgbGray(0.09, alpha: 0.78)
            let borderStroke = isDarkText
                ? srgbGray(0, alpha: 0.12)
                : srgbGray(1, alpha: 0.18)

            ctx.setShadow(
                offset: CGSize(width: 0, height: 2),
                blur: 6,
                color: srgbGray(0, alpha: 0.25)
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
        // 避免后台线程操作 AppKit NSGraphicsContext / NSFont 引起的竞态或死锁
        let paragraphStyle = makeTextParagraphStyle()
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: ctFont,
            kCTForegroundColorAttributeName: textCGColor,
            kCTParagraphStyleAttributeName: paragraphStyle
        ]
        guard let attributed = CFAttributedStringCreate(
            kCFAllocatorDefault,
            text as CFString,
            attributes as CFDictionary
        ) else {
            ctx.restoreGState()
            return
        }
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)

        // 切入局部 y 向上坐标系（左下为原点，顶部对应 drawRect.minY），使 CoreText 正向绘制
        ctx.translateBy(x: drawRect.minX, y: drawRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity

        if needsTextShadow {
            ctx.setShadow(
                offset: CGSize(width: 0, height: 1.0),
                blur: 2.8,
                color: srgbGray(0, alpha: 0.40)
            )
        }

        let framePath = CGPath(rect: CGRect(origin: .zero, size: drawRect.size), transform: nil)
        let ctFrame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), framePath, nil)
        CTFrameDraw(ctFrame, ctx)
        ctx.restoreGState()
    }

    /// 绘制文字水印：半透明大字，无底卡、无阴影，不遮挡下方内容
    ///
    /// 与 drawText 同样使用纯 CoreText，保证导出在后台线程也安全。
    private static func drawWatermark(_ item: Annotation, in ctx: CGContext) {
        guard let text = item.text, !text.isEmpty else { return }
        let drawRect = item.frame.standardized
        guard drawRect.width >= 1, drawRect.height >= 1 else { return }

        let ctFont = makeTextCTFont(size: item.style.fontSize)
        let alpha = AnnotationFlowPolicy.watermarkAlpha(requested: item.style.color.alpha)
        let textCGColor = CGColor(
            red: CGFloat(item.style.color.red),
            green: CGFloat(item.style.color.green),
            blue: CGFloat(item.style.color.blue),
            alpha: alpha
        )

        ctx.saveGState()
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: ctFont,
            kCTForegroundColorAttributeName: textCGColor,
            kCTParagraphStyleAttributeName: makeTextParagraphStyle()
        ]
        guard let attributed = CFAttributedStringCreate(
            kCFAllocatorDefault, text as CFString, attributes as CFDictionary
        ) else {
            ctx.restoreGState()
            return
        }
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)

        ctx.translateBy(x: drawRect.minX, y: drawRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity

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

            ctx.setFillColor(CGColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 1.0))
            ctx.fill(localRect)

            ctx.setStrokeColor(srgbGray(1, alpha: 0.06))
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
        ctx.setFillColor(srgbGray(0, alpha: 0.55))
        ctx.fill(fullSelection)
        ctx.restoreGState()

        ctx.setStrokeColor(srgbGray(1, alpha: 0.42))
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
            color: srgbGray(0, alpha: 0.32)
        )
        ctx.setFillColor(item.style.color.cgColor)
        ctx.fillEllipse(in: circleRect)
        ctx.setShadow(offset: .zero, blur: 0, color: nil)

        ctx.setStrokeColor(srgbGray(1, alpha: 0.95))
        ctx.setLineWidth(2.0)
        ctx.strokeEllipse(in: circleRect)

        let textCGColor = item.style.color.relativeLuminance > 0.72
            ? CGColor(srgbRed: 0.12, green: 0.12, blue: 0.12, alpha: 1.0)
            : CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        let fontSize: CGFloat = number >= 10 ? 12.5 : 14.5
        let ctFont = makeCounterCTFont(size: fontSize)

        let attrs: [CFString: Any] = [
            kCTFontAttributeName: ctFont,
            kCTForegroundColorAttributeName: textCGColor
        ]
        guard let attributed = CFAttributedStringCreate(
            kCFAllocatorDefault,
            "\(number)" as CFString,
            attrs as CFDictionary
        ) else {
            ctx.restoreGState()
            return
        }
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
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.32)
            )
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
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
            ? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.12)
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
            ? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45)
            : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.10)
        ctx.setFillColor(separator)
        ctx.fill(CGRect(x: headerRect.minX, y: headerRect.maxY - 0.5, width: headerRect.width, height: 0.5))

        ctx.restoreGState()
    }
}
