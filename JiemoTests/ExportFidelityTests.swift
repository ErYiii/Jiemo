import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import Jiemo

/// 导出像素保真回归测试
///
/// 用随机噪声底图（任何重采样 / 插值 / 半像素偏移都会让像素值改变）配合小数选区，
/// 断言导出成品里的截图内容与原始冻结图对应像素逐一相等。
final class ExportFidelityTests: XCTestCase {

    private let screenSizePt = CGSize(width: 400, height: 300)

    /// 生成逐像素随机的噪声图（物理 800×600，即 2x 屏）
    private func makeNoiseImage(width: Int = 800, height: Int = 600, space: CGColorSpace? = nil) -> CGImage {
        let colorSpace = space ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        for i in stride(from: 0, to: bytes.count, by: 4) {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            bytes[i] = UInt8(truncatingIfNeeded: seed >> 24)
            bytes[i + 1] = UInt8(truncatingIfNeeded: seed >> 32)
            bytes[i + 2] = UInt8(truncatingIfNeeded: seed >> 40)
            bytes[i + 3] = 255
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    /// 以图像自身色彩空间读出 BGRA 原始字节，避免比较时引入色彩转换
    private func pixels(_ image: CGImage) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = CGContext(
            data: &buf, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return buf
    }

    /// 比较成品中 `outRect` 与原图 `srcRect`（均为像素、左上原点）区域，返回不相等的像素数
    private func mismatches(
        output: CGImage, outOrigin: (x: Int, y: Int),
        source: CGImage, srcRect: CGRect,
        excluding excluded: CGRect? = nil
    ) -> Int {
        let o = pixels(output), s = pixels(source)
        var bad = 0
        for row in 0..<Int(srcRect.height) {
            for col in 0..<Int(srcRect.width) {
                if let excluded, excluded.contains(CGPoint(x: col, y: row)) { continue }
                let oi = ((outOrigin.y + row) * output.width + (outOrigin.x + col)) * 4
                let si = ((Int(srcRect.minY) + row) * source.width + (Int(srcRect.minX) + col)) * 4
                if o[oi] != s[si] || o[oi + 1] != s[si + 1] || o[oi + 2] != s[si + 2] { bad += 1 }
            }
        }
        return bad
    }

    /// 小数选区（拖拽选区常见，如 x = 81.8984）
    private let fractionalSelection = CGRect(x: 81.8984375, y: 63.12109375, width: 227.12890625, height: 166.76953125)

    private func cropRect(for selection: CGRect) -> CGRect {
        CoordinateSpace.localTopLeftRectToImagePixels(
            selection, screenSizePt: screenSizePt, imagePixelSize: CGSize(width: 800, height: 600)
        )
    }

    func testPlainExportIsPixelIdentical() throws {
        let base = makeNoiseImage()
        let doc = AnnotationDocument(selection: fractionalSelection)
        let out = try ExportService.composeImage(
            frozenImage: base, screenSizePt: screenSizePt, backingScale: 2, document: doc
        )
        let crop = cropRect(for: fractionalSelection)
        XCTAssertEqual(out.width, Int(crop.width))
        XCTAssertEqual(out.height, Int(crop.height))
        XCTAssertEqual(mismatches(output: out, outOrigin: (0, 0), source: base, srcRect: crop), 0)
    }

    /// 有标注时，标注以外的截图像素必须原样保留（以前标注按小数缩放绘制，不影响底图）
    func testAnnotatedExportKeepsUntouchedPixelsIdentical() throws {
        let base = makeNoiseImage()
        var doc = AnnotationDocument(selection: fractionalSelection)
        doc.append(Annotation(
            kind: .rect, frame: CGRect(x: 10, y: 10, width: 40, height: 30),
            style: AnnotationStyle(color: .defaultRed, lineWidth: 3)
        ))
        let out = try ExportService.composeImage(
            frozenImage: base, screenSizePt: screenSizePt, backingScale: 2, document: doc
        )
        let crop = cropRect(for: fractionalSelection)
        // 排除标注及其阴影所在区域（像素坐标，留足余量）
        let excluded = CGRect(x: 0, y: 0, width: 130, height: 110)
        XCTAssertEqual(
            mismatches(output: out, outOrigin: (0, 0), source: base, srcRect: crop, excluding: excluded), 0,
            "带标注导出时底图像素发生了变化（重采样或色彩转换）"
        )
    }

    /// Display P3 屏幕（MacBook 内建屏）的截图导出不得发生色彩转换
    func testDisplayP3ExportIsPixelIdenticalAndTagged() throws {
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let base = makeNoiseImage(space: p3)
        var doc = AnnotationDocument(selection: fractionalSelection)
        doc.append(Annotation(
            kind: .arrow, frame: .zero,
            points: [CGPoint(x: 5, y: 5), CGPoint(x: 40, y: 30)],
            style: AnnotationStyle(color: .defaultRed, lineWidth: 3)
        ))
        let out = try ExportService.composeImage(
            frozenImage: base, screenSizePt: screenSizePt, backingScale: 2, document: doc
        )
        XCTAssertEqual(out.colorSpace?.name, CGColorSpace.displayP3)
        let crop = cropRect(for: fractionalSelection)
        let excluded = CGRect(x: 0, y: 0, width: 110, height: 90)
        XCTAssertEqual(mismatches(output: out, outOrigin: (0, 0), source: base, srcRect: crop, excluding: excluded), 0)

        // PNG 往返后应携带 P3 色彩配置并保持像素
        let png = try ExportService.encodePNG(from: out, backingScale: 2)
        let src = CGImageSourceCreateWithData(png as CFData, nil)!
        let decoded = CGImageSourceCreateImageAtIndex(src, 0, nil)!
        XCTAssertEqual(decoded.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(mismatches(output: decoded, outOrigin: (0, 0), source: base, srcRect: crop, excluding: excluded), 0)
    }

    /// 美化（留白 + 标题栏 + 圆角）时，卡片内部的截图内容必须 1:1 像素对齐
    func testBeautifyContentIsPixelAligned() throws {
        let base = makeNoiseImage()
        for padding in [CGFloat(32), 24.25, 17.5] {
            let config = BeautifyConfig(
                isEnabled: true, background: .midnightOcean, showWindowHeader: true,
                darkWindowHeader: false, shadowEnabled: true, cornerRadius: 12, padding: padding
            )
            let doc = AnnotationDocument(selection: fractionalSelection, items: [], beautify: config)
            let out = try ExportService.composeImage(
                frozenImage: base, screenSizePt: screenSizePt, backingScale: 2, document: doc
            )
            let crop = cropRect(for: fractionalSelection)
            let padPx = Int((padding * 2).rounded())
            let headerPx = Int(BeautifyConfig.windowHeaderHeight * 2)
            // 内容区避开圆角与 1px 内侧发丝描边
            let inset = 30
            let inner = CGRect(
                x: crop.minX + CGFloat(inset), y: crop.minY + CGFloat(inset),
                width: crop.width - CGFloat(inset * 2), height: crop.height - CGFloat(inset * 2)
            )
            XCTAssertEqual(out.width, Int(crop.width) + padPx * 2, "padding \(padding)")
            XCTAssertEqual(
                mismatches(
                    output: out, outOrigin: (padPx + inset, padPx + headerPx + inset),
                    source: base, srcRect: inner
                ), 0,
                "padding \(padding) 时美化内容被重采样"
            )
        }
    }

    /// 默认导出色彩：P3 屏截图转换为 sRGB，尺寸不变、颜色在 sRGB 中正确还原
    func testP3CaptureConvertsToSRGBWithoutResampling() throws {
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        // 用 P3 画布画一块“sRGB 纯红”：转换回 sRGB 后应仍接近 (255, 0, 0)
        let ctx = CGContext(
            data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0, space: p3,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
        ctx.setFillColor(CGColor(colorSpace: srgb, components: [1, 0, 0, 1])!)
        ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        let base = ctx.makeImage()!
        XCTAssertEqual(base.colorSpace?.name, CGColorSpace.displayP3)

        let doc = AnnotationDocument(selection: CGRect(x: 10, y: 10, width: 100, height: 80))
        let out = try ExportService.composeImage(
            frozenImage: base, screenSizePt: screenSizePt, backingScale: 2, document: doc,
            outputColorSpace: ExportService.sRGBColorSpace
        )
        XCTAssertEqual(out.colorSpace?.name, CGColorSpace.sRGB)
        XCTAssertEqual(out.width, 200)
        XCTAssertEqual(out.height, 160)
        let px = pixels(out)
        let center = ((80 * out.width) + 100) * 4
        // BGRA 字节序
        XCTAssertGreaterThanOrEqual(Int(px[center + 2]), 250, "红色通道")
        XCTAssertLessThanOrEqual(Int(px[center + 1]), 6, "绿色通道")
        XCTAssertLessThanOrEqual(Int(px[center]), 6, "蓝色通道")

        // 已是 sRGB 的截图（外接屏）选择 sRGB 输出时保持逐像素无损
        let noise = makeNoiseImage()
        let same = try ExportService.composeImage(
            frozenImage: noise, screenSizePt: screenSizePt, backingScale: 2,
            document: AnnotationDocument(selection: fractionalSelection),
            outputColorSpace: ExportService.sRGBColorSpace
        )
        XCTAssertEqual(
            mismatches(output: same, outOrigin: (0, 0), source: noise, srcRect: cropRect(for: fractionalSelection)), 0
        )
    }

    /// 选区吸附整数 pt：拖拽、移动、缩放后边界都是整数，导出尺寸 = 预览尺寸标签
    func testSelectionSnapsToWholePoints() {
        var sm = SelectionStateMachine(screenBounds: CGRect(x: 0, y: 0, width: 400, height: 300))
        sm.beginSelection(at: CGPoint(x: 10.4, y: 20.6))
        sm.updateDrag(to: CGPoint(x: 120.7, y: 99.2))
        sm.endDrag(at: CGPoint(x: 120.7, y: 99.2), windows: [])
        let sel = sm.selection!
        for v in [sel.minX, sel.minY, sel.maxX, sel.maxY] {
            XCTAssertEqual(v, v.rounded(), "选区边界 \(v) 不是整数 pt")
        }
        XCTAssertEqual(sel, CGRect(x: 10, y: 21, width: 111, height: 78))

        sm.beginMovingSelection(at: CGPoint(x: 50, y: 50))
        sm.updateDrag(to: CGPoint(x: 53.3, y: 47.8))
        sm.endDrag(at: CGPoint(x: 53.3, y: 47.8), windows: [])
        XCTAssertEqual(sm.selection, CGRect(x: 13, y: 19, width: 111, height: 78), "移动不应改变尺寸")

        // 旧版本持久化的小数选区（重截上次区域）也会被吸附
        let restored = SelectionStateMachine(
            screenBounds: CGRect(x: 0, y: 0, width: 400, height: 300),
            initialSelection: CGRect(x: 81.8984375, y: 63.12109375, width: 227.12890625, height: 166.76953125)
        )
        XCTAssertEqual(restored.selection, CGRect(x: 82, y: 63, width: 227, height: 167))
    }
}
