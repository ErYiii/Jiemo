import CoreGraphics
import XCTest
@testable import Jiemo

// MARK: - 测试用合成页面

/// 程序生成的「长页面」：每行由伪随机色块组成，中间夹几段纯白空行，模拟真实网页里的段落间距
private struct SyntheticPage {
    let width: Int
    let height: Int
    let pixels: [UInt8]

    init(width: Int, height: Int, seed: UInt64 = 0x5EED) {
        self.width = width
        self.height = height
        var state = seed
        func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state >> 33
        }
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            // 每 97 行留 6 行空白：制造重复签名，检验锚点投票不会被空白行误导
            if y % 97 < 6 { continue }
            let rowValue = next()
            for x in 0..<width {
                let block = UInt64(x / 7)
                let value = UInt8(truncatingIfNeeded: (rowValue &+ block &* 2_654_435_761) >> 3)
                let index = (y * width + x) * 4
                bytes[index] = value
                bytes[index + 1] = value &+ 41
                bytes[index + 2] = value &+ 97
                bytes[index + 3] = 255
            }
        }
        pixels = bytes
    }

    func row(_ y: Int) -> ArraySlice<UInt8> {
        pixels[(y * width * 4)..<((y + 1) * width * 4)]
    }
}

/// 一块「窗口」：显示页面的某一段，可带固定的顶栏和底栏
private struct SyntheticViewport {
    let page: SyntheticPage
    let height: Int
    var header: Int = 0
    var footer: Int = 0

    /// scroll 为主体区域顶部对应的页面行号
    func frame(scroll: Int) -> [UInt8] {
        let width = page.width
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let destination = y * width * 4
            if y < header {
                // 顶栏：固定的深灰渐变
                for x in 0..<width {
                    let index = destination + x * 4
                    bytes[index] = UInt8(30 + y % 50)
                    bytes[index + 1] = UInt8(30 + x % 60)
                    bytes[index + 2] = 40
                    bytes[index + 3] = 255
                }
            } else if y >= height - footer {
                for x in 0..<width {
                    let index = destination + x * 4
                    bytes[index] = 200
                    bytes[index + 1] = UInt8(100 + (y + x) % 80)
                    bytes[index + 2] = 20
                    bytes[index + 3] = 255
                }
            } else {
                bytes.replaceSubrange(destination..<(destination + width * 4), with: page.row(scroll + y))
            }
        }
        return bytes
    }
}

private func ingest(_ stitcher: ScrollStitcher, _ frame: [UInt8], width: Int) -> StitchIngestOutcome {
    frame.withUnsafeBytes { buffer in
        stitcher.ingest(base: buffer.baseAddress!, bytesPerRow: width * 4)
    }
}

/// 把 CGImage 读回 BGRA 字节
private func bytes(of image: CGImage) -> [UInt8] {
    var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let context = CGContext(
        data: &data,
        width: image.width,
        height: image.height,
        bitsPerComponent: 8,
        bytesPerRow: image.width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: ScrollStitcher.bitmapInfo
    )!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return data
}

private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

// MARK: - 位移估计

final class ScrollOffsetEstimatorTests: XCTestCase {

    private func randomRows(_ count: Int, seed: UInt64) -> [UInt64] {
        var state = seed
        return (0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return state
        }
    }

    func testIdenticalFramesAreUnchanged() {
        let rows = randomRows(400, seed: 1)
        XCTAssertEqual(ScrollOffsetEstimator.estimate(previous: rows, current: rows), .unchanged)
    }

    func testDetectsDownwardScroll() {
        let page = randomRows(1000, seed: 2)
        let previous = Array(page[100..<500])
        let current = Array(page[173..<573])
        guard case .shifted(let estimate) = ScrollOffsetEstimator.estimate(previous: previous, current: current) else {
            return XCTFail("应识别出滚动")
        }
        XCTAssertEqual(estimate.offset, 73)
        XCTAssertEqual(estimate.agreement, 1, accuracy: 0.0001)
    }

    func testDetectsUpwardScroll() {
        let page = randomRows(1000, seed: 3)
        let previous = Array(page[300..<700])
        let current = Array(page[260..<660])
        guard case .shifted(let estimate) = ScrollOffsetEstimator.estimate(previous: previous, current: current) else {
            return XCTFail("应识别出往回滚")
        }
        XCTAssertEqual(estimate.offset, -40)
    }

    func testFixedHeaderAndFooterAreExcluded() {
        let page = randomRows(1000, seed: 4)
        let header = randomRows(60, seed: 40)
        let footer = randomRows(30, seed: 41)
        let previous = header + Array(page[0..<310]) + footer
        let current = header + Array(page[55..<365]) + footer
        guard case .shifted(let estimate) = ScrollOffsetEstimator.estimate(previous: previous, current: current) else {
            return XCTFail("固定栏不应妨碍识别")
        }
        XCTAssertEqual(estimate.offset, 55)
        XCTAssertEqual(estimate.fixedTop, 60)
        XCTAssertEqual(estimate.fixedBottom, 30)
    }

    func testNoOverlapIsNoMatch() {
        let page = randomRows(2000, seed: 5)
        let previous = Array(page[0..<400])
        let current = Array(page[900..<1300])
        XCTAssertEqual(ScrollOffsetEstimator.estimate(previous: previous, current: current), .noMatch)
    }

    func testSmallInPlaceChangeIsUnchanged() {
        // 只有中间几行变化（光标闪烁、加载动画），不是滚动
        var current = randomRows(400, seed: 6)
        let previous = current
        for index in 200..<205 { current[index] &+= 1 }
        XCTAssertEqual(ScrollOffsetEstimator.estimate(previous: previous, current: current), .unchanged)
    }

    func testPlayingVideoRegionIsNotMistakenForFastScroll() {
        // 页面中间 30% 的区域在播视频（每帧全变），其余不动：不是滚动，也不该提示「滚动太快」
        let previous = randomRows(400, seed: 8)
        var current = previous
        let video = randomRows(120, seed: 80)
        current.replaceSubrange(140..<260, with: video)
        XCTAssertEqual(ScrollOffsetEstimator.estimate(previous: previous, current: current), .unchanged)
    }

