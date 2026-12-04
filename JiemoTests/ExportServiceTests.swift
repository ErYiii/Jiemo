import CoreGraphics
import Foundation
import XCTest
@testable import Jiemo

final class ExportServiceTests: XCTestCase {

    /// 生成一张测试用纯色 Retina 2x 冻结截图（逻辑 400×300，物理 800×600）
    private func makeSolidImage(width: Int, height: Int, r: CGFloat, g: CGFloat, b: CGFloat) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    func testRetina2xCompositionAndPNGExport() throws {
        let baseImage = makeSolidImage(width: 800, height: 600, r: 0.95, g: 0.95, b: 0.95)
        let selection = CGRect(x: 50, y: 40, width: 200, height: 150)

        var doc = AnnotationDocument(selection: selection)
        doc.append(
            Annotation(
                kind: .rect,
                frame: CGRect(x: 20, y: 20, width: 100, height: 80),
                style: AnnotationStyle(color: .defaultRed, lineWidth: 4.0)
            )
        )
        doc.append(
            Annotation(
                kind: .mosaic,
                frame: CGRect(x: 130, y: 30, width: 50, height: 50),
                style: AnnotationStyle(mosaicMode: .pixelate, mosaicIntensity: 3.0)
            )
        )
        doc.append(
            Annotation(
                kind: .counter,
                frame: CGRect(x: 30, y: 100, width: 28, height: 28),
                style: AnnotationStyle(color: .defaultRed)
            )
        )

        let composed = try ExportService.composeImage(
            frozenImage: baseImage,
            screenSizePt: CGSize(width: 400, height: 300),
            backingScale: 2.0,
            document: doc
        )

        // 2x Retina 屏输出应严格为 400×300 物理像素
        XCTAssertEqual(composed.width, 400)
        XCTAssertEqual(composed.height, 300)

        let pngData = try ExportService.encodePNG(from: composed, backingScale: 2.0)
        XCTAssertGreaterThan(pngData.count, 100)
        // 验证 PNG 魔数头（89 50 4E 47）
        XCTAssertEqual(Array(pngData.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
    }

    func testFileNamingAndUniqueResolution() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_764_316_800) // 固定时间点
        let name = ExportService.makeFileName(date: fixedDate)
        XCTAssertTrue(name.hasPrefix("截墨_"))
        XCTAssertTrue(name.hasSuffix(".png"))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jiemo-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dummyPNG = Data([0x89, 0x50, 0x4E, 0x47])
        let firstURL = try ExportService.saveToFile(pngData: dummyPNG, directory: tempDir, date: fixedDate)
        let secondURL = try ExportService.saveToFile(pngData: dummyPNG, directory: tempDir, date: fixedDate)

        XCTAssertNotEqual(firstURL.lastPathComponent, secondURL.lastPathComponent)
        XCTAssertTrue(secondURL.lastPathComponent.contains("_1.png"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondURL.path))
    }

