import SwiftUI

/// 原地选区工具条（一级工具栏 + 智能方向二级样式 / macOS 外观美化栏）
struct SelectionToolbarView: View {

    @Bindable var editorState: EditorState

    var body: some View {
        VStack(alignment: .trailing, spacing: 7) {
            if editorState.shouldShowSecondaryBar && editorState.secondaryBarAbove {
                SecondaryPanelContainer(editorState: editorState)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
            }

            PrimaryToolBar(editorState: editorState)

            if editorState.shouldShowSecondaryBar && !editorState.secondaryBarAbove {
                SecondaryPanelContainer(editorState: editorState)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
        }
        .padding(14)
        .animation(.spring(response: 0.22, dampingFraction: 0.86), value: editorState.shouldShowSecondaryBar)
        .animation(.easeOut(duration: 0.14), value: editorState.isBeautifyPanelOpen)
        .animation(.easeOut(duration: 0.12), value: editorState.effectiveStyleKind)
        // 工具条浮在任意截图内容之上，不能跟随系统主题：
        // 浅色外观下半透明材质压在深色截图上会被抬成中灰，而图标是黑色，
        // 实测对比度只有 3.09:1，图标几乎看不清。固定深色 HUD 才能保证任何背景下的可读性。
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - macOS 原生浮层材质修饰器

private struct MacOSFloatingSurface: ViewModifier {
    var cornerRadius: CGFloat = 12

    func body(content: Content) -> some View {
        content
            // 先铺一层深色底：截图上可能是任意颜色，纯半透明材质在浅色内容上会变白，
            // 图标（浅色）随之失去对比。固定深底 + 材质保留毛玻璃质感，同时保证对比度稳定。
            .background {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(Color.black.opacity(0.42))
                    .background(.ultraThinMaterial, in: .rect(cornerRadius: cornerRadius))
            }
            .overlay {
                // 细腻双层边框：顶部高光发丝线 + 外圈柔和边框，还原 macOS 原生浮层质感
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.22), .white.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.85
                    )
            }
            .shadow(color: .black.opacity(0.26), radius: 14, x: 0, y: 5)
            .shadow(color: .black.opacity(0.08), radius: 2, x: 0, y: 1)
    }
}

// MARK: - 一级工具栏

private struct PrimaryToolBar: View {

    @Bindable var editorState: EditorState

    private let orderedTools: [AnnotationKind] = [
        .rect, .ellipse, .arrow, .line, .pen, .highlight, .text, .watermark, .mosaic, .counter, .spotlight, .eraser
    ]

    /// 选中工具的高亮块在工具间“滑动”过去，而不是原地闪现
    @Namespace private var toolSelection

