import AppKit
import XCTest
@testable import Jiemo

/// 校验菜单栏图标：模板图标 + 取景框角、框内浓墨、框外淡墨三处像素都存在
final class AppIconFactoryTests: XCTestCase {

    @MainActor
    func testMenuBarIconIsTemplate() {
        let icon = AppIconFactory.makeMenuBarIcon()
        XCTAssertTrue(icon.isTemplate, "菜单栏图标必须是模板图标，才能自动适配深浅色菜单栏")
        XCTAssertEqual(icon.size, AppIconFactory.menuBarIconSize)
    }

    func testMenuBarGlyphHasFrameCornersAndInkStroke() {
        let px = 72 // 18pt × 4，便于精确取样
        let ctx = CGContext(
            data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: px * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        AppIconFactory.drawMenuBarGlyph(in: ctx, rect: CGRect(x: 0, y: 0, width: px, height: px))
        let data = ctx.data!.assumingMemoryBound(to: UInt8.self)
        // 以 pt（左下原点）取样 alpha
        func alpha(_ x: CGFloat, _ y: CGFloat) -> Int {
            let col = Int(x * 4), row = px - 1 - Int(y * 4)
            return Int(data[(row * px + col) * 4 + 3])
        }
        XCTAssertGreaterThan(alpha(5.1, 14.9), 200, "左上取景框角应可见")
        XCTAssertGreaterThan(alpha(8.0, 9.0), 200, "框内笔画应为浓墨")
        let faded = alpha(2.6, 9.0)
        XCTAssertGreaterThan(faded, 40, "框外起笔应可见")
        XCTAssertLessThan(faded, 160, "框外起笔应为半透明淡墨（对应选区外压暗）")
        XCTAssertEqual(alpha(10.5, 1.0), 0, "图标下方应为透明")
    }
}
