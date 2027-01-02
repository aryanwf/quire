import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Evens out the small steps in which a screen reports a slow finger. Every point moves towards the middle of its neighbours
/// along the line, within a few points of the screen. A quick finger leaves no neighbours that close, so its line stays as
/// it is. So do corners, and both ends: the newest point is always exactly where the finger is, and nothing lags behind.
///
/// The result depends only on the points, so what was shown while drawing is what remains.
struct StrokeCalming: Equatable, Sendable {
    /// In points of the screen: how far neighbours count, and over which distance the direction is judged.
    private static let reach = 4.2, span = 5.0
    /// A finger that rests reports the same place for ever.
    private static let mostNeighbours = 60

    private let unit: Double
    private var raw: [CGPoint] = []
    /// Evened out, as many as were added.
    private(set) var points: [CGPoint] = []
    /// So many at the beginning don't change any more.
    private(set) var settled = 0

    /// `scale` is how large one unit of the points is on the screen.
    init(scale: Double = 1) { unit = 1 / max(scale, 0.0001) }

    static func calmed(_ points: [CGPoint], scale: Double = 1) -> [CGPoint] {
        var calming = StrokeCalming(scale: scale)
        calming.add(points)
        return calming.points
    }

    mutating func add(_ new: [CGPoint]) {
        guard !new.isEmpty else { return }
        raw += new
        points.removeLast(points.count - settled)
        var isSettling = true
        for index in settled..<raw.count {
            let (point, isFinal) = calmed(at: index)
            points.append(point)
            if isSettling, isFinal { settled += 1 } else { isSettling = false }
        }
    }

    /// The last point in one direction that is needed for a place, and whether there are enough of them.
    private func end(from index: Int, by step: Int) -> (index: Int, isEnough: Bool) {
        var at = index, count = 0
        while raw.indices.contains(at + step) {
            at += step
            count += 1
            if MarkGeometry.distance(raw[at], raw[index]) >= Self.span * unit || count == Self.mostNeighbours { return (at, true) }
        }
        return (at, false)
    }

    private func calmed(at index: Int) -> (point: CGPoint, isFinal: Bool) {
        let here = raw[index], before = end(from: index, by: -1), after = end(from: index, by: 1)
        // As far on one side as on the other, so that the ends don't pull.
        let far = [before, after].map { $0.isEnough ? Self.span * unit : MarkGeometry.distance(raw[$0.index], here) }
        let reach = min(Self.reach * unit, far[0], far[1]), strength = straightness(raw[before.index], here, raw[after.index])
        guard reach > 0, strength > 0 else { return (here, after.isEnough) }
        var x = Double(here.x), y = Double(here.y), sum = 1.0
        for neighbour in before.index...after.index where neighbour != index {
            let part = MarkGeometry.distance(raw[neighbour], here) / reach
            guard part < 1 else { continue }
            let weight = exp(-4.5 * part * part)
            x += weight * raw[neighbour].x
            y += weight * raw[neighbour].y
            sum += weight
        }
        return (CGPoint(x: here.x + (x / sum - here.x) * strength, y: here.y + (y / sum - here.y) * strength), after.isEnough)
    }

    /// 1 where the line goes straight on, 0 at a corner.
    private func straightness(_ before: CGPoint, _ here: CGPoint, _ after: CGPoint) -> Double {
        let length = MarkGeometry.distance(before, here) * MarkGeometry.distance(here, after)
        guard length > 0 else { return 0 }
        let turn = ((here.x - before.x) * (after.x - here.x) + (here.y - before.y) * (after.y - here.y)) / length
        // From 60 degrees on nothing, up to 25 everything.
        return min(max((turn - 0.5) / 0.4, 0), 1)
    }
}
