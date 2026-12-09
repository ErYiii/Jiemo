import AppKit
import CoreGraphics
import Foundation
import SwiftUI

/// 标注工具类型
enum AnnotationKind: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case rect
    case ellipse
    case arrow
    case pen
    case highlight
    case text
    case mosaic
    case counter
    case spotlight
    case line
    case eraser
    case watermark

    var id: String { rawValue }

    /// 中文展示名
    var title: String {
        switch self {
        case .rect: return "矩形"
        case .ellipse: return "椭圆"
        case .arrow: return "箭头"
        case .pen: return "画笔"
        case .highlight: return "高亮笔"
        case .text: return "文字"
        case .mosaic: return "打码"
        case .counter: return "序号"
        case .spotlight: return "聚光灯"
        case .line: return "直线"
        case .eraser: return "橡皮擦"
        case .watermark: return "水印"
        }
    }

    /// 字母单键快捷键
    var shortcutKey: String {
        switch self {
        case .rect: return "R"
        case .ellipse: return "O"
        case .arrow: return "A"
        case .pen: return "P"
        case .highlight: return "H"
        case .text: return "T"
        case .mosaic: return "M"
        case .counter: return "N"
        case .spotlight: return "S"
        case .line: return "I"
        case .eraser: return "E"
        case .watermark: return "W"
        }
    }

    /// 对应数字键快捷切换（1 ~ 9）
    var digitShortcut: String {
        switch self {
        case .rect: return "1"
        case .ellipse: return "2"
        case .arrow: return "3"
        case .pen: return "4"
        case .highlight: return "5"
        case .text: return "6"
        case .mosaic: return "7"
        case .counter: return "8"
        case .spotlight: return "9"
        // 1~9 已分配给原有九种工具，新工具只用字母键
        case .line, .eraser, .watermark: return ""
        }
    }

    /// 工具栏图标（SF Symbols）
    var symbolName: String {
        switch self {
        case .rect: return "rectangle"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .pen: return "scribble.variable"
        case .highlight: return "highlighter"
        // 不用 textformat：中文系统下它会被替换成「格式」二字，容易误认为格式工具
        case .text: return "character.cursor.ibeam"
        case .mosaic: return "checkerboard.rectangle"
        case .counter: return "1.circle"
        case .spotlight: return "light.max"
        case .line: return "line.diagonal"
        case .eraser: return "eraser"
        case .watermark: return "water.waves"
        }
    }

    /// 是否支持颜色选择
    var supportsColor: Bool {
        switch self {
        case .mosaic, .spotlight, .eraser: return false
        default: return true
        }
    }

    /// 是否支持线宽选择
    var supportsLineWidth: Bool {
        switch self {
        case .rect, .ellipse, .arrow, .pen, .highlight, .line: return true
        default: return false
        }
    }

    /// 是否支持描边 / 半透明填充切换
    var supportsFillToggle: Bool {
        self == .rect || self == .ellipse
    }

    /// 是否支持字号与文字底框样式选择
    var supportsFontSize: Bool {
        self == .text || self == .watermark
    }

    /// 是否支持打码选项
    var supportsMosaicOptions: Bool {
        self == .mosaic
    }

    /// 按键字符反查对应工具（同时兼容字母键与数字键 1~9）
    static func fromShortcut(_ character: String) -> AnnotationKind? {
        let upper = character.uppercased()
        // 空字符串必须直接返回 nil：新工具的 digitShortcut 为空串，
        // 否则 "" == "" 会误命中直线 / 橡皮擦。
        guard !upper.isEmpty else { return nil }
        return Self.allCases.first { $0.shortcutKey == upper || $0.digitShortcut == upper }
    }
}

/// 打码效果模式（满足日常分享与安全防还原双场景）
enum MosaicMode: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case pixelate
    case gaussianBlur
    case solidRedact

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pixelate: return "马赛克"
        case .gaussianBlur: return "模糊"
        case .solidRedact: return "安全遮挡"
        }
    }
}

