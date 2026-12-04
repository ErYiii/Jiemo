import AppKit
import CoreGraphics

/// 专业像素放大镜视图（从冻结图精确采样 11×11 最近邻像素，显示坐标、取色圆点与 HEX 色值）
///
/// 性能优化：持久化复用 1×1 像素采样缓冲区与 `CGContext`，120Hz 指针移动下零堆分配、零帧抖动。
@MainActor
final class MagnifierView: NSView {

    /// 放大镜网格尺寸（奇数，保证正中心存在单个高亮像素）
    private let gridCells = 11
    private let cellSize: CGFloat = 12
    private var previewSize: CGFloat { CGFloat(gridCells) * cellSize } // 132pt
    private let infoBarHeight: CGFloat = 46

    private var frozenImage: CGImage?
    private var screenSizePt: CGSize = .zero
    private var backingScale: CGFloat = 2.0

    /// 持久化 1×1 RGBA 像素读取上下文，彻底避免每帧创建 CGContext
    ///
    /// 由 CGContext 自己持有像素内存（data: nil），以前把 Swift 数组的临时指针交给
    /// CGContext 长期使用，属于悬空指针，数组一旦搬迁内存就会读到垃圾值。
    /// 采样到 sRGB：取色 HEX 与网页 / 设计稿的 sRGB 色值一致（P3 屏也不偏色）。
    private lazy var sampleContext: CGContext? = {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        return CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )
    }()

    private var cursorTopLeft: CGPoint = .zero
    private(set) var currentHexColor: String = "#000000"

    /// 缓存的字体（nil 表示系统取不到该字体，此时跳过文字绘制）
    ///
    /// 三处文字以前在 draw 里每帧新建 NSFont，macOS 偶发在 CoreText 的
    /// `TAttributes::ApplyFont` 里对字体属性字典插入 nil 而崩溃（EXC_CRASH / SIGABRT）。
    /// 改为创建一次并校验可用性，取不到就不画文字，绝不让绘制路径抛异常。
    private static let coordinateFont = makeFont(
        monospaced: true, size: 10.5, weight: .medium
    )
    private static let hintFont = makeFont(
        monospaced: false, size: 9.5, weight: .medium
    )
    private static let hexFont = makeFont(
        monospaced: true, size: 11.5, weight: .semibold
    )

    private static func makeFont(
        monospaced: Bool,
        size: CGFloat,
        weight: NSFont.Weight
    ) -> NSFont? {
        let font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        // 校验：字体必须能解析出有效 PostScript 名，否则绘制时 CoreText 会拿到 nil 属性
        guard let name = font.fontDescriptor.postscriptName, !name.isEmpty else { return nil }
        return font
    }
    private(set) var currentRGBColor: String = "rgb(0, 0, 0)"
    private var currentSampledColor: NSColor = .black
    private var copiedHintLabel: String?
    private var copiedResetWorkItem: DispatchWorkItem?
    private var lastSampledPixelX: Int = -1
    private var lastSampledPixelY: Int = -1

    override var isFlipped: Bool { true }

    var intrinsicPanelSize: CGSize {
        CGSize(width: previewSize, height: previewSize + infoBarHeight)
    }

    init() {
        let initialSize = CGSize(width: 132, height: 178)
        super.init(frame: CGRect(origin: .zero, size: initialSize))
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.42
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -4)
        // 预设静态 shadowPath：120Hz 移动时避免 Core Animation 逐帧离屏扫描 Alpha 通道
        layer?.shadowPath = CGPath(
            roundedRect: CGRect(origin: .zero, size: initialSize),
            cornerWidth: 12,
            cornerHeight: 12,
            transform: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 Storyboard 初始化 MagnifierView")
    }

    func configure(image: CGImage, screenSizePt: CGSize, scale: CGFloat) {
        self.frozenImage = image
        self.screenSizePt = screenSizePt
        self.backingScale = max(scale, 1.0)
        setFrameSize(intrinsicPanelSize)
    }

    /// 更新光标位置与采样色值，并自动防越界定位到光标旁
    func update(cursorTopLeft: CGPoint, in containerBounds: CGRect) {
        self.cursorTopLeft = cursorTopLeft
        let pixelChanged = sampleCenterPixelIfNeeded()

        let size = intrinsicPanelSize
        let offset: CGFloat = 22
        let margin: CGFloat = 12

        var x = cursorTopLeft.x + offset
        var y = cursorTopLeft.y + offset

        if x + size.width + margin > containerBounds.maxX {
            x = cursorTopLeft.x - offset - size.width
        }
        if y + size.height + margin > containerBounds.maxY {
            y = cursorTopLeft.y - offset - size.height
        }

        x = max(margin, min(x, containerBounds.maxX - size.width - margin))
        y = max(margin, min(y, containerBounds.maxY - size.height - margin))

        let newOrigin = CGPoint(x: x.rounded(), y: y.rounded())
        if frame.origin != newOrigin || frame.size != size {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            frame = CGRect(origin: newOrigin, size: size)
            CATransaction.commit()
        }
        if pixelChanged {
            needsDisplay = true
        }
    }

    /// 展示短暂的“已复制 HEX / RGB”反馈提示
    func flashCopiedHint(label: String = "已复制") {
        copiedHintLabel = label
        needsDisplay = true
        copiedResetWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.copiedHintLabel = nil
            self?.needsDisplay = true
        }
        copiedResetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    func clearResources() {
        copiedResetWorkItem?.cancel()
        copiedResetWorkItem = nil
        frozenImage = nil
        lastSampledPixelX = -1
        lastSampledPixelY = -1
    }

    // MARK: - 采样与绘制

    private func sampleCenterPixelIfNeeded() -> Bool {
        guard let image = frozenImage,
              let ctx = sampleContext,
              screenSizePt.width > 0,
              screenSizePt.height > 0 else {
            return false
        }

        let scaleX = CGFloat(image.width) / screenSizePt.width
        let scaleY = CGFloat(image.height) / screenSizePt.height
        let px = max(0, min(image.width - 1, Int((cursorTopLeft.x * scaleX).rounded(.down))))
        let py = max(0, min(image.height - 1, Int((cursorTopLeft.y * scaleY).rounded(.down))))

        if px == lastSampledPixelX && py == lastSampledPixelY {
            return false
        }
        lastSampledPixelX = px
        lastSampledPixelY = py

        guard let singlePixel = image.cropping(to: CGRect(x: px, y: py, width: 1, height: 1)) else { return true }

        ctx.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
        ctx.draw(singlePixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))

        guard let raw = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return true }
        let r = raw[0]
        let g = raw[1]
        let b = raw[2]
        currentHexColor = String(format: "#%02X%02X%02X", r, g, b)
        currentRGBColor = "rgb(\(r), \(g), \(b))"
        currentSampledColor = NSColor(
            srgbRed: CGFloat(r) / 255.0,
            green: CGFloat(g) / 255.0,
            blue: CGFloat(b) / 255.0,
            alpha: 1.0
        )
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let fullBounds = bounds

        ctx.saveGState()
        let clipPath = CGPath(
            roundedRect: fullBounds,
            cornerWidth: 12,
            cornerHeight: 12,
            transform: nil
        )
        ctx.addPath(clipPath)
        ctx.clip()

        // 1. 放大像素区域
        let previewRect = CGRect(x: 0, y: 0, width: previewSize, height: previewSize)
        ctx.setFillColor(NSColor(white: 0.08, alpha: 1).cgColor)
        ctx.fill(previewRect)

        if let image = frozenImage, screenSizePt.width > 0, screenSizePt.height > 0 {
            let scaleX = CGFloat(image.width) / screenSizePt.width
            let scaleY = CGFloat(image.height) / screenSizePt.height
            let centerPx = lastSampledPixelX >= 0
                ? lastSampledPixelX
                : max(0, min(image.width - 1, Int((cursorTopLeft.x * scaleX).rounded(.down))))
            let centerPy = lastSampledPixelY >= 0
                ? lastSampledPixelY
                : max(0, min(image.height - 1, Int((cursorTopLeft.y * scaleY).rounded(.down))))
            let half = gridCells / 2

            let startPx = centerPx - half
            let startPy = centerPy - half
            let validRect = CGRect(x: startPx, y: startPy, width: gridCells, height: gridCells)
                .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))

            if !validRect.isNull, !validRect.isEmpty, let cropped = image.cropping(to: validRect) {
                let offsetX = (validRect.minX - CGFloat(startPx)) * cellSize
                let offsetY = (validRect.minY - CGFloat(startPy)) * cellSize
                let drawRect = CGRect(
                    x: offsetX,
                    y: offsetY,
                    width: validRect.width * cellSize,
                    height: validRect.height * cellSize
                )

                ctx.saveGState()
                ctx.interpolationQuality = .none
                ctx.translateBy(x: 0, y: drawRect.minY + drawRect.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(cropped, in: drawRect)
                ctx.restoreGState()
            }
        }

        // 2. 像素网格细线
        ctx.setStrokeColor(NSColor(white: 1.0, alpha: 0.14).cgColor)
        ctx.setLineWidth(0.5)
        for i in 1..<gridCells {
            let pos = CGFloat(i) * cellSize
            ctx.move(to: CGPoint(x: pos, y: 0))
            ctx.addLine(to: CGPoint(x: pos, y: previewSize))
            ctx.move(to: CGPoint(x: 0, y: pos))
            ctx.addLine(to: CGPoint(x: previewSize, y: pos))
        }
        ctx.strokePath()

        // 3. 中心像素高对比准星框
        let centerIndex = CGFloat(gridCells / 2)
        let centerCell = CGRect(
            x: centerIndex * cellSize,
            y: centerIndex * cellSize,
            width: cellSize,
            height: cellSize
        )
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(2.2)
        ctx.stroke(centerCell.insetBy(dx: -0.5, dy: -0.5))

        ctx.setStrokeColor(NSColor.systemBlue.cgColor)
        ctx.setLineWidth(1.2)
        ctx.stroke(centerCell.insetBy(dx: 0.5, dy: 0.5))

        // 4. 底部信息栏（坐标 + 颜色圆点 + HEX + 快捷键提示）
        let infoRect = CGRect(x: 0, y: previewSize, width: previewSize, height: infoBarHeight)
        ctx.setFillColor(NSColor(white: 0.10, alpha: 0.94).cgColor)
        ctx.fill(infoRect)

        ctx.setFillColor(NSColor(white: 1.0, alpha: 0.12).cgColor)
        ctx.fill(CGRect(x: 0, y: previewSize, width: previewSize, height: 0.5))

        let pxX = lastSampledPixelX >= 0 ? lastSampledPixelX : Int((cursorTopLeft.x * backingScale).rounded(.down))
        let pxY = lastSampledPixelY >= 0 ? lastSampledPixelY : Int((cursorTopLeft.y * backingScale).rounded(.down))

        let coordText = "\(pxX), \(pxY)" as NSString
        if let coordFont = Self.coordinateFont {
            let coordAttrs: [NSAttributedString.Key: Any] = [
                .font: coordFont,
                .foregroundColor: NSColor(white: 0.72, alpha: 1.0)
            ]
            coordText.draw(at: NSPoint(x: 10, y: previewSize + 6), withAttributes: coordAttrs)
        }

        let isCopied = copiedHintLabel != nil
        let hintText = (copiedHintLabel ?? "C 色值") as NSString
        if let hintFont = Self.hintFont {
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: hintFont,
                .foregroundColor: isCopied
                    ? NSColor.systemGreen
                    : NSColor(white: 0.54, alpha: 1.0)
            ]
            let hintSize = hintText.size(withAttributes: hintAttrs)
            hintText.draw(
                at: NSPoint(x: previewSize - hintSize.width - 9, y: previewSize + 6.5),
                withAttributes: hintAttrs
            )
        }

        let swatchRect = CGRect(x: 10, y: previewSize + 24, width: 12, height: 12)
        ctx.setFillColor(currentSampledColor.cgColor)
        ctx.fillEllipse(in: swatchRect)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.75).cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokeEllipse(in: swatchRect)

        let hexText = currentHexColor as NSString
        if let hexFont = Self.hexFont {
            let hexAttrs: [NSAttributedString.Key: Any] = [
                .font: hexFont,
                .foregroundColor: NSColor.white
            ]
            hexText.draw(at: NSPoint(x: 28, y: previewSize + 23), withAttributes: hexAttrs)
        }

        // 外圈双层精致描边
        ctx.resetClip()
        ctx.setStrokeColor(NSColor(white: 1.0, alpha: 0.25).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(
            CGPath(
                roundedRect: fullBounds.insetBy(dx: 0.5, dy: 0.5),
                cornerWidth: 11.5,
                cornerHeight: 11.5,
                transform: nil
            )
        )
        ctx.strokePath()
        ctx.restoreGState()
    }
}
