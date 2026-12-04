import CoreGraphics
import Foundation

/// 帧的行签名：对每一行「取样带」内的像素做 64 位哈希
///
/// 长截图对齐只比较行签名而不比较像素，一帧 2000 行只需 2000 个整数，
/// 位移估计与固定栏检测都在签名上完成，代价是 O(行数)。
///
/// 取样带去掉左右两侧：macOS 浮动滚动条只在滚动时出现在右边缘，
/// 页面左右常有随滚动变化的阴影或侧栏，把它们排除在外，对齐更稳定。
enum RowSignature {

    /// 取样带（像素列范围）：左右各去掉 6%，右侧至少再去掉一条滚动条的宽度
    static func sampleBand(pixelWidth: Int, backingScale: CGFloat) -> Range<Int> {
        guard pixelWidth > 0 else { return 0..<0 }
        let side = Int((Double(pixelWidth) * 0.06).rounded())
        let scrollbar = Int((16 * max(backingScale, 1)).rounded())
        let lower = side
        let upper = pixelWidth - max(side, scrollbar)
        // 选区太窄时退回整行：宁可受滚动条影响，也不能没有样本
        guard upper - lower >= 16 else { return 0..<pixelWidth }
        return lower..<upper
    }

    /// 计算 BGRA（每像素 4 字节）位图每一行取样带的哈希（同时返回 3 个水平子带签名，用于带固定侧边栏页面容错）
    ///
    /// 单遍扫描像素内存，总读取字节数与 `hashRows` 完全一致：
    /// - 整行哈希直接用于常规页面快速对齐；
    /// - 当整行对齐失败（例如左侧存在 25% 宽固定目录栏）时，可立即复用 3 个子带哈希分别对齐。
    static func hashRowsSegmented(
        base: UnsafeRawPointer,
        height: Int,
        bytesPerRow: Int,
        band: Range<Int>
    ) -> (full: [UInt64], segments: [[UInt64]]) {
        guard height > 0, !band.isEmpty else { return ([], []) }
        // 取样带够宽时均分为 3 段（左 / 中 / 右），否则退回仅整行哈希
        guard band.count >= 96 else {
            return (hashRows(base: base, height: height, bytesPerRow: bytesPerRow, band: band), [])
        }
        let step = band.count / 3
        let r0 = band.lowerBound..<(band.lowerBound + step)
        let r1 = r0.upperBound..<(r0.upperBound + step)
        let r2 = r1.upperBound..<band.upperBound
        let seg0 = hashRows(base: base, height: height, bytesPerRow: bytesPerRow, band: r0)
        let seg1 = hashRows(base: base, height: height, bytesPerRow: bytesPerRow, band: r1)
        let seg2 = hashRows(base: base, height: height, bytesPerRow: bytesPerRow, band: r2)

        let prime: UInt64 = 0x0000_0100_0000_01b3
        var full = [UInt64](repeating: 0, count: height)
        for y in 0..<height {
            var h = seg0[y]
            h = (h ^ seg1[y]) &* prime; h ^= h >> 31
            h = (h ^ seg2[y]) &* prime; h ^= h >> 31
            full[y] = h
        }
        return (full, [seg0, seg1, seg2])
    }

    /// 计算 BGRA（每像素 4 字节）位图每一行取样带的哈希
    ///
    /// 4 路独立累加器并行混合（每轮 32 字节）：单路「乘法 → 移位」是串行依赖链，
    /// CPU 大部分时间在等上一步的结果；4 路互不依赖，能同时占满乘法单元。
    /// 4K 全宽选区下每帧耗时约为单路的三分之一。同一内容在任意帧中得到相同签名。
    static func hashRows(
        base: UnsafeRawPointer,
        height: Int,
        bytesPerRow: Int,
        band: Range<Int>
    ) -> [UInt64] {
        guard height > 0, !band.isEmpty else { return [] }
        let startByte = band.lowerBound * 4
        let byteCount = band.count * 4
        let blockCount = byteCount / 32
        let wordStart = blockCount * 32
        let wordCount = (byteCount - wordStart) / 8
        let tailStart = wordStart + wordCount * 8

        let prime: UInt64 = 0x0000_0100_0000_01b3
        var result = [UInt64](repeating: 0, count: height)
        result.withUnsafeMutableBufferPointer { out in
            for y in 0..<height {
                let row = base.advanced(by: y * bytesPerRow + startByte)
                var h0: UInt64 = 0xcbf2_9ce4_8422_2325
                var h1: UInt64 = 0x9e37_79b9_7f4a_7c15
                var h2: UInt64 = 0xc2b2_ae3d_27d4_eb4f
                var h3: UInt64 = 0x1656_67b1_9e37_79f9
                for block in 0..<blockCount {
                    let offset = block * 32
                    h0 = (h0 ^ row.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) &* prime
                    h1 = (h1 ^ row.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self)) &* prime
                    h2 = (h2 ^ row.loadUnaligned(fromByteOffset: offset + 16, as: UInt64.self)) &* prime
                    h3 = (h3 ^ row.loadUnaligned(fromByteOffset: offset + 24, as: UInt64.self)) &* prime
                    h0 ^= h0 >> 29
                    h1 ^= h1 >> 29
                    h2 ^= h2 >> 29
                    h3 ^= h3 >> 29
                }
                // 合并 4 路（顺序有关：交换两路内容会得到不同的签名）
                var hash = h0
                hash = (hash ^ h1) &* prime; hash ^= hash >> 31
                hash = (hash ^ h2) &* prime; hash ^= hash >> 31
                hash = (hash ^ h3) &* prime; hash ^= hash >> 31
                for index in 0..<wordCount {
                    let word = row.loadUnaligned(fromByteOffset: wordStart + index * 8, as: UInt64.self)
                    hash = (hash ^ word) &* prime
                    hash ^= hash >> 29
                }
                if tailStart < byteCount {
                    for offset in tailStart..<byteCount {
                        let byte = UInt64(row.load(fromByteOffset: offset, as: UInt8.self))
                        hash = (hash ^ byte) &* prime
                    }
                }
                out[y] = hash
            }
        }
        return result
    }
}
