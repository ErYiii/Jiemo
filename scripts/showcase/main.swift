// 截墨 README 演示图生成器（由 scripts/generate-showcase.sh 编译运行，不参与 App 构建）
//
// 做法：先用代码画一张「演示桌面」（编辑器、配置面板里的地址、令牌、电话都是虚构的），
// 当作冻结截图交给截墨真实的覆盖层、工具条、预览卡片与贴图窗口；
// 再用 ScreenCaptureKit 只录制本进程自己的窗口，屏幕上的其他内容不会进入画面。
import AppKit
import ScreenCaptureKit

setvbuf(stdout, nil, _IONBF, 0)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let outDir = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "docs/assets", isDirectory: true)
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

guard let screen = NSScreen.screens.first else { fatalError("没有显示器") }
let screenFrame = screen.frame
let screenSize = screenFrame.size
let scale = screen.backingScaleFactor
/// 设计稿按 1920×1080 布局，其他尺寸的屏幕等比缩放
let k = screenSize.width / 1920.0
func R(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x * k, y: y * k, width: w * k, height: h * k) }
func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * k, y: y * k) }

// MARK: - 绘图工具

func color(_ hex: String, _ a: CGFloat = 1) -> NSColor {
    var v: UInt64 = 0
    Scanner(string: hex.replacingOccurrences(of: "#", with: "")).scanHexInt64(&v)
    return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: a)
}

func text(_ s: String, _ p: CGPoint, size: CGFloat, _ c: NSColor, weight: NSFont.Weight = .regular, mono: Bool = false) {
    let font = mono ? NSFont.monospacedSystemFont(ofSize: size * k, weight: weight) : NSFont.systemFont(ofSize: size * k, weight: weight)
    NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: c]).draw(at: p)
}

func codeLine(_ parts: [(String, String)], _ p: CGPoint) {
    let line = NSMutableAttributedString()
    for (s, hex) in parts {
        line.append(NSAttributedString(string: s, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 14.5 * k, weight: .regular), .foregroundColor: color(hex)
        ]))
    }
    line.draw(at: p)
}

func fill(_ r: CGRect, _ c: NSColor, radius: CGFloat = 0) {
    c.setFill()
    NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
}

func windowFrame(_ r: CGRect, dark: Bool, title: String) {
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 18 * k), blur: 46 * k, color: NSColor.black.withAlphaComponent(0.42).cgColor)
    fill(r, dark ? color("#1E1F24") : color("#FBFBFD"), radius: 12 * k)
    ctx.restoreGState()
    NSColor.white.withAlphaComponent(dark ? 0.08 : 0.0).setStroke()
    NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 12 * k, yRadius: 12 * k).stroke()
    // 标题栏
    let bar = CGRect(x: r.minX, y: r.minY, width: r.width, height: 40 * k)
    let path = NSBezierPath(roundedRect: bar, xRadius: 12 * k, yRadius: 12 * k)
    path.append(NSBezierPath(rect: CGRect(x: bar.minX, y: bar.midY, width: bar.width, height: bar.height / 2)))
    (dark ? color("#2A2B31") : color("#EEEEF2")).setFill()
    path.fill()
    for (i, hex) in ["#FF5F57", "#FEBC2E", "#28C840"].enumerated() {
        fill(CGRect(x: r.minX + (16 + CGFloat(i) * 20) * k, y: r.minY + 14 * k, width: 12 * k, height: 12 * k), color(hex), radius: 6 * k)
    }
    let attr = NSAttributedString(string: title, attributes: [
        .font: NSFont.systemFont(ofSize: 13 * k, weight: .semibold),
        .foregroundColor: dark ? color("#C9CAD1") : color("#3A3A40")
    ])
    attr.draw(at: CGPoint(x: r.midX - attr.size().width / 2, y: r.minY + 11 * k))
}

// MARK: - 演示桌面（全部为虚构内容）

/// 配置面板各行的设计坐标（截图场景复用，标注位置与内容对齐）
let panel = R(980, 236, 840, 560)
let rowY: [CGFloat] = [340, 392, 444, 496, 548].map { $0 * k }
let valueX = panel.minX + 190 * k
let saveButton = CGRect(x: panel.maxX - 170 * k, y: panel.maxY - 78 * k, width: 136 * k, height: 40 * k)
let codeWindow = R(90, 96, 840, 650)