    func testScrollWhileVideoPlays() {
        // 滚动的同时，页面里占四分之一的视频在播放：仍应识别出滚动
        let page = randomRows(1200, seed: 10)
        let previous = Array(page[200..<600])
        var current = Array(page[260..<660])
        current.replaceSubrange(120..<220, with: randomRows(100, seed: 100))
        guard case .shifted(let estimate) = ScrollOffsetEstimator.estimate(previous: previous, current: current) else {
            return XCTFail("视频区域不应妨碍识别滚动")
        }
        XCTAssertEqual(estimate.offset, 60)
    }

    func testWholeFrameReplacedIsNoMatch() {
        // 整帧都换了（切换标签页等）：确实对不上
        let previous = randomRows(400, seed: 9)
        let current = randomRows(400, seed: 90)
        XCTAssertEqual(ScrollOffsetEstimator.estimate(previous: previous, current: current), .noMatch)
    }

    func testRepeatedContentFallsBackToExhaustiveSearch() {
        // 周期为 50 行的重复内容 + 一个唯一记号：没有可靠锚点时仍能找到位移
        let period = randomRows(50, seed: 7)
        var page: [UInt64] = (0..<1200).map { period[$0 % 50] }
        page[620] = 42
        let previous = Array(page[300..<700])
        let current = Array(page[310..<710])
        guard case .shifted(let estimate) = ScrollOffsetEstimator.estimate(previous: previous, current: current) else {
            return XCTFail("应识别出滚动")
        }
        XCTAssertEqual(estimate.offset, 10)
    }

    func testSparseNoisyVotesFallBackToExhaustiveSearch() {
        // 大片重复内容中夹杂 2 个噪声假锚点（投出错误位移票），应仍能回退全量搜索找到正确位移
        let period = randomRows(40, seed: 11)
        let page: [UInt64] = (0..<1000).map { period[$0 % 40] }
        var previous = Array(page[200..<600])
        var current = Array(page[215..<615])
        // 在不对应位置植入两个仅在 previous 出现一次的噪声行，制造稀疏错误锚点投票
        previous[50] = 0xDEAD_BEEF_0001
        previous[120] = 0xDEAD_BEEF_0002
        current[300] = 0xDEAD_BEEF_0001
        current[10] = 0xDEAD_BEEF_0002
        guard case .shifted(let estimate) = ScrollOffsetEstimator.estimate(previous: previous, current: current) else {
            return XCTFail("稀疏噪声锚点不应妨碍回退全量搜索")
        }
        XCTAssertEqual(estimate.offset, 15)
    }

    func testZeroOffsetVotesDoNotSuppressRealScroll() {
        // 顶部第 2 行有实时动效打断了 fixedTop，导致第 3..<120 行全部静止落入移动区并投向 offset=0；
        // 下方 120..<400 在滚动 45 行：排除 offset=0 投票后应准确识别真实位移 45
        let page = randomRows(1000, seed: 21)
        let staticBar = randomRows(120, seed: 22)
        var previous = staticBar + Array(page[0..<280])
        var current = staticBar + Array(page[45..<325])
        previous[2] = 0x1111_2222
        current[2] = 0x3333_4444
        guard case .shifted(let estimate) = ScrollOffsetEstimator.estimate(previous: previous, current: current) else {
            return XCTFail("含动效的固定栏不应通过 offset=0 投票压制真实滚动")
        }
        XCTAssertEqual(estimate.offset, 45)
    }

    func testUniformExhaustiveSearchDoesNotFabricateShift() {
        // 移动区全部是相同的纯色行，只底边 1 行有微弱变化：全量搜索不应无中生有拼出 +1 假位移
        var previous = [UInt64](repeating: 0xAAAA_BBBB, count: 300)
        var current = previous
        previous[0] = 0x1
        current[0] = 0x2
        previous[299] = 0x3
        current[299] = 0x4
        XCTAssertEqual(ScrollOffsetEstimator.estimate(previous: previous, current: current), .noMatch)
    }
}

// MARK: - 拼接

final class ScrollStitcherTests: XCTestCase {

    private let width = 120

    private func makeStitcher(height: Int, maxOutputHeight: Int? = nil) -> ScrollStitcher {
        ScrollStitcher(
            pixelWidth: width,
            pixelHeight: height,
            backingScale: 2,
            colorSpace: sRGB,
            maxOutputHeight: maxOutputHeight
        )
    }

    /// 期望的长图：页面第 0 行到 lastScroll + 视口主体高度
    private func expectedBytes(page: SyntheticPage, viewport: SyntheticViewport, lastScroll: Int) -> [UInt8] {
        let bodyEnd = lastScroll + viewport.height - viewport.footer
        let headerRows = Array(viewport.frame(scroll: 0).prefix(viewport.header * width * 4))
        var result = headerRows
        for y in viewport.header..<bodyEnd {
            result.append(contentsOf: page.row(y))
        }
        let last = viewport.frame(scroll: lastScroll)
        result.append(contentsOf: last.suffix(viewport.footer * width * 4))
        return result
    }

