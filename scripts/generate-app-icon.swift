#!/usr/bin/env swift
// 截墨 App 图标生成脚本
//
// 用法：swift scripts/generate-app-icon.swift [输出目录]
// 默认输出到 Jiemo/Resources/Assets.xcassets/AppIcon.appiconset/
//
// 设计：宣纸底上一笔书法横画（墨），一个截图选区框住中段：选区内浓墨、选区外淡墨，
// 正是截墨截图时“选区内原亮度、选区外压暗”的样子（截）；右下角一枚朱红印章点睛。全部矢量绘制，按 1024 画布生成后高质量缩放到各尺寸。

import AppKit
import CoreGraphics
import CoreText
import Foundation

let canvas: CGFloat = 1024

// MARK: - 可调参数

/// 图标主体（squircle）在 1024 画布中的尺寸与位置，遵循 macOS 图标网格（824 内容区）
let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
/// 书法横画的中心线（三次贝塞尔：起笔左侧略低，向右上微微扬起后收笔）
let strokeStart = CGPoint(x: 176, y: 446)
let strokeControl1 = CGPoint(x: 356, y: 536)
let strokeControl2 = CGPoint(x: 572, y: 556)
let strokeEnd = CGPoint(x: 770, y: 552)
/// 笔画最大宽度
let strokeMaxWidth: CGFloat = 158
/// 截图选区（选区内浓墨、选区外淡墨）
let selectionRect = CGRect(x: 392, y: 376, width: 384, height: 296)
/// 选区外笔画的墨色浓度（对应截图时选区外被压暗）
let outsideInkAlpha: CGFloat = 0.22

// MARK: - 颜色

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

let paperTop = rgb(0xFBF8F1)
let paperBottom = rgb(0xEAE3D4)
let inkCore = rgb(0x2A2A30)
let inkEdge = rgb(0x0C0C0E)
let sealRed = rgb(0xC9372C)
let sealRedDark = rgb(0xA92A22)

// MARK: - 几何

/// macOS 风格超椭圆（squircle）路径
func squirclePath(in rect: CGRect, exponent n: CGFloat = 5.0) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2, b = rect.height / 2
    let cx = rect.midX, cy = rect.midY
    let steps = 720
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = cx + a * (c >= 0 ? 1 : -1) * pow(abs(c), 2 / n)
        let y = cy + b * (s >= 0 ? 1 : -1) * pow(abs(s), 2 / n)
        if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
    }
    path.closeSubpath()
    return path
}

func bezierPoint(_ t: CGFloat) -> CGPoint {
    let u = 1 - t
    let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
    return CGPoint(
        x: a * strokeStart.x + b * strokeControl1.x + c * strokeControl2.x + d * strokeEnd.x,
        y: a * strokeStart.y + b * strokeControl1.y + c * strokeControl2.y + d * strokeEnd.y
    )
}

func bezierTangent(_ t: CGFloat) -> CGVector {
    let u = 1 - t
    let dx = 3 * u * u * (strokeControl1.x - strokeStart.x)
        + 6 * u * t * (strokeControl2.x - strokeControl1.x)
        + 3 * t * t * (strokeEnd.x - strokeControl2.x)
    let dy = 3 * u * u * (strokeControl1.y - strokeStart.y)
        + 6 * u * t * (strokeControl2.y - strokeControl1.y)
        + 3 * t * t * (strokeEnd.y - strokeControl2.y)
    let len = max(0.0001, sqrt(dx * dx + dy * dy))
    return CGVector(dx: dx / len, dy: dy / len)
}

/// 笔画宽度随进度变化：起笔顿笔饱满 → 行笔略收 → 收笔渐细（飞白处由后续擦除完成）
func strokeWidth(_ t: CGFloat) -> CGFloat {
    let head = t < 0.12 ? 0.86 + 0.14 * sin(t / 0.12 * .pi / 2) : 1.0
    let body = 1.0 - 0.10 * sin(min(1, max(0, (t - 0.12) / 0.6)) * .pi)
    let tail = t > 0.66 ? 1.0 - 0.62 * pow((t - 0.66) / 0.34, 1.5) : 1.0
    let wobble = 1 + 0.015 * sin(t * 17) + 0.006 * sin(t * 41 + 1)
    return strokeMaxWidth * head * body * tail * wobble
}

/// 书法横画轮廓：沿中心线两侧偏移，起笔加圆头
func brushStrokePath() -> CGPath {
    let steps = 400
    var left: [CGPoint] = [], right: [CGPoint] = []
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps)
        let p = bezierPoint(t)
        let d = bezierTangent(t)
        let n = CGVector(dx: -d.dy, dy: d.dx)
        // 毛笔笔锋略斜：上沿比下沿稍前移，形成自然的斜切起收笔
        let w = strokeWidth(t) / 2
        // 上下两侧各自独立的细微毛边，避免“管子”般的对称感
        let wl = w * (1 + 0.018 * sin(t * 23 + 0.3) + 0.006 * sin(t * 71 + 2.0))
        let wr = w * (1 + 0.022 * sin(t * 19 + 1.7) + 0.007 * sin(t * 59 + 0.6))
        left.append(CGPoint(x: p.x + n.dx * wl + d.dx * wl * 0.16, y: p.y + n.dy * wl + d.dy * wl * 0.16))
        right.append(CGPoint(x: p.x - n.dx * wr - d.dx * wr * 0.16, y: p.y - n.dy * wr - d.dy * wr * 0.16))
    }
    let path = CGMutablePath()
    path.addLines(between: left + right.reversed())
    path.closeSubpath()
    return path
}

