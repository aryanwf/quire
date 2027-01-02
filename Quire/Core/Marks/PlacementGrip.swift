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

    /// `corners` are on the screen: four of a frame, or the two ends of a line. nil if the touch is for what lies below: also
    /// when it is on an object that can't be moved.
    static func at(_ place: CGPoint, corners: [CGPoint], canMove: Bool, canResize: Bool) -> PlacementGrip? {
        let distances = corners.map { MarkGeometry.distance($0, place) }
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