    func testFirstFrameOnly() throws {
        let page = SyntheticPage(width: width, height: 1000)
        let viewport = SyntheticViewport(page: page, height: 300)
        let stitcher = makeStitcher(height: 300)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 0), width: width), .first)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 0), width: width), .unchanged)
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, 300)
        XCTAssertEqual(bytes(of: image), viewport.frame(scroll: 0))
    }

    func testStitchesDownwardScrollPixelExact() throws {
        let page = SyntheticPage(width: width, height: 2000)
        let viewport = SyntheticViewport(page: page, height: 300)
        let stitcher = makeStitcher(height: 300)
        // 不均匀的滚动步长：模拟触控板惯性滚动先快后慢
        var scroll = 0
        _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        for step in [3, 40, 120, 200, 150, 90, 31, 7, 1] {
            scroll += step
            let outcome = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
            XCTAssertEqual(outcome, .appended(rows: step), "步长 \(step)")
        }
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, scroll + 300)
        XCTAssertEqual(bytes(of: image), expectedBytes(page: page, viewport: viewport, lastScroll: scroll))
    }

    func testFixedHeaderAndFooterAppearOnce() throws {
        let page = SyntheticPage(width: width, height: 3000)
        var viewport = SyntheticViewport(page: page, height: 400)
        viewport.header = 48
        viewport.footer = 36
        let stitcher = makeStitcher(height: 400)
        var scroll = 0
        _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        for step in [60, 120, 200, 250, 10] {
            scroll += step
            _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        }
        let image = try XCTUnwrap(stitcher.makeImage())
        // 高度 = 顶栏 + 主体（0 ~ 最后位置的主体底部）+ 底栏，顶栏底栏各一份
        XCTAssertEqual(image.height, scroll + 400)
        XCTAssertEqual(bytes(of: image), expectedBytes(page: page, viewport: viewport, lastScroll: scroll))
    }

    func testScrollingBackDoesNotCorruptResult() throws {
        let page = SyntheticPage(width: width, height: 3000)
        let viewport = SyntheticViewport(page: page, height: 300)
        let stitcher = makeStitcher(height: 300)
        _ = ingest(stitcher, viewport.frame(scroll: 0), width: width)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 200), width: width), .appended(rows: 200))
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 120), width: width), .moved)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 40), width: width), .moved)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 230), width: width), .appended(rows: 30))
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 400), width: width), .appended(rows: 170))
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(bytes(of: image), expectedBytes(page: page, viewport: viewport, lastScroll: 400))
    }

    func testRecoversAfterScrollingTooFast() throws {
        let page = SyntheticPage(width: width, height: 3000)
        let viewport = SyntheticViewport(page: page, height: 300)
        let stitcher = makeStitcher(height: 300)
        _ = ingest(stitcher, viewport.frame(scroll: 0), width: width)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 100), width: width), .appended(rows: 100))
        // 一下滚了一屏多，和参考帧没有重叠
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 700), width: width), .lostTrack)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 900), width: width), .lostTrack)
        // 往回滚到与参考帧有重叠的位置，继续拼接
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 250), width: width), .appended(rows: 150))
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 450), width: width), .appended(rows: 200))
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(bytes(of: image), expectedBytes(page: page, viewport: viewport, lastScroll: 450))
    }

    func testStopsAtHeightLimit() throws {
        let page = SyntheticPage(width: width, height: 3000)
        let viewport = SyntheticViewport(page: page, height: 300)
        let stitcher = makeStitcher(height: 300, maxOutputHeight: 500)
        _ = ingest(stitcher, viewport.frame(scroll: 0), width: width)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 150), width: width), .appended(rows: 150))
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 300), width: width), .appended(rows: 50))
        XCTAssertTrue(stitcher.isLimitReached)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 450), width: width), .limitReached)
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, 500)
    }

    func testTilesAreContiguous() {
        let page = SyntheticPage(width: width, height: 3000)
        let viewport = SyntheticViewport(page: page, height: 300)
        let stitcher = makeStitcher(height: 300)
        var scroll = 0
        _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        for step in [80, 80, 80, 80] {
            scroll += step
            _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        }
        var expectedOrigin = 0
        for tile in stitcher.tiles {
            XCTAssertEqual(tile.originY, expectedOrigin)
            expectedOrigin += tile.height
        }
        XCTAssertEqual(expectedOrigin, stitcher.outputHeight)
    }

    func testSmallAppendsAreMergedIntoChunks() throws {
        // 每帧只滚几行（触控板慢速滚动）：图像条数量按 512 行一块增长，而不是每帧一块
        let page = SyntheticPage(width: width, height: 4000)
        let viewport = SyntheticViewport(page: page, height: 300)
        let stitcher = makeStitcher(height: 300)
        var scroll = 0
        _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        for _ in 0..<300 {
            scroll += 7
            XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: scroll), width: width), .appended(rows: 7))
        }
        let appendedRows = scroll
        let expectedChunks = 1 + Int((Double(appendedRows) / Double(ScrollStitcher.tileChunkRows)).rounded(.up))
        XCTAssertLessThanOrEqual(stitcher.tiles.count, expectedChunks)
        for tile in stitcher.tiles.dropFirst() {
            XCTAssertLessThanOrEqual(tile.height, ScrollStitcher.tileChunkRows)
        }
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(bytes(of: image), expectedBytes(page: page, viewport: viewport, lastScroll: scroll))
    }

    func testSampleBandSkipsEdgesAndScrollbar() {
        let band = RowSignature.sampleBand(pixelWidth: 1000, backingScale: 2)
        XCTAssertEqual(band.lowerBound, 60)
        XCTAssertEqual(band.upperBound, 940)
        // 极窄选区退回整行
        XCTAssertEqual(RowSignature.sampleBand(pixelWidth: 40, backingScale: 2), 0..<40)
    }
}

// MARK: - 滚动条残留

final class ScrollbarResidueTests: XCTestCase {

    private let width = 200
    private let height = 300

    /// 在帧的右边缘画出浮动滚动条的滑块：位置按滚动进度，长度 = 视口² / 页面高
    private func frameWithKnob(_ viewport: SyntheticViewport, scroll: Int, maxScroll: Int, visible: Bool) -> [UInt8] {
        var frame = viewport.frame(scroll: scroll)
        guard visible else { return frame }
        let knobLength = max(24, height * height / viewport.page.height)
        let top = Int(Double(height - knobLength) * Double(scroll) / Double(max(1, maxScroll)))
        for y in top..<min(height, top + knobLength) {
            for x in (width - 14)..<(width - 4) {
                let index = (y * width + x) * 4
                frame[index] = 110; frame[index + 1] = 110; frame[index + 2] = 110; frame[index + 3] = 255
            }
        }
        return frame
    }