func makeDesktop() -> CGImage {
    let w = Int(screenSize.width * scale), h = Int(screenSize.height * scale)
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: scale, y: -scale)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)

    // 壁纸：深靛蓝到紫，右下暖色光晕
    let bg = NSGradient(colors: [color("#141E46"), color("#3B2A78"), color("#7A3E8E")])!
    bg.draw(in: CGRect(origin: .zero, size: screenSize), angle: -60)
    for (c, x, y, r) in [("#FF8A5B", 1650.0, 980.0, 620.0), ("#4FA3FF", 220.0, 900.0, 520.0), ("#B46CFF", 1300.0, 120.0, 480.0)] {
        let g = NSGradient(colors: [color(c, 0.55), color(c, 0)])!
        g.draw(fromCenter: P(x, y), radius: 0, toCenter: P(x, y), radius: r * k, options: [])
    }

    // 菜单栏
    fill(R(0, 0, 1920, 30), NSColor.white.withAlphaComponent(0.16))
    text("截墨演示", P(22, 6), size: 13.5, .white, weight: .bold)
    for (i, s) in ["文件", "编辑", "显示", "窗口", "帮助"].enumerated() { text(s, P(110 + CGFloat(i) * 58, 6), size: 13.5, .white) }
    text("周日 11月29日  10:24", P(1748, 6), size: 13.5, .white, weight: .medium)

    // 代码编辑器（深色）
    windowFrame(codeWindow, dark: true, title: "ExportService.swift — Jiemo")
    fill(CGRect(x: codeWindow.minX, y: codeWindow.minY + 40 * k, width: 190 * k, height: codeWindow.height - 40 * k), color("#232429"))
    let files: [(String, Bool)] = [("Jiemo", false), ("  App", false), ("  Capture", false), ("  Overlay", false), ("  Annotation", false),
                                   ("  Export", false), ("    ExportService.swift", true), ("    Pasteboard.swift", false), ("  Settings", false), ("JiemoTests", false)]
    for (i, f) in files.enumerated() {
        let y = codeWindow.minY + (60 + CGFloat(i) * 28) * k
        if f.1 { fill(CGRect(x: codeWindow.minX + 8 * k, y: y - 4 * k, width: 174 * k, height: 26 * k), color("#3D5AFE", 0.35), radius: 6 * k) }
        text(f.0, CGPoint(x: codeWindow.minX + 18 * k, y: y), size: 13, f.1 ? .white : color("#A6A8B1"))
    }
    let code: [[(String, String)]] = [
        [("/// 把截图与标注合成为原始分辨率的图像", "#6A9955")],
        [("static func ", "#FF7AB2"), ("composeImage", "#67B7FF"), ("(", "#E4E4E7")],
        [("    snapshot: ", "#E4E4E7"), ("CaptureSnapshot", "#5DD8C0"), (",", "#E4E4E7")],
        [("    document: ", "#E4E4E7"), ("AnnotationDocument", "#5DD8C0")],
        [(") ", "#E4E4E7"), ("throws", "#FF7AB2"), (" -> ", "#E4E4E7"), ("CGImage", "#5DD8C0"), (" {", "#E4E4E7")],
        [("    let ", "#FF7AB2"), ("selection = document.selection.standardized", "#E4E4E7")],
        [("    guard ", "#FF7AB2"), ("selection.width >= ", "#E4E4E7"), ("1", "#D9C97C"), (" else {", "#E4E4E7")],
        [("        throw ", "#FF7AB2"), ("ExportError", "#5DD8C0"), (".invalidSelection", "#E4E4E7")],
        [("    }", "#E4E4E7")],
        [("    // 底图与画布 1:1 像素对应，只做色彩转换", "#6A9955")],
        [("    ctx.interpolationQuality = .", "#E4E4E7"), ("none", "#67B7FF")],
        [("    ctx.", "#E4E4E7"), ("draw", "#67B7FF"), ("(croppedBase, in: canvasRect)", "#E4E4E7")],
        [("    ", "#E4E4E7"), ("AnnotationRenderer", "#5DD8C0"), (".", "#E4E4E7"), ("render", "#67B7FF"), ("(items: document.items,", "#E4E4E7")],
        [("        in: ctx, environment: env)", "#E4E4E7")],
        [("    return ", "#FF7AB2"), ("try ", "#FF7AB2"), ("applyBeautify", "#67B7FF"), ("(to: ctx.", "#E4E4E7"), ("makeImage", "#67B7FF"), ("()!)", "#E4E4E7")],
        [("}", "#E4E4E7")],
        [("", "#E4E4E7")],
        [("/// 剪贴板先承诺、后交付：回车后立即可粘贴", "#6A9955")],
        [("func ", "#FF7AB2"), ("promise", "#67B7FF"), ("() {", "#E4E4E7")],
        [("    item.", "#E4E4E7"), ("setDataProvider", "#67B7FF"), ("(provider, forTypes: [.png])", "#E4E4E7")],
        [("}", "#E4E4E7")]
    ]
    for (i, parts) in code.enumerated() {
        let y = codeWindow.minY + (62 + CGFloat(i) * 26) * k
        text(String(format: "%2d", i + 41), CGPoint(x: codeWindow.minX + 206 * k, y: y), size: 13, color("#5C5E68"), mono: true)
        codeLine(parts, CGPoint(x: codeWindow.minX + 244 * k, y: y))
    }

    // 部署配置面板（浅色）
    windowFrame(panel, dark: false, title: "部署配置 — 生产环境")
    text("服务连接", CGPoint(x: panel.minX + 36 * k, y: panel.minY + 64 * k), size: 20, color("#1C1C1E"), weight: .bold)
    text("保存后约 30 秒内生效，请确认无误再提交。", CGPoint(x: panel.minX + 36 * k, y: panel.minY + 96 * k), size: 13, color("#86868B"))
    let rows: [(String, String)] = [
        ("服务器地址", "203.0.113.42:8443"),
        ("访问令牌", "sk-live-7f3a9c2e5b1d4a8f6e0c93"),
        ("数据库密码", "Jm#2026!prod-demo-only"),
        ("值班电话", "138 0013 8000"),
        ("通知邮箱", "ops@example.com")
    ]
    for (i, row) in rows.enumerated() {
        let y = rowY[i]
        fill(CGRect(x: panel.minX + 28 * k, y: y - 12 * k, width: panel.width - 56 * k, height: 44 * k), i % 2 == 0 ? color("#F2F2F7") : .clear, radius: 8 * k)
        text(row.0, CGPoint(x: panel.minX + 44 * k, y: y), size: 14.5, color("#6E6E73"), weight: .medium)
        text(row.1, CGPoint(x: valueX, y: y), size: 15, color("#1C1C1E"), mono: true)
    }
    // 开关与按钮
    text("启用自动备份", CGPoint(x: panel.minX + 44 * k, y: panel.maxY - 70 * k), size: 14.5, color("#1C1C1E"))
    fill(CGRect(x: panel.minX + 150 * k, y: panel.maxY - 72 * k, width: 44 * k, height: 24 * k), color("#34C759"), radius: 12 * k)
    fill(CGRect(x: panel.minX + 172 * k, y: panel.maxY - 70 * k, width: 20 * k, height: 20 * k), .white, radius: 10 * k)
    fill(CGRect(x: saveButton.minX - 110 * k, y: saveButton.minY, width: 96 * k, height: saveButton.height), color("#E5E5EA"), radius: 9 * k)
    text("取消", CGPoint(x: saveButton.minX - 76 * k, y: saveButton.minY + 10 * k), size: 15, color("#1C1C1E"), weight: .medium)
    fill(saveButton, color("#0A84FF"), radius: 9 * k)
    text("保存更改", CGPoint(x: saveButton.minX + 36 * k, y: saveButton.minY + 10 * k), size: 15, .white, weight: .semibold)

    // 程序坞（通用图形，不使用任何真实应用图标）
    let dock = R(640, 990, 640, 76)
    fill(dock, NSColor.white.withAlphaComponent(0.2), radius: 22 * k)
    let icons: [(String, String)] = [("#5E5CE6", "folder.fill"), ("#0A84FF", "safari.fill"), ("#30D158", "message.fill"), ("#FF9F0A", "note.text"),
                                     ("#FF375F", "music.note"), ("#64D2FF", "terminal.fill"), ("#BF5AF2", "paintbrush.pointed.fill"), ("#8E8E93", "gearshape.fill")]
    for (i, icon) in icons.enumerated() {
        let r = CGRect(x: dock.minX + (20 + CGFloat(i) * 76) * k, y: dock.minY + 10 * k, width: 56 * k, height: 56 * k)
        NSGradient(colors: [color(icon.0).blended(withFraction: 0.25, of: .white)!, color(icon.0)])!
            .draw(in: NSBezierPath(roundedRect: r, xRadius: 13 * k, yRadius: 13 * k), angle: -90)
        if let symbol = NSImage(systemSymbolName: icon.1, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 26 * k, weight: .medium)) {
            let tinted = NSImage(size: symbol.size, flipped: false) { rect in
                symbol.draw(in: rect); NSColor.white.set(); rect.fill(using: .sourceAtop); return true
            }
            tinted.draw(in: CGRect(x: r.midX - symbol.size.width / 2, y: r.midY - symbol.size.height / 2,
                                   width: symbol.size.width, height: symbol.size.height))
        }
    }

    NSGraphicsContext.current = nil
    return ctx.makeImage()!
}

