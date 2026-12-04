// 长截图端到端验证（由 scripts/stress-test.sh scroll 运行，不参与 App 构建）
//
// 真实链路：SCStream 采集 → 行签名对齐 → 拼接 → 成品，逐行解码验证。
// - 子进程（scrollpage 模式）显示一个带固定顶栏 / 底栏的长页面，并以变速（含往回滚）自动滚动到底
// - 页面每一像素行用黑白条码编码自己的行号；顶栏纯红、底栏纯蓝
// - 父进程采集该区域并拼接，完成后逐行解码：页面行号必须从 0 严格 +1 连续到底，红蓝栏各只出现一次
// 子进程是独立进程，不会被「排除截墨自身窗口」的采集过滤掉。
import AppKit
import Darwin

private enum ScrollE2E {
    static let pageWidthPt: CGFloat = 640
    static let pageHeightPt: CGFloat = 5000
    static let viewportHeightPt: CGFloat = 620
    static let headerPt: CGFloat = 40
    static let footerPt: CGFloat = 36
    /// 条码位数与每位宽度（像素）
    static let bits = 16
    static let blockPx = 24
    static let barcodeOriginPx = 80
}

// MARK: - 子进程：长页面

@MainActor
func runScrollPage() {
    guard let screen = NSScreen.main else { exit(2) }
    let scale = screen.backingScaleFactor
    let widthPx = Int(ScrollE2E.pageWidthPt * scale)
    let heightPx = Int(ScrollE2E.pageHeightPt * scale)

    // 生成条码页面
    var pixels = [UInt8](repeating: 255, count: widthPx * heightPx * 4)
    for y in 0..<heightPx {
        for bit in 0..<ScrollE2E.bits where (y >> bit) & 1 == 1 {
            let start = ScrollE2E.barcodeOriginPx + bit * ScrollE2E.blockPx
            for x in start..<min(widthPx, start + ScrollE2E.blockPx) {
                let index = (y * widthPx + x) * 4
                pixels[index] = 0; pixels[index + 1] = 0; pixels[index + 2] = 0
            }
        }
    }
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    let pageImage = CGImage(
        width: widthPx, height: heightPx, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: widthPx * 4,
        space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
    )!

    let contentSize = CGSize(
        width: ScrollE2E.pageWidthPt,
        height: ScrollE2E.headerPt + ScrollE2E.viewportHeightPt + ScrollE2E.footerPt
    )
    let localOrigin = CGPoint(x: 120, y: 140)
    let frame = CGRect(
        x: screen.frame.minX + localOrigin.x,
        y: screen.frame.maxY - localOrigin.y - contentSize.height,
        width: contentSize.width,
        height: contentSize.height
    )
    let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.level = .floating
    window.isOpaque = true
    window.backgroundColor = .white
    let root = NSView(frame: CGRect(origin: .zero, size: contentSize))
    window.contentView = root

    let footer = NSView(frame: CGRect(x: 0, y: 0, width: contentSize.width, height: ScrollE2E.footerPt))
    footer.wantsLayer = true
    footer.layer?.backgroundColor = CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
    let header = NSView(frame: CGRect(
        x: 0, y: contentSize.height - ScrollE2E.headerPt, width: contentSize.width, height: ScrollE2E.headerPt
    ))
    header.wantsLayer = true
    header.layer?.backgroundColor = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)

    let scrollView = NSScrollView(frame: CGRect(
        x: 0, y: ScrollE2E.footerPt, width: contentSize.width, height: ScrollE2E.viewportHeightPt
    ))
    // scrollbar：打开系统浮动滚动条并在滚动时持续显示，验证成品右边缘没有滑块残留
    // scrollbar：模拟浮动滚动条（用程序滚动时系统不会显示真实的浮动滚动条）；
    // scrollbar legacy：系统真实的常显滚动条（轨道 + 滑块）
    let showsScrollbar = CommandLine.arguments.contains("scrollbar")
    let isLegacy = CommandLine.arguments.contains("legacy")
    scrollView.hasVerticalScroller = showsScrollbar && isLegacy
    scrollView.scrollerStyle = .legacy
    scrollView.drawsBackground = true
    let documentView = FlippedImageView(frame: CGRect(x: 0, y: 0, width: ScrollE2E.pageWidthPt, height: ScrollE2E.pageHeightPt))
    documentView.wantsLayer = true
    documentView.layer?.contents = pageImage
    documentView.layer?.contentsGravity = .resize
    documentView.layer?.magnificationFilter = .nearest
    documentView.layer?.minificationFilter = .nearest
    scrollView.documentView = documentView
    root.addSubview(scrollView)
    root.addSubview(header)
    root.addSubview(footer)

    // 模拟的浮动滚动条滑块：宽 7pt、距右边 3pt，半透明深灰圆角；长度 = 视口² / 页面高
    let knob = NSView()
    knob.wantsLayer = true
    knob.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
    knob.layer?.cornerRadius = 3.5
    knob.alphaValue = 0
    let knobHeight = max(24, ScrollE2E.viewportHeightPt * ScrollE2E.viewportHeightPt / ScrollE2E.pageHeightPt)
    func placeKnob(progress: CGFloat) {
        let travel = ScrollE2E.viewportHeightPt - 6 - knobHeight
        let top = 3 + travel * min(1, max(0, progress))
        knob.frame = CGRect(
            x: contentSize.width - 10,
            y: ScrollE2E.footerPt + ScrollE2E.viewportHeightPt - top - knobHeight,
            width: 7,
            height: knobHeight
        )
    }
    placeKnob(progress: 0)
    if showsScrollbar && !isLegacy { root.addSubview(knob) }
    window.orderFrontRegardless()
    if showsScrollbar, !CommandLine.arguments.contains("legacy") { scrollView.scrollerStyle = .overlay }

    print("ready \(localOrigin.x) \(localOrigin.y) \(contentSize.width) \(contentSize.height)")

    // 变速滚动：慢起步 → 快速 → 往回滚一段 → 再向下 → 减速到底
    let maxOffset = ScrollE2E.pageHeightPt - ScrollE2E.viewportHeightPt
    var offset: CGFloat = 0
    var tick = 0
    var speeds: [CGFloat] = []
    speeds += Array(repeating: 1.5, count: 40)
    speeds += Array(repeating: 9, count: 60)
    speeds += Array(repeating: 26, count: 40)
    speeds += Array(repeating: -12, count: 30)
    if CommandLine.arguments.contains("fast") {
        // 激进场景：每帧 60pt 的快速滑动，再一下跳过一屏多（必然丢失对齐），然后往回滚接上
        speeds += Array(repeating: 60, count: 20)
        speeds += [700]
        speeds += Array(repeating: -40, count: 20)
    }
    speeds += Array(repeating: 18, count: 400)
    // up：从页面中段开始截，先往下滚一段，再一路往上滚到页面顶部，最后滚到底。
    // 成品应当是完整的页面（顶部是往上补出来的）
    if CommandLine.arguments.contains("up") {
        offset = (maxOffset * 0.4).rounded()
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: offset))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        speeds = Array(repeating: 9, count: 40)
        speeds += Array(repeating: -14, count: Int(((offset + 360) / 14).rounded(.up)) + 10)
        speeds += Array(repeating: 18, count: 400)
    }
    // static：页面不自己滚，由长截图的自动滚动驱动（scroll auto 模式）
    if CommandLine.arguments.contains("static") {
        // 调试：报告页面收到的滚轮事件与滚动位置（写到标准错误，父进程会原样透传）
        if ProcessInfo.processInfo.environment["JIEMO_AUTOSCROLL_DEBUG"] == "1" {
            let log: @Sendable (String) -> Void = { text in
                FileHandle.standardError.write(Data(String(format: "[page %.3f] %@\n", ProcessInfo.processInfo.systemUptime, text).utf8))
            }
            _ = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                let cg = event.cgEvent
                log("wheel dy=\(event.scrollingDeltaY) inverted=\(event.isDirectionInvertedFromDevice) line=\(cg?.getIntegerValueField(.scrollWheelEventDeltaAxis1) ?? 0) point=\(cg?.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) ?? 0) cont=\(cg?.getIntegerValueField(.scrollWheelEventIsContinuous) ?? 0) marker=\(cg?.getIntegerValueField(.eventSourceUserData) ?? 0) pid=\(cg?.getIntegerValueField(.eventSourceUnixProcessID) ?? 0) state=\(cg?.getIntegerValueField(.eventSourceStateID) ?? 0)")
                return event
            }
            scrollView.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main
            ) { _ in
                MainActor.assumeIsolated { log("offset \(Int(scrollView.contentView.bounds.origin.y))") }
            }
        }
        return
    }

    var finished = false
    Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { _ in
        MainActor.assumeIsolated {
            guard !finished else { return }
            tick += 1
            // 先静止一会儿，等采集启动；有滚动条时多等，让显示时闪出的滚动条先淡出（真实使用中框选也要一两秒）
            let idleTicks = showsScrollbar ? 150 : 50
            guard tick > idleTicks else { return }
            let index = tick - idleTicks
            let speed = index < speeds.count ? speeds[index] : 18
            offset = min(maxOffset, max(0, offset + speed))
            scrollView.contentView.scroll(to: CGPoint(x: 0, y: offset))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            if showsScrollbar, !isLegacy {
                // 滚动中显示滑块；停下 0.5 秒后淡出（与系统浮动滚动条一致）
                placeKnob(progress: offset / maxOffset)
                knob.alphaValue = 1
                if offset >= maxOffset {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        NSAnimationContext.runAnimationGroup { context in
                            context.duration = 0.4
                            knob.animator().alphaValue = 0
                        }
                    }
                }
            }
            if offset >= maxOffset {
                finished = true
                print("done")
            }
        }
    }
}