    private func run(pageHeight: Int, step: Int, fadeOutAtEnd: Bool) throws -> (image: [UInt8], clean: [UInt8], lastScroll: Int) {
        let page = SyntheticPage(width: width, height: pageHeight, seed: 0xBA5E)
        let viewport = SyntheticViewport(page: page, height: height)
        let stitcher = ScrollStitcher(pixelWidth: width, pixelHeight: height, backingScale: 2, colorSpace: sRGB)
        let maxScroll = pageHeight - height
        // 首帧还没开始滚，滚动条不显示
        _ = ingest(stitcher, viewport.frame(scroll: 0), width: width)
        var scroll = 0
        while scroll < maxScroll {
            scroll = min(maxScroll, scroll + step)
            _ = ingest(stitcher, frameWithKnob(viewport, scroll: scroll, maxScroll: maxScroll, visible: true), width: width)
        }
        if fadeOutAtEnd {
            // 停下后滚动条淡出：先半透明，再完全消失（位移为 0 的静止帧）
            var half = frameWithKnob(viewport, scroll: scroll, maxScroll: maxScroll, visible: true)
            let clean = viewport.frame(scroll: scroll)
            for index in stride(from: 0, to: half.count, by: 4) where half[index] != clean[index] {
                half[index] = UInt8((Int(half[index]) + Int(clean[index])) / 2)
            }
            _ = ingest(stitcher, half, width: width)
            _ = ingest(stitcher, clean, width: width)
        }
        let image = try XCTUnwrap(stitcher.makeImage())
        var clean: [UInt8] = []
        for y in 0..<(scroll + height) { clean.append(contentsOf: page.row(y)) }
        return (bytes(of: image), clean, scroll)
    }

    private func dirtyRows(_ image: [UInt8], _ clean: [UInt8], rows: Range<Int>) -> Int {
        let rowBytes = width * 4
        let dirty = rows.filter { y in image[(y * rowBytes)..<((y + 1) * rowBytes)] != clean[(y * rowBytes)..<((y + 1) * rowBytes)] }
        if !dirty.isEmpty { print("残留行：", dirty.prefix(40).map(String.init).joined(separator: ",")) }
        return dirty.count
    }

    func testKnobResidueIsRemovedWhenScrollbarFadesOut() throws {
        let result = try run(pageHeight: 2400, step: 23, fadeOutAtEnd: true)
        XCTAssertEqual(result.image.count, result.clean.count)
        XCTAssertEqual(dirtyRows(result.image, result.clean, rows: 0..<(result.lastScroll + height)), 0, "滑块残留应全部修掉")
    }

    func testKnobResidueAboveLastScreenIsRemovedWithoutFade() throws {
        // 用户滚完立刻按回车：最后一屏来不及淡出，但之前的部分应当干净
        let result = try run(pageHeight: 2400, step: 17, fadeOutAtEnd: false)
        XCTAssertEqual(dirtyRows(result.image, result.clean, rows: 0..<result.lastScroll), 0)
    }

    func testShortPageStillCleansMostRows() throws {
        // 页面只有视口的 2.5 倍：滑块很长，投票余量小，也不应残留
        let result = try run(pageHeight: 750, step: 11, fadeOutAtEnd: true)
        XCTAssertEqual(dirtyRows(result.image, result.clean, rows: 0..<(result.lastScroll + height)), 0)
    }

    func testCleanPageIsNotModified() throws {
        // 没有滚动条时不应改动任何像素（已由其它拼接测试逐像素覆盖，这里再确认修补计数为 0）
        let page = SyntheticPage(width: width, height: 1500)
        let viewport = SyntheticViewport(page: page, height: height)
        let stitcher = ScrollStitcher(pixelWidth: width, pixelHeight: height, backingScale: 2, colorSpace: sRGB)
        for scroll in stride(from: 0, through: 1200, by: 40) {
            _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        }
        _ = stitcher.makeImage()
        XCTAssertEqual(stitcher.residuePatchCount, 0)
    }
}

// MARK: - 横向：转置

final class ScrollTransposeTests: XCTestCase {

    /// 每个像素编码自己的坐标：B = x，G = y，R = 0x5A
    private func coordinateImage(width: Int, height: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                bytes[i] = UInt8(x); bytes[i + 1] = UInt8(y); bytes[i + 2] = 0x5A
            }
        }
        return bytes
    }

    func testTransposeSwapsRowsAndColumns() {
        let width = 37, height = 23
        let source = coordinateImage(width: width, height: height)
        var destination = [UInt8](repeating: 0, count: width * height * 4)
        let ok = source.withUnsafeBytes { src in
            destination.withUnsafeMutableBytes { dst in
                ScrollFrameStream.transpose(
                    source: src.baseAddress!, width: width, height: height, sourceRowBytes: width * 4,
                    destination: dst.baseAddress!, destinationRowBytes: height * 4
                )
            }
        }
        XCTAssertTrue(ok)
        // 转置后宽 = 原高，高 = 原宽；(u, v) 处是原图 (v, u)
        for v in 0..<width {
            for u in 0..<height {
                let i = (v * height + u) * 4
                XCTAssertEqual(destination[i], UInt8(v), "x")
                XCTAssertEqual(destination[i + 1], UInt8(u), "y")
            }
        }
    }

    func testRightEdgeBecomesBottomAndBottomBecomesRight() {
        // 向右滚出现的新内容（原图右边缘）应落在转置后的底部；横向滚动条（原图底边）落在右边缘
        let width = 40, height = 20
        let source = coordinateImage(width: width, height: height)
        var destination = [UInt8](repeating: 0, count: width * height * 4)
        _ = source.withUnsafeBytes { src in
            destination.withUnsafeMutableBytes { dst in
                ScrollFrameStream.transpose(
                    source: src.baseAddress!, width: width, height: height, sourceRowBytes: width * 4,
                    destination: dst.baseAddress!, destinationRowBytes: height * 4
                )
            }
        }
        let bottomRowFirstPixel = ((width - 1) * height) * 4
        XCTAssertEqual(destination[bottomRowFirstPixel], UInt8(width - 1), "转置后最后一行来自原图最右一列")
        let rightColumnTopPixel = (height - 1) * 4
        XCTAssertEqual(destination[rightColumnTopPixel + 1], UInt8(height - 1), "转置后最右一列来自原图最底一行")
    }

    func testTransposedImageRoundTrips() throws {
        let width = 64, height = 30
        let bytes = coordinateImage(width: width, height: height)
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        let image = CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: sRGB, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        let once = try XCTUnwrap(ScrollFrameStream.transposed(image))
        XCTAssertEqual(once.width, height)
        XCTAssertEqual(once.height, width)
        let twice = try XCTUnwrap(ScrollFrameStream.transposed(once))
        let original = ScrollTransposeTests.rgb(of: image)
        XCTAssertEqual(ScrollTransposeTests.rgb(of: twice), original, "转置两次回到原图")
    }

    private static func rgb(of image: CGImage) -> [UInt8] {
        let all = bytes(of: image)
        var result: [UInt8] = []
        result.reserveCapacity(all.count / 4 * 3)
        var index = 0
        while index + 2 < all.count {
            result.append(all[index])
            result.append(all[index + 1])
            result.append(all[index + 2])
            index += 4
        }
        return result
    }
}