    var body: some View {
        HStack(spacing: 3) {
            HStack(spacing: 3) {
                ForEach(orderedTools) { tool in
                    ToolbarIconButton(
                        symbolName: tool.symbolName,
                        tooltip: tool.digitShortcut.isEmpty
                            ? "\(tool.title)（\(tool.shortcutKey)）"
                            : "\(tool.title)（\(tool.shortcutKey) / \(tool.digitShortcut)）",
                        isSelected: editorState.activeTool == tool,
                        selectionNamespace: toolSelection,
                        action: { editorState.toggleTool(tool) }
                    )
                }
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.82), value: editorState.activeTool)

            ToolbarDivider()

            // macOS 外观美化开关（圆角 / 红黄绿标题栏 / 壁纸投影）
            if editorState.canBeautify {
                ToolbarIconButton(
                    symbolName: "macwindow",
                    tooltip: "macOS 外观美化（B）",
                    isSelected: editorState.isBeautifyPanelOpen,
                    hasAccentDot: editorState.beautify.isEnabled && !editorState.isBeautifyPanelOpen,
                    action: { editorState.toggleBeautifyPanel() }
                )

                ToolbarDivider()
            }

            ToolbarIconButton(
                symbolName: "arrow.uturn.backward",
                tooltip: "撤销（⌘Z）",
                isEnabled: editorState.canUndo,
                action: { editorState.onUndo?() }
            )

            ToolbarIconButton(
                symbolName: "arrow.uturn.forward",
                tooltip: "重做（⇧⌘Z）",
                isEnabled: editorState.canRedo,
                action: { editorState.onRedo?() }
            )

            ToolbarDivider()

            if editorState.canLongCapture {
                ToolbarIconButton(
                    symbolName: "rectangle.expand.vertical",
                    tooltip: "长截图：滚动页面自动拼接（⌘L）",
                    action: { editorState.onLongCapture?() }
                )
            }

            ToolbarIconButton(
                symbolName: "pin",
                tooltip: "贴图置顶（⌘P）",
                action: { editorState.onPin?() }
            )

            ToolbarIconButton(
                symbolName: "square.and.arrow.down",
                tooltip: "保存（⌘S）",
                action: { editorState.onSave?() }
            )

            ToolbarIconButton(
                symbolName: "square.and.pencil",
                tooltip: "另存为…（可选 PNG / JPEG / WebP / TIFF）",
                action: { editorState.onSaveAs?() }
            )

            ToolbarIconButton(
                symbolName: "xmark",
                tooltip: "取消（Esc）",
                tint: .secondary,
                action: { editorState.onCancel?() }
            )

            ConfirmButton(
                title: editorState.confirmButtonTitle,
                action: { editorState.onConfirm?() }
            )
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .modifier(MacOSFloatingSurface(cornerRadius: 12))
    }
}

// MARK: - 二级面板路由（美化面板 / 标注样式栏）

private struct SecondaryPanelContainer: View {

    @Bindable var editorState: EditorState

    var body: some View {
        if editorState.isBeautifyPanelOpen {
            BeautifyOptionsBar(editorState: editorState)
        } else {
            StyleOptionsBar(editorState: editorState)
        }
    }
}

// MARK: - macOS 外观美化二级栏（100% 实时 GPU 预览）

private struct BeautifyOptionsBar: View {

    @Bindable var editorState: EditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // 第一行：总开关 + 标题栏 + 深浅 + 阴影 + 设为默认
            HStack(spacing: 8) {
                Toggle(
                    isOn: Binding(
                        get: { editorState.beautify.isEnabled },
                        set: { enabled in editorState.updateBeautify { $0.isEnabled = enabled } }
                    )
                ) {
                    Text("macOS 外观")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .toggleStyle(.switch)
                .controlSize(.mini)

                if editorState.beautify.isEnabled {
                    ToolbarDivider()

                    HStack(spacing: 4) {
                        CompactChipButton(
                            title: "标题栏",
                            symbol: "macwindow.badge.plus",
                            isSelected: editorState.beautify.showWindowHeader,
                            action: {
                                editorState.updateBeautify { $0.showWindowHeader.toggle() }
                            }
                        )

                        if editorState.beautify.showWindowHeader {
                            CompactChipButton(
                                title: editorState.beautify.darkWindowHeader ? "深色" : "浅色",
                                symbol: editorState.beautify.darkWindowHeader ? "moon.fill" : "sun.max.fill",
                                isSelected: editorState.beautify.darkWindowHeader,
                                action: {
                                    editorState.updateBeautify { $0.darkWindowHeader.toggle() }
                                }
                            )
                        }

                        CompactChipButton(
                            title: "投影",
                            symbol: "shadow",
                            isSelected: editorState.beautify.shadowEnabled,
                            action: {
                                editorState.updateBeautify { $0.shadowEnabled.toggle() }
                            }
                        )
                    }

                    ToolbarDivider()

                    CompactChipButton(
                        title: editorState.didSaveBeautifyDefault ? "已存默认" : "设为默认",
                        symbol: editorState.didSaveBeautifyDefault ? "checkmark" : "star",
                        isSelected: editorState.didSaveBeautifyDefault,
                        action: {
                            editorState.onSaveBeautifyDefault?()
                        }
                    )
                }
            }

            // 第二行：6 款壁纸预设 + 留白布局 + 圆角档位（每项点击即刻实时预览）
            if editorState.beautify.isEnabled {
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        ForEach(BeautifyBackgroundPreset.allCases) { preset in
                            let isSelected = editorState.beautify.background == preset
                            Button {
                                editorState.updateBeautify { $0.background = preset }
                            } label: {
                                ZStack {
                                    BackgroundPresetSwatch(preset: preset)
                                        .frame(width: 17, height: 17)
                                    if isSelected {
                                        Circle()
                                            .strokeBorder(Color.accentColor, lineWidth: 2)
                                            .frame(width: 22, height: 22)
                                    }
                                }
                                .frame(width: 22, height: 22)
                                .contentShape(Circle())
                            }
                            .buttonStyle(PressableButtonStyle())
                            .help("壁纸：\(preset.title)")
                        }
                    }

                    ToolbarDivider()

                    HStack(spacing: 3) {
                        ForEach(BeautifyConfig.paddingPresets, id: \.value) { preset in
                            let isSelected = abs(editorState.beautify.padding - preset.value) < 1
                            Button {
                                editorState.updateBeautify { $0.padding = preset.value }
                            } label: {
                                Text(preset.label)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? .white : .primary)
                                    .padding(.horizontal, 6)
                                    .frame(height: 22)
                                    .background(
                                        isSelected ? Color.accentColor : .primary.opacity(0.08),
                                        in: .rect(cornerRadius: 6)
                                    )
                            }
                            .buttonStyle(PressableButtonStyle())
                            .help("外边距 \(Int(preset.value)) pt")
                        }
                    }

