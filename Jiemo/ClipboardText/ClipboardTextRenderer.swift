import AppKit
import CoreGraphics
import Foundation

/// 文字图的布局结果（纯逻辑，可单测）
struct TextImageLayout: Equatable, Sendable {
    /// 规范化后的文本
    let text: String
    /// 文字内容尺寸（不含留白，逻辑点）
    let contentSize: CGSize
    /// 最终位图尺寸（含四周留白，逻辑点）
    let imageSize: CGSize
    /// 实际换行后的行数
    let lineCount: Int
}

/// 文字渲染失败原因
enum TextRenderError: Error, Equatable, Sendable {
    /// 文本渲染后高度超过上限
    case tooLong
    /// 无法生成位图
    case renderFailed
}

/// 剪贴板纯文字 → 白底黑字位图的渲染器
///
/// 对标 Snipaste 的「贴文字」：白底不透明、深色文字、自动换行、
/// 宽度随内容自适应但有上限，四周留白均匀。
/// 全部使用系统本地框架，不发起任何网络请求（宪法 III）。
enum ClipboardTextRenderer {

    // MARK: - 常量

    /// 默认字号：可读性与紧凑度的平衡点
    ///
    /// NSFont 不是 Sendable，静态存储会在 Swift 6 严格并发下报错；
    /// 改为每次返回新实例，调用频率极低（一次按键一次），开销可忽略。
    static func defaultFont() -> NSFont {
        .systemFont(ofSize: 16, weight: .regular)
    }

    /// 文字内容最大宽度（逻辑点）
    static let maxContentWidth: CGFloat = 600

    /// 四周留白（逻辑点）
    static let padding: CGFloat = 16

    /// 渲染倍率（Retina 2x，与现有贴图一致）
    static let backingScale: CGFloat = 2.0

    /// 文字颜色：深灰黑，白底上高对比
    private static let textColor: NSColor = NSColor(white: 0.10, alpha: 1.0)

    // MARK: - 文本规范化

    /// 把剪贴板纯文本规范化为可渲染文本
    ///
    /// - 空串或只有空白/换行 → nil（表示「无文字」，调用方回退到原有贴图行为）
    /// - 制表符展开为 4 个空格
    /// - 换行保留
    /// - 其它不可见控制字符替换为空格
    static func normalizedText(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var output = ""
        output.reserveCapacity(trimmed.count)
        for ch in trimmed {
            switch ch {
            case "\t":
                output += "    "
            case "\n", "\r":
                output.append(ch)
            default:
                if ch.isControlCharacter {
                    output += " "
                } else {
                    output.append(ch)
                }
            }
        }
        return output
    }

    // MARK: - 布局计算

    /// 计算文字图布局（纯逻辑，先于渲染调用）
    ///
    /// - Parameters:
    ///   - text: 规范化后的文本
    ///   - font: 字体
    ///   - maxWidth: 内容最大宽度
    ///   - padding: 四周留白
    ///   - maxHeight: 内容高度上限
    /// - Throws: `.tooLong` 当内容高度超过上限
    static func layout(
        for text: String,
        font: NSFont,
        maxWidth: CGFloat,
        padding: CGFloat,
        maxHeight: CGFloat
    ) throws -> TextImageLayout {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = .left

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraph
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)

        let limit = NSSize(width: maxWidth, height: .greatestFiniteMagnitude)
        let rawRect = attributed.boundingRect(
            with: limit,
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        let lineHeight = max(NSLayoutManager().defaultLineHeight(for: font), 1)

        // 行数：对每一个显式换行分出的段落，单独算它需要几行，再求和。
        // 不能直接用 ceil(总高度/行高)：boundingRect 的行高包含行距与字体余量，
        // 单行文本会被算成 2 行。
        let paragraphs = text.split(separator: "\n", omittingEmptySubsequences: false)
        var lineCount = 0
        for paragraph in paragraphs {
            let perLine = NSAttributedString(
                string: String(paragraph),
                attributes: attributes
            ).boundingRect(
                with: limit,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            ).height
            lineCount += max(1, Int(round(perLine / lineHeight)))
        }

        // 高度用「行数 × 行高」而不是 boundingRect 的高度：
        // CoreText 实际绘制按行推进，boundingRect 会少算最后一行底部，
        // 用它当图片高度会把最后一行裁掉。
        let content = CGSize(
            width: ceil(rawRect.width) + 4,
            // 取两种度量的较大值再留 4pt：CoreText 实际行高略大于
            // NSLayoutManager.defaultLineHeight，只按行数算会裁掉最后一行底部
            height: max(ceil(rawRect.height), ceil(CGFloat(lineCount) * lineHeight)) + 4
        )
        guard content.height <= maxHeight else { throw TextRenderError.tooLong }

        // 宽度额外 4pt：行尾中文标点在恰好贴合时会被裁掉
        let imageSize = CGSize(
            width: content.width + padding * 2,
            height: content.height + padding * 2
        )
        return TextImageLayout(
            text: text,
            contentSize: content,
            imageSize: imageSize,
            lineCount: lineCount
        )
    }

    // MARK: - 离屏渲染

    /// 把布局渲染成白底黑字位图（Retina 2x）
    static func render(layout: TextImageLayout) -> CGImage? {
        let scale = backingScale
        let pixelW = Int((layout.imageSize.width * scale).rounded(.up))
        let pixelH = Int((layout.imageSize.height * scale).rounded(.up))
        guard pixelW > 0, pixelH > 0 else { return nil }

        guard let context = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        // 纯白不透明底
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
        context.scaleBy(x: scale, y: scale)

        // CGContext 是左下原点；NSGraphicsContext 用 flipped:false 保持同一坐标系，
        // 再手动把顶左的 y 换算成左下原点。若用 flipped:true，
        // NSMutableAttributedString.draw(in:) 会在已翻转的上下文里再翻一次，文字上下颠倒。
        let nsContext = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = .left
        // 用 NSMutableAttributedString + addAttribute 明确传入对象类型。
        // 直接把 [NSAttributedString.Key: Any] 传给 NSString.draw 时，
        // Swift 6 会把 NSFont 包成 __SwiftValue，CoreText 调用 pointSize 时崩溃。
        let attributed = NSMutableAttributedString(string: layout.text)
        let range = NSRange(location: 0, length: attributed.length)
        attributed.addAttribute(.font, value: defaultFont(), range: range)
        attributed.addAttribute(.foregroundColor, value: textColor, range: range)
        attributed.addAttribute(.paragraphStyle, value: paragraph, range: range)

        // 绘制区域用「可用高度」而非贴合的 contentSize：
        // boundingRect 的度量与 CoreText 实际绘制存在亚像素差异，
        // 恰好贴合会让最后一行底部被裁掉。
        let drawWidth = max(layout.contentSize.width, ClipboardTextRenderer.maxContentWidth)
        let drawHeight = layout.imageSize.height - padding * 2
        let rect = NSRect(
            x: padding,
            y: padding,
            width: drawWidth,
            height: drawHeight
        )
        attributed.draw(in: rect)

        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
}

// MARK: - 字符判定

private extension Character {
    /// 是否为不可见控制字符（换行与制表符由调用方单独处理）
    var isControlCharacter: Bool {
        guard let scalar = unicodeScalars.first, unicodeScalars.count == 1 else { return false }
        return scalar.value < 0x20 || scalar.value == 0x7F
    }
}
