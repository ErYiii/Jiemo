import Foundation
import Observation

/// 覆盖层画布与 SwiftUI 选区工具条之间的响应式共享状态
@Observable
@MainActor
final class EditorState {

    /// 当前激活的绘制工具（为 nil 表示处于选区调整 / 选择标注模式）
    var activeTool: AnnotationKind?
    /// 当前样式（当选中已有标注时，同步映射该标注的样式；修改后会实时写回）
    var style: AnnotationStyle
    /// macOS 外观美化配置
    var beautify: BeautifyConfig
    /// 是否正在展开 macOS 外观美化二级面板
    var isBeautifyPanelOpen: Bool = false
    /// 当前是否可撤销 / 重做 / 存在标注
    var canUndo: Bool = false
    var canRedo: Bool = false
    var hasAnnotations: Bool = false
    /// 当前选中的已有标注 ID 与类型
    var selectedAnnotationID: UUID?
    var selectedAnnotationKind: AnnotationKind?
    /// 二级样式栏是否应展示在主工具条上方（由 ToolbarLayout 决定）
    var secondaryBarAbove: Bool = false
    /// 主完成按钮动态文案（根据偏好显示「复制」/「保存」/「复制并存」）
    var confirmButtonTitle: String = "复制"
    /// 是否刚将美化方案存为默认（用于按钮短暂勾选反馈）
    var didSaveBeautifyDefault: Bool = false
    /// 是否提供长截图入口（重新标注旧截图时屏幕内容已变，不提供）
    var canLongCapture: Bool = false
    /// 是否提供外观美化开关（长图编辑窗口里没有屏幕背景可供预览，不提供）
    var canBeautify: Bool = true

    /// 独立记忆普通标注色与高亮笔色：切到高亮笔默认荧光黄，切回箭头/矩形等自动恢复主标色
    private var regularAnnotationColor: AnnotationColor
    private var highlightAnnotationColor: AnnotationColor = .defaultHighlightYellow

    /// 供二级样式栏判断应展示哪类工具的参数（优先跟随激活工具，其次跟随选中标注）
    var effectiveStyleKind: AnnotationKind? {
        activeTool ?? selectedAnnotationKind
    }

    /// 是否需要展示二级栏（美化面板或标注样式栏）
    var shouldShowSecondaryBar: Bool {
        if isBeautifyPanelOpen { return true }
        guard let kind = effectiveStyleKind else { return false }
        return kind.supportsColor
            || kind.supportsLineWidth
            || kind.supportsFillToggle
            || kind.supportsFontSize
            || kind.supportsMosaicOptions
    }

    // MARK: - 画布回调

    var onToolSelected: ((AnnotationKind?) -> Void)?
    var onStyleUpdated: ((AnnotationStyle) -> Void)?
    var onBeautifyUpdated: ((BeautifyConfig) -> Void)?
    var onSaveBeautifyDefault: (() -> Void)?
    var onPanelVisibilityChanged: (() -> Void)?
    var onUndo: (() -> Void)?
    var onRedo: (() -> Void)?
    var onPin: (() -> Void)?
    var onSave: (() -> Void)?
    var onSaveAs: (() -> Void)?
    var onCancel: (() -> Void)?
    var onConfirm: (() -> Void)?
    var onLongCapture: (() -> Void)?

    init(
        initialStyle: AnnotationStyle = AnnotationStyle(),
        initialBeautify: BeautifyConfig = BeautifyConfig(),
        confirmButtonTitle: String = "复制"
    ) {
        self.style = initialStyle
        self.regularAnnotationColor = initialStyle.color
        self.beautify = initialBeautify
        self.confirmButtonTitle = confirmButtonTitle
    }

    /// 切换工具（再次点击已激活工具则退出工具回到选择/调整模式）
    func toggleTool(_ tool: AnnotationKind) {
        isBeautifyPanelOpen = false
        let previousTool = activeTool
        if activeTool == tool {
            activeTool = nil
            if previousTool == .highlight {
                style.color = regularAnnotationColor
            }
        } else {
            activeTool = tool
            if tool == .highlight {
                if previousTool != .highlight {
                    regularAnnotationColor = style.color
                }
                style.color = highlightAnnotationColor
            } else if previousTool == .highlight {
                style.color = regularAnnotationColor
            }
        }
        onToolSelected?(activeTool)
    }