                    ToolbarDivider()

                    HStack(spacing: 3) {
                        ForEach(BeautifyConfig.cornerRadiusPresets, id: \.value) { preset in
                            let isSelected = abs(editorState.beautify.cornerRadius - preset.value) < 1
                            Button {
                                editorState.updateBeautify { $0.cornerRadius = preset.value }
                            } label: {
                                Text(preset.label)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? .white : .primary)
                                    .padding(.horizontal, 6)
                                    .frame(height: 22)
                                    .background(
                                        isSelected ? Color.accentColor : .primary.opacity(0.08),
                                        in: .rect(cornerRadius: 6)
                                    )
                            }
                            .buttonStyle(PressableButtonStyle())
                            .help("圆角 \(Int(preset.value)) pt")
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .modifier(MacOSFloatingSurface(cornerRadius: 11))
    }
}

private struct BackgroundPresetSwatch: View {
    let preset: BeautifyBackgroundPreset

    var body: some View {
        if preset == .transparent {
            Circle()
                .fill(.primary.opacity(0.08))
                .overlay {
                    Image(systemName: "checkerboard.rectangle")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.secondary)
                }
                .overlay {
                    Circle().strokeBorder(.primary.opacity(0.24), lineWidth: 0.75)
                }
        } else {
            Circle()
                .fill(
                    LinearGradient(
                        colors: preset.gradientColors.map(\.swiftUIColor),
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay {
                    Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.75)
                }
        }
    }
}

// MARK: - 标注二级样式栏

private struct StyleOptionsBar: View {

    @Bindable var editorState: EditorState

