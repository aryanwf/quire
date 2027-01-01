import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Which mark a finger means.
enum MarkFinder {
    /// `marks` go from the lowest to the topmost. `reach` is how far a finger may miss, in points of the page.
    ///
    /// A thin line is hard to hit, so passing it closely counts as a hit. Otherwise the topmost mark below the finger wins,
    /// then the nearest one. Last comes the inside of an empty shape: what is drawn in it has to stay reachable.
    static func mark(at point: CGPoint, in marks: [PageMark], reach: Double) -> PageMark? {
        let distances = marks.map { distance(to: $0, from: point) }
        for (mark, distance) in zip(marks, distances).reversed() where distance <= (mark.mark.kind.isLine ? reach / 2 : 0) { return mark }
        var nearest: (mark: PageMark, distance: Double)?
        for (mark, distance) in zip(marks, distances).reversed() where distance <= reach && distance < nearest?.distance ?? .infinity {
            nearest = (mark, distance)
        }
        return nearest?.mark ?? marks.last { isInside(point, $0.mark) }
    }

    /// From what is drawn. 0 on it.
    static func distance(to found: PageMark, from point: CGPoint) -> Double {
        let mark = found.mark, half = mark.width / 2
        switch mark.kind {
        case .highlight, .underline, .strikeout, .squiggly, .stamp:
            return mark.quads.map { MarkGeometry.distance(point, toArea: $0) }.min() ?? MarkGeometry.distance(point, toArea: found.bounds.corners)
        case .ink:
            return max((mark.strokes.map { MarkGeometry.distance(point, toLine: $0.points) }.min() ?? .infinity) - half, 0)
        case .line: return max(MarkGeometry.distance(point, toLine: mark.points) - half, 0)
        case .arrow:
            guard let tip = mark.points.last else { return .infinity }
            return max(min(MarkGeometry.distance(point, toLine: mark.points) - half, MarkGeometry.distance(point, tip) - 2 * mark.width), 0)
        case .rectangle: return max(MarkGeometry.distance(point, toLine: mark.outline.corners, isClosed: true) - half, 0)
        case .ellipse: return max(MarkGeometry.distance(point, toLine: ellipse(in: mark.outline), isClosed: true) - half, 0)
        case .note, .other:
            guard !found.bounds.isNull else { return .infinity }
            return MarkGeometry.distance(found.bounds, CGRect(origin: point, size: .zero))
        }
    }

    private static func isInside(_ point: CGPoint, _ mark: Mark) -> Bool {
        switch mark.kind {
        case .rectangle: return mark.outline.contains(point)
        case .ellipse: return MarkGeometry.contains(ellipse(in: mark.outline), point)
        default: return false
        }
    }

    private static func ellipse(in box: CGRect) -> [CGPoint] {
        (0..<72).map { step in
            let angle = Double(step) * .pi / 36
            return CGPoint(x: box.midX + cos(angle) * box.width / 2, y: box.midY + sin(angle) * box.height / 2)
        }
    }
}
