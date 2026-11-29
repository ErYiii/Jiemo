import CoreGraphics
import Foundation
import XCTest
@testable import Jiemo

/// 资源占用与稳定性回归测试（内存上限、无损压缩还原、渲染正确性）
final class RobustnessTests: XCTestCase {

    private func makeNoise(width: Int, height: Int) -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        var seed: UInt64 = 0x1234_5678_9ABC_DEF1
        for i in stride(from: 0, to: bytes.count, by: 4) {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            bytes[i] = UInt8(truncatingIfNeeded: seed >> 24)
            bytes[i + 1] = UInt8(truncatingIfNeeded: seed >> 32)
            bytes[i + 2] = UInt8(truncatingIfNeeded: seed >> 40)
        }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private func rgba(_ image: CGImage, _ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        var px = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(
            data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (Int(px[0]), Int(px[1]), Int(px[2]))
    }

    /// 回归：拖动打码框 300 帧（每帧尺寸不同），缓存必须始终在字节预算内
    /// （以前用 Core Image + 按条数缓存，实测峰值 2.3~3.2GB）
    func testMosaicCacheStaysWithinMemoryBudgetWhileDragging() {
        let image = makeNoise(width: 3840, height: 2160)
        let cache = MosaicFilterCache()
        let screen = CGSize(width: 1920, height: 1080)
        for mode in [MosaicMode.pixelate, .gaussianBlur] {
            for i in 0..<300 {
                let rect = CGRect(x: 10, y: 10, width: 60 + CGFloat(i) * 6, height: 40 + CGFloat(i) * 3.4)
                let tile = cache.filteredTile(from: image, displayRectTopLeft: rect, screenSizePt: screen, mode: mode, intensity: 3)
                XCTAssertNotNil(tile)
                XCTAssertLessThanOrEqual(cache.currentCachedBytes, 32 * 1_048_576)
            }
        }
        cache.clear()
        XCTAssertEqual(cache.currentCachedBytes, 0)
    }

    /// 马赛克结果是“每色块 1 像素”的小图，且色块网格锚定原点：拖大打码框时已有色块不变
    func testPixelateTileIsTinyAndGridIsStable() {
        let image = makeNoise(width: 800, height: 600)
        let cache = MosaicFilterCache()
        let screen = CGSize(width: 400, height: 300)
        let block = MosaicFilterCache.pixelateBlockSize(intensity: 3, scale: 2)

        let small = cache.filteredTile(from: image, displayRectTopLeft: CGRect(x: 33, y: 21, width: 80, height: 50),
                                       screenSizePt: screen, mode: .pixelate, intensity: 3)!
        let large = cache.filteredTile(from: image, displayRectTopLeft: CGRect(x: 33, y: 21, width: 200, height: 140),
                                       screenSizePt: screen, mode: .pixelate, intensity: 3)!
        // 覆盖区域对齐到色块网格
        for v in [small.coveredPixelRect.minX, small.coveredPixelRect.minY, large.coveredPixelRect.minX] {
            XCTAssertEqual(Int(v) % block, 0)
        }
        XCTAssertEqual(small.coveredPixelRect.origin, large.coveredPixelRect.origin)
        // 每块 1 像素
        XCTAssertEqual(small.image.width, Int((small.coveredPixelRect.width / CGFloat(block)).rounded(.up)))
        // 同一位置的色块颜色在拖大前后一致（不“游动”）
        let a = rgba(small.image, 0, 0), b = rgba(large.image, 0, 0)
        XCTAssertLessThanOrEqual(abs(a.r - b.r) + abs(a.g - b.g) + abs(a.b - b.b), 6)
        XCTAssertTrue(small.usesNearestNeighbor)
    }

    /// 聚光灯：聚光灯内部保持原亮度，外部压暗，两个重叠聚光灯融合（重叠处不会被二次压暗）
    func testSpotlightUnionKeepsHolesBrightAndDimsOutside() throws {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        let base = ctx.makeImage()!

        var doc = AnnotationDocument(selection: CGRect(x: 0, y: 0, width: 400, height: 300))
        doc.append(Annotation(kind: .spotlight, frame: CGRect(x: 20, y: 20, width: 100, height: 100), style: AnnotationStyle()))
        doc.append(Annotation(kind: .spotlight, frame: CGRect(x: 80, y: 60, width: 100, height: 100), style: AnnotationStyle()))
        let out = try ExportService.composeImage(frozenImage: base, screenSizePt: CGSize(width: 400, height: 300),
                                                 backingScale: 2, document: doc)
        XCTAssertGreaterThan(rgba(out, 100, 100).r, 250, "第一个聚光灯内部应保持原亮度")
        XCTAssertGreaterThan(rgba(out, 200, 180).r, 250, "两个聚光灯重叠处应保持原亮度")
        XCTAssertGreaterThan(rgba(out, 300, 260).r, 250, "第二个聚光灯内部应保持原亮度")
        let outside = rgba(out, 700, 500).r
        XCTAssertLessThan(outside, 130, "聚光灯外部应被压暗")
        XCTAssertGreaterThan(outside, 100, "压暗约 55%，不应接近全黑")
    }

    /// 可重开会话：压缩为 PNG 后释放位图，再取用时逐像素无损还原
    @MainActor
    func testReopenableCaptureCompressesLosslesslyAndReleasesBitmap() async throws {
        let image = makeNoise(width: 320, height: 200)
        let snapshot = CaptureSnapshot(
            id: 7, screenFrameAppKit: CGRect(x: 0, y: 0, width: 160, height: 100),
            displayBoundsTopLeft: CGRect(x: 0, y: 0, width: 160, height: 100),
            backingScaleFactor: 2, image: image, windows: []
        )
        let session = ReopenableCapture(
            snapshot: snapshot, document: AnnotationDocument(selection: CGRect(x: 1, y: 2, width: 30, height: 40)),
            compressAfter: 0.05
        )
        XCTAssertTrue(session.isHoldingBitmap)
        for _ in 0..<100 where session.isHoldingBitmap {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(session.isHoldingBitmap, "空闲后应释放整屏位图")

        let restored = try XCTUnwrap(session.snapshot())
        XCTAssertEqual(restored.id, 7)
        XCTAssertEqual(restored.backingScaleFactor, 2)
        XCTAssertEqual(restored.image.width, 320)
        for (x, y) in [(0, 0), (319, 199), (123, 77), (5, 190)] {
            let a = rgba(image, x, y), b = rgba(restored.image, x, y)
            XCTAssertTrue(a == b, "(\(x), \(y)) 压缩还原后像素不一致：\(a) vs \(b)")
        }
        XCTAssertEqual(session.document.selection, CGRect(x: 1, y: 2, width: 30, height: 40))
    }

    /// 截屏服务卡死（不可取消的阻塞调用）时，超时保护必须按时返回错误，而不是永远挂起
    func testCaptureTimeoutReturnsEvenIfOperationHangs() async {
        let start = ContinuousClock.now
        do {
            _ = try await CaptureService.withTimeout(.milliseconds(200)) { () -> Int in
                usleep(3_000_000)   // 模拟无法取消的阻塞系统调用
                return 1
            }
            XCTFail("应当超时")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("无响应"))
            XCTAssertTrue(error.localizedDescription.contains("秒"))
            XCTAssertFalse(error.localizedDescription.contains("seconds"), "超时提示应使用中文单位")
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(1), "超时保护没有及时返回")

        // 正常情况直接返回结果
        let value = try? await CaptureService.withTimeout(.seconds(2)) { 42 }
        XCTAssertEqual(value, 42)
    }

    /// CoreText 后台线程渲染验证：多行中文文字与序号徽章在后台并发合成稳定、像素清晰可见
    func testCoreTextRenderingInBackgroundThreadProducesVisiblePixels() async throws {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        let whiteBase = ctx.makeImage()!

        var textStyle = AnnotationStyle(color: AnnotationColor(hex: "#FF3B30"), fontSize: 22)
        textStyle.textBackground = .none
        var doc = AnnotationDocument(selection: CGRect(x: 0, y: 0, width: 300, height: 200))
        doc.append(Annotation(
            kind: .text,
            frame: CGRect(x: 20, y: 20, width: 220, height: 80),
            style: textStyle,
            text: "截墨中文排版\n第二行测试"
        ))
        doc.append(Annotation(
            kind: .counter,
            frame: CGRect(x: 220, y: 120, width: 28, height: 28),
            style: AnnotationStyle(color: AnnotationColor(hex: "#007AFF")),
            number: 1
        ))

        let rendered: CGImage = try await Task.detached(priority: .userInitiated) {
            try ExportService.composeImage(
                frozenImage: whiteBase,
                screenSizePt: CGSize(width: 300, height: 200),
                backingScale: 2,
                document: doc,
                outputColorSpace: ExportService.sRGBColorSpace
            )
        }.value

        // 验证文字区域与序号区域均真实绘制了非白色像素
        var foundRedTextPixel = false
        for y in stride(from: 40, to: 180, by: 2) {
            for x in stride(from: 40, to: 420, by: 2) {
                let p = rgba(rendered, x, y)
                if p.r > 180 && p.g < 120 && p.b < 120 {
                    foundRedTextPixel = true
                    break
                }
            }
            if foundRedTextPixel { break }
        }
        XCTAssertTrue(foundRedTextPixel, "后台线程 CoreText 应正确绘制红色中文文字")

        let counterCenter = rgba(rendered, 468, 268)
        XCTAssertTrue(counterCenter.b > 150 || (counterCenter.r > 200 && counterCenter.g > 200 && counterCenter.b > 200),
                      "序号圆徽章区域应被正确渲染")
    }

    /// 文件名模板清洗：前导点号不能生成隐藏文件
    func testMakeFileNameStripsLeadingDots() {
        let name1 = ExportService.makeFileName(template: "..", pixelSize: CGSize(width: 100, height: 100))
        XCTAssertFalse(name1.hasPrefix("."), "不应生成以点开头的隐藏文件：\(name1)")
        XCTAssertTrue(name1.hasSuffix(".png"))

        let name2 = ExportService.makeFileName(template: ".secret_shot", pixelSize: CGSize(width: 100, height: 100))
        XCTAssertEqual(name2, "secret_shot.png")
    }

    @MainActor
    func testReopenableCaptureDiscardPreventsRestore() {
        let image = makeNoise(width: 64, height: 64)
        let snapshot = CaptureSnapshot(
            id: 1, screenFrameAppKit: CGRect(x: 0, y: 0, width: 32, height: 32),
            displayBoundsTopLeft: CGRect(x: 0, y: 0, width: 32, height: 32),
            backingScaleFactor: 2, image: image, windows: []
        )
        let session = ReopenableCapture(snapshot: snapshot, document: AnnotationDocument(), compressAfter: 60)
        session.discard()
        XCTAssertFalse(session.isHoldingBitmap)
        XCTAssertNil(session.snapshot())
    }
}
