import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// What a stroke looks like.
struct PenStyle: Codable, Equatable, Sendable {
    /// 0xRRGGBB
    var color: UInt32 = 0
    var opacity = 1.0
    var width = 1.5
    /// A felt marker drawn by hand.
    var multiplies = false
}

/// Strokes that belong together, such as the letters of a word, become one mark, so that they are selected and moved as
/// one. Each stroke stays a step of its own for undo.
struct StrokeGrouping: Equatable, Sendable {
    /// From lifting the pen to the next touch, in seconds.
    static let longestPause = 1.2
    /// Every stroke writes the whole mark again, so a mark doesn't grow forever.
    static let mostStrokes = 80

    private let id: String
    private let page: Int
    private let style: PenStyle
    /// Of its strokes without their width.
    private var area: CGRect
    private var end: TimeInterval

    /// The change that a finished stroke is. `last` is what the call before returned; `marks` are those of the page now,
    /// with everything that isn't stored yet: a mark that was undone or erased doesn't get another stroke.
    static func change(
        adding stroke: Stroke, from start: TimeInterval, to end: TimeInterval, style: PenStyle, page: Int, pageSize: CGSize,
        after last: StrokeGrouping?, marks: [Mark], author: String? = nil, now: Date = Date()
    ) -> (change: MarkChange, group: StrokeGrouping) {
        let area = CGRect(around: stroke.points)
        if var group = last, group.page == page, group.style == style, let mark = marks.first(where: { $0.id == group.id }),
           mark.strokes.count < mostStrokes, start >= group.end, start - group.end <= longestPause,
           MarkGeometry.distance(area, group.area) <= group.reach(pageSize) {
            group.area = group.area.union(area)
            group.end = end
            return (.addStroke(stroke, to: group.id, page: page), group)
        }
        let mark = Mark(
            id: Mark.newID(), kind: .ink, strokes: [stroke], color: style.color, opacity: style.opacity, width: style.width,
            multiplies: style.multiplies, author: author, modified: Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded())
        )
        return (.add(mark, page: page), StrokeGrouping(id: mark.id, page: page, style: style, area: area, end: end))
    }

    /// How far the next stroke may be away. Letters stand closer together than words, and that grows with the writing.
    /// The height of a dot or a dash says nothing, so there is a least distance, for the page and for the pen.
    private func reach(_ page: CGSize) -> Double {
        let side = min(page.width, page.height)
        return min(max(area.height * 0.5, side * 0.01, style.width * 3), side * 0.06) + style.width
    }
}

/// Leaves out the points of a stroke that nobody would miss. What counts is the curve that the engine draws through the
/// rest, see `smoothStroke` in core/src/smooth.cpp: it has to pass the others closely enough.
enum StrokeThinning {
    /// In points. At eight times the size this is less than half a point on the screen.
    static let tolerance = 0.05

    private struct Sample {
        let place: CGPoint
        let force: Double
    }

    /// The stroke with fewer points, on a grid of 1/100 point.
    static func thinned(_ stroke: Stroke, width: Double, tolerance: Double = tolerance) -> Stroke {
        let forces = stroke.forces?.count == stroke.points.count ? stroke.forces : nil
        var samples: [Sample] = []
        for (index, point) in stroke.points.enumerated() where abs(point.x) < 1e7 && abs(point.y) < 1e7 {
            let place = CGPoint(x: (point.x * 100).rounded() / 100, y: (point.y * 100).rounded() / 100)
            let force = forces.map { $0[index].isFinite ? ($0[index] * 1000).rounded() / 1000 : 0 } ?? 0
            if samples.last?.place != place { samples.append(Sample(place: place, force: force)) }
        }
        let kept = samples.count > 2 ? needed(samples, width: forces == nil ? 0 : width, tolerance) : samples
        return Stroke(points: kept.map(\.place), forces: forces.map { _ in kept.map(\.force) })
    }

    /// Starts with the ends, and adds the worst point of each part until the curve passes all of them.
    private static func needed(_ samples: [Sample], width: Double, _ tolerance: Double) -> [Sample] {
        var kept = [0, samples.count / 2, samples.count - 1], isDone = false
        while !isDone {
            isDone = true
            var next = [0]
            for part in 1..<kept.count {
                let first = kept[part - 1], last = kept[part]
                defer { next.append(last) }
                guard last > first + 1 else { continue }
                let a = samples[first].place, b = samples[last].place
                let before = part > 1 ? samples[kept[part - 2]].place : nil, after = part + 1 < kept.count ? samples[kept[part + 1]].place : nil
                let curve = curve(
                    before.flatMap { turnsBack($0, a, b) ? nil : $0 }, a, b, after.flatMap { turnsBack(a, b, $0) ? nil : $0 }
                )
                var worst = tolerance, found: Int?
                for index in first + 1..<last {
                    let share = Double(index - first) / Double(last - first), force = samples[first].force + share * (samples[last].force - samples[first].force)
                    let error = max(MarkGeometry.distance(samples[index].place, toLine: curve), abs(samples[index].force - force) * width)
                    if error > worst { (worst, found) = (error, index) }
                }
                guard let found else { continue }
                next.append(found)
                isDone = false
            }
            kept = next
        }
        return kept.map { samples[$0] }
    }