// MARK: - 残留修补：视口超出已拼接范围

final class ScrollbarResidueBoundsTests: XCTestCase {
    /// 回归：达到长度上限后视口整个落在已拼接范围之外，不能因为区间上界小于下界而崩溃
    func testViewportBeyondCoveredHeightDoesNotCrash() {
        let cleaner = ScrollbarResidueCleaner(columns: 8..<10)
        let width = 10, height = 20
        let bytes = [UInt8](repeating: 200, count: width * height * 4)
        bytes.withUnsafeBytes { buffer in
            cleaner.observe(
                base: buffer.baseAddress!, bytesPerRow: width * 4, frameRows: 0..<height,
                contentOrigin: 0, coveredHeight: 20, appended: 0..<20, isQuiet: false, isTrusted: true
            )
            cleaner.observe(
                base: buffer.baseAddress!, bytesPerRow: width * 4, frameRows: 0..<height,
                contentOrigin: 500, coveredHeight: 20, appended: nil, isQuiet: false
            )
        }
        XCTAssertTrue(cleaner.resolve().isEmpty)
    }
}

// MARK: - 往上补内容

final class ScrollStitcherUpwardTests: XCTestCase {

    private let width = 240

    private func makeStitcher(height: Int, maxOutputHeight: Int? = nil) -> ScrollStitcher {
        ScrollStitcher(pixelWidth: width, pixelHeight: height, backingScale: 2, colorSpace: sRGB, maxOutputHeight: maxOutputHeight)
    }

    /// 期望成品：首帧吸顶栏 + 页面主体 [最高位置, 最低位置] + 吸底栏
    private func expected(page: SyntheticPage, viewport: SyntheticViewport, minScroll: Int, maxScroll: Int) -> [UInt8] {
        let rowBytes = width * 4
        let frame = viewport.frame(scroll: maxScroll)
        var result = Array(frame.prefix(viewport.header * rowBytes))
        for y in (minScroll + viewport.header)..<(maxScroll + viewport.height - viewport.footer) {
            result.append(contentsOf: page.row(y))
        }
        result.append(contentsOf: frame.suffix(viewport.footer * rowBytes))
        return result
    }

    func testStartingMidPageAndScrollingUpGrowsAtTop() throws {
        let page = SyntheticPage(width: width, height: 4000)
        var viewport = SyntheticViewport(page: page, height: 400)
        viewport.header = 48
        viewport.footer = 36
        let stitcher = makeStitcher(height: 400)
        _ = ingest(stitcher, viewport.frame(scroll: 1500), width: width)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 1700), width: width), .appended(rows: 200))
        // 回到起点：在已拼接范围内，只移动
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 1500), width: width), .moved)
        // 越过起点往上：补到顶部
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 1380), width: width), .appended(rows: 120))
        var scroll = 1380
        for step in [7, 40, 200, 3, 150] {
            scroll -= step
            XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: scroll), width: width), .appended(rows: step), "上滚 \(step)")
        }
        // 一下跳到更远处：与参考帧没有重叠，但与已拼内容重叠，全局重新对齐后直接接上，底部继续生长
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 1800), width: width), .appended(rows: 100))
        XCTAssertEqual(stitcher.relockCount, 1)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: scroll + 150), width: width), .moved, "再跳回上面也能接上")
        var down = scroll + 150
        while down < 1900 {
            down = min(1900, down + 150)
            _ = ingest(stitcher, viewport.frame(scroll: down), width: width)
        }
        XCTAssertEqual(stitcher.prependedRows, 1500 - scroll)
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, 48 + (1900 + 400 - 36) - (scroll + 48) + 36)
        XCTAssertEqual(bytes(of: image), expected(page: page, viewport: viewport, minScroll: scroll, maxScroll: 1900))

        // 图像条自上而下连续
        var origin = 0
        for tile in stitcher.tiles {
            XCTAssertEqual(tile.originY, origin)
            origin += tile.height
        }
        XCTAssertEqual(origin + 36, stitcher.outputHeight)
    }

    func testSmallUpwardStepsAreMergedIntoChunks() throws {
        let page = SyntheticPage(width: width, height: 5000)
        let viewport = SyntheticViewport(page: page, height: 300)
        let stitcher = makeStitcher(height: 300)
        var scroll = 3000
        _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        for _ in 0..<300 {
            scroll -= 7
            XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: scroll), width: width), .appended(rows: 7))
        }
        let expectedChunks = 1 + Int((Double(2100) / Double(ScrollStitcher.tileChunkRows)).rounded(.up))
        XCTAssertLessThanOrEqual(stitcher.tiles.count, expectedChunks)
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(bytes(of: image), expected(page: page, viewport: viewport, minScroll: scroll, maxScroll: 3000))
    }

    func testUpwardGrowthRespectsHeightLimit() throws {
        let page = SyntheticPage(width: width, height: 3000)
        let viewport = SyntheticViewport(page: page, height: 300)
        let stitcher = makeStitcher(height: 300, maxOutputHeight: 500)
        _ = ingest(stitcher, viewport.frame(scroll: 1000), width: width)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 850), width: width), .appended(rows: 150))
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 700), width: width), .appended(rows: 50))
        XCTAssertTrue(stitcher.isLimitReached)
        // 已达上限后继续往上滚，必须明确回报 limitReached（供提示条展示上限状态）
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 550), width: width), .limitReached)
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, 500)
        XCTAssertEqual(bytes(of: image), expected(page: page, viewport: viewport, minScroll: 800, maxScroll: 1000))
    }

    func testFirstScrollUpwardPreservesFixedFooter() throws {
        // 回归：带吸底栏的页面（如聊天窗口输入框），首次直接往上滚并完成，成品底部必须保留吸底栏，不能出现透明空洞
        let page = SyntheticPage(width: width, height: 3000)
        var viewport = SyntheticViewport(page: page, height: 400)
        viewport.header = 44
        viewport.footer = 48
        let stitcher = makeStitcher(height: 400)
        _ = ingest(stitcher, viewport.frame(scroll: 1200), width: width)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 1080), width: width), .appended(rows: 120))
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 950), width: width), .appended(rows: 130))
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, 400 + 250)
        XCTAssertEqual(bytes(of: image), expected(page: page, viewport: viewport, minScroll: 950, maxScroll: 1200))
    }
}

