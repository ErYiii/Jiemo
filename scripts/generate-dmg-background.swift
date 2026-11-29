#!/usr/bin/env swift
// 生成 DMG 安装窗口背景图（1x + 2x），由 scripts/release.sh 调用
//
// 用法：swift scripts/generate-dmg-background.swift <输出目录> [--unsigned]
//   --unsigned：未经 Apple 公证的构建，在底部加一行首次打开的提示
//
// 布局与 release.sh 中 Finder 窗口布局一一对应：窗口内容区 660×400 pt，
// App 图标中心 (170, 190)，「应用程序」替身中心 (490, 190)（坐标原点在左上角）。
// 图片本身为 1100×700，窗口只显示左上角 660×400，其余部分是防止露白的底色。

import AppKit

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    FileHandle.standardError.write("用法：generate-dmg-background.swift <输出目录> [--unsigned]\n".data(using: .utf8)!)
    exit(1)
}
let outputDirectory = URL(fileURLWithPath: arguments[1], isDirectory: true)
let isUnsigned = arguments.contains("--unsigned")

let canvasSize = CGSize(width: 660, height: 400)
// 实际图片比窗口大一圈：访达把背景贴在窗口左上角，窗口超出图片的部分会露出白色。
// 标题栏高度、系统版本、用户手动拉大窗口都会让内容区比 660×400 大，多出来的部分也铺满宣纸底色。
let imageSize = CGSize(width: 1100, height: 700)
let appIconCenter = CGPoint(x: 170, y: 190)
let applicationsCenter = CGPoint(x: 490, y: 190)

// 与 App 图标一致的宣纸与墨色
let paperTop = NSColor(srgbRed: 0.985, green: 0.972, blue: 0.945, alpha: 1)
let paperBottom = NSColor(srgbRed: 0.955, green: 0.937, blue: 0.900, alpha: 1)
let ink = NSColor(srgbRed: 0.13, green: 0.12, blue: 0.11, alpha: 1)

func render(scale: CGFloat) -> Data {
    let pixelsWide = Int(imageSize.width * scale)
    let pixelsHigh = Int(imageSize.height * scale)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelsWide,
        pixelsHigh: pixelsHigh,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = imageSize

    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = context
    let cg = context.cgContext

    // 翻转为左上角原点，与 Finder 图标坐标一致
    cg.translateBy(x: 0, y: imageSize.height)
    cg.scaleBy(x: 1, y: -1)

    // 宣纸底：窗口高度内上浅下深，横向铺满整张图避免出现竖直接缝；窗口以下保持底色
    paperBottom.setFill()
    CGRect(origin: .zero, size: imageSize).fill()
    let gradient = NSGradient(starting: paperTop, ending: paperBottom)!
    gradient.draw(in: CGRect(x: 0, y: 0, width: imageSize.width, height: canvasSize.height), angle: 90)

    // 一笔淡墨箭头：起笔细、行笔粗、收笔再细，模拟毛笔横画
    let startX = appIconCenter.x + 82
    let endX = applicationsCenter.x - 82
    let y = appIconCenter.y
    let stroke = NSBezierPath()
    stroke.move(to: CGPoint(x: startX, y: y))
    stroke.curve(
        to: CGPoint(x: endX - 14, y: y - 1.2),
        controlPoint1: CGPoint(x: startX + 50, y: y - 3.6),
        controlPoint2: CGPoint(x: endX - 60, y: y - 4.2)
    )
    stroke.curve(
        to: CGPoint(x: startX, y: y),
        controlPoint1: CGPoint(x: endX - 60, y: y + 2.4),
        controlPoint2: CGPoint(x: startX + 50, y: y + 1.6)
    )
    stroke.close()
    ink.withAlphaComponent(0.55).setFill()
    stroke.fill()

    // 箭头尖
    let head = NSBezierPath()
    head.move(to: CGPoint(x: endX, y: y - 1))
    head.line(to: CGPoint(x: endX - 16, y: y - 9))
    head.line(to: CGPoint(x: endX - 12, y: y - 1))
    head.line(to: CGPoint(x: endX - 16, y: y + 7))
    head.close()
    head.fill()

    // 标题
    func drawCentered(_ text: String, y: CGFloat, font: NSFont, color: NSColor) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
            .kern: 0.6
        ]
        // 文字绘制需要未翻转的坐标系，临时还原
        NSGraphicsContext.saveGraphicsState()
        let flip = NSAffineTransform()
        flip.translateX(by: 0, yBy: imageSize.height)
        flip.scaleX(by: 1, yBy: -1)
        flip.concat()
        let size = (text as NSString).size(withAttributes: attributes)
        let rect = CGRect(x: 0, y: imageSize.height - y - size.height, width: canvasSize.width, height: size.height)
        (text as NSString).draw(in: rect, withAttributes: attributes)
        NSGraphicsContext.restoreGraphicsState()
    }

    let titleFont = NSFont(name: "PingFangSC-Medium", size: 17) ?? .systemFont(ofSize: 17, weight: .medium)
    let hintFont = NSFont(name: "PingFangSC-Regular", size: 11.5) ?? .systemFont(ofSize: 11.5)
    drawCentered("把截墨拖到「应用程序」即可安装", y: 46, font: titleFont, color: ink.withAlphaComponent(0.82))

    if isUnsigned {
        drawCentered(
            "首次打开若被系统拦截：系统设置 → 隐私与安全性 → 仍要打开",
            y: 336,
            font: hintFont,
            color: ink.withAlphaComponent(0.52)
        )
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
try render(scale: 1).write(to: outputDirectory.appendingPathComponent("background.png"))
try render(scale: 2).write(to: outputDirectory.appendingPathComponent("background@2x.png"))
print("✅ 已生成 DMG 背景：\(outputDirectory.path)")
