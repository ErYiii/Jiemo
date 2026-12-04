import Foundation

/// 两帧之间的滚动位移估计结果
struct ScrollEstimate: Equatable, Sendable {
    /// 内容向上移动的像素行数：正数表示向下滚动（看到更下方的内容），负数表示往回滚
    ///
    /// 含义：当前帧第 i 行 = 上一帧第 i + offset 行
    let offset: Int
    /// 顶部在两帧同一位置完全相同的行数（吸顶导航栏等固定区域）
    let fixedTop: Int
    /// 底部在两帧同一位置完全相同的行数（吸底工具栏等固定区域）
    let fixedBottom: Int
    /// 重叠区域内逐行吻合的比例（0~1）
    let agreement: Double
}

/// 位移估计的三种结论
enum ScrollMatch: Equatable, Sendable {
    /// 画面没有滚动（可能有原地变化，如光标闪烁、动画）
    case unchanged
    /// 找到了可信的滚动位移
    case shifted(ScrollEstimate)
    /// 两帧之间找不到足够的重叠（滚得太快，或画面整体换了）
    case noMatch
}

/// 基于行签名的滚动位移估计（纯函数，可单测）
///
/// 算法：
/// 1. 两帧同一位置相同的首尾行视为固定区域，不参与匹配
/// 2. 上一帧中只出现一次的行签名作为「锚点」，当前帧每一行若命中锚点就为对应位移投一票
/// 3. 取票数最高的位移，再在整个重叠区逐行验证吻合率，低于阈值就判为找不到
/// 4. 没有锚点时（大片重复内容）退回全量搜索
///
/// 屏幕内容没有噪声，滚动是整像素平移，所以签名精确相等即可，不需要容差。
enum ScrollOffsetEstimator {

    /// 判定为可信位移所需的最少重叠行数（像素）
    static let minimumOverlapRows = 24
    /// 重叠区逐行吻合率阈值
    static let requiredAgreement = 0.9
    /// 票数高度集中时放宽的吻合率：页面里在播视频时，视频区域会拉低吻合率，但不会给错误的位移投票
    static let relaxedAgreement = 0.6
    /// 放宽条件：最高票占全部票数的比例与最少票数
    static let dominantVoteShare = 0.5
    static let dominantVoteMinimum = 32
    /// 锚点总票数低于该值且候选均验证失败时，视为锚点过于稀疏（可能被个别噪声干扰），允许回退全量搜索
    static let sparseVotesFallbackLimit = 16
    /// 对不上的两帧中，变化区域低于帧高的这个比例时视为原地变化（视频、动画），而不是滚得太快
    static let inPlaceChangeRatio = 0.5
    /// 变化区域覆盖已知滚动区域的这个比例以上时，视为滚得太快而不是原地变化
    static let scrollAreaCoverageRatio = 0.9

    /// - Parameter knownScrollArea: 已经确认过的滚动区域（帧内行号，去掉吸顶 / 吸底栏）。
    ///   滚动区域本身不到半帧时（选区里带着大块固定界面），滚得太快与原地变化单看变化区域大小分不清：
    ///   变化区域几乎占满整个滚动区域，就是滚丢了，必须报告，不能当作原地变化把参考帧换掉、悄悄漏掉一段内容
    static func estimate(
        previous: [UInt64],
        current: [UInt64],
        knownScrollArea: Range<Int>? = nil
    ) -> ScrollMatch {
        let count = previous.count
        guard count > 0, current.count == count else { return .noMatch }
        if previous == current { return .unchanged }

        // 1. 固定区域：首尾在两帧同一位置完全相同的连续行
        var fixedTop = 0
        while fixedTop < count, previous[fixedTop] == current[fixedTop] {
            fixedTop += 1
        }
        var fixedBottom = 0
        while fixedBottom < count - fixedTop,
              previous[count - 1 - fixedBottom] == current[count - 1 - fixedBottom] {
            fixedBottom += 1
        }
        let lower = fixedTop
        let upper = count - fixedBottom
        let movingRows = upper - lower
        guard movingRows > 0 else { return .unchanged }

        // 2. 锚点投票
        var occurrences: [UInt64: Int] = [:]
        occurrences.reserveCapacity(movingRows)
        var firstIndex: [UInt64: Int] = [:]
        firstIndex.reserveCapacity(movingRows)
        for index in lower..<upper {
            let hash = previous[index]
            occurrences[hash, default: 0] += 1
            if firstIndex[hash] == nil { firstIndex[hash] = index }
        }

        var votes: [Int: Int] = [:]
        for index in lower..<upper {
            let hash = current[index]
            guard occurrences[hash] == 1, let source = firstIndex[hash] else { continue }
            let offset = source - index
            // 排除位移 0：吸顶栏顶部若有微弱动效导致 fixedTop 提前截断，其余静止行会全部投给 0，
            // 既可能压过真实位移导致漏滚，也会稀释 totalVotes 让视频页面失去宽松验证资格
            guard offset != 0 else { continue }
            votes[offset, default: 0] += 1
        }

        // 票数从高到低依次验证，前几名都通不过再退回全量搜索
        let candidates = votes.sorted { lhs, rhs in
            lhs.value != rhs.value ? lhs.value > rhs.value : abs(lhs.key) < abs(rhs.key)
        }.prefix(4).map(\.key)

        let totalVotes = votes.values.reduce(0, +)
        var best: (offset: Int, agreement: Double)?
        for offset in candidates {
            guard let agreement = agreement(previous, current, offset: offset, lower: lower, upper: upper) else {
                continue
            }
            let offsetVotes = votes[offset] ?? 0
            let isDominant = offsetVotes >= dominantVoteMinimum
                && Double(offsetVotes) >= Double(totalVotes) * dominantVoteShare
            if agreement >= requiredAgreement || (isDominant && agreement >= relaxedAgreement) {
                best = (offset, agreement)
                break
            }
        }
        // 有足够锚点却都验证失败，说明两帧确实对不上（多半是滚得太快），不必做全量搜索；
        // 但若锚点极其稀疏（大片重复内容夹杂零星噪声），允许回退到带早停剪枝的全量搜索
        if best == nil, totalVotes < sparseVotesFallbackLimit {
            best = exhaustiveSearch(previous, current, lower: lower, upper: upper)
        }

        guard let best else {
            // 对不上时，看变化区域有多大：真正的滚动几乎整帧都会变（固定栏除外）。
            // 变化区域很小（光标闪烁），或不到半帧（页面里在播视频、轮播图、加载动画），
            // 都按原地变化处理，不能误报「滚动太快」
            let isInPlaceChange = movingRows < minimumOverlapRows
                || (Double(movingRows) < Double(count) * inPlaceChangeRatio
                    && !covers(lower..<upper, scrollArea: knownScrollArea))
            return isInPlaceChange ? .unchanged : .noMatch
        }
        guard best.offset != 0 else { return .unchanged }
        return .shifted(ScrollEstimate(
            offset: best.offset,
            fixedTop: fixedTop,
            fixedBottom: fixedBottom,
            agreement: best.agreement
        ))
    }