    var body: some View {
        if let kind = editorState.effectiveStyleKind {
            HStack(spacing: 10) {
                if kind.supportsLineWidth {
                    LineWidthSelector(
                        selectedWidth: editorState.style.lineWidth,
                        onSelect: editorState.updateLineWidth
                    )
                }

                if kind.supportsFillToggle {
                    ToolbarDivider()
                    CompactChipButton(
                        title: editorState.style.isFilled ? "填充" : "描边",
                        symbol: editorState.style.isFilled ? "square.fill" : "square",
                        isSelected: editorState.style.isFilled,
                        action: { editorState.updateFilled(!editorState.style.isFilled) }
                    )
                }

                if kind.supportsFontSize {
                    FontSizeSelector(
                        selectedSize: editorState.style.fontSize,
                        onSelect: editorState.updateFontSize
                    )

                    ToolbarDivider()

                    TextBackgroundSelector(
                        selected: editorState.style.textBackground,
                        onSelect: editorState.updateTextBackground
                    )
                }

                if kind.supportsMosaicOptions {
                    MosaicOptionsSelector(
                        mode: editorState.style.mosaicMode,
                        intensity: editorState.style.mosaicIntensity,
                        onSelectMode: editorState.updateMosaicMode,
                        onChangeIntensity: editorState.updateMosaicIntensity
                    )
                }

                if (kind.supportsLineWidth || kind.supportsFontSize) && kind.supportsColor {
                    ToolbarDivider()
                }

                if kind.supportsColor {
                    ColorPaletteSelector(
                        selectedColor: editorState.style.color,
                        onSelect: editorState.updateColor
                    )
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .modifier(MacOSFloatingSurface(cornerRadius: 11))
        }
    }
}

// MARK: - 精致交互子控件

private struct ToolbarIconButton: View {
    let symbolName: String
    let tooltip: String
    var isSelected: Bool = false
    var isEnabled: Bool = true
    var hasAccentDot: Bool = false
    var tint: Color = .primary
    /// 传入时选中背景参与跨按钮滑动动画
    var selectionNamespace: Namespace.ID? = nil
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: symbolName)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                    .frame(width: 28, height: 28)
                    .foregroundStyle(isSelected ? .white : tint)
                    .background { background }

                if hasAccentDot {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 5.5, height: 5.5)
                        .offset(x: -3, y: 3)
                }
            }
            .contentShape(.rect(cornerRadius: 7))
        }
        .buttonStyle(PressableButtonStyle(pressedScale: 0.86))
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.34)
        // 系统 .help 要悬停约 1 秒才弹，且在这套无边框浮层窗口上经常不出现；
        // 改用自定义悬停标签，鼠标一进入就显示工具名与快捷键。
        .accessibilityLabel(tooltip)
        .onHover { hovering in
            isHovered = hovering
        }
        .animation(.easeOut(duration: 0.1), value: isHovered)
        .overlay(alignment: .top) {
            if isHovered && isEnabled {
                Text(tooltip)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.black.opacity(0.88))
                    }
                    // 浮在工具条上方，不遮挡按钮本身；标签不吃鼠标，避免移入时抖动
                    .offset(y: -34)
                    .allowsHitTesting(false)
                    .transition(.opacity.animation(.easeOut(duration: 0.12)))
            }
        }
    }

    @ViewBuilder
    private var background: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        if isSelected {
            if let selectionNamespace {
                shape.fill(Color.accentColor)
                    .matchedGeometryEffect(id: "activeToolHighlight", in: selectionNamespace)
            } else {
                shape.fill(Color.accentColor)
            }
        } else if isHovered && isEnabled {
            shape.fill(.primary.opacity(0.10))
        }
    }
}

private struct CompactChipButton: View {
    let title: String
    let symbol: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
            }
            .foregroundStyle(isSelected ? .white : .primary)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(
                isSelected ? Color.accentColor : .primary.opacity(0.08),
                in: .rect(cornerRadius: 6)
            )
            .contentShape(.rect(cornerRadius: 6))
        }
        .buttonStyle(PressableButtonStyle())
    }
}