private final class FlippedImageView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - 父进程：采集 + 验证

@MainActor
func runScrollE2E() async -> Bool {
    guard let screen = NSScreen.main,
          let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
        print("没有主屏幕"); return false
    }
    let scale = screen.backingScaleFactor

    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    let withScrollbar = CommandLine.arguments.contains("scrollbar")
    let isHorizontal = CommandLine.arguments.contains("horizontal")
    child.arguments = (isHorizontal ? ["scrollpagehorizontal"] : ["scrollpage"])
        + (CommandLine.arguments.contains("fast") ? ["fast"] : [])
        + (CommandLine.arguments.contains("up") ? ["up"] : [])
        + (withScrollbar ? ["scrollbar"] : [])
        + (CommandLine.arguments.contains("legacy") ? ["legacy"] : [])
    let pipe = Pipe()
    child.standardOutput = pipe
    try! child.run()
    defer { child.terminate() }

    let lines = AsyncStream<String> { continuation in
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") { continuation.yield(String(line)) }
        }
    }
    var iterator = lines.makeAsyncIterator()

    guard let ready = await iterator.next(), ready.hasPrefix("ready") else {
        print("子进程没有就绪"); return false
    }
    let numbers = ready.split(separator: " ").dropFirst().compactMap { Double($0) }
    let selection = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
    try? await Task.sleep(for: .milliseconds(withScrollbar ? 1_800 : 300))

    let context = ScrollCaptureContext(
        displayID: CGDirectDisplayID(number.uint32Value),
        screenFrameAppKit: screen.frame,
        backingScale: scale,
        selection: selection
    )
    final class Counter: @unchecked Sendable {
        let lock = NSLock()
        var reports = 0, appended = 0, lost = 0
        func record(_ outcome: StitchIngestOutcome) {
            lock.lock(); defer { lock.unlock() }
            reports += 1
            if case .appended = outcome { appended += 1 }
            if outcome == .lostTrack { lost += 1 }
        }
    }
    let counter = Counter()
    let stream = ScrollFrameStream(
        context: context,
        onProgress: { counter.record($0.outcome) },
        onFailure: { print("采集失败：\($0.localizedDescription)") }
    )
    // 测试页在子进程里，本进程没有任何窗口时 ScreenCaptureKit 不会列出本进程，
    // 帧流会因「无法排除自身界面」拒绝启动。真实 App 启动采集时边框与覆盖层都已在屏上，
    // 这里摆一个透明的小窗口模拟这一前提
    let ownWindow = NSWindow(
        contentRect: CGRect(x: screen.frame.minX, y: screen.frame.minY, width: 2, height: 2),
        styleMask: [.borderless], backing: .buffered, defer: false
    )
    ownWindow.isOpaque = false
    ownWindow.backgroundColor = .clear
    ownWindow.ignoresMouseEvents = true
    ownWindow.orderFrontRegardless()
    defer { ownWindow.orderOut(nil) }
    let started = ContinuousClock.now
    do {
        try await stream.start()
    } catch {
        print("启动采集失败：\(error.localizedDescription)"); return false
    }

    while let line = await iterator.next() {
        if line == "done" { break }
    }
    // 有滚动条时等它淡出（约 1 秒），最后一屏靠淡出后的静止帧修补
    try? await Task.sleep(for: .milliseconds(withScrollbar ? 1800 : 400))
    let finishStart = ContinuousClock.now
    guard let image = await stream.finish() else {
        print("没有成品"); return false
    }
    let composeMs = ms(finishStart.duration(to: .now))
    print("采集 \(String(format: "%.1f", ms(started.duration(to: .now)) / 1000)) s，进度回报 \(counter.reports) 次，追加 \(counter.appended) 次，丢失对齐 \(counter.lost) 次，合成 \(String(format: "%.0f", composeMs)) ms")
    print("成品 \(image.width)×\(image.height) px，内存 \(String(format: "%.1f", footprintMB())) MB")

    let url = FileManager.default.temporaryDirectory.appendingPathComponent("jiemo-scroll-e2e.png")
    if let data = try? ExportService.encodePNG(from: image, backingScale: scale) {
        try? data.write(to: url)
        print("成品已保存：\(url.path)")
    }

    if isHorizontal {
        // 横向成品应当更宽而不是更高；转置后用纵向的逐行校验
        print("横向成品 \(image.width)×\(image.height)，方向\(image.width > image.height ? "正确" : "错误")")
        guard image.width > image.height, let transposed = ScrollFrameStream.transposed(image) else { return false }
        return verify(image: transposed, scale: scale)
    }
    return verify(image: image, scale: scale)
}

