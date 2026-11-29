import AppKit
import XCTest
@testable import Jiemo

/// 校验覆盖层底座的遮罩挖空位置：顶左坐标换算到图层坐标后方向正确
@MainActor
final class OverlayBackdropViewTests: XCTestCase {

    private let size = 100

    private func makeWhiteSnapshot() -> CaptureSnapshot {
        let ctx = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let frame = CGRect(x: 0, y: 0, width: size, height: size)
        return CaptureSnapshot(
            id: 1,
            screenFrameAppKit: frame,
            displayBoundsTopLeft: frame,
            backingScaleFactor: 1,
            image: ctx.makeImage()!,
            windows: []
        )
    }

    /// 渲染底座并返回指定像素（顶左坐标）的红色通道值
    private func renderRed(of view: OverlayBackdropView, atTopLeft points: [(Int, Int)]) -> [UInt8] {
        let ctx = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        view.layer!.render(in: ctx)
        let data = ctx.data!.assumingMemoryBound(to: UInt8.self)
        // 位图内存第 0 行是图像顶部
        return points.map { x, y in data[(y * size + x) * 4] }
    }

    func testCutoutAtTopLeftStaysBrightAndRestIsDimmed() {
        let view = OverlayBackdropView(snapshot: makeWhiteSnapshot())
        view.update(cutout: CGRect(x: 0, y: 0, width: 40, height: 40), dimmed: true, hover: nil)

        let reds = renderRed(of: view, atTopLeft: [(10, 10), (90, 90), (10, 90)])
        XCTAssertGreaterThan(reds[0], 240, "选区（左上角）内不应被压暗")
        XCTAssertLessThan(reds[1], 200, "选区外应被压暗")
        XCTAssertLessThan(reds[2], 200, "左下角在选区外，应被压暗")
    }

    func testNoCutoutDimsWholeScreen() {
        let view = OverlayBackdropView(snapshot: makeWhiteSnapshot())
        view.update(cutout: nil, dimmed: true, hover: nil)

        let reds = renderRed(of: view, atTopLeft: [(10, 10), (50, 50)])
        XCTAssertLessThan(reds[0], 200)
        XCTAssertLessThan(reds[1], 200)
    }

    /// Shottr 式空闲态：未按下鼠标前画面不压暗，与真实桌面像素一致；悬停窗口只有细描边
    func testIdleStateIsNotDimmedAndHoverDrawsThinOutlineOnly() {
        let view = OverlayBackdropView(snapshot: makeWhiteSnapshot())
        view.update(cutout: nil, dimmed: false, hover: CGRect(x: 20, y: 20, width: 60, height: 60))
        XCTAssertFalse(view.isDimmed)

        let reds = renderRed(of: view, atTopLeft: [(5, 5), (50, 50), (90, 90)])
        XCTAssertGreaterThan(reds[0], 240, "空闲态窗口外不应压暗")
        XCTAssertGreaterThan(reds[1], 240, "空闲态悬停窗口内部不应填充或压暗")
        XCTAssertGreaterThan(reds[2], 240, "空闲态整屏保持原亮度")

        // 进入框选后才压暗
        view.update(cutout: CGRect(x: 20, y: 20, width: 60, height: 60), dimmed: true, hover: nil)
        XCTAssertTrue(view.isDimmed)
        let after = renderRed(of: view, atTopLeft: [(5, 5), (50, 50)])
        XCTAssertLessThan(after[0], 200, "框选后选区外应压暗")
        XCTAssertGreaterThan(after[1], 240, "框选后选区内保持原亮度")
    }

    /// 校验 macOS 外观实时 GPU 预览：切换壁纸颜色与留白边距时，选区外侧立即反映变化且选区中心保持原图清晰
    func testBeautifyPreviewRespondsImmediatelyToPresetAndPaddingChanges() {
        let view = OverlayBackdropView(snapshot: makeWhiteSnapshot())
        let selection = CGRect(x: 30, y: 40, width: 40, height: 30)

        let sunset = BeautifyConfig(
            isEnabled: true,
            background: .sonomaSunset,
            showWindowHeader: false,
            darkWindowHeader: false,
            shadowEnabled: false,
            cornerRadius: 6,
            padding: 16
        )
        let frameSunset = sunset.previewFrameRect(for: selection)
        view.update(cutout: frameSunset, dimmed: true, hover: nil)
        view.updateBeautify(selection: selection, config: sunset)

        let ctx1 = renderRGBA(of: view)
        // 选区外侧左侧壁纸区域 (x: 20, y: 55) 应呈现霞光暖色（R 明显大于 B）
        let sunsetLeft = pixel(ctx1, 20, 55)
        XCTAssertGreaterThan(sunsetLeft.r, sunsetLeft.b + 40, "霞光壁纸应在选区外侧立即实时渲染")
        // 选区内部中心 (x: 50, y: 55) 应保持原图纯白
        let insideCenter = pixel(ctx1, 50, 55)
        XCTAssertGreaterThan(insideCenter.r, 240, "选区内部应镂空露出高清原图")

        // 实时切换壁纸为「暮蓝」并收紧留白为 0：外侧立即更新，绝不等待导出才生效
        let midnight = BeautifyConfig(
            isEnabled: true,
            background: .midnightOcean,
            showWindowHeader: false,
            darkWindowHeader: false,
            shadowEnabled: false,
            cornerRadius: 6,
            padding: 16
        )
        view.updateBeautify(selection: selection, config: midnight)
        let ctx2 = renderRGBA(of: view)
        let oceanLeft = pixel(ctx2, 20, 55)
        XCTAssertGreaterThan(oceanLeft.b, oceanLeft.r + 25, "切换至暮蓝壁纸后应即时变为冷蓝色调")

        // 将留白改为 0：原本 x = 20 的外侧像素不再显示壁纸而是回到压暗遮罩
        let zeroPad = BeautifyConfig(
            isEnabled: true,
            background: .sonomaSunset,
            showWindowHeader: false,
            darkWindowHeader: false,
            shadowEnabled: false,
            cornerRadius: 0,
            padding: 0
        )
        view.update(cutout: selection, dimmed: true, hover: nil)
        view.updateBeautify(selection: selection, config: zeroPad)
        let ctx3 = renderRGBA(of: view)
        let outsideAfterZero = pixel(ctx3, 20, 55)
        XCTAssertLessThan(abs(outsideAfterZero.r - outsideAfterZero.b), 10, "留白切为 0 后外侧应恢复中性压暗遮罩")
    }

    private func renderRGBA(of view: OverlayBackdropView) -> [UInt8] {
        let ctx = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        CATransaction.flush()
        view.layer!.render(in: ctx)
        let buffer = UnsafeBufferPointer(
            start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: size * size * 4
        )
        return Array(buffer)
    }

    private func pixel(_ data: [UInt8], _ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        let i = (y * size + x) * 4
        return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
    }
}