/// 文字批注背景样式
enum TextBackgroundStyle: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    /// 纯文字 + 柔和可读性阴影
    case none
    /// 高对比实色圆角标签（自动适配黑白字色）
    case solidBadge
    /// 半透明深色磨砂卡片（浅深背景皆清晰）
    case frostedCard

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "纯文字"
        case .solidBadge: return "色块标签"
        case .frostedCard: return "磨砂底卡"
        }
    }

    var symbolName: String {
        switch self {
        case .none: return "character"
        case .solidBadge: return "capsule.fill"
        case .frostedCard: return "rectangle.fill"
        }
    }
}

/// macOS 截图外观美化背景预设
enum BeautifyBackgroundPreset: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case transparent
    case sonomaSunset
    case auroraMist
    case midnightOcean
    case inkSlate
    case warmSand

    var id: String { rawValue }

    var title: String {
        switch self {
        case .transparent: return "纯净透明"
        case .sonomaSunset: return "霞光"
        case .auroraMist: return "极光"
        case .midnightOcean: return "暮蓝"
        case .inkSlate: return "松墨"
        case .warmSand: return "暖砂"
        }
    }

    /// 渐变色起止点（sRGB）
    var gradientColors: [AnnotationColor] {
        switch self {
        case .transparent:
            return []
        case .sonomaSunset:
            return [
                AnnotationColor(hex: "#FF6B6B"),
                AnnotationColor(hex: "#FF9F43"),
                AnnotationColor(hex: "#5F27CD")
            ]
        case .auroraMist:
            return [
                AnnotationColor(hex: "#4FACFE"),
                AnnotationColor(hex: "#00F2FE"),
                AnnotationColor(hex: "#43E97B")
            ]
        case .midnightOcean:
            return [
                AnnotationColor(hex: "#1E3C72"),
                AnnotationColor(hex: "#2A5298"),
                AnnotationColor(hex: "#6B73FF")
            ]
        case .inkSlate:
            return [
                AnnotationColor(hex: "#232526"),
                AnnotationColor(hex: "#414345")
            ]
        case .warmSand:
            return [
                AnnotationColor(hex: "#F6D365"),
                AnnotationColor(hex: "#FDA085")
            ]
        }
    }
}

/// macOS 现代截图外观美化配置（原地开关，实时预览，无损导出）
struct BeautifyConfig: Equatable, Hashable, Sendable {
    /// 是否启用 macOS 外观美化
    var isEnabled: Bool = false
    /// 背景壁纸渐变预设
    var background: BeautifyBackgroundPreset = .midnightOcean
    /// 是否套用 macOS 原生红黄绿窗口标题栏
    var showWindowHeader: Bool = true
    /// 窗口标题栏风格（浅色 / 深色）
    var darkWindowHeader: Bool = false
    /// 是否启用真实悬浮投影
    var shadowEnabled: Bool = true
    /// 截图内容圆角（pt）
    var cornerRadius: CGFloat = 12.0
    /// 背景画布留白内边距（pt）
    var padding: CGFloat = 32.0
    /// macOS 窗口标题栏高度（pt）
    static let windowHeaderHeight: CGFloat = 28.0

    /// 留白内边距预设档位
    static let paddingPresets: [(label: String, value: CGFloat)] = [
        ("无", 0),
        ("紧凑", 16),
        ("标准", 32),
        ("展陈", 52)
    ]

    /// 圆角预设档位
    static let cornerRadiusPresets: [(label: String, value: CGFloat)] = [
        ("直角", 0),
        ("适中", 12),
        ("圆润", 20)
    ]

    /// 启用的标题栏高度（未开启外观或未开启标题栏时为 0）
    var effectiveHeaderHeight: CGFloat {
        (isEnabled && showWindowHeader) ? Self.windowHeaderHeight : 0
    }