/// 逐行解码成品并验证连续性
@MainActor
private func verify(image: CGImage, scale: CGFloat) -> Bool {
    let width = image.width, height = image.height
    var data = [UInt8](repeating: 0, count: width * height * 4)
    let context = CGContext(
        data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

    enum Row: Equatable { case header, footer, page(Int), unknown }
    func pixel(_ x: Int, _ y: Int) -> (Int, Int, Int) {
        let i = (y * width + x) * 4
        return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
    }
    func classify(_ y: Int) -> Row {
        let probe = pixel(width / 2, y)
        if probe.0 > 200, probe.1 < 80, probe.2 < 80 { return .header }
        if probe.2 > 200, probe.0 < 80, probe.1 < 80 { return .footer }
        var value = 0
        for bit in 0..<ScrollE2E.bits {
            let x = ScrollE2E.barcodeOriginPx + bit * ScrollE2E.blockPx + ScrollE2E.blockPx / 2
            let (r, g, b) = pixel(x, y)
            let luminance = (r + g + b) / 3
            if luminance < 128 { value |= 1 << bit }
        }
        return .page(value)
    }

    let rows = (0..<height).map(classify)
    let headerRows = rows.prefix { $0 == .header }.count
    let footerRows = rows.reversed().prefix { $0 == .footer }.count
    let body = rows[headerRows..<(height - footerRows)]
    var gaps = 0, firstGap: Int?
    var previous: Int?
    for (offset, row) in body.enumerated() {
        guard case .page(let value) = row else {
            gaps += 1; if firstGap == nil { firstGap = headerRows + offset }; continue
        }
        if let previous, value != previous + 1 {
            gaps += 1; if firstGap == nil { firstGap = headerRows + offset }
        }
        previous = value
    }
    let expectedHeader = Int(ScrollE2E.headerPt * scale)
    let expectedFooter = Int(ScrollE2E.footerPt * scale)
    let firstValue: Int? = { if case .page(let v) = body.first { return v }; return nil }()
    let expectedLast = Int(ScrollE2E.pageHeightPt * scale) - 1
    let redElsewhere = body.filter { $0 == .header }.count
    let blueElsewhere = body.filter { $0 == .footer }.count

    print("顶栏 \(headerRows)/\(expectedHeader) 行，底栏 \(footerRows)/\(expectedFooter) 行，主体 \(body.count) 行")
    print("主体首行 \(firstValue.map(String.init) ?? "?")，末行 \(previous.map(String.init) ?? "?")（期望 0 → \(expectedLast)）")
    print("不连续 \(gaps) 处\(firstGap.map { "（首处在第 \($0) 行）" } ?? "")，主体中多余顶栏 \(redElsewhere) 行、底栏 \(blueElsewhere) 行")

    // 右边缘（滚动条所在的 24pt）每一行都应与最常见的样子一致：
    // 浮动滚动条淡出后是纯白，常显滚动条是一条空轨道；和它不同的行就是滑块残留
    let edgeStart = width - Int(24 * scale)
    func edge(_ y: Int) -> [UInt8] { Array(data[((y * width + edgeStart) * 4)..<((y + 1) * width * 4)]) }
    var patterns: [[UInt8]: Int] = [:]
    for y in headerRows..<(height - footerRows) { patterns[edge(y), default: 0] += 1 }
    let dominant = patterns.max { $0.value < $1.value }?.key ?? []
    let residueRows = (headerRows..<(height - footerRows)).filter { edge($0) != dominant }
    print("右边缘滚动条残留 \(residueRows.count) 行\(residueRows.first.map { "（首处在第 \($0) 行）" } ?? "")")
    if !residueRows.isEmpty {
        // 合并成区段，便于定位
        var ranges: [ClosedRange<Int>] = []
        for row in residueRows {
            if let last = ranges.last, last.upperBound + 1 == row { ranges[ranges.count - 1] = last.lowerBound...row } else { ranges.append(row...row) }
        }
        print("  残留区段：" + ranges.prefix(12).map { "\($0.lowerBound)-\($0.upperBound)" }.joined(separator: " "))
    }

    let passed = headerRows == expectedHeader && footerRows == expectedFooter && gaps == 0
        && firstValue == 0 && previous == expectedLast && redElsewhere == 0 && blueElsewhere == 0
        // 常显滚动条一直在屏幕上，第一屏、最后一屏的滑块无法从画面中去掉（已知限制），只报告不判失败
        && (residueRows.isEmpty || CommandLine.arguments.contains("legacy"))
    print(passed ? "✅ 长截图端到端验证通过" : "❌ 长截图端到端验证失败")
    return passed
}

// MARK: - 界面流程演示（scrollui 模式）

/// 直接驱动长截图会话：边框、预览列、提示条、完成流程都真实运行；拼接中途与完成前各截一张全屏图供目视检查
@MainActor
func runScrollUIDemo() async -> Bool {
    guard let screen = NSScreen.main,
          let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
        return false
    }
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["scrollpage"]
    let pipe = Pipe()
    child.standardOutput = pipe
    try! child.run()
    defer { child.terminate() }
    let lines = AsyncStream<String> { continuation in
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") { continuation.yield(String(line)) }
        }
    }
    var iterator = lines.makeAsyncIterator()
    guard let ready = await iterator.next(), ready.hasPrefix("ready") else { return false }
    let numbers = ready.split(separator: " ").dropFirst().compactMap { Double($0) }
    let selection = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])

    let session = ScrollCaptureSession(context: ScrollCaptureContext(
        displayID: CGDirectDisplayID(number.uint32Value),
        screenFrameAppKit: screen.frame,
        backingScale: screen.backingScaleFactor,
        selection: selection
    ))
    var result: String?
    session.onEnd = { reason in
        switch reason {
        case .finished(let image, let rect):
            result = "完成：\(image.width)×\(image.height) px，预览列图片位置 \(rect.map { "\($0)" } ?? "无")"
        case .cancelled: result = "已取消"
        case .failed(let error): result = "失败：\(error.localizedDescription)"
        }
    }
    session.start(onLive: { print("首帧到达，进入实时拼接") })

    func shoot(_ name: String) {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-m", path]
        try? task.run()
        task.waitUntilExit()
        print("界面截图：\(path)")
    }

    try? await Task.sleep(for: .seconds(3))
    shoot("jiemo-scroll-ui-mid.png")
    // 没有辅助功能权限时按空格：提示条应切换到「需要授权」
    if !AutoScroller.isPermitted, let hud = NSApp.windows.first(where: { $0 is ScrollCaptureHUDPanel }) {
        let space = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: hud.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 49
        )!
        hud.sendEvent(space)
        try? await Task.sleep(for: .milliseconds(500))
        shoot("jiemo-scroll-ui-auth.png")
    }
    while let line = await iterator.next() {
        if line == "done" { break }
    }
    try? await Task.sleep(for: .milliseconds(900))
    shoot("jiemo-scroll-ui-bottom.png")
    session.finish()
    for _ in 0..<50 where result == nil {
        try? await Task.sleep(for: .milliseconds(100))
    }
    print(result ?? "会话没有结束")
    session.closeRemainingUI()
    return result?.hasPrefix("完成") ?? false
}

