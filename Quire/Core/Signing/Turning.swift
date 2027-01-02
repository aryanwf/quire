import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Turning an object on a page by a handle beside its frame.
enum Turning {
    /// In degrees, to each side of level and upright.
    static let tolerance = 4.0
    /// Of the handle, in points of the screen.
    static let reach = 22.0
    private static let quarter = Double.pi / 2

    // MARK: The object

    /// As far around its middle as the finger went. `start` is the object when the finger came down. nil if the finger is so
    /// close to the middle that it has no direction.
    static func turned(_ start: Placement, from: CGPoint, to: CGPoint, rules: Placement.Rules) -> (placement: Placement, isStraight: Bool)? {
        let middle = start.center
        guard MarkGeometry.distance(from, middle) > 1e-3, MarkGeometry.distance(to, middle) > 1e-3 else { return nil }
        let way = atan2(to.y - middle.y, to.x - middle.x) - atan2(from.y - middle.y, from.x - middle.x)
        let wanted = start.angle + way, nearest = (wanted / quarter).rounded() * quarter
        let isStraight = abs(wanted - nearest) <= tolerance * .pi / 180
        return (set(start, to: isStraight ? nearest : wanted, rules: rules), isStraight)
    }

    /// Around its middle, and moved only if too little of it would be left on the page.
    static func set(_ place: Placement, to angle: Double, rules: Placement.Rules) -> Placement {
        let middle = place.center, size = place.size
        let turned = Placement(CGRect(x: middle.x - size.width / 2, y: middle.y - size.height / 2, width: size.width, height: size.height), angle: normal(angle))
        return turned.kept(on: rules)
    }

    /// By degrees, clockwise. What was nearly at a whole step goes there.
    static func step(_ place: Placement, by step: Int, rules: Placement.Rules) -> Placement {
        let now = place.angle * 180 / .pi, size = Double(abs(step))
        guard size > 0 else { return place }
        let next = step > 0 ? ((now + 0.01) / size).rounded(.down) * size + size : ((now - 0.01) / size).rounded(.up) * size - size
        return set(place, to: next * .pi / 180, rules: rules)
    }

    /// Whole degrees, clockwise as seen, from -179 to 180.
    static func degrees(_ angle: Double) -> Int {
        let whole = Int((normal(angle) * 180 / .pi).rounded())
        return whole <= -180 ? whole + 360 : whole
    }

    static func spoken(_ angle: Double) -> String {
        let degrees = degrees(angle)
        switch degrees {
        case 0: return "Straight"
        case 180: return "Upside down"
        default: return "\(abs(degrees)) \(abs(degrees) == 1 ? "degree" : "degrees") to the \(degrees > 0 ? "right" : "left")"
        }
    }

    private static func normal(_ angle: Double) -> Double {
        let turned = remainder(angle, 2 * .pi)
        // So that straight is exactly straight.
        return abs(turned) < 1e-9 ? 0 : turned
    }

    // MARK: The handle

    enum Side: CaseIterable, Sendable { case bottom, top, right, left }

    /// Beside the middle of one side, far enough away that it takes no touch from the corners or the object itself. `corners`
    /// and `free` are on the screen. The side stays the same while the finger turns it, so pass it again then.
    static func handle(beside corners: [CGPoint], in free: CGRect, side: Side? = nil) -> (side: Side, edge: CGPoint, place: CGPoint)? {
        guard corners.count == 4 else { return nil }
        let found = Side.allCases.compactMap { handle(beside: corners, side: $0) }
        if let side { return found.first { $0.side == side } }
        let room = free.insetBy(dx: reach, dy: reach)
        func outside(_ point: CGPoint) -> Double { hypot(max(room.minX - point.x, point.x - room.maxX, 0), max(room.minY - point.y, point.y - room.maxY, 0)) }
        return found.first { outside($0.place) == 0 } ?? found.min { outside($0.place) < outside($1.place) }
    }

    private static func handle(beside corners: [CGPoint], side: Side) -> (side: Side, edge: CGPoint, place: CGPoint)? {
        let pair: (Int, Int), across: (Int, Int)
        switch side {
        case .bottom: (pair, across) = ((3, 2), (0, 3))
        case .top: (pair, across) = ((0, 1), (3, 0))
        case .right: (pair, across) = ((1, 2), (0, 1))
        case .left: (pair, across) = ((0, 3), (1, 0))
        }
        let out = CGPoint(x: corners[across.1].x - corners[across.0].x, y: corners[across.1].y - corners[across.0].y), depth = hypot(out.x, out.y)
        guard depth > 1e-6 else { return nil }
        let edge = CGPoint(x: (corners[pair.0].x + corners[pair.1].x) / 2, y: (corners[pair.0].y + corners[pair.1].y) / 2)
        let half = MarkGeometry.distance(corners[pair.0], corners[pair.1]) / 2
        let shortest = min(MarkGeometry.distance(corners[0], corners[1]), MarkGeometry.distance(corners[0], corners[3]))
        // See PlacementGrip: 26 around a corner, and a margin around small objects.
        let fromCorners = (26 + reach + 1) * (26 + reach + 1) - half * half, fromObject = max(4, (44 - shortest) / 2) + reach + 1
        let distance = max(fromObject, max(fromCorners, 0).squareRoot())
        return (side, edge, CGPoint(x: edge.x + out.x / depth * distance, y: edge.y + out.y / depth * distance))
    }
}