    /// 变化区域是否几乎占满已知滚动区域
    private static func covers(_ moving: Range<Int>, scrollArea: Range<Int>?) -> Bool {
        guard let area = scrollArea, area.count >= minimumOverlapRows else { return false }
        let overlap = moving.clamped(to: area).count
        return Double(overlap) >= Double(area.count) * scrollAreaCoverageRatio
    }

    /// 在移动区域内按给定位移逐行比较，返回吻合率；重叠不足或已不可能达到下限时返回 nil
    static func agreement(
        _ previous: [UInt64],
        _ current: [UInt64],
        offset: Int,
        lower: Int,
        upper: Int,
        minimumAgreement: Double = 0
    ) -> Double? {
        // 当前帧第 i 行对应上一帧第 i + offset 行，两者都要落在移动区域内
        let start = max(lower, lower - offset)
        let end = min(upper, upper - offset)
        let overlap = end - start
        guard overlap >= minimumOverlapRows else { return nil }
        // 早停剪枝：允许的最大不匹配行数一旦超出，剩余行全吻合也达不到阈值，立即终止
        let maxMismatches = minimumAgreement > 0
            ? Int((Double(overlap) * (1.0 - minimumAgreement) + 1e-9).rounded(.down))
            : overlap
        var mismatched = 0
        for index in start..<end {
            if current[index] != previous[index + offset] {
                mismatched += 1
                if mismatched > maxMismatches { return nil }
            }
        }
        return Double(overlap - mismatched) / Double(overlap)
    }

    /// 全量搜索：没有可靠锚点时逐个位移验证（配合早停剪枝，不匹配的位移会在前 10% 行内迅速退出）
    private static func exhaustiveSearch(
        _ previous: [UInt64],
        _ current: [UInt64],
        lower: Int,
        upper: Int
    ) -> (offset: Int, agreement: Double)? {
        let movingRows = upper - lower
        let span = movingRows - minimumOverlapRows
        guard span > 0 else { return nil }
        // 若移动区内几乎全是同一种行（例如大片纯色空白），任意小位移都会刷出假吻合，直接拒绝
        let firstCurrent = current[lower]
        var hasVariation = false
        for idx in (lower + 1)..<upper where current[idx] != firstCurrent {
            hasVariation = true
            break
        }
        guard hasVariation else { return nil }
        // 在满足吻合率阈值的前提下，按实际吻合行数最多（同票优先小位移）择优：
        // 避免远距离短重叠区靠避开零星噪声刷出 100% 假吻合，反超近距离大重叠区的真实位移
        var best: (offset: Int, agreement: Double, matched: Int)?
        for magnitude in 1...span {
            let maxPossibleOverlap = movingRows - magnitude
            // 后续所有更大位移的最大重叠行数都已不如当前最优匹配行数，可直接剪枝结束
            if let currentBest = best, maxPossibleOverlap <= currentBest.matched {
                break
            }
            for offset in [magnitude, -magnitude] {
                guard let value = agreement(
                    previous, current,
                    offset: offset, lower: lower, upper: upper,
                    minimumAgreement: requiredAgreement
                ), value >= requiredAgreement else { continue }
                // 真正匹配上的行里必须包含至少 2 种不同签名，避免大片纯色区间夹杂首尾噪点仍凭空拼出 +1 假位移
                let overlapStart = max(lower, lower - offset)
                let overlapEnd = min(upper, upper - offset)
                var firstMatchedHash: UInt64?
                var hasDistinctMatchedRows = false
                for idx in overlapStart..<overlapEnd where current[idx] == previous[idx + offset] {
                    let h = current[idx]
                    if let first = firstMatchedHash {
                        if h != first {
                            hasDistinctMatchedRows = true
                            break
                        }
                    } else {
                        firstMatchedHash = h
                    }
                }
                guard hasDistinctMatchedRows else { continue }
                let matched = Int((value * Double(maxPossibleOverlap)).rounded())
                if best == nil || matched > best!.matched || (matched == best!.matched && value > best!.agreement) {
                    best = (offset, value, matched)
                }
            }
            if let currentBest = best, currentBest.agreement >= 0.999 {
                return (currentBest.offset, currentBest.agreement)
            }
        }
        return best.map { ($0.offset, $0.agreement) }
    }
}