// MARK: - 完整交互流程（scrollflow 模式）

/// 走真实的协调器：预设选区打开覆盖层 → 向覆盖窗口发送 ⌘L → 覆盖层淡出、开始拼接 →
/// 滚到底后再触发一次长截图（即「完成」）→ 导出并飞入预览卡片。
/// 导出动作设为「只保存到临时目录」，不会改动剪贴板。
@MainActor
func runScrollFlow() async -> Bool {
    guard let screen = NSScreen.main,
          let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
        return false
    }
    let outputDir = FileManager.default.temporaryDirectory.appendingPathComponent("jiemo-scroll-flow", isDirectory: true)
    try? FileManager.default.removeItem(at: outputDir)
    try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

    let defaults = UserDefaults(suiteName: "jiemo.stress.scrollflow")!
    defaults.removePersistentDomain(forName: "jiemo.stress.scrollflow")
    let prefs = PreferencesStore(defaults: defaults)
    prefs.defaultExportAction = .saveOnly
    prefs.saveDirectoryPath = outputDir.path
    prefs.showQuickPreviewCard = true
    prefs.playCaptureSound = false
    prefs.defaultBeautifyEnabled = false
    let coordinator = CaptureCoordinator(preferences: prefs)

    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    // horizontal：横向页面，中途截屏检查横向预览带
    let isHorizontal = CommandLine.arguments.contains("horizontal")
    child.arguments = [isHorizontal ? "scrollpagehorizontal" : "scrollpage"]
    let pipe = Pipe()
    child.standardOutput = pipe
    try! child.run()
    defer { child.terminate() }
    let lines = AsyncStream<String> { continuation in
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") { continuation.yield(String(line)) }
        }
    }
    var iterator = lines.makeAsyncIterator()
    guard let ready = await iterator.next(), ready.hasPrefix("ready") else { return false }
    let numbers = ready.split(separator: " ").dropFirst().compactMap { Double($0) }
    let selection = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
    if isHorizontal {
        Task.detached {
            try? await Task.sleep(for: .seconds(4.5))
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("jiemo-scroll-flow-horizontal.png").path
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            task.arguments = ["-x", "-m", path]
            try? task.run(); task.waitUntilExit()
            print("横向进行中截图：\(path)")
        }
    }

    // 1. 预设选区打开覆盖层（与「重截上次区域」相同的入口）
    coordinator.startRegionCapture(
        preselectedRegion: LastCaptureRegion(displayID: number.uint32Value, rect: selection),
        forceAnnotateInPlace: true
    )
    var overlay: NSWindow?
    for _ in 0..<40 {
        overlay = NSApp.windows.first { $0 is OverlayWindow && $0.isVisible }
        if overlay != nil { break }
        try? await Task.sleep(for: .milliseconds(50))
    }
    guard let overlay else { print("覆盖层没有出现"); return false }
    print("覆盖层已出现")
    try? await Task.sleep(for: .milliseconds(300))

    // 2. ⌘L 进入长截图
    let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: overlay.windowNumber, context: nil, characters: "l", charactersIgnoringModifiers: "l",
        isARepeat: false, keyCode: 37
    )!
    overlay.sendEvent(event)
    guard coordinator.isScrollCapturing else { print("⌘L 没有进入长截图"); return false }
    print("⌘L 已进入长截图")

    // 覆盖层应在首帧后淡出
    for _ in 0..<40 where NSApp.windows.contains(where: { $0 is OverlayWindow && $0.isVisible }) {
        try? await Task.sleep(for: .milliseconds(50))
    }
    let overlayGone = !NSApp.windows.contains { $0 is OverlayWindow && $0.isVisible }
    print(overlayGone ? "覆盖层已淡出" : "覆盖层没有淡出")

    // 3. 等页面滚到底，再触发一次长截图 = 完成
    while let line = await iterator.next() {
        if line == "done" { break }
    }
    try? await Task.sleep(for: .milliseconds(500))
    coordinator.startScrollCapture()

    // 4. 等导出文件写入，拍下预览卡片
    var saved: URL?
    for _ in 0..<60 {
        saved = try? FileManager.default.contentsOfDirectory(at: outputDir, includingPropertiesForKeys: nil).first
        if saved != nil { break }
        try? await Task.sleep(for: .milliseconds(100))
    }
    try? await Task.sleep(for: .milliseconds(900))
    let shot = FileManager.default.temporaryDirectory.appendingPathComponent("jiemo-scroll-flow-card.png").path
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    task.arguments = ["-x", "-m", shot]
    try? task.run()
    task.waitUntilExit()
    print("预览卡片截图：\(shot)")

    guard let saved, let source = CGImageSourceCreateWithURL(saved as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        print("❌ 没有导出文件"); return false
    }
    print("导出文件：\(saved.lastPathComponent)（\(image.width)×\(image.height) px）")
    let content = isHorizontal ? ScrollFrameStream.transposed(image) : image
    let passed = overlayGone && !coordinator.isScrollCapturing
        && (!isHorizontal || image.width > image.height)
        && content.map { verify(image: $0, scale: screen.backingScaleFactor) } == true
    print(passed ? "✅ 长截图完整流程通过" : "❌ 长截图完整流程失败")
    return passed
}

