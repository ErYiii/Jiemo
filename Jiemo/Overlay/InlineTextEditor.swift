import AppKit
import Foundation

/// 兼容中文输入法（IME）与全套编辑快捷键的原地内联文字编辑器
///
/// 专业打磨要点：
/// 1. 显式处理 `⌘A / ⌘C / ⌘V / ⌘X / ⌘Z / ⇧⌘Z`，彻底修复菜单栏常驻 App（无 Edit 主菜单）下无法粘贴与全选的经典痛点。
/// 2. 严格检测 `hasMarkedText()`，在中文拼音/五笔候选词组合阶段完全交由系统输入法处理，绝不误拦截回车与 Esc。
/// 3. `Enter` / `⌘Enter` 立即确认完成，`⇧Enter` / `⌥Enter` 换行，所见即所得实时预览纯字/色块标签/磨砂底卡三种样式。
@MainActor
final class InlineTextEditor: NSTextView {

    /// 提交回调（传入最终文字内容与紧凑排版矩形）
    var onCommit: ((String, CGRect) -> Void)?
    /// 取消回调
    var onCancel: (() -> Void)?

    /// 最大允许外框边界（选区在画布中的矩形），防止输入框溢出选区
    private var constrainingBounds: CGRect = .zero
    private let minimumWidth: CGFloat = 110
    /// 文字距编辑框边缘的内边距，必须与提交时 `insetBy(dx: 6, dy: 5)` 及渲染器排版严格一致
    static let horizontalInset: CGFloat = 6
    static let verticalInset: CGFloat = 5
    private var currentStyle: AnnotationStyle = AnnotationStyle()

    init(frame: CGRect, constrainingBounds: CGRect, style: AnnotationStyle, initialText: String = "") {
        self.constrainingBounds = constrainingBounds
        self.currentStyle = style

        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(size: NSSize(width: max(110, frame.width), height: .greatestFiniteMagnitude))
        textContainer.widthTracksTextView = false
        // 渲染器用 NSAttributedString 直接排版（无行片段内边距），这里必须为 0，
        // 否则编辑时文字比提交后的成品右移 3pt，提交瞬间文字会“跳”一下
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        super.init(frame: frame, textContainer: textContainer)

        isRichText = false
        importsGraphics = false
        allowsUndo = true
        drawsBackground = false
        backgroundColor = .clear
        isVerticallyResizable = true
        isHorizontallyResizable = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        textContainerInset = NSSize(width: Self.horizontalInset, height: Self.verticalInset)

        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.borderWidth = 1.25
        layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.92).cgColor