    /// 切换 macOS 外观美化面板（首次打开自动开启美化，体验直觉流畅）
    func toggleBeautifyPanel() {
        guard canBeautify else { return }
        if isBeautifyPanelOpen {
            isBeautifyPanelOpen = false
        } else {
            isBeautifyPanelOpen = true
            if !beautify.isEnabled {
                beautify.isEnabled = true
                onBeautifyUpdated?(beautify)
            }
        }
        onPanelVisibilityChanged?()
    }

    /// 由画布单向同步工具切换（避免循环触发回调；离开高亮笔时自动恢复常规主色）
    func syncActiveTool(_ tool: AnnotationKind?) {
        let previousTool = activeTool
        if tool != nil {
            isBeautifyPanelOpen = false
        }
        if previousTool == .highlight && tool != .highlight {
            style.color = regularAnnotationColor
        } else if tool == .highlight && previousTool != .highlight {
            regularAnnotationColor = style.color
            style.color = highlightAnnotationColor
        }
        if activeTool != tool {
            activeTool = tool
        }
    }

    /// 由画布同步选中标注状态与样式
    func syncSelectedAnnotation(_ annotation: Annotation?) {
        selectedAnnotationID = annotation?.id
        selectedAnnotationKind = annotation?.kind
        if let annotation {
            isBeautifyPanelOpen = false
            style = annotation.style
        }
    }

    func updateColor(_ color: AnnotationColor) {
        guard style.color != color else { return }
        style.color = color
        if effectiveStyleKind == .highlight {
            highlightAnnotationColor = color
        } else {
            regularAnnotationColor = color
        }
        onStyleUpdated?(style)
    }

    func updateLineWidth(_ width: CGFloat) {
        let clamped = min(max(width, 1.5), 16.0)
        guard abs(style.lineWidth - clamped) > 0.05 else { return }
        style.lineWidth = clamped
        onStyleUpdated?(style)
    }

    func updateFilled(_ filled: Bool) {
        guard style.isFilled != filled else { return }
        style.isFilled = filled
        onStyleUpdated?(style)
    }

    func updateFontSize(_ size: CGFloat) {
        let clamped = min(max(size, 11.0), 64.0)
        guard abs(style.fontSize - clamped) > 0.1 else { return }
        style.fontSize = clamped
        onStyleUpdated?(style)
    }

    func updateTextBackground(_ bg: TextBackgroundStyle) {
        guard style.textBackground != bg else { return }
        style.textBackground = bg
        onStyleUpdated?(style)
    }

    func updateMosaicMode(_ mode: MosaicMode) {
        guard style.mosaicMode != mode else { return }
        style.mosaicMode = mode
        onStyleUpdated?(style)
    }

    func updateMosaicIntensity(_ intensity: Double) {
        let clamped = min(max(intensity, 1.0), 5.0)
        guard abs(style.mosaicIntensity - clamped) > 0.01 else { return }
        style.mosaicIntensity = clamped
        onStyleUpdated?(style)
    }

    func updateBeautify(_ mutate: (inout BeautifyConfig) -> Void) {
        var copy = beautify
        mutate(&copy)
        guard copy != beautify else { return }
        beautify = copy
        onBeautifyUpdated?(beautify)
    }

    /// 滚轮微调当前工具的粗细 / 字号 / 打码强度，返回供画布显示的微型提示文案
    func adjustParameterByScroll(stepPositive: Bool) -> String? {
        guard let kind = effectiveStyleKind else { return nil }
        let direction: CGFloat = stepPositive ? 1.0 : -1.0

        if kind.supportsFontSize {
            let next = (style.fontSize + direction * 2.0).rounded()
            updateFontSize(next)
            return "字号 \(Int(style.fontSize)) pt"
        }
        if kind.supportsLineWidth {
            let next = ((style.lineWidth + direction * 0.5) * 2.0).rounded() / 2.0
            updateLineWidth(next)
            return String(format: "粗细 %.1f pt", style.lineWidth)
        }
        if kind.supportsMosaicOptions && style.mosaicMode != .solidRedact {
            let next = ((style.mosaicIntensity + Double(direction) * 0.5) * 2.0).rounded() / 2.0
            updateMosaicIntensity(next)
            return String(format: "打码强度 %.1f", style.mosaicIntensity)
        }
        return nil
    }

    func clearCallbacks() {
        onToolSelected = nil
        onStyleUpdated = nil
        onBeautifyUpdated = nil
        onSaveBeautifyDefault = nil
        onPanelVisibilityChanged = nil
        onUndo = nil
        onRedo = nil
        onPin = nil
        onSave = nil
        onSaveAs = nil
        onCancel = nil
        onConfirm = nil
        onLongCapture = nil
    }
}