/// 主操作按钮：系统强调色实心按钮 + 回车键提示，一眼可知“回车即完成”
private struct ConfirmButton: View {
    let title: String
    let action: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Image(systemName: "return")
                    .font(.system(size: 9.5, weight: .bold))
                    .frame(width: 17, height: 15)
                    .background(.white.opacity(0.22), in: .rect(cornerRadius: 4, style: .continuous))
            }
            .foregroundStyle(.white)
            .padding(.leading, 11)
            .padding(.trailing, 6)
            .frame(height: 28)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.accentColor)
                    .overlay {
                        // 顶部一层极淡高光，让实心按钮有微妙的立体感
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [.white.opacity(isHovered ? 0.22 : 0.14), .clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
            }
            .shadow(color: Color.accentColor.opacity(isHovered ? 0.45 : 0.25), radius: isHovered ? 6 : 3, y: 1)
            .contentShape(.rect(cornerRadius: 7))
        }
        .buttonStyle(PressableButtonStyle(pressedScale: 0.94))
        .help("\(title)并完成（回车 / ⌘C）")
        .onHover { hovering in
            isHovered = hovering
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

private struct ToolbarDivider: View {
    var body: some View {
        Rectangle()
            .fill(.primary.opacity(0.15))
            .frame(width: 1, height: 18)
            .padding(.horizontal, 2)
    }
}

private struct ColorPaletteSelector: View {
    let selectedColor: AnnotationColor
    let onSelect: (AnnotationColor) -> Void

    var body: some View {
        HStack(spacing: 5) {
            ForEach(AnnotationColor.palette, id: \.self) { color in
                let isSelected = color == selectedColor
                Button {
                    onSelect(color)
                } label: {
                    ZStack {
                        Circle()
                            .fill(color.swiftUIColor)
                            .frame(width: 16, height: 16)
                            .overlay {
                                Circle()
                                    .strokeBorder(.primary.opacity(0.22), lineWidth: 0.75)
                            }
                        if isSelected {
                            Circle()
                                .strokeBorder(Color.accentColor, lineWidth: 2)
                                .frame(width: 21, height: 21)
                        }
                    }
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle())
                .help(color.hexString)
            }
        }
    }
}

private struct LineWidthSelector: View {
    let selectedWidth: CGFloat
    let onSelect: (CGFloat) -> Void

    var body: some View {
        HStack(spacing: 5) {
            ForEach(AnnotationStyle.lineWidthPresets, id: \.self) { preset in
                let isSelected = abs(preset - selectedWidth) < 0.75
                let dotDiameter = min(13, max(4, preset + 2.5))
                Button {
                    onSelect(preset)
                } label: {
                    ZStack {
                        Circle()
                            .fill(isSelected ? Color.accentColor.opacity(0.18) : .clear)
                            .frame(width: 22, height: 22)
                        Circle()
                            .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.78))
                            .frame(width: dotDiameter, height: dotDiameter)
                    }
                    .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle())
                .help("线条粗细 \(preset.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(preset))" : String(format: "%.1f", preset))pt（支持滚轮微调）")
            }
        }
    }
}

private struct FontSizeSelector: View {
    let selectedSize: CGFloat
    let onSelect: (CGFloat) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(AnnotationStyle.fontSizePresets, id: \.self) { size in
                let isSelected = abs(size - selectedSize) < 1.0
                Button {
                    onSelect(size)
                } label: {
                    Text("\(Int(size))")
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium, design: .rounded))
                        .foregroundStyle(isSelected ? .white : .primary)
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .background(
                            isSelected ? Color.accentColor : .primary.opacity(0.08),
                            in: .rect(cornerRadius: 6)
                        )
                }
                .buttonStyle(PressableButtonStyle())
                .help("字号 \(Int(size))pt（支持滚轮微调）")
            }
        }
    }
}

private struct TextBackgroundSelector: View {
    let selected: TextBackgroundStyle
    let onSelect: (TextBackgroundStyle) -> Void

    var body: some View {
        HStack(spacing: 3) {
            ForEach(TextBackgroundStyle.allCases) { style in
                let isSelected = style == selected
                Button {
                    onSelect(style)
                } label: {
                    Text(style.title)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .white : .primary)
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .background(
                            isSelected ? Color.accentColor : .primary.opacity(0.08),
                            in: .rect(cornerRadius: 6)
                        )
                }
                .buttonStyle(PressableButtonStyle())
            }
        }
    }
}

private struct MosaicOptionsSelector: View {
    let mode: MosaicMode
    let intensity: Double
    let onSelectMode: (MosaicMode) -> Void
    let onChangeIntensity: (Double) -> Void

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 3) {
                ForEach(MosaicMode.allCases) { item in
                    let isSelected = item == mode
                    Button {
                        onSelectMode(item)
                    } label: {
                        Text(item.title)
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? .white : .primary)
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .background(
                                isSelected ? Color.accentColor : .primary.opacity(0.08),
                                in: .rect(cornerRadius: 6)
                            )
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }

            if mode != .solidRedact {
                ToolbarDivider()

                HStack(spacing: 6) {
                    Text("强度")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { intensity },
                            set: { onChangeIntensity($0) }
                        ),
                        in: 1.0...5.0,
                        step: 0.5
                    )
                    .controlSize(.small)
                    .frame(width: 82)
                }
            }
        }
    }
}
