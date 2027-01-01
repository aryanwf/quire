import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

enum MarkGeometry {
    static func distance(_ first: CGPoint, _ second: CGPoint) -> Double { hypot(first.x - second.x, first.y - second.y) }

    /// From a point to a piece of a straight line.
    static func distance(_ point: CGPoint, from start: CGPoint, to end: CGPoint) -> Double {
        let dx = end.x - start.x, dy = end.y - start.y, length = dx * dx + dy * dy
        guard length > 0 else { return distance(point, start) }
        let along = min(max(((point.x - start.x) * dx + (point.y - start.y) * dy) / length, 0), 1)
        return distance(point, CGPoint(x: start.x + along * dx, y: start.y + along * dy))
    }

    /// Between two pieces of straight lines. 0 if they cross.
    static func distance(_ a: CGPoint, _ b: CGPoint, to c: CGPoint, _ d: CGPoint) -> Double {
        func side(_ p: CGPoint, _ q: CGPoint, _ r: CGPoint) -> Double { (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x) }
        let first = side(a, b, c), second = side(a, b, d), third = side(c, d, a), fourth = side(c, d, b)
        if first * second < 0, third * fourth < 0 { return 0 }
        return min(distance(a, from: c, to: d), distance(b, from: c, to: d), distance(c, from: a, to: b), distance(d, from: a, to: b))
    }

    /// From a point to a line through all the points. A single one is a dot.
    static func distance(_ point: CGPoint, toLine points: [CGPoint], isClosed: Bool = false) -> Double {
        guard let first = points.first, let last = points.last else { return .infinity }
        var least = isClosed ? distance(point, from: last, to: first) : distance(point, first)
        for index in points.indices.dropFirst() { least = min(least, distance(point, from: points[index - 1], to: points[index])) }
        return least
    }

    /// Whether the point is inside, by the even-odd rule.
    static func contains(_ corners: [CGPoint], _ point: CGPoint) -> Bool {
        var isInside = false, last = corners.count - 1
        for index in corners.indices {
            let a = corners[index], b = corners[last]
            if (a.y > point.y) != (b.y > point.y), point.x < (b.x - a.x) * (point.y - a.y) / (b.y - a.y) + a.x { isInside.toggle() }
            last = index
        }
        return isInside
    }

    /// 0 inside.
    static func distance(_ point: CGPoint, toArea corners: [CGPoint]) -> Double {
        contains(corners, point) ? 0 : distance(point, toLine: corners, isClosed: true)
    }

    static func distance(_ first: CGRect, _ second: CGRect) -> Double {
        hypot(max(first.minX - second.maxX, second.minX - first.maxX, 0), max(first.minY - second.maxY, second.minY - first.maxY, 0))
    }
}

extension CGRect {
    /// Clockwise as seen, from the top left.
    var corners: [CGPoint] {
        [CGPoint(x: minX, y: minY), CGPoint(x: maxX, y: minY), CGPoint(x: maxX, y: maxY), CGPoint(x: minX, y: maxY)]
    }
}