/// 起笔顿笔：笔锋按下形成的略向左上突出的斜圆头（单独路径，避免与笔画轮廓绕向相反而互相抵消）
func brushHeadPath() -> CGPath {
    let p = bezierPoint(0.0)
    let w = strokeWidth(0.0)
    let rect = CGRect(x: p.x - w * 0.42, y: p.y - w * 0.50, width: w * 0.80, height: w * 1.02)
    var transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
        .rotated(by: -0.35)
        .translatedBy(x: -rect.midX, y: -rect.midY)
    return CGPath(ellipseIn: rect, transform: &transform)
}

/// 在当前透明图层中擦出飞白：收笔段若干条沿笔势的细缝，越靠末端越长越多
func eraseDryBrush(_ ctx: CGContext) {
    var rng = SeededRandom(state: 7)
    ctx.saveGState()
    ctx.setBlendMode(.destinationOut)
    ctx.setLineCap(.round)
    for _ in 0..<13 {
        let f = -0.40 + rng.next() * 0.80
        let start = 0.66 + rng.next() * 0.24
        let width = 2.5 + rng.next() * 5.5
        ctx.setLineWidth(width)
        ctx.setStrokeColor(rgb(0x000000, 0.55 + rng.next() * 0.45))
        var first = true
        var t = start
        while t <= 1.0 {
            let p = bezierPoint(t)
            let d = bezierTangent(t)
            let n = CGVector(dx: -d.dy, dy: d.dx)
            let off = f * strokeWidth(t)
            let q = CGPoint(x: p.x + n.dx * off, y: p.y + n.dy * off)
            if first { ctx.move(to: q); first = false } else { ctx.addLine(to: q) }
            t += 0.004
        }
        ctx.strokePath()
    }
    ctx.restoreGState()
}

/// 确定性伪随机（保证每次生成结果一致）
struct SeededRandom {
    var state: UInt64
    mutating func next() -> CGFloat {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return CGFloat((state >> 33) % 1_000_000) / 1_000_000
    }
}

// MARK: - 绘制

