import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 导出过程可能产生的错误
enum ExportError: LocalizedError, Sendable {
    case invalidSelection
    case cropFailed
    case contextCreationFailed
    case pngEncodingFailed
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidSelection: return "选区尺寸无效，无法导出。"
        case .cropFailed: return "裁切原始屏幕图像失败。"
        case .contextCreationFailed: return "创建高分辨率合成画布失败。"
        case .pngEncodingFailed: return "生成 PNG 数据失败。"
        case .writeFailed(let detail): return "保存截图文件失败：\(detail)"
        }
    }
}

/// 导出结果摘要
struct ExportOutcome: Sendable {
    let image: CGImage
    let pngData: Data
    let backingScale: CGFloat
    let pixelSize: CGSize
    let copiedToClipboard: Bool
    let savedFileURL: URL?
}

/// 高清合成导出、macOS 外观封装、剪贴板写入与本地 PNG 保存服务
///
/// 关键保证：
/// 1. 严格按原始显示器物理分辨率（如 Retina 2x）合成，绝不降采样，标注矢量锐利不糊。
/// 2. 直接调用 `AnnotationRenderer.render` 与 `BeautifyRenderer`，所见即所得。
/// 3. 写入 PNG 时附带 72 × scale DPI 元数据，在文档/笔记软件中自动以正确逻辑尺寸展示。
enum ExportService {

