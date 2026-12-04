import AppKit
import Foundation

/// 一条可恢复的贴图状态（data-model.md: PinnedSnapshot）
struct PinnedSnapshot: Codable, Equatable, Sendable {
    let id: UUID
    let imageFileName: String
    let originX: Double
    let originY: Double
    let width: Double
    let height: Double
    let zoom: Double
    let opacity: Double
    let ignoresMouseEvents: Bool
    let displayID: UInt32

    var origin: CGPoint { CGPoint(x: originX, y: originY) }
    var size: CGSize { CGSize(width: width, height: height) }
}

/// 贴图快照持久化（FR-015）
///
/// 状态量小，用 UserDefaults 存 JSON；图片文件落在 Application Support/Jiemo/Pins/。
/// 恢复时跳过文件已删除或屏幕已不存在的记录。
@MainActor
final class PinPersistenceStore {

    static let shared = PinPersistenceStore()

    private let defaults: UserDefaults
    private let key = "jiemo.pinnedSnapshots"
    private let fileManager = FileManager.default
    private let directoryURL: URL

    private(set) var snapshots: [PinnedSnapshot] = []

    init(defaults: UserDefaults = .standard, directoryURL: URL? = nil) {
        self.defaults = defaults
        let base = directoryURL ?? Self.defaultDirectory()
        self.directoryURL = base
        load()
    }

    static func defaultDirectory() -> URL {
        let urls = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        let base = urls.first ?? FileManager.default.homeDirectoryForCurrentUser
        return base
            .appendingPathComponent("Jiemo", isDirectory: true)
            .appendingPathComponent("Pins", isDirectory: true)
    }

    func imageURL(for snapshot: PinnedSnapshot) -> URL {
        directoryURL.appendingPathComponent(snapshot.imageFileName)
    }

    /// 写入/更新一条贴图快照
    func upsert(_ snapshot: PinnedSnapshot) {
        snapshots.removeAll { $0.id == snapshot.id }
        snapshots.append(snapshot)
        persist()
    }

    /// 移除一条贴图快照
    func remove(id: UUID) {
        snapshots.removeAll { $0.id == id }
        persist()
    }

    /// 保存贴图图片文件；返回相对文件名
    @discardableResult
    func saveImage(_ pngData: Data, id: UUID) -> String? {
        let fileName = "\(id.uuidString).png"
        do {
            if !fileManager.fileExists(atPath: directoryURL.path) {
                try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            }
            try pngData.write(to: imageURL(for: PinnedSnapshot(
                id: id,
                imageFileName: fileName,
                originX: 0, originY: 0, width: 0, height: 0,
                zoom: 1, opacity: 1, ignoresMouseEvents: false, displayID: 0
            )), options: .atomic)
            return fileName
        } catch {
            AppLogger.app.error("保存贴图图片失败：\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// 删除贴图图片文件
    func removeImage(fileName: String) {
        try? fileManager.removeItem(at: directoryURL.appendingPathComponent(fileName))
    }

    /// 清理全部持久化贴图（菜单「关闭全部贴图」时调用）
    func clearAll() {
        for snapshot in snapshots { removeImage(fileName: snapshot.imageFileName) }
        snapshots.removeAll()
        persist()
    }

    /// 过滤掉图片缺失或显示器已不存在的记录
    func validSnapshots() -> [PinnedSnapshot] {
        let activeDisplayIDs = Set(NSScreen.screens.compactMap { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                .map { CGDirectDisplayID($0.uint32Value) }
        })
        return snapshots.filter { snapshot in
            fileManager.fileExists(atPath: imageURL(for: snapshot).path)
                && activeDisplayIDs.contains(snapshot.displayID)
        }
    }

    // MARK: - 私有

    private func load() {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([PinnedSnapshot].self, from: data) else {
            snapshots = []
            return
        }
        snapshots = decoded
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(snapshots) else { return }
        defaults.set(data, forKey: key)
    }
}
