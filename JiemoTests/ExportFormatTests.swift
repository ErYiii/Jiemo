import XCTest
@testable import Jiemo

/// 导出格式映射与质量边界（spec 001 US3）
final class ExportFormatTests: XCTestCase {

    func testAllFormatsHaveDistinctExtensions() {
        let extensions = ExportFormat.allCases.map(\.fileExtension)
        XCTAssertEqual(Set(extensions).count, ExportFormat.allCases.count)
        XCTAssertEqual(ExportFormat.png.fileExtension, "png")
        XCTAssertEqual(ExportFormat.jpeg.fileExtension, "jpg")
        XCTAssertEqual(ExportFormat.webp.fileExtension, "webp")
        XCTAssertEqual(ExportFormat.tiff.fileExtension, "tiff")
    }

    func testQualityClamp() {
        XCTAssertEqual(ExportFormat.clampQuality(0.1), 0.5)
        XCTAssertEqual(ExportFormat.clampQuality(1.8), 1.0)
        XCTAssertEqual(ExportFormat.clampQuality(0.75), 0.75)
    }

    func testSupportsQualityAndAlpha() {
        XCTAssertTrue(ExportFormat.jpeg.supportsQuality)
        XCTAssertTrue(ExportFormat.webp.supportsQuality)
        XCTAssertFalse(ExportFormat.png.supportsQuality)
        XCTAssertFalse(ExportFormat.tiff.supportsQuality)
        XCTAssertTrue(ExportFormat.png.supportsAlpha)
        XCTAssertFalse(ExportFormat.jpeg.supportsAlpha)
        XCTAssertNotNil(ExportFormat.jpeg.transparencyNote)
        XCTAssertNil(ExportFormat.png.transparencyNote)
    }

    func testFormatFromExtension() {
        XCTAssertEqual(ExportFormat.fromFileExtension("PNG"), .png)
        XCTAssertEqual(ExportFormat.fromFileExtension("jpeg"), .jpeg)
        XCTAssertEqual(ExportFormat.fromFileExtension("JPG"), .jpeg)
        XCTAssertEqual(ExportFormat.fromFileExtension("webp"), .webp)
        XCTAssertEqual(ExportFormat.fromFileExtension("tif"), .tiff)
        XCTAssertNil(ExportFormat.fromFileExtension("bmp"))
    }
}