// MARK: - 小滚动区域滚丢

final class ScrollSmallScrollAreaTests: XCTestCase {

    private func randomRows(_ count: Int, seed: UInt64) -> [UInt64] {
        var state = seed
        return (0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return state
        }
    }

    /// 选区 400 行，只有中间 120 行在滚（上下是大块固定界面）：整段换掉不到半帧
    private func frames() -> (previous: [UInt64], current: [UInt64]) {
        let fixed = randomRows(400, seed: 3)
        var previous = fixed, current = fixed
        let before = randomRows(120, seed: 7), after = randomRows(120, seed: 11)
        previous.replaceSubrange(200..<320, with: before)
        current.replaceSubrange(200..<320, with: after)
        return (previous, current)
    }

    func testWithoutKnownScrollAreaLooksLikeInPlaceChange() {
        let (previous, current) = frames()
        XCTAssertEqual(ScrollOffsetEstimator.estimate(previous: previous, current: current), .unchanged)
    }

    func testFastScrollInSmallKnownAreaIsNoMatch() {
        let (previous, current) = frames()
        XCTAssertEqual(
            ScrollOffsetEstimator.estimate(previous: previous, current: current, knownScrollArea: 200..<320),
            .noMatch,
            "变化区域占满已知滚动区域：是滚丢了，不能当作原地变化"
        )
    }

    func testVideoInsideKnownAreaIsStillInPlaceChange() {
        let fixed = randomRows(400, seed: 3)
        var current = fixed
        current.replaceSubrange(220..<260, with: randomRows(40, seed: 13))
        XCTAssertEqual(
            ScrollOffsetEstimator.estimate(previous: fixed, current: current, knownScrollArea: 100..<380),
            .unchanged
        )
    }
}

// MARK: - 橡皮筋回弹

final class ScrollRubberBandTests: XCTestCase {

    let width = 96
    let height = 200
    /// 回弹露出的背景色（BGRA）
    private let gutter: [UInt8] = [236, 236, 236, 255]

    func makeStitcher() -> ScrollStitcher {
        ScrollStitcher(pixelWidth: width, pixelHeight: height, backingScale: 2, colorSpace: sRGB)
    }

    /// 页面第 scroll 行起的一屏；超出页面两端的行是纯色背景（拉过头露出来的部分）
    fileprivate func frame(_ page: SyntheticPage, scroll: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let source = scroll + y
            let destination = y * width * 4
            if source >= 0, source < page.height {
                bytes.replaceSubrange(destination..<(destination + width * 4), with: page.row(source))
            } else {
                for x in 0..<width {
                    bytes.replaceSubrange((destination + x * 4)..<(destination + x * 4 + 4), with: gutter)
                }
            }
        }
        return bytes
    }

    fileprivate func pageRows(_ page: SyntheticPage, _ rows: Range<Int>) -> [UInt8] {
        rows.flatMap { page.row($0) }
    }

    func testOverscrollAtBottomIsTrimmed() throws {
        let page = SyntheticPage(width: width, height: 700, seed: 0xB0B)
        let stitcher = makeStitcher()
        let bottom = page.height - height
        var outcomes: [StitchIngestOutcome] = []
        for scroll in [0, 120, 260, 400, bottom, bottom + 40, bottom + 70, bottom + 30, bottom] {
            outcomes.append(ingest(stitcher, frame(page, scroll: scroll), width: width))
        }
        XCTAssertEqual(outcomes[6], .appended(rows: 30), "拉过头时背景确实被追加进来")
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, page.height, "回弹露出的背景被裁掉，长图到页面末尾为止")
        XCTAssertEqual(bytes(of: image), pageRows(page, 0..<page.height))
    }

    func testOverscrollAtTopIsTrimmedWhenGrowingUpward() throws {
        let page = SyntheticPage(width: width, height: 900, seed: 0xACE)
        let stitcher = makeStitcher()
        for scroll in [500, 380, 240, 100, 0, -50, -80, -20, 0] {
            _ = ingest(stitcher, frame(page, scroll: scroll), width: width)
        }
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, 500 + height)
        XCTAssertEqual(bytes(of: image), pageRows(page, 0..<(500 + height)))
    }

    func testScrollingBackUpBeforeFinishingKeepsRealContent() throws {
        let page = SyntheticPage(width: width, height: 900, seed: 0xD06)
        let stitcher = makeStitcher()
        // 滚到 600 后往回滚到 300 再完成：600 之下的内容不是空白，必须保留
        for scroll in [0, 150, 300, 450, 600, 450, 300] {
            _ = ingest(stitcher, frame(page, scroll: scroll), width: width)
        }
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, 600 + height)
        XCTAssertEqual(bytes(of: image), pageRows(page, 0..<(600 + height)))
    }

    func testRealContentEndingInWhitespaceStillVisibleIsKept() throws {
        // 页面最后一屏本身有大段留白、且最后一帧仍显示着它：不能裁
        let page = SyntheticPage(width: width, height: 600, seed: 0xFEE)
        let stitcher = makeStitcher()
        let bottom = page.height - height
        for scroll in [0, 150, 300, bottom] {
            _ = ingest(stitcher, frame(page, scroll: scroll), width: width)
        }
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, page.height)
    }
}