// MARK: - 长截图模式提示（scrollbadge 模式）

/// 用长截图快捷键的入口打开覆盖层，截屏检查顶部提示胶囊，然后按 Esc 退出
@MainActor
func runScrollBadgeDemo() async -> Bool {
    let defaults = UserDefaults(suiteName: "jiemo.stress.scrollbadge")!
    let coordinator = CaptureCoordinator(preferences: PreferencesStore(defaults: defaults))
    coordinator.startScrollCapture()
    var overlay: NSWindow?
    for _ in 0..<40 {
        overlay = NSApp.windows.first { $0 is OverlayWindow && $0.isVisible }
        if overlay != nil { break }
        try? await Task.sleep(for: .milliseconds(50))
    }
    guard let overlay else { print("覆盖层没有出现"); return false }
    try? await Task.sleep(for: .milliseconds(400))
    let shot = FileManager.default.temporaryDirectory.appendingPathComponent("jiemo-scroll-badge.png").path
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    task.arguments = ["-x", "-m", shot]
    try? task.run()
    task.waitUntilExit()
    print("提示截图：\(shot)")
    let esc = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: overlay.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
        isARepeat: false, keyCode: 53
    )!
    overlay.sendEvent(esc)
    try? await Task.sleep(for: .milliseconds(200))
    let closed = !NSApp.windows.contains { $0 is OverlayWindow && $0.isVisible }
    print(closed ? "Esc 已关闭覆盖层" : "Esc 没有关闭覆盖层")
    return closed
}


// MARK: - 自动滚动（scroll auto 模式）

/// 页面静止，由长截图的自动滚动驱动到底并自动完成，逐行验证成品。
/// 需要运行终端拥有「辅助功能」权限（发送合成滚轮事件），没有时明确跳过。
@MainActor
func runScrollAutoE2E() async -> Bool? {
    guard AutoScroller.isPermitted else {
        print("⏭️ 跳过：自动滚动需要辅助功能权限。在「系统设置 → 隐私与安全性 → 辅助功能」中允许当前终端后重试")
        return nil
    }
    guard let screen = NSScreen.main,
          let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
        return false
    }
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["scrollpage", "static"]
    let pipe = Pipe()
    child.standardOutput = pipe
    try! child.run()
    defer { child.terminate() }
    let lines = AsyncStream<String> { continuation in
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") { continuation.yield(String(line)) }
        }
    }
    var iterator = lines.makeAsyncIterator()
    guard let ready = await iterator.next(), ready.hasPrefix("ready") else { return false }
    let numbers = ready.split(separator: " ").dropFirst().compactMap { Double($0) }
    let selection = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
    let context = ScrollCaptureContext(
        displayID: CGDirectDisplayID(number.uint32Value),
        screenFrameAppKit: screen.frame,
        backingScale: screen.backingScaleFactor,
        selection: selection
    )
    // 仅测试：把指针移到选区中心（自动滚动只在指针位于选区内时工作）
    let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
    let center = context.selectionGlobalAppKit
    CGWarpMouseCursorPosition(CGPoint(x: center.midX, y: primaryHeight - center.midY))
    // 测试期间光标不跟随实体鼠标，避免有人碰到鼠标把指针带出选区；结束时恢复
    CGAssociateMouseAndMouseCursorPosition(0)
    defer { CGAssociateMouseAndMouseCursorPosition(1) }

    let session = ScrollCaptureSession(context: context)
    var finished: CGImage?
    var ended = false
    session.onEnd = { reason in
        ended = true
        if case .finished(let image, _) = reason { finished = image }
    }
    let started = ContinuousClock.now
    session.start(onLive: {})
    try? await Task.sleep(for: .milliseconds(600))
    guard let hud = NSApp.windows.first(where: { $0 is ScrollCaptureHUDPanel }) else {
        print("提示条没有出现"); return false
    }
    let space = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: hud.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
        isARepeat: false, keyCode: 49
    )!
    hud.sendEvent(space)
    if ProcessInfo.processInfo.environment["JIEMO_AUTOSCROLL_DEBUG"] == "1" {
        // 调试：列出选区中心这一点上从上到下的窗口
        let point = CGPoint(x: center.midX, y: primaryHeight - center.midY)
        print("指针 \(NSEvent.mouseLocation)，事件位置（CG）\(point)")
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in list {
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict), bounds.contains(point) else { continue }
            print("  窗口 \(info[kCGWindowOwnerName as String] ?? "?") 层级 \(info[kCGWindowLayer as String] ?? "?") alpha \(info[kCGWindowAlpha as String] ?? "?") \(bounds)")
        }
    }
    for _ in 0..<600 where !ended {
        try? await Task.sleep(for: .milliseconds(100))
    }
    session.closeRemainingUI()
    guard let image = finished else {
        print("❌ 自动滚动没有自动完成"); return false
    }
    print("自动滚动用时 \(String(format: "%.1f", ms(started.duration(to: .now)) / 1000)) s，成品 \(image.width)×\(image.height) px")
    return verify(image: image, scale: screen.backingScaleFactor)
}