// MARK: - 场景

let desktopImage = makeDesktop()
let snapshot = CaptureSnapshot(
    id: 1, screenFrameAppKit: screenFrame,
    displayBoundsTopLeft: CGRect(origin: .zero, size: screenSize),
    backingScaleFactor: scale, image: desktopImage, windows: []
)
let defaults = UserDefaults(suiteName: "jiemo.showcase")!
defaults.removePersistentDomain(forName: "jiemo.showcase")
let prefs = PreferencesStore(defaults: defaults)

/// 演示桌面窗口：垫在覆盖层下方，工具条的毛玻璃材质采样到的也是演示画面
@MainActor func makeDesktopWindow() -> NSWindow {
    let w = NSWindow(contentRect: screenFrame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
    w.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
    w.isOpaque = true
    w.hasShadow = false
    let v = NSView(frame: CGRect(origin: .zero, size: screenSize))
    v.wantsLayer = true
    v.layer?.contents = desktopImage
    v.layer?.contentsScale = scale
    w.contentView = v
    w.setFrame(screenFrame, display: true)
    w.orderFrontRegardless()
    return w
}

@MainActor final class OverlayStage {
    let window: OverlayWindow
    let canvas: CanvasView
    init(selection: CGRect?, document: AnnotationDocument?) {
        window = OverlayWindow(screenFrame: screenFrame)
        canvas = CanvasView(snapshot: snapshot, preferences: prefs, initialSelection: selection,
                            initialDocument: document, forceAnnotateInPlace: true)
        let backdrop = OverlayBackdropView(snapshot: snapshot)
        let root = NSView(frame: backdrop.frame)
        root.wantsLayer = true
        root.addSubview(backdrop)
        root.addSubview(canvas)
        canvas.backdrop = backdrop
        window.contentView = root
        canvas.invalidateCanvas()
        window.orderFrontRegardless()
    }
    func close() {
        canvas.teardown()
        window.contentView = nil
        window.orderOut(nil)
    }
}

func sleep(_ seconds: Double) async { try? await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }

/// 只录制本进程的窗口，裁出顶左坐标（pt）的区域后保存
@MainActor func capture(_ name: String, crop: CGRect) async throws {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    let pid = ProcessInfo.processInfo.processIdentifier
    let mine = content.windows.filter { $0.owningApplication?.processID == pid }
    guard let display = content.displays.first(where: { $0.frame.origin == .zero }) ?? content.displays.first else { return }
    let filter = SCContentFilter(display: display, including: mine)
    let config = SCStreamConfiguration()
    config.width = Int(screenSize.width * scale)
    config.height = Int(screenSize.height * scale)
    config.showsCursor = false
    config.colorSpaceName = CGColorSpace.sRGB
    let full = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    let bounds = CGRect(origin: .zero, size: screenSize)
    let c = crop.intersection(bounds)
    let px = CGRect(x: c.minX * scale, y: c.minY * scale, width: c.width * scale, height: c.height * scale).integral
    guard let cropped = full.cropping(to: px) else { return }
    let url = outDir.appendingPathComponent("\(name).png")
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cropped, [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144] as CFDictionary)
    CGImageDestinationFinalize(dest)
    print("✓ \(name).png  \(cropped.width)×\(cropped.height)")
}