    /// 启用的画布外边距（未开启外观时为 0）
    var effectivePadding: CGFloat {
        isEnabled ? max(0, padding) : 0
    }

    /// 启用的圆角半径（未开启外观时为 0）
    var effectiveCornerRadius: CGFloat {
        isEnabled ? max(0, cornerRadius) : 0
    }

    /// 计算屏幕顶左坐标系中的窗口卡片区域（含标题栏）
    func cardRect(for selection: CGRect) -> CGRect {
        let sel = selection.standardized
        let headerH = effectiveHeaderHeight
        return CGRect(
            x: sel.minX,
            y: sel.minY - headerH,
            width: sel.width,
            height: sel.height + headerH
        )
    }

    /// 计算屏幕顶左坐标系中的完整美化预览外框（卡片外扩留白内边距）
    func previewFrameRect(for selection: CGRect) -> CGRect {
        let card = cardRect(for: selection)
        let pad = effectivePadding
        return card.insetBy(dx: -pad, dy: -pad)
    }

    /// 计算最终成品画布的逻辑尺寸（pt）
    func finalCanvasSize(for selectionSize: CGSize) -> CGSize {
        guard isEnabled else { return selectionSize }
        return CGSize(
            width: selectionSize.width + effectivePadding * 2,
            height: selectionSize.height + effectiveHeaderHeight + effectivePadding * 2
        )
    }
}

