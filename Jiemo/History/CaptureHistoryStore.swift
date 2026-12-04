import AppKit
import Foundation
import Observation

/// 一条截图历史记录（data-model.md: HistoryEntry）
struct HistoryEntry: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let createdAt: Date
    let imageFileName: String
    let pixelWidth: Int
    let pixelHeight: Int
    let displayID: UInt32
    let isLongCapture: Bool
}

/// 截图历史本地存储（FR-012 / FR-013 / FR-014）
///
/// 索引用 JSON，图片文件落在 Application Support/Jiemo/History/。
/// 完全本地，不联网；单条失败不影响主截图流程。
@Observable
@MainActor
final class CaptureHistoryStore {

    static let shared = CaptureHistoryStore()

    /// 默认保留最近 50 张（spec.md Assumptions）
    static let defaultLimit = 50

    private let fileManager = FileManager.default
    private let directoryURL: URL
    private let indexURL: URL
    private var entries: [HistoryEntry] = []

    /// 当前条数（供 UI 与测试观察）
    var count: Int { entries.count }

    /// 全部记录，按时间倒序
    var allEntries: [HistoryEntry] { entries }

    init(directoryURL: URL? = nil) {
        let base = directoryURL ?? Self.defaultDirectory()
        self.directoryURL = base
        self.indexURL = base.appendingPathComponent("history-index.json")
        load()
    }

    static func defaultDirectory() -> URL {
        let urls = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        let base = urls.first ?? FileManager.default.homeDirectoryForCurrentUser
        return base
            .appendingPathComponent("Jiemo", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
    }

    /// 图片文件完整路径
    func imageURL(for entry: HistoryEntry) -> URL {
        directoryURL.appendingPathComponent(entry.imageFileName)
    }

    /// 追加一条历史；超出上限时淘汰最旧记录（FR-014）
    ///
    /// - Returns: 新建的记录；写盘失败时返回 nil，但不抛错影响截图主流程
    @discardableResult
    func add(
        pngData: Data,
        pixelSize: CGSize,
        displayID: UInt32,
        isLongCapture: Bool,
        limit: Int = defaultLimit
    ) -> HistoryEntry? {
        let effectiveLimit = max(1, limit)
        let id = UUID()
        let fileName = "\(id.uuidString).png"
        let entry = HistoryEntry(
            id: id,
            createdAt: Date(),
            imageFileName: fileName,
            pixelWidth: Int(pixelSize.width.rounded()),
            pixelHeight: Int(pixelSize.height.rounded()),
            displayID: displayID,
            isLongCapture: isLongCapture
        )
        do {
            try ensureDirectory()
            try pngData.write(to: imageURL(for: entry), options: .atomic)
            entries.insert(entry, at: 0)
            prune(to: effectiveLimit)
            persistIndex()
            return entry
        } catch {
            AppLogger.export.error("写入截图历史失败：\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// 读取指定历史的图片
    func imageData(for entry: HistoryEntry) -> Data? {
        try? Data(contentsOf: imageURL(for: entry))
    }

    /// 删除单条历史及其文件
    func remove(id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let entry = entries.remove(at: index)
        try? fileManager.removeItem(at: imageURL(for: entry))
        persistIndex()
    }

    /// 清空全部历史与文件（FR-013）
    func clearAll() {
        for entry in entries {
            try? fileManager.removeItem(at: imageURL(for: entry))
        }
        entries.removeAll()
        persistIndex()
    }

    /// 启动时清理索引中图片已丢失的记录
    func pruneMissingFiles() {
        let before = entries.count
        entries = entries.filter { entry in
            self.fileManager.fileExists(atPath: self.imageURL(for: entry).path)
        }
        if entries.count != before {
            persistIndex()
            let removed = before - entries.count
            AppLogger.app.info("截图历史清理失效记录：\(removed, privacy: .public) 条")
        }
    }

    // MARK: - 私有

    private func ensureDirectory() throws {
        if !fileManager.fileExists(atPath: directoryURL.path) {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([HistoryEntry].self, from: data) else {
            entries = []
            return
        }
        entries = decoded.sorted { $0.createdAt > $1.createdAt }
        pruneMissingFiles()
    }

    private func prune(to limit: Int) {
        guard entries.count > limit else { return }
        let removed = Array(entries.suffix(from: limit))
        entries = Array(entries.prefix(limit))
        for entry in removed {
            try? fileManager.removeItem(at: imageURL(for: entry))
        }
    }

    private func persistIndex() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? ensureDirectory()
        try? data.write(to: indexURL, options: .atomic)
    }
}
