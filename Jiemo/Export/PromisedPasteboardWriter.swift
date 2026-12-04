import AppKit
import Foundation

/// 剪贴板“先承诺、后交付”
///
/// 回车复制时，合成 + PNG 压缩在后台进行（4K 全屏约 100~140ms）。以前要等压缩完才写剪贴板，
/// 用户手快 ⌘V 会粘贴出**上一张**图。现在确认的瞬间就在剪贴板上登记“有一张 PNG”，
/// 粘贴方真正来取数据时再交付；若此时还没压缩完，就在提供数据的回调里短暂等待结果。
///
/// 压缩完成后若还没有任何 App 来取，就把承诺换成实际数据：这样即使截墨随后退出，剪贴板内容也不会丢。
@MainActor
final class PromisedPasteboardWriter {

    /// 等待压缩结果的上限：超过即放弃交付（正常情况远小于此值）
    nonisolated static let deliveryTimeout: TimeInterval = 3

    private let pasteboard: NSPasteboard
    /// 数据提供者：后台压缩线程完成后**直接**调用它的 `fulfill`，不能绕道主线程——
    /// 粘贴方取数据的回调就在主线程上等待，绕道主线程会互相等待直到超时
    nonisolated let provider = PromisedPNGProvider()
    private var promisedChangeCount: Int = -1

    /// 当前仍挂在剪贴板上的承诺（数据提供者需要被强引用，直到剪贴板不再需要它）
    private static var outstanding: [ObjectIdentifier: PromisedPasteboardWriter] = [:]

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    /// 立即在剪贴板登记一张 PNG（不阻塞，不需要数据）
    func promise() {
        // 先清理已被其它复制覆盖的过期承诺，防止历史大图残留内存
        let currentCount = pasteboard.changeCount
        Self.outstanding = Self.outstanding.filter { $0.value.promisedChangeCount == currentCount }

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.png])
        pasteboard.writeObjects([item])
        promisedChangeCount = pasteboard.changeCount
        provider.onFinished = { [weak self] in
            Task { @MainActor in self?.release() }
        }
        Self.outstanding[ObjectIdentifier(self)] = self
    }

    /// 压缩结束后在主线程收尾；传 nil 表示导出失败（撤下仍属于本次的空承诺）
    ///
    /// 调用前应已在后台线程调用过 `provider.fulfill(_:)`；这里再调用一次只是兜底，重复调用无副作用。
    func finalize(with data: Data?) {
        provider.fulfill(data)
        // 剪贴板已被别人改写：承诺作废，立即释放内存
        guard pasteboard.changeCount == promisedChangeCount else {
            release()
            return
        }
        if let data {
            if !provider.hasDelivered {
                // 还没人来取：直接换成实际数据，截墨退出后剪贴板内容依然有效，且立刻释放持有
                pasteboard.clearContents()
                pasteboard.setData(data, forType: .png)
                release()
            } else {
                // 已被剪贴板工具（Raycast/Paste/Maccy）提前读取过一次：
                // 避免立刻 clearContents 导致剪贴板工具重复入库，延迟 30 秒后落地实数据并释放数十 MB 内存
                let expectedCount = promisedChangeCount
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                    guard let self else { return }
                    if self.pasteboard.changeCount == expectedCount {
                        self.pasteboard.clearContents()
                        self.pasteboard.setData(data, forType: .png)
                    }
                    self.release()
                }
            }
        } else {
            pasteboard.clearContents()
            release()
        }
    }

    private func release() {
        provider.clearStoredData()
        Self.outstanding[ObjectIdentifier(self)] = nil
    }

    /// App 退出前把仍挂着的承诺换成实际数据，保证退出后剪贴板里的截图依然能粘贴
    static func resolveAllBeforeTermination() {
        for writer in outstanding.values {
            guard writer.pasteboard.changeCount == writer.promisedChangeCount,
                  let data = writer.provider.readyData else { continue }
            writer.pasteboard.clearContents()
            writer.pasteboard.setData(data, forType: .png)
        }
        outstanding.removeAll()
    }
}

/// 剪贴板数据提供者：在系统要求数据时交付 PNG（数据未就绪时等待后台压缩完成）
///
/// 回调由 AppKit 在主线程发起；压缩在后台线程进行、不依赖主线程，因此这里的短暂等待不会死锁。
final class PromisedPNGProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {

    private let condition = NSCondition()
    private var isReady = false
    private var data: Data?
    private var delivered = false
    /// 剪贴板不再需要本提供者时回调（内容被替换或清空）
    var onFinished: (@Sendable () -> Void)?

    /// 是否已经有 App 取走过数据
    var hasDelivered: Bool {
        condition.lock()
        defer { condition.unlock() }
        return delivered
    }

    /// 已就绪的数据（未就绪或失败时为 nil）
    var readyData: Data? {
        condition.lock()
        defer { condition.unlock() }
        return isReady ? data : nil
    }

    /// 交付压缩结果（可在任意线程调用；首次调用生效）
    func fulfill(_ data: Data?) {
        condition.lock()
        guard !isReady else {
            condition.unlock()
            return
        }
        self.data = data
        isReady = true
        condition.broadcast()
        condition.unlock()
    }

    func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        condition.lock()
        let deadline = Date().addingTimeInterval(PromisedPasteboardWriter.deliveryTimeout)
        while !isReady {
            if !condition.wait(until: deadline) { break }
        }
        let payload = data
        if payload != nil { delivered = true }
        condition.unlock()
        if let payload {
            item.setData(payload, forType: type)
        }
    }

    /// 释放缓存的大块 PNG 字节
    func clearStoredData() {
        condition.lock()
        data = nil
        condition.unlock()
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        onFinished?()
    }
}