/// 配置面板上的一组标注（坐标为选区内的点）
func panelAnnotations(in sel: CGRect) -> [Annotation] {
    func local(_ r: CGRect) -> CGRect { r.offsetBy(dx: -sel.minX, dy: -sel.minY) }
    func lp(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - sel.minX, y: p.y - sel.minY) }
    var red = AnnotationStyle(); red.color = AnnotationColor(hex: "#FF3B30"); red.lineWidth = 3.5
    var items: [Annotation] = []
    // 令牌：马赛克；密码：纯色安全遮挡
    var mosaic = AnnotationStyle(); mosaic.mosaicMode = .pixelate; mosaic.mosaicIntensity = 4
    items.append(Annotation(kind: .mosaic, frame: local(CGRect(x: valueX - 6 * k, y: rowY[1] - 6 * k, width: 300 * k, height: 32 * k)), style: mosaic))
    var solid = AnnotationStyle(); solid.mosaicMode = .solidRedact
    items.append(Annotation(kind: .mosaic, frame: local(CGRect(x: valueX - 6 * k, y: rowY[2] - 6 * k, width: 240 * k, height: 32 * k)), style: solid))
    // 高亮服务器地址
    var hl = AnnotationStyle(); hl.color = AnnotationColor(hex: "#FFCC00"); hl.lineWidth = 6
    items.append(Annotation(kind: .highlight, points: [lp(CGPoint(x: valueX, y: rowY[0] + 11 * k)), lp(CGPoint(x: valueX + 176 * k, y: rowY[0] + 11 * k))], style: hl))
    // 保存按钮：红框 + 箭头 + 说明文字
    items.append(Annotation(kind: .rect, frame: local(saveButton.insetBy(dx: -8 * k, dy: -8 * k)), style: red))
    var label = AnnotationStyle(); label.color = AnnotationColor(hex: "#FF3B30"); label.fontSize = 18; label.textBackground = .solidBadge
    let labelText = "确认无误后再保存"
    let labelSize = NSAttributedString(string: labelText, attributes: [.font: NSFont.systemFont(ofSize: 18, weight: .semibold)]).size()
    let labelRect = CGRect(x: saveButton.minX - 330 * k, y: saveButton.minY - 96 * k, width: ceil(labelSize.width) + 4, height: ceil(labelSize.height))
    items.append(Annotation(kind: .text, frame: local(labelRect), style: label, text: labelText))
    items.append(Annotation(kind: .arrow, points: [lp(CGPoint(x: labelRect.maxX + 14, y: labelRect.midY)),
                                                     lp(CGPoint(x: saveButton.minX + 28 * k, y: saveButton.minY - 14 * k))], style: red))
    // 序号
    var badge = AnnotationStyle(); badge.color = AnnotationColor(hex: "#0A84FF")
    for (i, y) in [rowY[0], rowY[1], rowY[2]].enumerated() {
        let c = CGPoint(x: panel.maxX - 70 * k, y: y + 10 * k)
        items.append(Annotation(kind: .counter, frame: local(CGRect(x: c.x - 14, y: c.y - 14, width: 28, height: 28)), style: badge, number: i + 1))
    }
    return items
}