// MARK: - 超长图贴图（pinlong 模式）

/// 贴一张合成长图（顶部红、底部蓝、中间灰色刻度），截图检查初始显示顶部、按 End 后显示底部
@MainActor
func runPinLongDemo() async -> Bool {
    let width = 1200, height = 9000
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )!
    ctx.setFillColor(gray: 0.92, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.setFillColor(gray: 0.6, alpha: 1)
    for y in stride(from: 0, to: height, by: 300) {
        ctx.fill(CGRect(x: 0, y: y, width: width, height: 6))
    }
    // CGContext 原点在左下：y 大的是图像顶部
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: height - 400, width: width, height: 400))
    ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: 400))
    let image = ctx.makeImage()!

    PinWindowManager.shared.pin(image: image, pngData: Data(), backingScale: 2, onSave: { _, _, done in done(nil) })
    try? await Task.sleep(for: .milliseconds(500))
    guard let window = NSApp.windows.first(where: { $0 is PinnedScreenshotWindow && $0.isVisible }) else {
        print("贴图窗口没有出现"); return false
    }
    print("贴图窗口：\(window.frame)")

    func sample() -> (top: NSColor?, bottom: NSColor?) {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("jiemo-pin-sample.png").path
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", path]
        try? task.run(); task.waitUntilExit()
        guard let data = FileManager.default.contents(atPath: path), let rep = NSBitmapImageRep(data: data) else {
            return (nil, nil)
        }
        let x = rep.pixelsWide / 3
        return (rep.colorAt(x: x, y: 40), rep.colorAt(x: x, y: rep.pixelsHigh - 40))
    }
    func isRed(_ c: NSColor?) -> Bool { guard let c = c?.usingColorSpace(.sRGB) else { return false }; return c.redComponent > 0.8 && c.blueComponent < 0.3 }
    func isBlue(_ c: NSColor?) -> Bool { guard let c = c?.usingColorSpace(.sRGB) else { return false }; return c.blueComponent > 0.8 && c.redComponent < 0.3 }

    let first = sample()
    let topOK = isRed(first.top) && !isBlue(first.bottom)
    print("初始：顶部\(isRed(first.top) ? "红" : "非红")，底部\(isBlue(first.bottom) ? "蓝" : "非蓝") → \(topOK ? "✅ 显示图像顶部" : "❌")")

    let end = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
        isARepeat: false, keyCode: 119
    )!
    window.keyDown(with: end)
    try? await Task.sleep(for: .milliseconds(300))
    let second = sample()
    let bottomOK = isBlue(second.bottom) && !isRed(second.top)
    print("按 End：顶部\(isRed(second.top) ? "红" : "非红")，底部\(isBlue(second.bottom) ? "蓝" : "非蓝") → \(bottomOK ? "✅ 显示图像底部" : "❌")")

    let shotPath = FileManager.default.temporaryDirectory.appendingPathComponent("jiemo-pin-long.png").path
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    task.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", shotPath]
    try? task.run(); task.waitUntilExit()
    print("贴图截图：\(shotPath)")
    PinWindowManager.shared.closeAll()
    return topOK && bottomOK
}

// MARK: - 拼接性能基准（scrollbench 模式）