extension ScrollRubberBandTests {

    /// 页面开头是纯色行、最后一步只滚了几行：两帧顶部碰巧相同的纯色行不能当作视口之外裁掉
    func testUniformFirstRowsAtTopAreKeptAfterSmallFinalStep() throws {
        let page = SyntheticPage(width: width, height: 900, seed: 0xACE)
        let stitcher = makeStitcher()
        // SyntheticPage 每 97 行开头有 6 行纯白：从 300 往上滚到 0，最后一步只滚 2 行
        for scroll in [300, 180, 60, 2, 0] {
            _ = ingest(stitcher, frame(page, scroll: scroll), width: width)
        }
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, 300 + height)
        XCTAssertEqual(bytes(of: image), pageRows(page, 0..<(300 + height)))
    }
}

extension ScrollRubberBandTests {

    /// 从中间开始、往上截到页面顶部（开头是纯色行），再一路滚到底：顶部的纯色行是页面内容，不能裁
    func testUniformPageTopIsKeptAfterScrollingBackDown() throws {
        let page = SyntheticPage(width: width, height: 900, seed: 0xC0DE)
        let stitcher = makeStitcher()
        for scroll in [300, 150, 0, 150, 300, 450, 600, 700] {
            _ = ingest(stitcher, frame(page, scroll: scroll), width: width)
        }
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, page.height)
        XCTAssertEqual(bytes(of: image), pageRows(page, 0..<page.height))
    }
}

// MARK: - 全局重新对齐与预览缩略图

final class ScrollRelockTests: XCTestCase {

    private let width = 120

    private func makeStitcher(height: Int) -> ScrollStitcher {
        ScrollStitcher(pixelWidth: width, pixelHeight: height, backingScale: 2, colorSpace: sRGB)
    }

    func testJumpBackAnywhereInsideStitchedRangeRelocksImmediately() throws {
        let page = SyntheticPage(width: width, height: 3000)
        let viewport = SyntheticViewport(page: page, height: 300)
        let stitcher = makeStitcher(height: 300)
        var scroll = 0
        _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        while scroll < 1200 {
            scroll += 100
            XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: scroll), width: width), .appended(rows: 100))
        }
        // 一下甩回中段：与参考帧（1200）毫无重叠，但在已拼范围内，直接接上
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 300), width: width), .moved)
        XCTAssertEqual(stitcher.relockCount, 1)
        // 从那里继续往下滚：按普通相邻帧对齐，不会重复追加
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 450), width: width), .moved)
        // 一下甩到已拼范围之外很远：确实对不上
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 2200), width: width), .lostTrack)
        // 滚回与已拼末尾重叠的位置：接上并追加
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 1350), width: width), .appended(rows: 150))
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, 1350 + 300)
        var expected: [UInt8] = []
        for y in 0..<(1350 + 300) { expected.append(contentsOf: page.row(y)) }
        XCTAssertEqual(bytes(of: image), expected)
    }

    func testRelockKeepsFixedBarsOnce() throws {
        let page = SyntheticPage(width: width, height: 3000)
        var viewport = SyntheticViewport(page: page, height: 400)
        viewport.header = 40
        viewport.footer = 30
        let stitcher = makeStitcher(height: 400)
        _ = ingest(stitcher, viewport.frame(scroll: 0), width: width)
        for scroll in stride(from: 150, through: 900, by: 150) {
            _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        }
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 100), width: width), .moved)
        XCTAssertEqual(stitcher.relockCount, 1)
        XCTAssertEqual(ingest(stitcher, viewport.frame(scroll: 1000), width: width), .appended(rows: 100))
        XCTAssertEqual(stitcher.relockCount, 2)
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, 40 + (1000 + 400 - 30 - 40) + 30)
    }
}

final class ScrollPreviewThumbnailTests: XCTestCase {

    func testThumbnailsAreDownsampledAndCoverTheBody() throws {
        let width = 480
        let page = SyntheticPage(width: width, height: 3000)
        let viewport = SyntheticViewport(page: page, height: 300)
        // 目标 60 px 宽 → 每 8 × 8 像素平均成一个
        let stitcher = ScrollStitcher(
            pixelWidth: width, pixelHeight: 300, backingScale: 2, colorSpace: sRGB, previewPixelWidth: 60
        )
        XCTAssertEqual(stitcher.thumbnailFactor, 8)
        XCTAssertEqual(stitcher.thumbnailWidth, 60)
        var scroll = 0
        _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        for _ in 0..<150 {
            scroll += 7
            _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        }
        let tiles = stitcher.tiles
        var origin = 0
        for tile in tiles {
            XCTAssertEqual(tile.originY, origin)
            XCTAssertEqual(tile.image.width, 60)
            XCTAssertEqual(tile.image.height, (tile.height + 7) / 8, "缩略图行数 = 原行数 / 8 向上取整")
            origin += tile.height
        }
        XCTAssertEqual(origin, stitcher.outputHeight)

        // 第二块（往下追加、逐帧增量算出来的）第一个缩略像素 = 原图对应 8×8 块的平均
        let tile = tiles[1]
        let thumb = bytes(of: tile.image)
        var sums = [Int](repeating: 0, count: 4)
        for y in tile.originY..<(tile.originY + 8) {
            let row = Array(page.row(y))
            for x in 0..<8 {
                for channel in 0..<4 { sums[channel] += Int(row[x * 4 + channel]) }
            }
        }
        for channel in 0..<4 {
            XCTAssertEqual(Int(thumb[channel]), (sums[channel] + 32) / 64, "通道 \(channel)")
        }
    }

