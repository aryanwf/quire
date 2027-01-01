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

enum StrokeThinning {
    /// In points. At eight times the size this is less than half a point on the screen.
    static let tolerance = 0.04
    /// The engine draws curves through the points. Without one now and then, a curve that follows a long straight part
    /// would bend it.
    static let longestGap = 12.0

    /// The stroke without the points that nobody would miss, on a grid of 1/100 point.
    static func thinned(_ stroke: Stroke, width: Double, tolerance: Double = tolerance) -> Stroke {
        let forces = stroke.forces?.count == stroke.points.count ? stroke.forces : nil
        var points: [(place: CGPoint, force: Double)] = []
        for (index, point) in stroke.points.enumerated() where abs(point.x) < 1e7 && abs(point.y) < 1e7 {
            let place = CGPoint(x: (point.x * 100).rounded() / 100, y: (point.y * 100).rounded() / 100)
            let force = forces.map { $0[index].isFinite ? ($0[index] * 1000).rounded() / 1000 : 0 } ?? 0
            if points.last?.place == place { continue }
            points.append((place, force))
        }
        guard points.count > 2 else { return Stroke(points: points.map(\.place), forces: forces.map { _ in points.map(\.force) }) }

        // Ramer, Douglas and Peucker, without recursion. Force counts as a difference in width.
        var isKept = [Bool](repeating: false, count: points.count), open = [(0, points.count - 1)]
        isKept[0] = true
        isKept[points.count - 1] = true
        while let (first, last) = open.popLast() {
            guard last > first + 1 else { continue }
            let from = points[first], to = points[last]
            let dx = to.place.x - from.place.x, dy = to.place.y - from.place.y, length = dx * dx + dy * dy
            var worst = tolerance, found: Int?
            for index in first + 1..<last {
                let point = points[index]
                let along = length > 0 ? min(max(((point.place.x - from.place.x) * dx + (point.place.y - from.place.y) * dy) / length, 0), 1) : 0
                let offset = hypot(point.place.x - from.place.x - along * dx, point.place.y - from.place.y - along * dy)
                let force = forces == nil ? 0 : abs(point.force - from.force - along * (to.force - from.force)) * width
                if max(offset, force) > worst { (worst, found) = (max(offset, force), index) }
            }
            if found == nil, length > longestGap * longestGap { found = (first + last) / 2 }
            guard let found else { continue }
            isKept[found] = true
            open.append((first, found))
            open.append((found, last))
        }
        let kept = points.indices.filter { isKept[$0] }.map { points[$0] }
        return Stroke(points: kept.map(\.place), forces: forces.map { _ in kept.map(\.force) })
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