    /// sRGB 色彩空间（导出默认目标：所有设备、浏览器、聊天软件都按 sRGB 解读）
    static let sRGBColorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    /// Display P3 色彩空间（广色域降级目标）
    static let displayP3ColorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? sRGBColorSpace
    /// 默认 8-bit BGRA 位图格式
    static let defaultBitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    /// 创建安全的 8-bit 位图上下文：在 HDR / XDR / 特殊显示器 ICC Profile 无法创建 8-bit 上下文时，
    /// 自动按「首选色空间 → Display P3 → sRGB」顺序降级，杜绝打码静默失效或导出报错
    static func makeBitmapContext(
        width: Int,
        height: Int,
        preferredColorSpace: CGColorSpace?,
        bytesPerRow: Int = 0,
        bitmapInfo: UInt32 = defaultBitmapInfo
    ) -> CGContext? {
        guard width > 0, height > 0 else { return nil }
        var candidates: [CGColorSpace] = []
        if let preferred = preferredColorSpace {
            candidates.append(preferred)
        }
        if preferredColorSpace?.name != displayP3ColorSpace.name {
            candidates.append(displayP3ColorSpace)
        }
        if preferredColorSpace?.name != sRGBColorSpace.name {
            candidates.append(sRGBColorSpace)
        }
        for space in candidates {
            if let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: space,
                bitmapInfo: bitmapInfo
            ) {
                return ctx
            }
        }
        return nil
    }

    /// 将冻结截图、标注与可选的 macOS 外观美化合成为高分辨率 CGImage
    ///
    /// - Parameter outputColorSpace: 成品色彩空间。传 nil 保留屏幕原生色彩空间（如 Display P3）；
    ///   传 sRGB 时对广色域屏截图做一次色彩转换，避免在不做色彩管理的软件里发灰、偏色。
    static func composeImage(
        frozenImage: CGImage,
        screenSizePt: CGSize,
        backingScale: CGFloat,
        document: AnnotationDocument,
        outputColorSpace: CGColorSpace? = nil
    ) throws -> CGImage {
        let selection = document.selection.standardized
        guard selection.width >= 1, selection.height >= 1 else {
            throw ExportError.invalidSelection
        }

        let imagePixelSize = CGSize(width: frozenImage.width, height: frozenImage.height)
        let cropPixelRect = CoordinateSpace.localTopLeftRectToImagePixels(
            selection,
            screenSizePt: screenSizePt,
            imagePixelSize: imagePixelSize
        )
        let pixelWidth = Int(cropPixelRect.width.rounded())
        let pixelHeight = Int(cropPixelRect.height.rounded())
        guard pixelWidth >= 1, pixelHeight >= 1 else {
            throw ExportError.invalidSelection
        }

        guard let croppedBase = frozenImage.cropping(to: cropPixelRect) else {
            throw ExportError.cropFailed
        }

        let sourceColorSpace = frozenImage.colorSpace ?? sRGBColorSpace
        let colorSpace = outputColorSpace ?? sourceColorSpace
        let needsColorConversion = colorSpace.name != sourceColorSpace.name

        // 第 1 阶段：合成带标注的选区图像（无标注且无需转色时零额外重绘，逐像素无损）
        let annotatedImage: CGImage
        if document.items.isEmpty && !needsColorConversion {
            annotatedImage = croppedBase
        } else {
            guard let ctx = makeBitmapContext(
                width: pixelWidth,
                height: pixelHeight,
                preferredColorSpace: colorSpace
            ) else {
                throw ExportError.contextCreationFailed
            }

            // 底图与画布 1:1 像素对应，关闭插值，确保只做色彩转换、不做任何重采样
            ctx.interpolationQuality = .none
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.draw(croppedBase, in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
            ctx.interpolationQuality = .high

            let scaleX = CGFloat(pixelWidth) / selection.width
            let scaleY = CGFloat(pixelHeight) / selection.height
            let cache = MosaicFilterCache()
            defer { cache.clear() }

            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(pixelHeight))
            ctx.scaleBy(x: scaleX, y: -scaleY)

            let env = AnnotationRenderer.RenderEnvironment(
                frozenImage: frozenImage,
                screenSizePt: screenSizePt,
                selectionInDisplayTopLeft: selection,
                mosaicCache: cache
            )
            AnnotationRenderer.render(
                items: document.items,
                draft: nil,
                selectionSize: selection.size,
                in: ctx,
                environment: env
            )
            ctx.restoreGState()

            guard let rendered = ctx.makeImage() else {
                throw ExportError.contextCreationFailed
            }
            annotatedImage = rendered
        }

        // 第 2 阶段：若未开启 macOS 外观美化，直接返回无损成品
        guard document.beautify.isEnabled else {
            return annotatedImage
        }

        return try applyMacOSBeautify(
            to: annotatedImage,
            selectionSizePt: selection.size,
            backingScale: max(backingScale, 1.0),
            config: document.beautify,
            colorSpace: colorSpace
        )
    }

    /// 套用 macOS 外观美化：渐变壁纸背景 + 真实多层窗口投影 + 连续圆角 + 可选红黄绿标题栏
    private static func applyMacOSBeautify(
        to contentImage: CGImage,
        selectionSizePt: CGSize,
        backingScale: CGFloat,
        config: BeautifyConfig,
        colorSpace: CGColorSpace
    ) throws -> CGImage {
        // 以内容图的真实像素尺寸反推卡片尺寸，保证截图像素与卡片边缘严格对齐，
        // 不会因 pt 四舍五入在边缘漏出半像素底色
        let contentSizePt = CGSize(
            width: CGFloat(contentImage.width) / backingScale,
            height: CGFloat(contentImage.height) / backingScale
        )
        // 留白与标题栏按整像素对齐
        let padding = (config.effectivePadding * backingScale).rounded() / backingScale
        let headerHeight = (config.effectiveHeaderHeight * backingScale).rounded() / backingScale
        let finalSizePt = CGSize(
            width: contentSizePt.width + padding * 2,
            height: contentSizePt.height + headerHeight + padding * 2
        )
        let outPixelWidth = max(1, Int((finalSizePt.width * backingScale).rounded()))
        let outPixelHeight = max(1, Int((finalSizePt.height * backingScale).rounded()))

        guard let ctx = makeBitmapContext(
            width: outPixelWidth,
            height: outPixelHeight,
            preferredColorSpace: colorSpace
        ) else {
            throw ExportError.contextCreationFailed
        }

        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // 切入顶左逻辑 pt 坐标系（自动乘以 backingScale，保持 Retina 绝对锐利）
        ctx.translateBy(x: 0, y: CGFloat(outPixelHeight))
        ctx.scaleBy(x: backingScale, y: -backingScale)

        // 无留白时不铺壁纸：圆角外保持透明，与真实 macOS 窗口截图一致
        let fullCanvasRect = CGRect(origin: .zero, size: finalSizePt)
        if padding > 0 {
            BeautifyRenderer.drawBackground(preset: config.background, in: fullCanvasRect, context: ctx)
        }

        let cardRect = CGRect(
            x: padding,
            y: padding,
            width: contentSizePt.width,
            height: contentSizePt.height + headerHeight
        )
        BeautifyRenderer.drawWindowCard(
            contentImage: contentImage,
            cardRect: cardRect,
            config: config,
            in: ctx
        )

        guard let finalImage = ctx.makeImage() else {
            throw ExportError.contextCreationFailed
        }
        return finalImage
    }

    /// 便捷入口：直接从 CaptureSnapshot 合成最终图像
    static func composeImage(
        snapshot: CaptureSnapshot,
        document: AnnotationDocument,
        outputColorSpace: CGColorSpace? = nil
    ) throws -> CGImage {
        try composeImage(
            frozenImage: snapshot.image,
            screenSizePt: snapshot.logicalSize,
            backingScale: snapshot.backingScaleFactor,
            document: document,
            outputColorSpace: outputColorSpace
        )
    }

    /// 将 CGImage 编码为带 Retina DPI 信息的无损 PNG 数据
    static func encodePNG(from image: CGImage, backingScale: CGFloat = 2.0) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw ExportError.pngEncodingFailed
        }

        let dpi = Double(72.0 * max(backingScale, 1.0))
        let properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)

        guard CGImageDestinationFinalize(destination) else {
            throw ExportError.pngEncodingFailed
        }
        return data as Data
    }

    /// 按指定格式编码（FR-009 / FR-011）
    ///
    /// 输入是已合成的成品 CGImage，与屏幕预览共用同一份图像，保证内容与标注一致。
    static func encode(
        image: CGImage,
        format: ExportFormat,
        quality: Double,
        backingScale: CGFloat
    ) throws -> Data {
        if format == .png {
            return try encodePNG(from: image, backingScale: backingScale)
        }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            format.utType.identifier as CFString,
            1,
            nil
        ) else {
            throw ExportError.pngEncodingFailed
        }

        let dpi = Double(72.0 * max(backingScale, 1.0))
        var properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        if format.supportsQuality {
            properties[kCGImageDestinationLossyCompressionQuality] = ExportFormat.clampQuality(quality)
        }

        // JPEG / TIFF 不支持透明，先合成到白底，避免透明区域变黑块
        let encodedImage: CGImage
        if !format.supportsAlpha, image.alphaInfo != .none {
            let width = image.width
            let height = image.height
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                throw ExportError.contextCreationFailed
            }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let flattened = ctx.makeImage() else {
                throw ExportError.contextCreationFailed
            }
            encodedImage = flattened
        } else {
            encodedImage = image
        }

        CGImageDestinationAddImage(destination, encodedImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ExportError.pngEncodingFailed
        }
        return data as Data
    }

    /// 将无损 PNG 极速写入系统剪贴板（取消昂贵阻塞的同步 TIFF 转换，主线程耗时 < 2ms）
    @MainActor
    static func copyToPasteboard(image: CGImage, pngData: Data, backingScale: CGFloat) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        pasteboard.writeObjects([item])
    }

    /// 默认命名模板
    static let defaultFileNameTemplate = "截墨_{datetime}"

    /// 按自定义模板生成安全的 PNG 文件名
    ///
    /// 支持占位符：`{date}`、`{time}`、`{datetime}`、`{width}`、`{height}`
    static func makeFileName(
        template: String = defaultFileNameTemplate,
        pixelSize: CGSize = .zero,
        date: Date = Date()
    ) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyyMMdd"
        let dateStr = dateFormatter.string(from: date)

        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = "HHmmss"
        let timeStr = timeFormatter.string(from: date)

        let datetimeStr = "\(dateStr)_\(timeStr)"
        let widthStr = "\(max(0, Int(pixelSize.width.rounded())))"
        let heightStr = "\(max(0, Int(pixelSize.height.rounded())))"

        let rawTemplate = template.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTemplate = rawTemplate.isEmpty ? defaultFileNameTemplate : rawTemplate

        var rendered = effectiveTemplate
            .replacingOccurrences(of: "{datetime}", with: datetimeStr)
            .replacingOccurrences(of: "{date}", with: dateStr)
            .replacingOccurrences(of: "{time}", with: timeStr)
            .replacingOccurrences(of: "{width}", with: widthStr)
            .replacingOccurrences(of: "{height}", with: heightStr)

        // 过滤路径分隔符、控制字符及前导点号（避免误生成访达不可见的隐藏文件）
        let forbidden = CharacterSet(charactersIn: "/:\\\0\n\r")
        rendered = rendered
            .components(separatedBy: forbidden)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while rendered.hasPrefix(".") {
            rendered.removeFirst()
        }
        rendered = rendered.trimmingCharacters(in: .whitespacesAndNewlines)

        if rendered.isEmpty {
            rendered = "截墨_\(datetimeStr)"
        }

        if rendered.lowercased().hasSuffix(".png") {
            return rendered
        }
        return "\(rendered).png"
    }

    /// 解析目录内不冲突的唯一保存路径（若同秒内连拍，自动追加 `_1`、`_2` 防覆盖）
    static func resolveUniqueFileURL(
        in directory: URL,
        template: String = defaultFileNameTemplate,
        pixelSize: CGSize = .zero,
        date: Date = Date()
    ) -> URL {
        let fileManager = FileManager.default
        let baseFileName = makeFileName(template: template, pixelSize: pixelSize, date: date)
        let stem = (baseFileName as NSString).deletingPathExtension
        let ext = (baseFileName as NSString).pathExtension

        var candidate = directory.appendingPathComponent(baseFileName)
        var suffix = 1
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(stem)_\(suffix).\(ext)")
            suffix += 1
        }
        return candidate
    }

    /// 保存 PNG 数据到指定目录并返回最终文件路径
    static func saveToFile(
        pngData: Data,
        directory: URL,
        template: String = defaultFileNameTemplate,
        pixelSize: CGSize = .zero,
        date: Date = Date()
    ) throws -> URL {
        let fileManager = FileManager.default
        do {
            if !fileManager.fileExists(atPath: directory.path) {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            let targetURL = resolveUniqueFileURL(
                in: directory,
                template: template,
                pixelSize: pixelSize,
                date: date
            )
            try pngData.write(to: targetURL, options: .atomic)
            return targetURL
        } catch {
            throw ExportError.writeFailed(error.localizedDescription)
        }
    }

    /// 全异步后台导出流：合成、PNG 压缩与磁盘写入全部在后台线程执行，主线程零卡顿
    ///
    /// 剪贴板“先承诺、后交付”：确认的瞬间就在剪贴板登记 PNG，压缩一完成立即交付，
    /// 用户手快 ⌘V 也不会粘出上一张图；“复制并保存”时先交付剪贴板再写盘，磁盘慢不拖累粘贴。
    static func exportAsync(
        snapshot: CaptureSnapshot,
        document: AnnotationDocument,
        action: DefaultExportAction,
        saveDirectory: URL,
        fileNameTemplate: String = defaultFileNameTemplate,
        outputColorSpace: CGColorSpace? = nil
    ) async throws -> ExportOutcome {
        let start = ContinuousClock.now
        let wantsCopy = action == .copyOnly || action == .copyAndSave
        let wantsSave = action == .saveOnly || action == .copyAndSave

        let writer: PromisedPasteboardWriter? = wantsCopy
            ? await MainActor.run {
                let writer = PromisedPasteboardWriter()
                writer.promise()
                return writer
            }
            : nil
        let provider = writer?.provider

        let encoded: (image: CGImage, pngData: Data)
        do {
            encoded = try await Task.detached(priority: .userInitiated) {
                do {
                    let composed = try composeImage(
                        snapshot: snapshot,
                        document: document,
                        outputColorSpace: outputColorSpace
                    )
                    let pngData = try encodePNG(from: composed, backingScale: snapshot.backingScaleFactor)
                    // 在后台线程直接交付：粘贴方可能正在主线程上等这份数据
                    provider?.fulfill(pngData)
                    return (composed, pngData)
                } catch {
                    provider?.fulfill(nil)
                    throw error
                }
            }.value
        } catch {
            await writer?.finalize(with: nil)
            throw error
        }
        await writer?.finalize(with: encoded.pngData)

        let pixelSize = CGSize(width: encoded.image.width, height: encoded.image.height)
        var savedURL: URL?
        if wantsSave {
            let pngData = encoded.pngData
            savedURL = try await Task.detached(priority: .userInitiated) {
                try saveToFile(
                    pngData: pngData,
                    directory: saveDirectory,
                    template: fileNameTemplate,
                    pixelSize: pixelSize
                )
            }.value
        }

        let elapsed = start.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15
        AppLogger.export.info(
            "异步导出完成：\(encoded.image.width)x\(encoded.image.height)px，耗时 \(String(format: "%.1f", ms), privacy: .public) ms"
        )

        return ExportOutcome(
            image: encoded.image,
            pngData: encoded.pngData,
            backingScale: snapshot.backingScaleFactor,
            pixelSize: pixelSize,
            copiedToClipboard: wantsCopy,
            savedFileURL: savedURL
        )
    }

    /// 同步导出入口（保留供测试或同步调用方使用）
    @MainActor
    static func export(
        snapshot: CaptureSnapshot,
        document: AnnotationDocument,
        action: DefaultExportAction,
        saveDirectory: URL,
        fileNameTemplate: String = defaultFileNameTemplate
    ) throws -> ExportOutcome {
        let start = ContinuousClock.now
        let composed = try composeImage(snapshot: snapshot, document: document)
        let pngData = try encodePNG(from: composed, backingScale: snapshot.backingScaleFactor)
        let pixelSize = CGSize(width: composed.width, height: composed.height)

        var copied = false
        var savedURL: URL?

        switch action {
        case .copyOnly:
            copyToPasteboard(image: composed, pngData: pngData, backingScale: snapshot.backingScaleFactor)
            copied = true
        case .saveOnly:
            savedURL = try saveToFile(
                pngData: pngData,
                directory: saveDirectory,
                template: fileNameTemplate,
                pixelSize: pixelSize
            )
        case .copyAndSave:
            copyToPasteboard(image: composed, pngData: pngData, backingScale: snapshot.backingScaleFactor)
            copied = true
            savedURL = try saveToFile(
                pngData: pngData,
                directory: saveDirectory,
                template: fileNameTemplate,
                pixelSize: pixelSize
            )
        }

        let elapsed = start.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15
        AppLogger.export.info(
            "导出完成：\(composed.width)x\(composed.height)px，耗时 \(String(format: "%.1f", ms), privacy: .public) ms"
        )

        return ExportOutcome(
            image: composed,
            pngData: pngData,
            backingScale: snapshot.backingScaleFactor,
            pixelSize: pixelSize,
            copiedToClipboard: copied,
            savedFileURL: savedURL
        )
    }
}
