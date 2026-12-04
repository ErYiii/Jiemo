import AppKit
import SwiftUI

/// 截图历史面板（FR-013）
///
/// 列出本地保存的最近截图，提供标注、贴图、复制、保存、删除与清空入口。
/// 复用 CaptureCoordinator 的既有链路，不另起导出实现。
@MainActor
struct HistoryWindow: View {

    let store: CaptureHistoryStore
    let onAnnotate: (HistoryEntry) -> Void
    let onPin: (HistoryEntry) -> Void
    let onCopy: (HistoryEntry) -> Void
    let onSave: (HistoryEntry) -> Void

    @State private var selectedID: UUID?
    @State private var showingClearConfirm = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("截图历史")
                    .font(.headline)
                Spacer()
                Text("\(store.count) 张")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("清空") {
                    showingClearConfirm = true
                }
                .disabled(store.count == 0)
                .confirmationDialog("确定清空全部截图历史？", isPresented: $showingClearConfirm) {
                    Button("清空", role: .destructive) { store.clearAll() }
                    Button("取消", role: .cancel) {}
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            if store.allEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 32))
                        .foregroundStyle(.tertiary)
                    Text("还没有截图历史")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("完成截图后会自动保存到本地历史")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(store.allEntries) { entry in
                            HistoryRow(
                                entry: entry,
                                thumbnail: thumbnail(for: entry),
                                isSelected: selectedID == entry.id,
                                onSelect: { selectedID = entry.id },
                                onAnnotate: { onAnnotate(entry) },
                                onPin: { onPin(entry) },
                                onCopy: { onCopy(entry) },
                                onSave: { onSave(entry) },
                                onDelete: { store.remove(id: entry.id) }
                            )
                        }
                    }
                    .padding(12)
                }
            }
        }
        .frame(width: 460, height: 520)
    }

    /// 缩略图从本地 PNG 解码；失败时显示占位
    private func thumbnail(for entry: HistoryEntry) -> NSImage? {
        guard let data = store.imageData(for: entry) else { return nil }
        return NSImage(data: data)
    }
}

private struct HistoryRow: View {
    let entry: HistoryEntry
    let thumbnail: NSImage?
    let isSelected: Bool
    let onSelect: () -> Void
    let onAnnotate: () -> Void
    let onPin: () -> Void
    let onCopy: () -> Void
    let onSave: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "photo")
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: 76, height: 52)
            .background(Color.secondary.opacity(0.08))
            .cornerRadius(6)

            VStack(alignment: .leading, spacing: 4) {
                Text(Self.dateFormatter.string(from: entry.createdAt))
                    .font(.subheadline)
                Text("\(entry.pixelWidth) × \(entry.pixelHeight) px\(entry.isLongCapture ? " · 长截图" : "")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button("标注", action: onAnnotate)
                    Button("贴图", action: onPin)
                    Button("复制", action: onCopy)
                    Button("保存", action: onSave)
                    Button("删除", role: .destructive, action: onDelete)
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            Spacer()
        }
        .padding(10)
        .background(isSelected ? Color.accentColor.opacity(0.10) : Color.clear)
        .cornerRadius(8)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .medium
        return f
    }()
}
