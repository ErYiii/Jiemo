import Foundation

/// 滚动条残留修补：长图右边缘那条窄列按「多帧投票」取干净的像素
///
/// 问题：macOS 浮动滚动条只在滚动时出现在右边缘。新内容在追加的那一帧里，
/// 右边缘可能正好压着滑块，长图上就会留下一段段灰色竖条。
///
/// 思路：同一行内容在视口里会经过很多帧，滑块只会在其中少数几帧压住它。
/// 滑块盖住某一行的帧数占比约为 视口高 /（页面高 + 视口高），页面比视口长时一定不到一半，
/// 所以每一行右边缘取「出现次数最多」的样子，就是没有滑块的样子。
///
/// 例外一是第一屏：页面开头的行一开始就在视口上部，滑块刚开始滚动时也在轨道顶部，
/// 它们离开视口前只经过两三帧，多数是脏的。但首帧是在开始滚动之前截的，浮动滚动条还没出现
/// （框选本身就要一两秒，之前的滚动条早已淡出），所以首帧的样子直接作为可信样本。
///
/// 例外二是最后一屏：滚到底时滑块一直停在轨道底部，多数票反而是脏的。
/// 但停下来后滚动条会淡出，淡出过程中的帧（位移为 0）最后一帧是干净的，
/// 所以最后一屏的行在「最后一帧是静止帧」时取最后一帧的样子。
///
/// 常显滚动条（非浮动）时轨道始终存在、只有滑块在动，投票结果是「只有轨道没有滑块」，同样更干净。
///
/// 线程：与 `ScrollStitcher` 相同，只在一个串行队列上使用。
final class ScrollbarResidueCleaner {

    /// 参与修补的像素列（右边缘窄列）
    let columns: Range<Int>
    /// 每行最多记录几种不同的样子：超出的视为噪声直接忽略
    static let maximumCandidates = 4
    /// 可信样本（首帧）的票数：压过任何正常的投票
    static let trustedVotes = 1_000

    private struct Candidate {
        let hash: UInt64
        var votes: Int
        let pixels: Data
    }

    private struct RowState {
        var candidates: [Candidate] = []
        /// 长图里实际放进去的那一份的签名
        var appendedHash: UInt64?
        /// 最近一次出现时的签名
        var lastHash: UInt64 = 0
        /// 最近一个静止帧里的样子：单独保存，不受候选数上限影响。
        /// 淡出动画每帧透明度都不同，很快会占满候选名额，最后那一帧干净的样子必须留得住
        var quietSample: Candidate?
    }

    /// 还在视口里、尚未定稿的行（内容坐标 → 状态）
    private var pending: [Int: RowState] = [:]
    /// 已定稿、需要替换的行（内容坐标 → 干净像素）
    private(set) var patches: [Int: Data] = [:]
    /// 内容坐标小于它的行已经定稿（nil 表示尚未触发向下定稿，允许向上负坐标行参与修补）
    private var finalizedBelow: Int?
    /// 最近一帧覆盖的内容行
    private var lastViewport: Range<Int> = 0..<0
    private var hasLastViewport = false
    private var lastFrameWasQuiet = false

    init(columns: Range<Int>) {
        self.columns = columns
    }

    /// 是否启用：选区太窄时取样带退回整行，没有可修补的边缘列
    var isEnabled: Bool { !columns.isEmpty }

    /// 观察一帧（兼容旧接口：coveredRange 默认为 0..<coveredHeight）
    func observe(
        base: UnsafeRawPointer,
        bytesPerRow: Int,
        frameRows: Range<Int>,
        contentOrigin: Int,
        coveredHeight: Int,
        appended: Range<Int>?,
        isQuiet: Bool,
        isTrusted: Bool = false
    ) {
        observe(
            base: base,
            bytesPerRow: bytesPerRow,
            frameRows: frameRows,
            contentOrigin: contentOrigin,
            coveredRange: 0..<max(0, coveredHeight),
            appendedRanges: appended.map { [$0] } ?? [],
            isQuiet: isQuiet,
            isTrusted: isTrusted
        )
    }