    func testMacOSBeautifyAndSolidRedactComposition() throws {
        let baseImage = makeSolidImage(width: 800, height: 600, r: 0.96, g: 0.97, b: 0.98)
        let selection = CGRect(x: 50, y: 40, width: 200, height: 150)

        let beautify = BeautifyConfig(
            isEnabled: true,
            background: .sonomaSunset,
            showWindowHeader: true,
            darkWindowHeader: true,
            cornerRadius: 12,
            padding: 32
        )
        var doc = AnnotationDocument(selection: selection, items: [], beautify: beautify)
        doc.append(
            Annotation(
                kind: .mosaic,
                frame: CGRect(x: 20, y: 20, width: 80, height: 30),
                style: AnnotationStyle(mosaicMode: .solidRedact)
            )
        )
        doc.append(
            Annotation(
                kind: .text,
                frame: CGRect(x: 20, y: 70, width: 140, height: 32),
                style: AnnotationStyle(color: .defaultRed, fontSize: 18, textBackground: .solidBadge),
                text: "截墨测试"
            )
        )

        let composed = try ExportService.composeImage(
            frozenImage: baseImage,
            screenSizePt: CGSize(width: 400, height: 300),
            backingScale: 2.0,
            document: doc
        )

        // 逻辑宽 = 200 + 32*2 = 264 -> 2x = 528 px
        // 逻辑高 = 150 + 28(标题栏) + 32*2 = 242 -> 2x = 484 px
        XCTAssertEqual(composed.width, 528)
        XCTAssertEqual(composed.height, 484)

        let pngData = try ExportService.encodePNG(from: composed, backingScale: 2.0)
        XCTAssertGreaterThan(pngData.count, 500)
        XCTAssertEqual(Array(pngData.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
    }

    func testBeautifyGeometryHelpersAndNoShadowNoPaddingExport() throws {
        let selection = CGRect(x: 100, y: 120, width: 200, height: 150)
        let config = BeautifyConfig(
            isEnabled: true,
            background: .auroraMist,
            showWindowHeader: true,
            darkWindowHeader: false,
            shadowEnabled: false,
            cornerRadius: 0,
            padding: 16
        )

        XCTAssertEqual(
            config.cardRect(for: selection),
            CGRect(x: 100, y: 92, width: 200, height: 178)
        )
        XCTAssertEqual(
            config.previewFrameRect(for: selection),
            CGRect(x: 84, y: 76, width: 232, height: 210)
        )

        let baseImage = makeSolidImage(width: 800, height: 600, r: 0.9, g: 0.9, b: 0.9)
        let noPad = BeautifyConfig(
            isEnabled: true,
            background: .transparent,
            showWindowHeader: false,
            darkWindowHeader: false,
            shadowEnabled: false,
            cornerRadius: 0,
            padding: 0
        )
        let doc = AnnotationDocument(selection: selection, items: [], beautify: noPad)
        let composed = try ExportService.composeImage(
            frozenImage: baseImage,
            screenSizePt: CGSize(width: 400, height: 300),
            backingScale: 2.0,
            document: doc
        )
        XCTAssertEqual(composed.width, 400)
        XCTAssertEqual(composed.height, 300)
    }

    func testCustomFileNameTemplatePlaceholdersAndSanitization() {
        let fixedDate = Date(timeIntervalSince1970: 1_764_316_800)
        let size = CGSize(width: 1440, height: 900)

        let custom = ExportService.makeFileName(
            template: "Shot_{date}_{time}_{width}x{height}",
            pixelSize: size,
            date: fixedDate
        )
        XCTAssertTrue(custom.hasPrefix("Shot_"))
        XCTAssertTrue(custom.hasSuffix("_1440x900.png"))

        // 含非法路径字符时应自动清洗为下划线，且不重复追加 .png
        let sanitized = ExportService.makeFileName(
            template: "work/demo:01_{width}.png",
            pixelSize: size,
            date: fixedDate
        )
        XCTAssertEqual(sanitized, "work_demo_01_1440.png")

        // 空模板应安全回退默认命名
        let fallback = ExportService.makeFileName(template: "   ", pixelSize: size, date: fixedDate)
        XCTAssertTrue(fallback.hasPrefix("截墨_"))
        XCTAssertTrue(fallback.hasSuffix(".png"))
    }

    /// 读取合成图在指定像素（左上原点）处的 RGBA
    private func rgba(_ image: CGImage, _ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
        let w = image.width, h = image.height
        let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let data = ctx.data!.assumingMemoryBound(to: UInt8.self)
        let i = (y * w + x) * 4
        return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]), Int(data[i + 3]))
    }

    /// 回归：美化圆角与边缘不得出现白边（以前卡片下垫白底，抗锯齿像素会透出白色）
    func testBeautifyRoundedEdgesHaveNoWhiteFringe() throws {
        // 纯黑内容 + 深色壁纸：任何明显偏亮的边缘像素都是白边
        let baseImage = makeSolidImage(width: 800, height: 600, r: 0, g: 0, b: 0)
        let config = BeautifyConfig(
            isEnabled: true,
            background: .midnightOcean,
            showWindowHeader: false,
            darkWindowHeader: true,
            shadowEnabled: true,
            cornerRadius: 20,
            padding: 32
        )
        let doc = AnnotationDocument(selection: CGRect(x: 100, y: 100, width: 200, height: 120), items: [], beautify: config)
        let image = try ExportService.composeImage(
            frozenImage: baseImage,
            screenSizePt: CGSize(width: 400, height: 300),
            backingScale: 2.0,
            document: doc
        )
        XCTAssertEqual(image.width, (200 + 64) * 2)
        XCTAssertEqual(image.height, (120 + 64) * 2)

        // 壁纸最亮处作为上限参考（含渐变，取四角最大亮度）
        let corners = [(2, 2), (image.width - 3, 2), (2, image.height - 3), (image.width - 3, image.height - 3)]
        let wallpaperMax = corners.map { rgba(image, $0.0, $0.1) }.map { max($0.r, $0.g, $0.b) }.max()!

        // 沿左上圆角弧线（半径 20pt = 40px，圆心在 (64+40, 64+40)）逐像素检查
        let center = 64.0 + 40.0
        for step in 0...20 {
            let angle = Double.pi + Double(step) / 20.0 * (Double.pi / 2)
            let x = Int((center + 40 * cos(angle)).rounded())
            let y = Int((center + 40 * sin(angle)).rounded())
            let p = rgba(image, x, y)
            XCTAssertLessThanOrEqual(
                max(p.r, p.g, p.b), wallpaperMax + 8,
                "圆角边缘 (\(x), \(y)) 出现比壁纸更亮的白边：\(p)"
            )
        }
        // 直边：左边缘第一列内容像素应为纯黑内容
        let edge = rgba(image, 64, 64 + 120)
        XCTAssertLessThan(max(edge.r, edge.g, edge.b), 40, "直边处不应混入亮色底")
    }

    /// 无留白时圆角外应为透明，而不是铺一小块壁纸
    func testBeautifyNoPaddingRoundedCornersAreTransparent() throws {
        let baseImage = makeSolidImage(width: 800, height: 600, r: 0.5, g: 0.5, b: 0.5)
        let config = BeautifyConfig(
            isEnabled: true,
            background: .sonomaSunset,
            showWindowHeader: false,
            darkWindowHeader: false,
            shadowEnabled: true,
            cornerRadius: 20,
            padding: 0
        )
        let doc = AnnotationDocument(selection: CGRect(x: 100, y: 100, width: 200, height: 120), items: [], beautify: config)
        let image = try ExportService.composeImage(
            frozenImage: baseImage,
            screenSizePt: CGSize(width: 400, height: 300),
            backingScale: 2.0,
            document: doc
        )
        XCTAssertEqual(rgba(image, 0, 0).a, 0, "圆角外应透明")
        XCTAssertEqual(rgba(image, 200, 120).a, 255, "卡片中心应不透明")
    }

    /// 回归：HDR / Extended Linear / 特殊色空间下 makeBitmapContext 必须安全降级，绝不返回 nil 导致打码失效
    func testMakeBitmapContextFallsBackFromUnsupportedColorSpace() {
        let extendedLinear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        let ctx = ExportService.makeBitmapContext(
            width: 64,
            height: 64,
            preferredColorSpace: extendedLinear
        )
        XCTAssertNotNil(ctx, "8-bit 上下文遇到不支持的色空间应自动降级到 P3/sRGB")

        let gray = CGColorSpaceCreateDeviceGray()
        let ctxFromGray = ExportService.makeBitmapContext(
            width: 64,
            height: 64,
            preferredColorSpace: gray
        )
        XCTAssertNotNil(ctxFromGray, "灰度色空间传入 32-bit BGRA 上下文应自动降级")
    }
}