    func testThumbnailsGrowWhenScrollingUpward() {
        let width = 480
        let page = SyntheticPage(width: width, height: 4000)
        let viewport = SyntheticViewport(page: page, height: 300)
        let stitcher = ScrollStitcher(
            pixelWidth: width, pixelHeight: 300, backingScale: 2, colorSpace: sRGB, previewPixelWidth: 60
        )
        var scroll = 2500
        _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        for _ in 0..<200 {
            scroll -= 5
            _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        }
        var origin = 0
        for tile in stitcher.tiles {
            XCTAssertEqual(tile.originY, origin)
            XCTAssertEqual(tile.image.height, (tile.height + 7) / 8)
            origin += tile.height
        }
        XCTAssertEqual(origin, stitcher.outputHeight)
    }
}

// MARK: - 固定侧边栏与窄滚动条修补回归

final class ScrollEnhancementRegressionTests: XCTestCase {

    func testFixedSidebarPageStitchesCleanly() throws {
        // 模拟 Notion / 飞书 / 微信 / IDE：左侧 30% 为固定侧边栏，右侧 70% 为滚动正文
        let width = 360
        let height = 300
        let sidebarWidth = 108
        let page = SyntheticPage(width: width, height: 2000, seed: 0x51DE)
        // 固定侧边栏像素（每一屏左侧都完全相同）
        let sidebarPage = SyntheticPage(width: sidebarWidth, height: height, seed: 0xBA4)

        func compositeFrame(scroll: Int) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            for y in 0..<height {
                let dst = y * width * 4
                bytes.replaceSubrange(dst..<(dst + width * 4), with: page.row(scroll + y))
                bytes.replaceSubrange(dst..<(dst + sidebarWidth * 4), with: sidebarPage.row(y))
            }
            return bytes
        }

        let stitcher = ScrollStitcher(pixelWidth: width, pixelHeight: height, backingScale: 2, colorSpace: sRGB)
        var scroll = 0
        XCTAssertEqual(ingest(stitcher, compositeFrame(scroll: scroll), width: width), .first)
        for step in [60, 85, 110, 95, 70] {
            scroll += step
            XCTAssertEqual(
                ingest(stitcher, compositeFrame(scroll: scroll), width: width),
                .appended(rows: step),
                "含固定侧边栏时也应准确识别位移 \(step)"
            )
        }
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, scroll + height)
    }

    func testWideScreenScrollbarCleanerDoesNotModifyInnerContent() throws {
        // 1600px 宽选区（2x 下 800pt）：6% 是 96px，但滚动条修补列应严格限定在右边缘 18pt（36px）内，
        // 绝不误改距右边缘 60px 处的正常内容（例如右侧浮动按钮或表格末列）
        let width = 1600
        let height = 240
        let page = SyntheticPage(width: width, height: 1000, seed: 0x4C00)
        let stitcher = ScrollStitcher(pixelWidth: width, pixelHeight: height, backingScale: 2, colorSpace: sRGB)
        var scroll = 0
        var first = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            first.replaceSubrange((y * width * 4)..<((y + 1) * width * 4), with: page.row(y))
        }
        _ = ingest(stitcher, first, width: width)

        // 后续帧在距右边缘 60px 处（1540）正常绘制新内容，不应被投票改写
        for step in [60, 60, 60, 60] {
            scroll += step
            var frame = [UInt8](repeating: 0, count: width * height * 4)
            for y in 0..<height {
                frame.replaceSubrange((y * width * 4)..<((y + 1) * width * 4), with: page.row(scroll + y))
            }
            _ = ingest(stitcher, frame, width: width)
        }
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, scroll + height)
        XCTAssertEqual(stitcher.residuePatchCount, 0)
    }

    func testUpwardPrependWithScrollbarResidueIsCleaned() throws {
        // 向上补内容（负坐标）也应支持滚动条残留投票修补
        let width = 200
        let height = 240
        let page = SyntheticPage(width: width, height: 1400, seed: 0x9988)
        let viewport = SyntheticViewport(page: page, height: height)
        let stitcher = ScrollStitcher(pixelWidth: width, pixelHeight: height, backingScale: 2, colorSpace: sRGB)

        func frameWithKnob(scroll: Int) -> [UInt8] {
            var f = viewport.frame(scroll: scroll)
            let knobLen = 36
            let top = max(0, min(height - knobLen, Int(Double(height - knobLen) * Double(scroll) / 1000.0)))
            for y in top..<(top + knobLen) {
                for x in (width - 14)..<(width - 4) {
                    let i = (y * width + x) * 4
                    f[i] = 100; f[i + 1] = 100; f[i + 2] = 100; f[i + 3] = 255
                }
            }
            return f
        }

        // 从页面中段（800）开始，一路往上滚到 0（靠近顶部时滑块正好压住顶部新补进来的行），停下后淡出
        _ = ingest(stitcher, viewport.frame(scroll: 800), width: width)
        var scroll = 800
        while scroll > 0 {
            scroll = max(0, scroll - 20)
            _ = ingest(stitcher, frameWithKnob(scroll: scroll), width: width)
        }
        // 最后一帧静止淡出
        _ = ingest(stitcher, viewport.frame(scroll: scroll), width: width)
        let image = try XCTUnwrap(stitcher.makeImage())
        XCTAssertEqual(image.height, 800 + height)
        XCTAssertGreaterThan(stitcher.residuePatchCount, 0, "向上补内容阶段的滑块残留也应得到修补")
    }
}