    /// 观察一帧（支持向下追加与向上补充负坐标内容）
    func observe(
        base: UnsafeRawPointer,
        bytesPerRow: Int,
        frameRows: Range<Int>,
        contentOrigin: Int,
        coveredRange: Range<Int>,
        appendedRanges: [Range<Int>],
        isQuiet: Bool,
        isTrusted: Bool = false
    ) {
        guard isEnabled, !frameRows.isEmpty, !coveredRange.isEmpty else { return }
        let hashes = RowSignature.hashRows(
            base: base.advanced(by: frameRows.lowerBound * bytesPerRow),
            height: frameRows.count,
            bytesPerRow: bytesPerRow,
            band: columns
        )
        let viewportStart = contentOrigin + frameRows.lowerBound
        // 达到长度上限后 coveredRange 不再增长、视口还在往外走：上界不能小于下界
        let clampedStart = max(viewportStart, coveredRange.lowerBound)
        let clampedEnd = max(clampedStart, min(contentOrigin + frameRows.upperBound, coveredRange.upperBound))
        let viewport = clampedStart..<clampedEnd

        // 往下滚时把已经离开视口顶部的行定稿，限制 pending 内存只保留当前视口附近
        if hasLastViewport, viewport.lowerBound > lastViewport.lowerBound,
           viewport.lowerBound > (finalizedBelow ?? Int.min) {
            finalize(rowsBelow: viewport.lowerBound)
        }
        // 往上滚时把已经离开视口底部的行定稿（向上补内容同样保持低内存）
        if hasLastViewport, viewport.upperBound < lastViewport.upperBound {
            finalize(rowsAbove: viewport.upperBound)
        }

        let minAllowedRow = finalizedBelow ?? Int.min
        for (index, hash) in hashes.enumerated() {
            let contentRow = viewportStart + index
            guard contentRow >= minAllowedRow, coveredRange.contains(contentRow) else { continue }
            var state = pending[contentRow] ?? RowState()
            state.lastHash = hash
            let weight = isTrusted ? Self.trustedVotes : 1
            if let existing = state.candidates.firstIndex(where: { $0.hash == hash }) {
                state.candidates[existing].votes += weight
            } else if state.candidates.count < Self.maximumCandidates {
                let frameRow = frameRows.lowerBound + index
                state.candidates.append(Candidate(hash: hash, votes: weight, pixels: copyStrip(base: base, bytesPerRow: bytesPerRow, row: frameRow)))
            }
            if isQuiet {
                let frameRow = frameRows.lowerBound + index
                if state.quietSample?.hash != hash {
                    state.quietSample = Candidate(hash: hash, votes: 0, pixels: copyStrip(base: base, bytesPerRow: bytesPerRow, row: frameRow))
                }
            }
            if appendedRanges.contains(where: { $0.contains(contentRow) }) {
                state.appendedHash = hash
            }
            pending[contentRow] = state
        }
        lastViewport = viewport
        hasLastViewport = true
        lastFrameWasQuiet = isQuiet
    }

    /// 首帧裁掉吸底栏后，这些行会由后续帧重新追加：清空它们的记录
    func discard(rowsFrom start: Int) {
        pending = pending.filter { $0.key < start }
        patches = patches.filter { $0.key < start }
    }

    /// 清空一段内容行的记录（往上补内容时，这些行原先记录的是吸顶栏的像素）
    func discard(rows: Range<Int>) {
        guard !rows.isEmpty else { return }
        pending = pending.filter { !rows.contains($0.key) }
        patches = patches.filter { !rows.contains($0.key) }
    }

    /// 结束：剩余的行全部定稿，返回需要替换的行
    func resolve() -> [Int: Data] {
        finalize(rowsBelow: Int.max)
        return patches
    }

    // MARK: - 内部

    private func finalize(rowsBelow limit: Int) {
        let rows = pending.keys.filter { $0 < limit }
        for row in rows {
            guard let state = pending.removeValue(forKey: row) else { continue }
            choose(row: row, state: state)
        }
        if limit != Int.max {
            finalizedBelow = max(finalizedBelow ?? limit, limit)
        }
    }

    private func finalize(rowsAbove limit: Int) {
        let rows = pending.keys.filter { $0 >= limit }
        for row in rows {
            guard let state = pending.removeValue(forKey: row) else { continue }
            choose(row: row, state: state)
        }
    }

    private func choose(row: Int, state: RowState) {
        guard let appendedHash = state.appendedHash, !state.candidates.isEmpty else { return }
        let winner: Candidate
        if lastFrameWasQuiet, lastViewport.contains(row),
           let latest = state.quietSample.flatMap({ $0.hash == state.lastHash ? $0 : nil })
            ?? state.candidates.first(where: { $0.hash == state.lastHash }) {
            // 最后一屏且画面已静止：滚动条已经淡出，取最后一帧
            winner = latest
        } else {
            // 票数最多；平票取先出现的（数组顺序即出现顺序）
            winner = state.candidates.reduce(state.candidates[0]) { best, next in
                next.votes > best.votes ? next : best
            }
        }
        if winner.hash != appendedHash {
            patches[row] = winner.pixels
        }
    }

    private func copyStrip(base: UnsafeRawPointer, bytesPerRow: Int, row: Int) -> Data {
        let start = base.advanced(by: row * bytesPerRow + columns.lowerBound * 4)
        return Data(bytes: start, count: columns.count * 4)
    }
}