/// 4K 屏全宽选区（3840 px 宽）的最坏情况：合成页面逐帧平移喂给拼接器，统计每帧耗时。
/// 60fps 的帧间隔是 16.7ms，拼接必须远低于这个值才不会让采集丢帧。
func runScrollBench() -> Bool {
    func bench(width: Int, height: Int, step: Int, label: String) -> Bool {
        let pageHeight = height * 12
        let bytesPerRow = width * 4
        // 合成页面：每行随机灰度 + 左侧随机色块，保证行签名唯一
        var page = [UInt8](repeating: 255, count: bytesPerRow * pageHeight)
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> UInt64 { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return seed }
        for y in 0..<pageHeight {
            let value = UInt8(truncatingIfNeeded: next())
            let blockEnd = Int(next() % UInt64(width / 2)) + 64
            for x in stride(from: 0, to: blockEnd * 4, by: 4) {
                page[y * bytesPerRow + x] = value
                page[y * bytesPerRow + x + 1] = value &+ 40
                page[y * bytesPerRow + x + 2] = value &+ 80
            }
        }
        let stitcher = ScrollStitcher(
            pixelWidth: width, pixelHeight: height, backingScale: 2,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
        )
        var times: [Double] = []
        var previewBytes = 0, previewUpdates = 0
        var offset = 0
        page.withUnsafeBytes { raw in
            while offset + height <= pageHeight {
                let base = raw.baseAddress!.advanced(by: offset * bytesPerRow)
                let start = ContinuousClock.now
                let outcome = stitcher.ingest(base: base, bytesPerRow: bytesPerRow)
                times.append(ms(start.duration(to: .now)))
                // 预览每次更新要换掉的图像（最后一块）有多大：这部分每帧都要传给 GPU
                if case .appended = outcome, let last = stitcher.tiles.last {
                    previewBytes += last.image.bytesPerRow * last.image.height
                    previewUpdates += 1
                }
                offset += step
            }
        }
        let start = ContinuousClock.now
        let image = stitcher.makeImage()
        let compose = ms(start.duration(to: .now))
        let sorted = times.sorted()
        let median = sorted[sorted.count / 2]
        let p99 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))]
        let worst = sorted.last ?? 0
        // 成品高度受拼接器的内存上限约束（4K 全宽约 17476 行），达到上限即视为完整
        let expectedHeight = min(pageHeight, stitcher.maxOutputHeight)
        let ok = image?.height == expectedHeight && p99 < 8
        print(String(
            format: "%@ %d×%d 步长 %d：%d 帧，每帧中位 %.2f ms，p99 %.2f ms，最慢 %.2f ms；合成 %d 行 %.0f ms；预览每次更新 %.1f KB %@",
            label, width, height, step, times.count, median, p99, worst, image?.height ?? 0, compose,
            Double(previewBytes) / Double(max(1, previewUpdates)) / 1024, ok ? "✅" : "❌"
        ))
        return ok
    }
    // 4K 全宽 × 视口 2000 px：慢滚、常速、快滚
    let results = [
        bench(width: 3840, height: 2000, step: 8, label: "4K 慢滚"),
        bench(width: 3840, height: 2000, step: 60, label: "4K 常速"),
        bench(width: 3840, height: 2000, step: 400, label: "4K 快滚"),
        bench(width: 1600, height: 1200, step: 40, label: "常见选区"),
    ]
    return !results.contains(false)
}

// MARK: - 长图标注窗口（longedit 模式）

/// 打开长图标注窗口，滚到中段，用合成鼠标事件画一个矩形，回车导出后检查成品上矩形的位置
@MainActor
func runLongEditDemo() async -> Bool {
    let scale: CGFloat = 2
    let width = 1200, height = 9000
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )!
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.setFillColor(gray: 0.75, alpha: 1)
    for y in stride(from: 0, to: height, by: 200) { ctx.fill(CGRect(x: 0, y: y, width: width, height: 4)) }
    let image = ctx.makeImage()!
    let sizePt = CGSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale)
    let snapshot = CaptureSnapshot(
        id: CGMainDisplayID(),
        screenFrameAppKit: CGRect(origin: .zero, size: sizePt),
        displayBoundsTopLeft: CGRect(origin: .zero, size: sizePt),
        backingScaleFactor: scale,
        image: image,
        windows: []
    )
    let document = AnnotationDocument(selection: CGRect(origin: .zero, size: sizePt), items: [], beautify: BeautifyConfig())
    let defaults = UserDefaults(suiteName: "jiemo.stress.longedit")!
    defaults.removePersistentDomain(forName: "jiemo.stress.longedit")
    let editor = LongImageEditor(snapshot: snapshot, document: document, preferences: PreferencesStore(defaults: defaults))
    var confirmed: AnnotationDocument?
    editor.onConfirm = { confirmed = $0 }
    editor.show()
    try? await Task.sleep(for: .milliseconds(500))

    guard let window = NSApp.windows.first(where: { $0.title == "标注长图" && $0.isVisible }),
          let contentView = window.contentView,
          let scrollView = contentView.subviews.first(where: { $0 is NSScrollView }) as? NSScrollView,
          let documentView = scrollView.documentView,
          let canvas = documentView.subviews.first(where: { $0 is CanvasView }) as? CanvasView else {
        print("❌ 标注窗口没有出现"); return false
    }
    func shoot(_ name: String) {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", path]
        try? task.run(); task.waitUntilExit()
        print("截图：\(path)")
    }
    shoot("jiemo-longedit-top.png")

    // 滚到中段（画布坐标 y = 2000pt 处在可见区域顶部）
    let targetTop = LongImageEditor.margin + 2000
    scrollView.contentView.scroll(to: CGPoint(x: 0, y: targetTop))
    scrollView.reflectScrolledClipView(scrollView.contentView)
    try? await Task.sleep(for: .milliseconds(300))

    func send(_ type: NSEvent.EventType, at canvasPoint: CGPoint) {
        let location = canvas.convert(canvasPoint, to: nil)
        let event = NSEvent.mouseEvent(
            with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!
        window.sendEvent(event)
    }
    func key(_ chars: String, _ code: UInt16) {
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
            isARepeat: false, keyCode: code
        )!
        window.sendEvent(event)
    }
    // 选矩形工具（R），在画布坐标 (100, 2100) → (300, 2250) 画一个矩形
    key("r", 15)
    let start = CGPoint(x: 100, y: 2100), end = CGPoint(x: 300, y: 2250)
    send(.leftMouseDown, at: start)
    for step in 1...8 {
        let t = CGFloat(step) / 8
        send(.leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
    }
    send(.leftMouseUp, at: end)
    try? await Task.sleep(for: .milliseconds(300))
    shoot("jiemo-longedit-mid.png")

    // 工具条应悬浮在窗口底部可见区域内
    func findToolbar(in view: NSView) -> NSView? {
        if String(describing: type(of: view)).contains("SelectionToolbarView") { return view }
        for child in view.subviews {
            if let found = findToolbar(in: child) { return found }
        }
        return nil
    }
    let toolbar = findToolbar(in: contentView)
    let toolbarRectInContent = toolbar.map { contentView.convert($0.bounds, from: $0) } ?? .zero
    let toolbarVisible = toolbar != nil && contentView.bounds.contains(toolbarRectInContent)
    print("工具条\(toolbarVisible ? "在" : "不在")窗口可见区域内：\(toolbarRectInContent)，窗口 \(contentView.bounds)")

    key("\r", 36)
    try? await Task.sleep(for: .milliseconds(300))
    guard let result = confirmed, let item = result.items.first else {
        print("❌ 回车没有导出，或没有画出标注"); editor.close(); return false
    }
    let bounds = item.frame
    print("标注：\(item.kind) \(bounds)")
    let positionOK = abs(bounds.minX - start.x) < 2 && abs(bounds.minY - start.y) < 2
        && abs(bounds.maxX - end.x) < 2 && abs(bounds.maxY - end.y) < 2

    // 合成成品，检查矩形左边线中点有颜色、矩形内部仍是白色
    guard let composed = try? ExportService.composeImage(snapshot: snapshot, document: result) else {
        print("❌ 合成失败"); editor.close(); return false
    }
    let rep = NSBitmapImageRep(cgImage: composed)
    func color(_ x: CGFloat, _ y: CGFloat) -> NSColor? { rep.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB) }
    let edge = color(start.x, (start.y + end.y) / 2)
    let inside = color((start.x + end.x) / 2, (start.y + end.y) / 2 + 3)
    let edgeColored = edge.map { abs($0.redComponent - $0.blueComponent) > 0.3 || abs($0.redComponent - $0.greenComponent) > 0.3 } ?? false
    let insideWhite = inside.map { $0.redComponent > 0.95 && $0.greenComponent > 0.95 && $0.blueComponent > 0.95 } ?? false
    print("成品 \(composed.width)×\(composed.height)；矩形边线\(edgeColored ? "有颜色" : "没有颜色")，内部\(insideWhite ? "白色" : "非白色")")
    editor.close()

    let passed = positionOK && edgeColored && insideWhite && toolbarVisible
        && composed.width == width && composed.height == height
    print(passed ? "✅ 长图标注验证通过" : "❌ 长图标注验证失败")
    return passed
}