        applyStyle(style)
        if !initialText.isEmpty {
            string = initialText
            setSelectedRange(NSRange(location: (initialText as NSString).length, length: 0))
        }
        updateDynamicFrame()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("不支持从 Storyboard 初始化 InlineTextEditor")
    }

    /// 实时更新编辑中文字的样式（支持打字过程中直接点工具条切换颜色、字号或底色卡片）
    func applyStyle(_ style: AnnotationStyle) {
        currentStyle = style
        let font = NSFont.systemFont(ofSize: style.fontSize, weight: .semibold)
        self.font = font

        let effectiveTextColor: NSColor
        switch style.textBackground {
        case .none:
            effectiveTextColor = style.color.nsColor
            layer?.backgroundColor = NSColor.black.withAlphaComponent(0.20).cgColor
        case .solidBadge:
            effectiveTextColor = style.color.relativeLuminance > 0.72
                ? NSColor(white: 0.10, alpha: 1.0)
                : NSColor.white
            layer?.backgroundColor = style.color.cgColor
        case .frostedCard:
            effectiveTextColor = style.color.nsColor
            let isDarkText = style.color.relativeLuminance < 0.28
            layer?.backgroundColor = isDarkText
                ? NSColor(white: 0.97, alpha: 0.90).cgColor
                : NSColor(white: 0.09, alpha: 0.80).cgColor
        }

        self.textColor = effectiveTextColor
        self.insertionPointColor = effectiveTextColor

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 2.0

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: effectiveTextColor,
            .paragraphStyle: paragraph
        ]
        typingAttributes = attrs
        if let storage = textStorage, storage.length > 0 {
            storage.setAttributes(attrs, range: NSRange(location: 0, length: storage.length))
        }
        updateDynamicFrame()
    }

    override func didChangeText() {
        super.didChangeText()
        updateDynamicFrame()
    }

    /// 中文/日文输入法在拼音组合态不会触发 didChangeText：同步扩张输入框，避免卡死在 110pt 窄条里疯狂折行
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        updateDynamicFrame()
    }

    /// 根据当前文本内容平滑扩展尺寸并约束在选区范围内（与 CoreText 渲染引擎同步测高，杜绝提交后末行被裁切）
    func updateDynamicFrame() {
        guard let layoutManager, let textContainer else { return }
        let availableWidth = max(48, constrainingBounds.maxX - frame.minX - 8)
        let effectiveMinWidth = min(minimumWidth, availableWidth)
        let maxAllowedWidth = max(effectiveMinWidth, availableWidth)
        // 排版宽度 = 编辑框宽度 - 左右内边距，与成品渲染的文字区域宽度一致，保证换行位置相同
        let layoutWidth = max(24, maxAllowedWidth - Self.horizontalInset * 2)
        textContainer.containerSize = NSSize(width: layoutWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)

        let used = layoutManager.usedRect(for: textContainer)
        let coreTextSize = string.isEmpty
            ? CGSize.zero
            : AnnotationRenderer.measureTextSize(
                text: string,
                fontSize: currentStyle.fontSize,
                maxWidth: layoutWidth
            )
        let contentWidth = max(ceil(used.width), ceil(coreTextSize.width))
        let contentHeight = max(ceil(used.height), ceil(coreTextSize.height))
        let lineHeight = currentStyle.fontSize * 1.42
        // 额外 4pt 宽度余量，防止成品排版因浮点误差把最后一个字挤到下一行
        let targetWidth = min(maxAllowedWidth, max(effectiveMinWidth, contentWidth + Self.horizontalInset * 2 + 4))
        let targetHeight = max(lineHeight + Self.verticalInset * 2 + 4, contentHeight + Self.verticalInset * 2 + 4)
        let maxAllowedHeight = max(lineHeight + Self.verticalInset * 2 + 4, constrainingBounds.maxY - frame.minY - 4)

        frame.size = CGSize(
            width: targetWidth,
            height: min(maxAllowedHeight, targetHeight)
        )
    }

    /// 显式提交当前文本（供点击画布外部或切换工具时调用；允许传入空文本，由画布区分“新建取消”与“清空删除”）
    func commitIfNeeded() {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            updateDynamicFrame()
        }
        onCommit?(string, frame)
    }

    /// 补齐菜单栏常驻 App（无标准 Edit 主菜单）下 NSTextView 缺失的文本编辑快捷键
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command), let chars = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }

        switch chars {
        case "a":
            selectAll(nil)
            return true
        case "c":
            copy(nil)
            return true
        case "v":
            paste(nil)
            return true
        case "x":
            cut(nil)
            return true
        case "z":
            if flags.contains(.shift) {
                undoManager?.redo()
            } else {
                undoManager?.undo()
            }
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        // 输入法处于候选词组合态时，直接交还系统输入法，不拦截 Esc 或回车
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }

        // Esc 取消当前文字输入
        if event.keyCode == 53 {
            onCancel?()
            return
        }

        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Shift+Enter 或 Option+Enter 插入换行；单独 Enter 或 ⌘Enter 快捷确认提交
            if flags.contains(.shift) || flags.contains(.option) {
                insertNewline(nil)
                return
            }
            commitIfNeeded()
            return
        }

        super.keyDown(with: event)
    }
}