Task { @MainActor in
  do {
    print("屏幕 \(Int(screenSize.width))×\(Int(screenSize.height)) @\(Int(scale))x，输出到 \(outDir.path)")
    let desktop = makeDesktopWindow()
    await sleep(0.6)

    // 1. 原地标注：选区上直接画，工具条贴在下方
    do {
        let sel = CGRect(x: panel.minX + 12 * k, y: panel.minY + 44 * k, width: panel.width - 24 * k, height: panel.height - 56 * k).integral
        var doc = AnnotationDocument(selection: sel)
        panelAnnotations(in: sel).forEach { doc.append($0) }
        let stage = OverlayStage(selection: sel, document: doc)
        stage.canvas.editorState.toggleTool(.arrow)
        await sleep(1.0)
        try await capture("annotate", crop: CGRect(x: sel.minX - 150 * k, y: sel.minY - 90 * k, width: sel.width + 300 * k, height: sel.height + 250 * k))
        stage.close()
    }

    // 2. macOS 窗口外观：按 B 后在选区上实时预览
    do {
        let sel = codeWindow.integral
        var beautify = BeautifyConfig()
        beautify.isEnabled = true
        beautify.background = .sonomaSunset
        beautify.showWindowHeader = false
        let doc = AnnotationDocument(selection: sel, items: [], beautify: beautify)
        let stage = OverlayStage(selection: sel, document: doc)
        stage.canvas.editorState.toggleBeautifyPanel()
        await sleep(1.0)
        try await capture("beautify", crop: CGRect(x: 0, y: 32 * k, width: panel.minX - 6 * k, height: sel.height + 300 * k))
        stage.close()
    }

    // 3. 框选：冻结画面上拖出选区，放大镜与尺寸标签
    do {
        prefs.showMagnifier = true
        let stage = OverlayStage(selection: nil, document: nil)
        let start = CGPoint(x: codeWindow.minX + 226 * k, y: codeWindow.minY + 52 * k)
        let end = CGPoint(x: codeWindow.minX + 668 * k, y: codeWindow.minY + 203 * k)
        func event(_ type: NSEvent.EventType, _ p: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: CGPoint(x: p.x, y: screenSize.height - p.y), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: stage.window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        stage.canvas.mouseMoved(with: event(.mouseMoved, start))
        stage.canvas.mouseDown(with: event(.leftMouseDown, start))
        for i in 1...24 {
            let t = CGFloat(i) / 24
            let p = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            stage.canvas.mouseDragged(with: event(.leftMouseDragged, p))
            await sleep(0.016)
        }
        await sleep(0.8)
        try await capture("select", crop: CGRect(x: codeWindow.minX + 120 * k, y: codeWindow.minY - 10 * k, width: 840 * k, height: 520 * k))
        stage.close()
        prefs.showMagnifier = false
    }

    // 4. 复制完成：预览卡片飞入角落 + 钉在桌面的贴图（桌面降到普通层级，不遮挡这两个浮窗）
    do {
        desktop.level = .normal
        let sel = CGRect(x: panel.minX + 12 * k, y: panel.minY + 44 * k, width: panel.width - 24 * k, height: panel.height - 56 * k).integral
        var doc = AnnotationDocument(selection: sel)
        panelAnnotations(in: sel).forEach { doc.append($0) }
        let image = try ExportService.composeImage(snapshot: snapshot, document: doc, outputColorSpace: ExportService.sRGBColorSpace)
        let png = try ExportService.encodePNG(from: image, backingScale: scale)

        // 贴图：把「剪贴板承诺」那段代码钉在桌面左下角的空白处
        let pinSel = CGRect(x: codeWindow.minX + 236 * k, y: codeWindow.minY + 492 * k, width: 520 * k, height: 112 * k).integral
        let pinImage = try ExportService.composeImage(snapshot: snapshot, document: AnnotationDocument(selection: pinSel), outputColorSpace: ExportService.sRGBColorSpace)
        PinWindowManager.shared.pin(image: pinImage, pngData: try ExportService.encodePNG(from: pinImage, backingScale: scale),
                                    backingScale: scale, initialOrigin: CGPoint(x: screenFrame.minX + 110 * k, y: screenFrame.maxY - 940 * k),
                                    onReannotate: nil, onSave: { _, _, done in done(nil) })

        let cardSize = QuickPreviewGeometry.cardSize(for: CGSize(width: image.width, height: image.height))
        let thumb = QuickPreviewPresenter.makeThumbnail(image, maxPixelSize: CGSize(width: cardSize.width * scale, height: cardSize.height * scale))
        let payload = QuickPreviewPayload(image: image, pngData: png, backingScale: scale,
                                          pixelSize: CGSize(width: image.width, height: image.height), statusBadge: "已复制",
                                          savedFileURL: nil, fileNameTemplate: ExportService.defaultFileNameTemplate,
                                          canAnnotate: true, preRenderedThumbnail: thumb)
        QuickPreviewPresenter.shared.show(payload: payload,
                                          sourceRectGlobal: CGRect(x: sel.minX, y: screenSize.height - sel.maxY, width: sel.width, height: sel.height),
                                          corner: .bottomRight, onAnnotate: {}, onPin: {}, onSave: { done in done(nil) }, onRevealInFinder: { _ in })
        await sleep(2.4)
        try await capture("preview-and-pin", crop: CGRect(origin: .zero, size: screenSize))
        QuickPreviewPresenter.shared.dismissImmediately()
        PinWindowManager.shared.closeAll()
    }

    // 5. 导出成品：标注 + macOS 窗口外观，直接是 App 导出的 PNG
    do {
        let sel = CGRect(x: panel.minX + 12 * k, y: panel.minY + 44 * k, width: panel.width - 24 * k, height: panel.height - 56 * k).integral
        var beautify = BeautifyConfig()
        beautify.isEnabled = true
        beautify.background = .auroraMist
        var doc = AnnotationDocument(selection: sel, items: [], beautify: beautify)
        panelAnnotations(in: sel).forEach { doc.append($0) }
        let image = try ExportService.composeImage(snapshot: snapshot, document: doc, outputColorSpace: ExportService.sRGBColorSpace)
        let url = outDir.appendingPathComponent("export.png")
        try ExportService.encodePNG(from: image, backingScale: scale).write(to: url)
        print("✓ export.png  \(image.width)×\(image.height)")
    }

    desktop.orderOut(nil)
    exit(0)
  } catch {
    print("❌ \(error)")
    exit(1)
  }
}

// 兜底：任何情况下 60 秒后退出，不让全屏窗口留在屏幕上
DispatchQueue.main.asyncAfter(deadline: .now() + 60) { exit(1) }
app.run()
