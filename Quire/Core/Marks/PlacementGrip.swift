import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// What a finger takes hold of: an object, one of its corners, or an end of a line.
enum PlacementGrip: Equatable, Sendable {
    case whole
    case corner(Placement.Handle)
    case end(LinePlacement.Handle)

    private static let reach = 26.0
    private static let smallest = 28.0

    /// Where the frame is drawn: around a small object at some distance, so that its handles don't cover it.
    static func frame(around corners: [CGPoint]) -> [CGPoint] {
        guard corners.count == 4 else { return corners }
        var frame = corners
        // Across and down, each with the corners on its far side.
        for (to, far) in [(1, [1, 2]), (3, [2, 3])] {
            let way = CGPoint(x: corners[to].x - corners[0].x, y: corners[to].y - corners[0].y), length = hypot(way.x, way.y)
            guard length > 1e-6, length < smallest else { continue }
            let more = (smallest - length) / 2 / length
            for index in frame.indices {
                let side: Double = far.contains(index) ? more : -more
                frame[index].x += way.x * side
                frame[index].y += way.y * side
            }
        }
        return frame
    }

    /// `corners` are on the screen: four of a frame, or the two ends of a line. nil if the touch is for what lies below: also
    /// when it is on an object that can't be moved.
    static func at(_ place: CGPoint, corners: [CGPoint], canMove: Bool, canResize: Bool) -> PlacementGrip? {
        // A frame is held where it is drawn.
        let corners = frame(around: corners), distances = corners.map { MarkGeometry.distance($0, place) }
        guard let nearest = distances.indices.min(by: { distances[$0] < distances[$1] }) else { return nil }
        if corners.count == 2 {
            let isOn = canMove && MarkGeometry.distance(place, toLine: corners) <= 22
            // A short line still has a middle to take hold of.
            let own = isOn ? max(min(reach, MarkGeometry.distance(corners[0], corners[1]) * 0.35), 8) : reach
            if canResize, distances[nearest] <= own { return .end(nearest == 0 ? .start : .end) }
            return isOn ? .whole : nil
        }
        guard corners.count == 4 else { return nil }
        let side = min(MarkGeometry.distance(corners[0], corners[1]), MarkGeometry.distance(corners[0], corners[3]))
        let own = canMove && MarkGeometry.contains(corners, place) ? min(reach, side * 0.3) : reach
        if canResize, distances[nearest] <= own { return .corner(Placement.Handle.corners[nearest]) }
        // Small things are hard to hit.
        return canMove && MarkGeometry.distance(place, toArea: corners) <= max(4, (44 - side) / 2) ? .whole : nil
    }
}