/// 纯值类型 RGBA 颜色模型（完全 Sendable，便于快照撤销、持久化与多端渲染）
struct AnnotationColor: Equatable, Hashable, Sendable, Codable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
        self.alpha = min(max(alpha, 0), 1)
    }

    /// 从 `#RRGGBB` 构造颜色
    init(hex: String, alpha: Double = 1.0) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        var rgbValue: UInt64 = 0
        if cleaned.count == 6, Scanner(string: cleaned).scanHexInt64(&rgbValue) {
            self.red = Double((rgbValue & 0xFF0000) >> 16) / 255.0
            self.green = Double((rgbValue & 0x00FF00) >> 8) / 255.0
            self.blue = Double(rgbValue & 0x0000FF) / 255.0
        } else {
            self.red = 1.0
            self.green = 0.23
            self.blue = 0.19
        }
        self.alpha = min(max(alpha, 0), 1)
    }

    var hexString: String {
        let r = Int((red * 255.0).rounded())
        let g = Int((green * 255.0).rounded())
        let b = Int((blue * 255.0).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    /// 感知亮度（0 ~ 1），用于自动匹配高对比文字颜色
    var relativeLuminance: Double {
        0.299 * red + 0.587 * green + 0.114 * blue
    }

    var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    func withAlpha(_ newAlpha: Double) -> AnnotationColor {
        AnnotationColor(red: red, green: green, blue: blue, alpha: newAlpha)
    }

    /// 专业精选 8 色调色板（兼顾浅色与深色屏幕背景的可读性）
    static let palette: [AnnotationColor] = [
        AnnotationColor(hex: "#FF3B30"), // 朱红（默认主标色）
        AnnotationColor(hex: "#FF9500"), // 明橙
        AnnotationColor(hex: "#FFCC00"), // 琥珀黄（高亮笔首选）
        AnnotationColor(hex: "#34C759"), // 翠绿
        AnnotationColor(hex: "#007AFF"), // 晴蓝
        AnnotationColor(hex: "#AF52DE"), // 紫罗兰
        AnnotationColor(hex: "#FFFFFF"), // 纯白
        AnnotationColor(hex: "#1C1C1E")  // 墨黑
    ]

    static let defaultRed = palette[0]
    static let defaultHighlightYellow = palette[2]
}

/// 标注样式（颜色、粗细、填充态、字号、文字背景、打码模式与强度）
struct AnnotationStyle: Equatable, Hashable, Sendable {
    var color: AnnotationColor = .defaultRed
    var lineWidth: CGFloat = 3.0
    /// 矩形 / 椭圆是否启用柔和半透明填充
    var isFilled: Bool = false
    var fontSize: CGFloat = 18.0
    var textBackground: TextBackgroundStyle = .none
    var mosaicMode: MosaicMode = .pixelate
    /// 打码强度：1.0（轻度）~ 5.0（重度）
    var mosaicIntensity: Double = 3.0

    /// 推荐预设线宽档位（细 / 中 / 粗 / 特粗）
    static let lineWidthPresets: [CGFloat] = [2.0, 3.5, 6.0, 9.0]
    /// 推荐预设字号档位
    static let fontSizePresets: [CGFloat] = [14.0, 18.0, 24.0, 32.0]
}

/// 单条标注模型（值类型，所有坐标均为选区内点坐标 pt，原点为选区左上角）
struct Annotation: Identifiable, Equatable, Sendable {
    let id: UUID
    var kind: AnnotationKind
    /// 包围盒（选区左上角为原点，单位 pt）
    var frame: CGRect
    /// 路径或端点集合：箭头为 `[起点, 终点]`，画笔/高亮笔为手绘点列
    var points: [CGPoint]
    var style: AnnotationStyle
    var text: String?
    var number: Int?

    init(
        id: UUID = UUID(),
        kind: AnnotationKind,
        frame: CGRect = .zero,
        points: [CGPoint] = [],
        style: AnnotationStyle = AnnotationStyle(),
        text: String? = nil,
        number: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.frame = frame.standardized
        self.points = points
        self.style = style
        self.text = text
        self.number = number
    }

    /// 计算用于渲染选中框与命中测试的有效包围盒
    var effectiveBounds: CGRect {
        switch kind {
        case .arrow, .pen, .highlight, .line:
            if !points.isEmpty {
                return GeometryHelpers.boundingBox(of: points)
            }
            return frame.standardized
        case .counter:
            let radius = Self.counterRadius
            return CGRect(
                x: frame.midX - radius,
                y: frame.midY - radius,
                width: radius * 2,
                height: radius * 2
            )
        default:
            return frame.standardized
        }
    }

    /// 序号圆徽章默认半径（pt）
    static let counterRadius: CGFloat = 14.0

    /// 整体平移标注
    func translated(dx: CGFloat, dy: CGFloat) -> Annotation {
        var copy = self
        copy.frame = frame.offsetBy(dx: dx, dy: dy)
        if !points.isEmpty {
            copy.points = points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        }
        return copy
    }

    /// 复制生成带新 ID 并轻微偏移的副本（用于 ⌘D 快速复用标注）
    func duplicated(offset: CGVector = CGVector(dx: 16, dy: 16)) -> Annotation {
        let moved = translated(dx: offset.dx, dy: offset.dy)
        return Annotation(
            id: UUID(),
            kind: moved.kind,
            frame: moved.frame,
            points: moved.points,
            style: moved.style,
            text: moved.text,
            number: nil
        )
    }

    /// 将标注从旧包围盒线性缩放到新包围盒（支持矢量路径、文字字号与矩形同步缩放）
    func scaled(to newFrame: CGRect) -> Annotation {
        var copy = self
        let target = newFrame.standardized
        let old = effectiveBounds
        copy.frame = target

        if kind == .text, old.height > 1 {
            // 拖拽文字四角时按高度比例同步调整字号并重算 CoreText 包围盒，避免缩小丢字或放大变空壳
            let ratio = target.height / old.height
            let scaledFont = min(64.0, max(11.0, (style.fontSize * ratio).rounded()))
            copy.style.fontSize = scaledFont
            if let text = copy.text, !text.isEmpty {
                let measured = AnnotationRenderer.measureTextSize(
                    text: text,
                    fontSize: scaledFont,
                    maxWidth: max(target.width, 40)
                )
                copy.frame = CGRect(
                    origin: target.origin,
                    size: CGSize(width: max(target.width, measured.width), height: max(target.height, measured.height))
                )
            }
        } else if !points.isEmpty {
            let scaleX = old.width > 0.001 ? target.width / old.width : 1.0
            let scaleY = old.height > 0.001 ? target.height / old.height : 1.0
            copy.points = points.map { pt in
                CGPoint(
                    x: target.minX + (pt.x - old.minX) * scaleX,
                    y: target.minY + (pt.y - old.minY) * scaleY
                )
            }
        }
        return copy
    }

    /// 更新箭头的起点（index == 0）或终点（index == 1）
    func movingArrowEndpoint(index: Int, to point: CGPoint, snap45: Bool = false) -> Annotation {
        guard kind == .arrow, points.count >= 2, index == 0 || index == 1 else { return self }
        var copy = self
        let otherIndex = index == 0 ? 1 : 0
        let fixedPoint = points[otherIndex]
        let finalPoint = snap45
            ? GeometryHelpers.snapEndpointTo45Degrees(from: fixedPoint, to: point)
            : point
        copy.points[index] = finalPoint
        copy.frame = GeometryHelpers.boundingBox(of: copy.points)
        return copy
    }
}

/// 一次截图会话内的完整标注文档（值类型，供撤销快照与渲染共用）
struct AnnotationDocument: Equatable, Sendable {
    /// 屏幕顶左坐标系中的选区矩形（单位 pt）
    var selection: CGRect
    /// 按添加先后排序的标注列表
    var items: [Annotation]
    /// macOS 外观美化配置（随文档同步撤销与导出）
    var beautify: BeautifyConfig

    init(
        selection: CGRect = .zero,
        items: [Annotation] = [],
        beautify: BeautifyConfig = BeautifyConfig()
    ) {
        self.selection = selection.standardized
        self.items = items
        self.beautify = beautify
    }

    /// 计算下一个待插入序号的编号（从 1 开始连续递增）
    func nextCounterNumber() -> Int {
        let count = items.filter { $0.kind == .counter }.count
        return count + 1
    }

    /// 添加标注；若为序号则自动赋递增编号
    mutating func append(_ annotation: Annotation) {
        var item = annotation
        if item.kind == .counter && item.number == nil {
            item.number = nextCounterNumber()
        }
        items.append(item)
    }

    /// 按 ID 更新标注
    @discardableResult
    mutating func update(_ annotation: Annotation) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == annotation.id }) else {
            return false
        }
        items[index] = annotation
        return true
    }

    /// 复制指定 ID 的标注并返回新创建的标注 ID（序号自动顺延递增）
    @discardableResult
    mutating func duplicate(id: UUID, offset: CGVector = CGVector(dx: 16, dy: 16)) -> UUID? {
        guard let existing = items.first(where: { $0.id == id }) else { return nil }
        let copy = existing.duplicated(offset: offset)
        append(copy)
        return copy.id
    }

    /// 按 ID 删除标注；若删除了序号则自动重新顺排剩余序号（①②③）
    @discardableResult
    mutating func remove(id: UUID) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let removed = items.remove(at: index)
        if removed.kind == .counter {
            renumberCounters()
        }
        return true
    }

    /// 对所有序号标注按添加顺序重新从 1 顺排
    mutating func renumberCounters() {
        var current = 1
        for index in items.indices where items[index].kind == .counter {
            items[index].number = current
            current += 1
        }
    }

    /// 当选区发生平移/缩放时同步修正标注在选区内的相对坐标，避免已有标注随选区原点漂移
    mutating func updateSelection(_ newSelection: CGRect) {
        let oldOrigin = selection.origin
        let normalized = newSelection.standardized
        let dx = oldOrigin.x - normalized.origin.x
        let dy = oldOrigin.y - normalized.origin.y
        selection = normalized
        if abs(dx) > 0.001 || abs(dy) > 0.001 {
            items = items.map { $0.translated(dx: dx, dy: dy) }
        }
    }
}
