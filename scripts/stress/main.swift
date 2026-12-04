// 截墨压力测试入口（由 scripts/stress-test.sh 编译运行，不参与 App 构建）
import AppKit
import Darwin

// 独立压测入口：复用 App 源码，真实截屏 + 覆盖层 + 打码导出循环
func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}
func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }

setvbuf(stdout, nil, _IONBF, 0)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let mode = CommandLine.arguments.dropFirst().first ?? "loop"

if mode == "scrollpagehorizontal" {
    Task { @MainActor in runScrollPageHorizontal() }
    app.run()
}
if mode == "scrollpage" {
    // 长截图端到端验证的子进程：只显示长页面并自动滚动
    Task { @MainActor in runScrollPage() }
    app.run()
}

Task { @MainActor in
    if mode == "scroll" {
        if CommandLine.arguments.contains("auto") {
            guard let passed = await runScrollAutoE2E() else { exit(0) }
            exit(passed ? 0 : 1)
        }
        exit(await runScrollE2E() ? 0 : 1)
    }
    if mode == "scrollui" {
        exit(await runScrollUIDemo() ? 0 : 1)
    }
    if mode == "longedit" {
        exit(await runLongEditDemo() ? 0 : 1)
    }
    if mode == "scrollbench" {
        exit(runScrollBench() ? 0 : 1)
    }
    if mode == "pinlong" {
        exit(await runPinLongDemo() ? 0 : 1)
    }
    if mode == "scrollbadge" {
        exit(await runScrollBadgeDemo() ? 0 : 1)
    }
    if mode == "scrollflow" {
        exit(await runScrollFlow() ? 0 : 1)
    }
    let prefs = PreferencesStore(defaults: UserDefaults(suiteName: "jiemo.stress")!)
    let controller = OverlayController()
    print("baseline \(String(format: "%.1f", footprintMB())) MB, screens \(NSScreen.screens.count)")
    await CaptureService.shared.prewarm()
    var caps: [Double] = [], presents: [Double] = [], exports: [Double] = [], fps: [Double] = []

    if mode == "bisect" {
        let snaps = try! await CaptureService.shared.captureAllDisplays()
        let snap = snaps[0]
        let size = snap.logicalSize
        let full = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        @MainActor func phase(_ name: String, _ body: () -> Void) {
            for _ in 0..<10 { autoreleasepool { body() } }
            print("\(name): \(String(format: "%.0f", footprintMB())) MB")
        }
        print("start \(String(format: "%.0f", footprintMB())) MB, cs=\(snap.image.colorSpace?.name as String? ?? "nil") \(snap.image.width)x\(snap.image.height)")
        phase("crop+encode PNG (native)") { _ = try! ExportService.encodePNG(from: snap.image.cropping(to: CGRect(x: 0, y: 0, width: snap.image.width, height: snap.image.height))!) }
        phase("compose empty native") { _ = try! ExportService.composeImage(snapshot: snap, document: AnnotationDocument(selection: full)) }
        phase("compose empty sRGB") { _ = try! ExportService.composeImage(snapshot: snap, document: AnnotationDocument(selection: full), outputColorSpace: ExportService.sRGBColorSpace) }
        var d1 = AnnotationDocument(selection: full); d1.append(Annotation(kind: .rect, frame: CGRect(x: 40, y: 40, width: 300, height: 200), style: AnnotationStyle()))
        phase("compose rect") { _ = try! ExportService.composeImage(snapshot: snap, document: d1) }
        var d2 = AnnotationDocument(selection: full); d2.append(Annotation(kind: .spotlight, frame: CGRect(x: 40, y: 40, width: 300, height: 200), style: AnnotationStyle()))
        phase("compose spotlight") { _ = try! ExportService.composeImage(snapshot: snap, document: d2) }
        var d3 = AnnotationDocument(selection: full); d3.append(Annotation(kind: .mosaic, frame: CGRect(x: 40, y: 40, width: size.width * 0.6, height: size.height * 0.6), style: AnnotationStyle()))
        phase("compose mosaic") { _ = try! ExportService.composeImage(snapshot: snap, document: d3) }
        let c = try! ExportService.composeImage(snapshot: snap, document: d1)
        phase("encode PNG of composed") { _ = try! ExportService.encodePNG(from: c) }
        exit(0)
    }
    if mode == "onescreen" {
        // 对比：截全部屏幕 vs 只截鼠标所在屏（全屏截图路径）
        let mouse = NSEvent.mouseLocation
        var all: [Double] = [], one: [Double] = []
        for _ in 0..<15 {
            let t0 = ContinuousClock.now
            _ = try! await CaptureService.shared.captureAllDisplays()
            all.append(ms(t0.duration(to: .now)))
            let t1 = ContinuousClock.now
            _ = try! await CaptureService.shared.captureAllDisplays(containingPoint: mouse)
            one.append(ms(t1.duration(to: .now)))
        }
        func med(_ a: [Double]) -> String { String(format: "%.1f", a.sorted()[a.count / 2]) }
        print("all screens median \(med(all)) ms, mouse screen only median \(med(one)) ms")
        exit(0)
    }
    if mode == "mosaicdrag" {
        // 模拟拖动一个打码框：每帧尺寸变化一次，统计滤镜缓存内存
        let snaps = try! await CaptureService.shared.captureAllDisplays()
        let snap = snaps[0]
        let cache = MosaicFilterCache()
        let before = footprintMB()
        var worst = 0.0
        let t = ContinuousClock.now
        for i in 0..<240 {
            let w = 100 + CGFloat(i) * 7, h = 60 + CGFloat(i) * 4
            autoreleasepool { _ = cache.filteredTile(from: snap.image, displayRectTopLeft: CGRect(x: 10, y: 10, width: min(w, snap.logicalSize.width - 20), height: min(h, snap.logicalSize.height - 20)),
                                    screenSizePt: snap.logicalSize, mode: CommandLine.arguments.contains("blur") ? .gaussianBlur : .pixelate, intensity: 3) }

            worst = max(worst, footprintMB())
        }
        print("mosaic drag 240 frames: \(String(format: "%.0f", ms(t.duration(to: .now)))) ms total, per-frame \(String(format: "%.1f", ms(t.duration(to: .now)) / 240)) ms, footprint \(String(format: "%.0f", before)) → peak \(String(format: "%.0f", worst)) MB")
        cache.clear()
        exit(0)
    }

    let skipCapture = mode.contains("nocap"), skipOverlay = mode.contains("noov"), skipExport = mode.contains("noexp")
    var reused: [CaptureSnapshot]? = nil
    for round in 0..<25 {
        let t0 = ContinuousClock.now
        let snapshots: [CaptureSnapshot]
        if skipCapture, let r = reused { snapshots = r } else { snapshots = try! await CaptureService.shared.captureAllDisplays(); reused = snapshots }
        caps.append(ms(t0.duration(to: .now)))
        let t1 = ContinuousClock.now
        if !skipOverlay {
        controller.present(snapshots: snapshots, preferences: prefs, onConfirm: { _, _ in }, onSave: { _, _ in }, onPin: { _, _ in }, onCancel: {})
        presents.append(ms(t1.duration(to: .now)))
        try? await Task.sleep(for: .milliseconds(80))
        controller.dismissAll()
        }
        if skipExport { try? await Task.sleep(for: .milliseconds(40)); fps.append(footprintMB()); exports.append(0); continue }

        let snap = snapshots[round % snapshots.count]
        let size = snap.logicalSize
        var doc = AnnotationDocument(selection: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        doc.append(Annotation(kind: .mosaic, frame: CGRect(x: 20, y: 20, width: size.width * 0.6, height: size.height * 0.6),
                              style: AnnotationStyle(mosaicMode: round.isMultiple(of: 2) ? .pixelate : .gaussianBlur)))
        doc.append(Annotation(kind: .rect, frame: CGRect(x: 40, y: 40, width: 300, height: 200), style: AnnotationStyle()))
        doc.append(Annotation(kind: .spotlight, frame: CGRect(x: 400, y: 100, width: 200, height: 150), style: AnnotationStyle()))
        let t2 = ContinuousClock.now
        if mode.contains("rawpool") {
            let d = doc
            _ = await Task.detached { autoreleasepool { let c = try! ExportService.composeImage(snapshot: snap, document: d, outputColorSpace: ExportService.sRGBColorSpace); return try! ExportService.encodePNG(from: c).count } }.value
        } else if mode.contains("raw") {
            let d = doc
            _ = await Task.detached { let c = try! ExportService.composeImage(snapshot: snap, document: d, outputColorSpace: ExportService.sRGBColorSpace); return try! ExportService.encodePNG(from: c).count }.value
        } else {
        _ = try! await ExportService.exportAsync(snapshot: snap, document: doc, action: mode.contains("save") ? .saveOnly : .copyOnly,
                                                 saveDirectory: FileManager.default.temporaryDirectory,
                                                 outputColorSpace: ExportService.sRGBColorSpace)
        }
        exports.append(ms(t2.duration(to: .now)))
        try? await Task.sleep(for: .milliseconds(40))
        fps.append(footprintMB())
    }
    func med(_ a: [Double]) -> String { String(format: "%.1f", a.isEmpty ? 0 : a.sorted()[a.count / 2]) }
    print("capture ms median \(med(caps)) max \(String(format: "%.1f", caps.max() ?? 0))")
    print("present ms median \(med(presents)) max \(String(format: "%.1f", presents.max() ?? 0))")
    print("export ms median \(med(exports)) max \(String(format: "%.1f", exports.max() ?? 0))")
    print("footprint MB per round: \(fps.map { String(format: "%.0f", $0) }.joined(separator: " "))")
    try? await Task.sleep(for: .seconds(2))
    print("idle after 2s: \(String(format: "%.1f", footprintMB())) MB")
    reused = nil
    try? await Task.sleep(for: .milliseconds(300))
    print("after dropping snapshots: \(String(format: "%.1f", footprintMB())) MB")
    malloc_zone_pressure_relief(nil, 0)
    print("after malloc pressure relief: \(String(format: "%.1f", footprintMB())) MB")
    exit(0)
}
app.run()
