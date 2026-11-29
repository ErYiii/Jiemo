import AppKit
import XCTest
@testable import Jiemo

/// 校验覆盖层完整分层合成：底图 → 遮罩 → 画布（标注）→ 选区装饰图层
///
/// 曾出现过底图作为子图层盖住遮罩与边框的问题，此测试从像素层面防止回归。
@MainActor
final class OverlayCompositionTests: XCTestCase {

    private let width = 400
    private let height = 300

    private func makeSnapshot() -> CaptureSnapshot {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        return CaptureSnapshot(
            id: 1, screenFrameAppKit: frame, displayBoundsTopLeft: frame,
            backingScaleFactor: 1, image: ctx.makeImage()!, windows: []
        )
    }

    /// 组装与 OverlayController 相同的视图层级并渲染为位图（返回 RGBA，第 0 行为顶部）
    private func renderOverlay(selection: CGRect) -> (data: [UInt8], image: CGImage) {
        let snapshot = makeSnapshot()
        let backdrop = OverlayBackdropView(snapshot: snapshot)
        let canvas = CanvasView(
            snapshot: snapshot,
            preferences: PreferencesStore.shared,
            initialSelection: selection
        )
        let root = NSView(frame: backdrop.frame)
        root.wantsLayer = true
        root.addSubview(backdrop)
        root.addSubview(canvas)
        canvas.backdrop = backdrop

        let window = NSWindow(
            contentRect: root.frame, styleMask: .borderless, backing: .buffered, defer: false
        )
        window.contentView = root
        canvas.invalidateCanvas()
        root.layoutSubtreeIfNeeded()
        root.display()

        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // 未上屏窗口中根图层树尚未提交，按视图层级顺序逐层渲染（与屏幕合成顺序一致）。
        // 底座是左下原点的 layer-hosting 图层，直接渲染；画布是 flipped 视图，
        // 需翻转上下文后渲染，二者最终都以位图内存第 0 行为屏幕顶部。
        CATransaction.flush()
        canvas.layer!.displayIfNeeded()
        backdrop.layer!.render(in: ctx)
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        canvas.layer!.render(in: ctx)
        let image = ctx.makeImage()!
        let buffer = UnsafeBufferPointer(
            start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: width * height * 4
        )
        window.contentView = nil
        return (Array(buffer), image)
    }

    private func pixel(_ data: [UInt8], _ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        // 位图内存第 0 行即屏幕顶部，与顶左坐标一致
        let i = (y * width + x) * 4
        return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
    }

    func testSelectionIsBrightOutsideIsDimmedAndBorderIsVisible() throws {
        let selection = CGRect(x: 100, y: 80, width: 160, height: 120)
        let result = renderOverlay(selection: selection)

        // 调试用：输出合成图，便于人工查看
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jiemo-overlay-composition.png")
        if let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, result.image, nil)
            CGImageDestinationFinalize(dest)
        }

        let inside = pixel(result.data, 180, 140)
        XCTAssertGreaterThan(inside.r, 220, "选区内部应保持原亮度")

        let insideTop = pixel(result.data, 180, 86)
        XCTAssertGreaterThan(insideTop.r, 220, "选区上沿内侧也应保持原亮度（遮罩挖空与边框对齐）")

        let belowSelection = pixel(result.data, 120, 206)
        XCTAssertLessThan(belowSelection.r, 200, "选区下沿外侧应被压暗")

        let outside = pixel(result.data, 20, 280)
        XCTAssertLessThan(outside.r, 200, "选区外应被遮罩压暗")

        // Shottr 式边框：选区左沿外侧紧贴一条 1pt 白色细线（x = 99），其外为压暗区
        let border = pixel(result.data, 99, 140)
        XCTAssertGreaterThan(border.r, 230, "选区外沿应有清晰的白色细边框")
        XCTAssertGreaterThan(border.b, 230, "边框应为中性白色")
        let beyondBorder = pixel(result.data, 94, 140)
        XCTAssertLessThan(beyondBorder.r, 200, "边框外侧应回到压暗区")
    }
}