    /// Where the pen turns back, the engine ends the line and begins a new one.
    private static func turnsBack(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> Bool {
        let lengths = MarkGeometry.distance(a, b) * MarkGeometry.distance(b, c)
        return lengths > 0 && ((b.x - a.x) * (c.x - b.x) + (b.y - a.y) * (c.y - b.y)) / lengths < -0.8
    }

    /// The part of a centripetal Catmull-Rom curve from `a` to `b`, in short straight pieces.
    private static func curve(_ before: CGPoint?, _ a: CGPoint, _ b: CGPoint, _ after: CGPoint?) -> [CGPoint] {
        func root(_ first: CGPoint, _ second: CGPoint) -> Double { max(MarkGeometry.distance(first, second), 1e-9).squareRoot() }
        func middle(_ first: CGPoint, _ second: CGPoint) -> CGPoint { CGPoint(x: (first.x + second.x) / 2, y: (first.y + second.y) / 2) }
        /// The control point next to `near`, where the curve comes from `outer` and goes on to `far`.
        func control(_ outer: CGPoint, _ near: CGPoint, _ far: CGPoint) -> CGPoint {
            let x = root(outer, near), y = root(near, far), k = 3 * x * (x + y), f = 2 * x * x + 3 * x * y + y * y
            return CGPoint(x: (x * x * far.x - y * y * outer.x + f * near.x) / k, y: (x * x * far.y - y * y * outer.y + f * near.y) / k)
        }
        var first = before.map { control($0, a, b) }, second = after.map { control($0, b, a) }
        if first == nil { first = second.map { middle(a, $0) } }
        if second == nil { second = first.map { middle(b, $0) } }
        guard let first, let second else { return [a, b] }
        return (0...16).map { step in
            let t = Double(step) / 16, u = 1 - t, p = u * u * u, q = 3 * u * u * t, r = 3 * u * t * t, s = t * t * t
            return CGPoint(x: p * a.x + q * first.x + r * second.x + s * b.x, y: p * a.y + q * first.y + r * second.y + s * b.y)
        }
    }
}

/// One wipe with the eraser. It takes whole strokes, and all of them together are one step for undo.
struct StrokeEraser: Equatable, Sendable {
    /// By mark, the places of its touched strokes.
    private(set) var touched: [String: Set<Int>] = [:]

    var isEmpty: Bool { touched.isEmpty }

    /// Moves it from one point to the next. `radius` is half its width, in points of the page. Pass the marks that may be
    /// erased, as they were when the wipe began. Returns whether it touched something new.
    @discardableResult
    mutating func move(from start: CGPoint, to end: CGPoint, radius: Double, over marks: [Mark]) -> Bool {
        let way = CGRect(around: [start, end])
        var isNew = false
        for mark in marks where mark.kind == .ink {
            let reach = radius + mark.width / 2
            for (index, stroke) in mark.strokes.enumerated() where touched[mark.id]?.contains(index) != true {
                guard MarkGeometry.distance(CGRect(around: stroke.points), way) <= reach, Self.touches(stroke, start, end, reach) else { continue }
                touched[mark.id, default: []].insert(index)
                isNew = true
            }
        }
        return isNew
    }

    /// What is left of the marks, for showing it during the wipe.
    func remaining(of mark: Mark) -> Mark? {
        guard let gone = touched[mark.id] else { return mark }
        var mark = mark
        mark.strokes = mark.strokes.enumerated().filter { !gone.contains($0.offset) }.map(\.element)
        return mark.strokes.isEmpty ? nil : mark
    }

    /// The whole wipe. A mark without strokes goes. nil if nothing was touched.
    func change(of marks: [Mark], page: Int) -> MarkChange? {
        var actions: [MarkAction] = [], count = 0
        for mark in marks {
            guard let gone = touched[mark.id] else { continue }
            count += gone.count
            if let rest = remaining(of: mark) {
                actions.append(.change(mark.id, MarkEdit(strokes: rest.strokes)))
            } else {
                actions.append(.remove(mark.id))
            }
        }
        return actions.isEmpty ? nil : MarkChange(page: page, actions: actions, summary: MarkSummary(kind: .ink, verb: .erased, count: count))
    }

    private static func touches(_ stroke: Stroke, _ start: CGPoint, _ end: CGPoint, _ reach: Double) -> Bool {
        let points = stroke.points
        guard let first = points.first else { return false }
        if MarkGeometry.distance(first, from: start, to: end) <= reach { return true }
        return points.indices.dropFirst().contains { MarkGeometry.distance(points[$0 - 1], points[$0], to: start, end) <= reach }
    }
}