/// 绘制完整笔画（含飞白）到一个透明图层，返回图像
func renderBrushLayer() -> CGImage {
    let ctx = CGContext(
        data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    // 墨色：沿笔势从起笔的浓黑过渡到收笔的稍淡（墨量递减）
    let gradient = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
        colors: [inkEdge, inkEdge, inkCore] as CFArray,
        locations: [0, 0.55, 1]
    )!
    for shape in [brushStrokePath(), brushHeadPath()] {
        ctx.saveGState()
        ctx.addPath(shape)
        ctx.clip()
        ctx.drawLinearGradient(gradient, start: strokeStart, end: strokeEnd, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.restoreGState()
    }
    eraseDryBrush(ctx)
    return ctx.makeImage()!
}

func drawIcon(_ ctx: CGContext) {
    let body = squirclePath(in: bodyRect)

    // 1. 图标外投影（macOS 图标规范自带的柔和落影）
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0x000000, 0.30))
    ctx.addPath(body)
    ctx.setFillColor(paperBottom)
    ctx.fillPath()
    ctx.restoreGState()

    // 2. 宣纸底：上亮下暖的纵向渐变 + 极淡纤维纹理
    ctx.saveGState()
    ctx.addPath(body)
    ctx.clip()
    let paper = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
        colors: [paperTop, paperBottom] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawLinearGradient(
        paper,
        start: CGPoint(x: 0, y: bodyRect.maxY),
        end: CGPoint(x: 0, y: bodyRect.minY),
        options: []
    )
    var rng = SeededRandom(state: 20261128)
    ctx.setLineCap(.round)
    for _ in 0..<140 {
        let x = bodyRect.minX + rng.next() * bodyRect.width
        let y = bodyRect.minY + rng.next() * bodyRect.height
        let len = 18 + rng.next() * 60
        let angle = (rng.next() - 0.5) * 0.9
        ctx.setStrokeColor(rgb(0x8A7A5C, 0.03 + rng.next() * 0.025))
        ctx.setLineWidth(0.8 + rng.next() * 1.2)
        ctx.move(to: CGPoint(x: x, y: y))
        ctx.addLine(to: CGPoint(x: x + cos(angle) * len, y: y + sin(angle) * len))
        ctx.strokePath()
    }

    // 3. 书法横画：选区外淡墨（如截图时被压暗），选区内浓墨
    let brush = renderBrushLayer()
    let full = CGRect(x: 0, y: 0, width: canvas, height: canvas)
    ctx.saveGState()
    ctx.setAlpha(outsideInkAlpha)
    ctx.draw(brush, in: full)
    ctx.restoreGState()

    ctx.saveGState()
    ctx.clip(to: selectionRect)
    // 选区内笔画落在纸上的极淡晕染，增加“吃纸”的质感
    ctx.setShadow(offset: .zero, blur: 6, color: rgb(0x000000, 0.25))
    ctx.draw(brush, in: full)
    ctx.restoreGState()

    // 选区四角取景标记（截）：墨色 L 形折角
    let arm: CGFloat = 58
    let gap: CGFloat = 20
    let r = selectionRect.insetBy(dx: -gap, dy: -gap)
    ctx.saveGState()
    ctx.setStrokeColor(rgb(0x1B1B1F, 0.92))
    ctx.setLineWidth(15)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    let corners: [(CGPoint, CGFloat, CGFloat)] = [
        (CGPoint(x: r.minX, y: r.maxY), 1, -1),
        (CGPoint(x: r.maxX, y: r.maxY), -1, -1),
        (CGPoint(x: r.minX, y: r.minY), 1, 1),
        (CGPoint(x: r.maxX, y: r.minY), -1, 1)
    ]
    for (p, sx, sy) in corners {
        ctx.move(to: CGPoint(x: p.x, y: p.y + sy * arm))
        ctx.addLine(to: p)
        ctx.addLine(to: CGPoint(x: p.x + sx * arm, y: p.y))
    }
    ctx.strokePath()
    ctx.restoreGState()

    // 4. 朱红印章（右下），白文“截”
    let sealSize: CGFloat = 116
    let sealRect = CGRect(x: bodyRect.maxX - 100 - sealSize, y: bodyRect.minY + 96, width: sealSize, height: sealSize)
    ctx.saveGState()
    let sealPath = CGPath(roundedRect: sealRect, cornerWidth: 16, cornerHeight: 16, transform: nil)
    ctx.addPath(sealPath)
    ctx.clip()
    let sealGradient = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
        colors: [sealRed, sealRedDark] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawLinearGradient(
        sealGradient,
        start: CGPoint(x: sealRect.minX, y: sealRect.maxY),
        end: CGPoint(x: sealRect.maxX, y: sealRect.minY),
        options: []
    )
    // 印泥斑驳：少量浅色小点，避免“塑料感”
    var sealRng = SeededRandom(state: 88)
    for _ in 0..<26 {
        let x = sealRect.minX + sealRng.next() * sealRect.width
        let y = sealRect.minY + sealRng.next() * sealRect.height
        let r = 1.5 + sealRng.next() * 3.5
        ctx.setFillColor(rgb(0xF6E9DF, 0.10 + sealRng.next() * 0.12))
        ctx.fillEllipse(in: CGRect(x: x, y: y, width: r, height: r))
    }
    // 白文“截”字
    let fontNames = ["STSongti-SC-Black", "STSongti-SC-Bold", "Songti SC", "PingFangSC-Semibold"]
    let font = fontNames.lazy.compactMap { name -> CTFont? in
        let f = CTFontCreateWithName(name as CFString, 80, nil)
        return (CTFontCopyPostScriptName(f) as String).lowercased().contains("song")
            || name.hasPrefix("PingFang") ? f : nil
    }.first ?? CTFontCreateWithName("PingFangSC-Semibold" as CFString, 80, nil)
    let attr = NSAttributedString(string: "截", attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): rgb(0xFFF7F0, 0.96)
    ])
    let line = CTLineCreateWithAttributedString(attr)
    let bounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
    ctx.textPosition = CGPoint(
        x: sealRect.midX - bounds.width / 2 - bounds.minX,
        y: sealRect.midY - bounds.height / 2 - bounds.minY
    )
    CTLineDraw(line, ctx)
    ctx.restoreGState()

    // 5. 主体内侧极淡描边，让图标在浅色背景（访达、Dock）上边缘清晰
    ctx.saveGState()
    ctx.addPath(body)
    ctx.clip()
    ctx.addPath(body)
    ctx.setStrokeColor(rgb(0x000000, 0.10))
    ctx.setLineWidth(2)
    ctx.strokePath()
    ctx.restoreGState()
}

// MARK: - 输出

func renderMaster() -> CGImage {
    let ctx = CGContext(
        data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    drawIcon(ctx)
    return ctx.makeImage()!
}

func resized(_ image: CGImage, to px: Int) -> CGImage {
    let ctx = CGContext(
        data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: px, height: px))
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "icon", code: 1)
    }
    try data.write(to: url)
}

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "Jiemo/Resources/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let master = renderMaster()
let outputs: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
]
for (name, px) in outputs {
    let image = px == 1024 ? master : resized(master, to: px)
    try writePNG(image, to: outDir.appendingPathComponent(name))
}
print("✅ 已生成 \(outputs.count) 个图标尺寸 → \(outDir.path)")
