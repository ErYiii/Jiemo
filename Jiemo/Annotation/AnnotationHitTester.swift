import CoreGraphics
import Foundation

/// 选中标注后的可拖拽编辑手柄类型
enum AnnotationHandle: Equatable, Sendable {
    case topLeft
    case topRight
    case bottomRight
    case bottomLeft
    case arrowStart
    case arrowEnd
}

/// 标注精准几何命中测试与编辑手柄定位器（纯函数，完全可单测）
enum AnnotationHitTester: Sendable {

    /// 默认命中容差（pt）
    static let defaultTolerance: CGFloat = 8.0

    /// 按从上层到下层的视觉优先级查找命中点处的最顶层标注 ID
    static func hitTest(
        at pointInSelection: CGPoint,
        in items: [Annotation],
        tolerance: CGFloat = defaultTolerance
    ) -> UUID? {
        for item in items.reversed() {
            if isPoint(pointInSelection, hitting: item, tolerance: tolerance) {
                return item.id
            }
        }
        return nil
    }

    /// 针对某条标注执行精准几何命中判断
    static func isPoint(
        _ point: CGPoint,
        hitting annotation: Annotation,
        tolerance: CGFloat = defaultTolerance
    ) -> Bool {
        let hitTol = max(tolerance, annotation.style.lineWidth * 0.5 + 5.0)

        switch annotation.kind {
        case .rect:
            let rect = annotation.frame.standardized
            let outer = rect.insetBy(dx: -hitTol, dy: -hitTol)
            guard outer.contains(point) else { return false }
            if annotation.style.isFilled {
                return true
            }
            let inner = rect.insetBy(dx: hitTol, dy: hitTol)
            if inner.width > 0 && inner.height > 0 && inner.contains(point) {
                // 空心矩形内部不拦截点击，方便点选矩形内部的其他标注
                return false
            }
            return true

        case .ellipse:
            let rect = annotation.frame.standardized
            guard rect.width > 1, rect.height > 1 else {
                return GeometryHelpers.distance(point, CGPoint(x: rect.midX, y: rect.midY)) <= hitTol
            }
            let rx = rect.width * 0.5
            let ry = rect.height * 0.5
            let dx = point.x - rect.midX
            let dy = point.y - rect.midY
            // 计算归一化椭圆半径比值，贴近边界（1.0）即为命中
            let outerRx = rx + hitTol
            let outerRy = ry + hitTol
            let outerDist = (dx * dx) / (outerRx * outerRx) + (dy * dy) / (outerRy * outerRy)
            guard outerDist <= 1.0 else { return false }
            if annotation.style.isFilled {
                return true
            }

            let innerRx = rx - hitTol
            let innerRy = ry - hitTol
            if innerRx > 0 && innerRy > 0 {
                let innerDist = (dx * dx) / (innerRx * innerRx) + (dy * dy) / (innerRy * innerRy)
                if innerDist < 1.0 { return false }
            }
            return true

        case .arrow, .line:
            guard annotation.points.count >= 2 else { return false }
            let start = annotation.points[0]
            let end = annotation.points[1]
            let dist = GeometryHelpers.distanceFromPoint(point, toSegmentStart: start, end: end)
            let arrowTol = max(hitTol, annotation.style.lineWidth * 2.4)
            return dist <= arrowTol

        case .eraser:
            return false

        case .pen, .highlight:
            let pts = annotation.points
            guard !pts.isEmpty else { return false }
            let strokeTol = annotation.kind == .highlight
                ? max(hitTol, annotation.style.lineWidth * 2.2)
                : hitTol
            if pts.count == 1 {
                return GeometryHelpers.distance(point, pts[0]) <= strokeTol
            }
            for i in 0..<(pts.count - 1) {
                if GeometryHelpers.distanceFromPoint(point, toSegmentStart: pts[i], end: pts[i + 1]) <= strokeTol {
                    return true
                }
            }
            return false

        case .text, .mosaic, .spotlight, .watermark:
            return annotation.frame.standardized.insetBy(dx: -4, dy: -4).contains(point)

        case .counter:
            let center = CGPoint(x: annotation.frame.midX, y: annotation.frame.midY)
            return GeometryHelpers.distance(point, center) <= Annotation.counterRadius + 4.0
        }
    }

    /// 返回某条选中标注的全部可拖拽手柄及坐标（选区坐标系）
    static func handles(for annotation: Annotation) -> [(handle: AnnotationHandle, point: CGPoint)] {
        switch annotation.kind {
        case .arrow:
            guard annotation.points.count >= 2 else { return [] }
            return [
                (.arrowStart, annotation.points[0]),
                (.arrowEnd, annotation.points[1])
            ]
        case .counter:
            // 序号为定尺寸圆形徽章，仅支持整体拖动，不提供形变手柄
            return []
        default:
            let rect = annotation.effectiveBounds
            return [
                (.topLeft, CGPoint(x: rect.minX, y: rect.minY)),
                (.topRight, CGPoint(x: rect.maxX, y: rect.minY)),
                (.bottomRight, CGPoint(x: rect.maxX, y: rect.maxY)),
                (.bottomLeft, CGPoint(x: rect.minX, y: rect.maxY))
            ]
        }
    }

    /// 命中测试选中标注的编辑手柄
    static func hitTestHandle(
        at pointInSelection: CGPoint,
        for annotation: Annotation,
        tolerance: CGFloat = 9.0
    ) -> AnnotationHandle? {
        for entry in handles(for: annotation) {
            if GeometryHelpers.distance(pointInSelection, entry.point) <= tolerance {
                return entry.handle
            }
        }
        return nil
    }

    /// 根据拖拽的角手柄更新矩形（用于缩放矩形、椭圆、马赛克、聚光灯、画笔、文字）
    static func resizedFrame(
        initial: CGRect,
        handle: AnnotationHandle,
        to point: CGPoint,
        lockSquare: Bool = false
    ) -> CGRect {
        let minSize: CGFloat = 12.0
        var minX = initial.minX
        var maxX = initial.maxX
        var minY = initial.minY
        var maxY = initial.maxY

        switch handle {
        case .topLeft:
            minX = min(maxX - minSize, point.x)
            minY = min(maxY - minSize, point.y)
            if lockSquare {
                let side = max(maxX - minX, maxY - minY)
                minX = maxX - side
                minY = maxY - side
            }
        case .topRight:
            maxX = max(minX + minSize, point.x)
            minY = min(maxY - minSize, point.y)
            if lockSquare {
                let side = max(maxX - minX, maxY - minY)
                maxX = minX + side
                minY = maxY - side
            }
        case .bottomRight:
            maxX = max(minX + minSize, point.x)
            maxY = max(minY + minSize, point.y)
            if lockSquare {
                let side = max(maxX - minX, maxY - minY)
                maxX = minX + side
                maxY = minY + side
            }
        case .bottomLeft:
            minX = min(maxX - minSize, point.x)
            maxY = max(minY + minSize, point.y)
            if lockSquare {
                let side = max(maxX - minX, maxY - minY)
                minX = maxX - side
                maxY = minY + side
            }
        case .arrowStart, .arrowEnd:
            return initial
        }

        return CGRect(
            x: minX,
            y: minY,
            width: max(minSize, maxX - minX),
            height: max(minSize, maxY - minY)
        )
    }
}
