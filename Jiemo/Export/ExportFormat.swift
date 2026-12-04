import AppKit
import Foundation
import UniformTypeIdentifiers

/// 导出图片格式（FR-009）
///
/// PNG 为默认无损格式，保留透明；JPEG / WebP 为有损格式，透明区域合成白底；
/// TIFF 无损。所有格式共用同一份已合成 CGImage，保证屏幕显示与导出一致（宪法 IV）。
enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case png
    case jpeg
    case webp
    case tiff

    var id: String { rawValue }

    var title: String {
        switch self {
        case .png: return "PNG（无损）"
        case .jpeg: return "JPEG"
        case .webp: return "WebP"
        case .tiff: return "TIFF（无损）"
        }
    }

    /// 默认文件后缀（不含点）
    var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        case .webp: return "webp"
        case .tiff: return "tiff"
        }
    }

    /// 系统统一类型标识，用于 ImageIO 编码与 NSSavePanel 过滤
    var utType: UTType {
        switch self {
        case .png: return .png
        case .jpeg: return .jpeg
        case .webp: return UTType("public.webp") ?? .png
        case .tiff: return .tiff
        }
    }

    /// 是否支持质量档位
    var supportsQuality: Bool {
        self == .jpeg || self == .webp
    }

    /// 是否保留透明通道
    var supportsAlpha: Bool {
        self == .png || self == .webp || self == .tiff
    }

    /// 用户选择有损格式时的透明区域提示
    var transparencyNote: String? {
        supportsAlpha ? nil : "该格式不支持透明，透明区域将合成为白色"
    }

    /// 把用户给出的质量值夹到合法区间（data-model.md: 0.5...1.0）
    static func clampQuality(_ value: Double) -> Double {
        min(max(value, 0.5), 1.0)
    }

    /// 从文件后缀推断格式；无法识别时返回 nil
    static func fromFileExtension(_ ext: String) -> ExportFormat? {
        switch ext.lowercased() {
        case "png": return .png
        case "jpg", "jpeg": return .jpeg
        case "webp": return .webp
        case "tif", "tiff": return .tiff
        default: return nil
        }
    }
}
