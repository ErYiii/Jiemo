import CoreGraphics
import Foundation

/// 截墨通用几何与路径算法（纯函数，无副作用，方便单元测试）
enum GeometryHelpers: Sendable {

    /// 由任意起止点构造标准化矩形；当 `lockSquare == true` 时锁定为正方形
    static func makeRect(from start: CGPoint, to end: CGPoint, lockSquare: Bool = false) -> CGRect {
        var dx = end.x - start.x
        var dy = end.y - start.y
        if lockSquare {
            let side = max(abs(dx), abs(dy))
            dx = dx >= 0 ? side : -side
            dy = dy >= 0 ? side : -side
        }
        return CGRect(
            x: min(start.x, start.x + dx),
            y: min(start.y, start.y + dy),
            width: abs(dx),
            height: abs(dy)
        )
    }

    /// 当按住 Shift 时，将终点吸附到相对于起点的 45° 倍数方向上（适用于箭头、高亮直线）
    static func snapEndpointTo45Degrees(from start: CGPoint, to end: CGPoint) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let distance = hypot(dx, dy)
        guard distance > 0.001 else { return end }
        let angle = atan2(dy, dx)
        let step = CGFloat.pi / 4.0
        let snappedAngle = (angle / step).rounded() * step
        return CGPoint(
            x: start.x + cos(snappedAngle) * distance,
            y: start.y + sin(snappedAngle) * distance
        )
    }

    /// 将矩形限制在给定边界内（保持宽高不超过边界）
    static func clampRect(_ rect: CGRect, inside bounds: CGRect) -> CGRect {
        let normalized = rect.standardized
        let width = min(normalized.width, bounds.width)
        let height = min(normalized.height, bounds.height)
        let x = min(max(normalized.minX, bounds.minX), bounds.maxX - width)
        let y = min(max(normalized.minY, bounds.minY), bounds.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// 将矩形与边界求交并保证非负尺寸
    static func clipRect(_ rect: CGRect, to bounds: CGRect) -> CGRect {
        let intersection = rect.standardized.intersection(bounds)
        return intersection.isNull ? .zero : intersection
    }

    /// 将点钳制在矩形边界内
    static func clampPoint(_ point: CGPoint, inside bounds: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }

    /// 计算两点欧氏距离
    static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(b.x - a.x, b.y - a.y)
    }

    /// 计算点 P 到线段 AB 的最短距离
    static func distanceFromPoint(_ p: CGPoint, toSegmentStart a: CGPoint, end b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        if lengthSquared < 0.0001 {
            return hypot(p.x - a.x, p.y - a.y)
        }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared))
        let projection = CGPoint(x: a.x + t * dx, y: a.y + t * dy)
        return hypot(p.x - projection.x, p.y - projection.y)
    }

    /// 计算点集的最小包围盒
    static func boundingBox(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// 使用中点二次贝塞尔曲线平滑离散手绘点列，消除折线锯齿
    ///
    /// 时间复杂度 O(n)，空间复杂度 O(n)，绘制 60/120fps 零卡顿。
    static func buildSmoothedPath(from points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)

        if points.count == 1 {
            path.addLine(to: CGPoint(x: first.x + 0.1, y: first.y + 0.1))
            return path
        }
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }

        for index in 1..<(points.count - 1) {
            let current = points[index]
            let next = points[index + 1]
            let midPoint = CGPoint(
                x: (current.x + next.x) * 0.5,
                y: (current.y + next.y) * 0.5
            )
            path.addQuadCurve(to: midPoint, control: current)
        }

        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }
}
