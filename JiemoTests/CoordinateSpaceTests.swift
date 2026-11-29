import CoreGraphics
import XCTest
@testable import Jiemo

final class CoordinateSpaceTests: XCTestCase {

    func testAppKitAndTopLeftRoundTrip() {
        let containerHeight: CGFloat = 900
        let rectTopLeft = CGRect(x: 120, y: 180, width: 320, height: 240)

        let appKitRect = CoordinateSpace.topLeftRectToAppKit(rectTopLeft, containerHeight: containerHeight)
        XCTAssertEqual(appKitRect.minX, 120, accuracy: 0.001)
        XCTAssertEqual(appKitRect.minY, 480, accuracy: 0.001)
        XCTAssertEqual(appKitRect.width, 320, accuracy: 0.001)
        XCTAssertEqual(appKitRect.height, 240, accuracy: 0.001)

        let restored = CoordinateSpace.appKitRectToTopLeft(appKitRect, containerHeight: containerHeight)
        XCTAssertEqual(restored, rectTopLeft)
    }

    func testMultiDisplayGlobalToLocalOffset() {
        // 副屏位于主屏右侧（x = 1440, y = -200，宽高 2560×1440）
        let secondaryBounds = CGRect(x: 1440, y: -200, width: 2560, height: 1440)
        let windowGlobal = CGRect(x: 1640, y: 100, width: 800, height: 600)

        let local = CoordinateSpace.globalTopLeftToDisplayLocal(
            windowGlobal,
            displayBoundsTopLeft: secondaryBounds
        )
        XCTAssertEqual(local, CGRect(x: 200, y: 300, width: 800, height: 600))
    }

    func testMixedDPIRetinaPixelConversion() {
        // 2x Retina 显示器：逻辑 1512×982，物理像素 3024×1964
        let screenPt = CGSize(width: 1512, height: 982)
        let imagePx = CGSize(width: 3024, height: 1964)
        let selection = CGRect(x: 100, y: 50, width: 400, height: 300)

        let pxRect = CoordinateSpace.localTopLeftRectToImagePixels(
            selection,
            screenSizePt: screenPt,
            imagePixelSize: imagePx
        )
        XCTAssertEqual(pxRect, CGRect(x: 200, y: 100, width: 800, height: 600))

        // 1x 外接显示器
        let externalPx = CoordinateSpace.localTopLeftRectToImagePixels(
            selection,
            screenSizePt: CGSize(width: 1920, height: 1080),
            imagePixelSize: CGSize(width: 1920, height: 1080)
        )
        XCTAssertEqual(externalPx, selection)
    }

    func testSelectionCoordinateConversion() {
        let selection = CGRect(x: 200, y: 150, width: 500, height: 400)
        let displayPoint = CGPoint(x: 260, y: 210)
        let inSelection = CoordinateSpace.displayTopLeftToSelection(displayPoint, selectionTopLeft: selection)
        XCTAssertEqual(inSelection, CGPoint(x: 60, y: 60))

        let backToDisplay = CoordinateSpace.selectionToDisplayTopLeft(inSelection, selectionTopLeft: selection)
        XCTAssertEqual(backToDisplay, displayPoint)
    }
}