// MARK: - 横向长截图（scroll horizontal 模式）

/// 子进程：横向长页面。是纵向条码页面的转置——每一列用条码编码自己的列号，
/// 左侧固定栏纯红、右侧固定栏纯蓝；向右变速滚动（含往回滚）
@MainActor
func runScrollPageHorizontal() {
    guard let screen = NSScreen.main else { exit(2) }
    let scale = screen.backingScaleFactor
    let lengthPx = Int(ScrollE2E.pageHeightPt * scale)   // 横向长度
    let crossPx = Int(ScrollE2E.pageWidthPt * scale)     // 页面高度
    var pixels = [UInt8](repeating: 255, count: lengthPx * crossPx * 4)
    for x in 0..<lengthPx {
        for bit in 0..<ScrollE2E.bits where (x >> bit) & 1 == 1 {
            let start = ScrollE2E.barcodeOriginPx + bit * ScrollE2E.blockPx
            for y in start..<min(crossPx, start + ScrollE2E.blockPx) {
                let index = (y * lengthPx + x) * 4
                pixels[index] = 0; pixels[index + 1] = 0; pixels[index + 2] = 0
            }
        }
    }
    let pageImage = CGImage(
        width: lengthPx, height: crossPx, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: lengthPx * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
    )!

    let contentSize = CGSize(
        width: ScrollE2E.headerPt + ScrollE2E.viewportHeightPt + ScrollE2E.footerPt,
        height: ScrollE2E.pageWidthPt
    )
    let localOrigin = CGPoint(x: 120, y: 140)
    let window = NSWindow(
        contentRect: CGRect(
            x: screen.frame.minX + localOrigin.x,
            y: screen.frame.maxY - localOrigin.y - contentSize.height,
            width: contentSize.width, height: contentSize.height
        ),
        styleMask: [.borderless], backing: .buffered, defer: false
    )
    window.level = .floating
    window.isOpaque = true
    window.backgroundColor = .white
    let root = NSView(frame: CGRect(origin: .zero, size: contentSize))
    window.contentView = root
    let left = NSView(frame: CGRect(x: 0, y: 0, width: ScrollE2E.headerPt, height: contentSize.height))
    left.wantsLayer = true
    left.layer?.backgroundColor = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
    let right = NSView(frame: CGRect(
        x: contentSize.width - ScrollE2E.footerPt, y: 0, width: ScrollE2E.footerPt, height: contentSize.height
    ))
    right.wantsLayer = true
    right.layer?.backgroundColor = CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
    let scrollView = NSScrollView(frame: CGRect(
        x: ScrollE2E.headerPt, y: 0, width: ScrollE2E.viewportHeightPt, height: contentSize.height
    ))
    scrollView.hasHorizontalScroller = false
    let documentView = FlippedImageView(frame: CGRect(x: 0, y: 0, width: ScrollE2E.pageHeightPt, height: ScrollE2E.pageWidthPt))
    documentView.wantsLayer = true
    documentView.layer?.contents = pageImage
    documentView.layer?.contentsGravity = .resize
    documentView.layer?.magnificationFilter = .nearest
    documentView.layer?.minificationFilter = .nearest
    scrollView.documentView = documentView
    root.addSubview(scrollView)
    root.addSubview(left)
    root.addSubview(right)
    window.orderFrontRegardless()
    print("ready \(localOrigin.x) \(localOrigin.y) \(contentSize.width) \(contentSize.height)")

    let maxOffset = ScrollE2E.pageHeightPt - ScrollE2E.viewportHeightPt
    var speeds: [CGFloat] = []
    speeds += Array(repeating: 1.5, count: 40)
    speeds += Array(repeating: 9, count: 60)
    speeds += Array(repeating: 26, count: 40)
    speeds += Array(repeating: -12, count: 30)
    speeds += Array(repeating: 18, count: 400)
    var offset: CGFloat = 0
    var tick = 0
    var finished = false
    Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { _ in
        MainActor.assumeIsolated {
            guard !finished else { return }
            tick += 1
            guard tick > 50 else { return }
            let index = tick - 50
            offset = min(maxOffset, max(0, offset + (index < speeds.count ? speeds[index] : 18)))
            scrollView.contentView.scroll(to: CGPoint(x: offset, y: 0))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            if offset >= maxOffset {
                finished = true
                print("done")
            }
        }
    }
}
