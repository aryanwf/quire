import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The place of an object on a page that can be moved and resized by hand: a rectangle, possibly turned. In points from
/// the top left of the page as displayed. Knows nothing about what the object is.
struct Placement: Equatable, Sendable {
    /// The corner that is the top left one for whoever looks at the object.
    private(set) var origin: CGPoint
    private(set) var size: CGSize
    /// In radians, clockwise as seen.
    let angle: Double

    init(_ rect: CGRect, angle: Double = 0) {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        self.angle = angle
        size = rect.size
        origin = .zero
        origin = offset(center, -rect.width / 2, -rect.height / 2)
    }

    /// Top left, top right, bottom right, bottom left as the reader of the object sees them. nil if they aren't those of
    /// a rectangle that can be seen.
    init?(corners: [CGPoint]) {
        guard corners.count == 4, corners.allSatisfy({ abs($0.x) < 1e7 && abs($0.y) < 1e7 }) else { return nil }
        let along = CGPoint(x: corners[1].x - corners[0].x, y: corners[1].y - corners[0].y)
        let down = CGPoint(x: corners[3].x - corners[0].x, y: corners[3].y - corners[0].y)
        let width = hypot(along.x, along.y), height = hypot(down.x, down.y)
        // The bottom has to be below the top, at a right angle, and the fourth corner where the others put it.
        let slack = 0.02 * max(width, height) + 0.01
        guard width > 0, height > 0, abs(along.x * down.x + along.y * down.y) <= slack * max(width, height),
              along.x * down.y - along.y * down.x > 0,
              hypot(corners[1].x + down.x - corners[2].x, corners[1].y + down.y - corners[2].y) <= slack else { return nil }
        origin = corners[0]
        size = CGSize(width: width, height: height)
        angle = atan2(along.y, along.x)
    }

    var corners: [CGPoint] { [point(0, 0), point(1, 0), point(1, 1), point(0, 1)] }
    var center: CGPoint { point(0.5, 0.5) }
    var bounds: CGRect { CGRect(around: corners) }

    /// A place in it: 0,0 is its top left corner, 1,1 the one at the bottom right.
    func point(_ across: Double, _ down: Double) -> CGPoint { offset(origin, across * size.width, down * size.height) }

    private func offset(_ point: CGPoint, _ along: Double, _ down: Double) -> CGPoint {
        CGPoint(x: point.x + along * cos(angle) - down * sin(angle), y: point.y + along * sin(angle) + down * cos(angle))
    }

    /// The way from a corner to a point, along and down the object.
    private func way(from start: CGPoint, to end: CGPoint) -> (along: Double, down: Double) {
        let dx = end.x - start.x, dy = end.y - start.y
        return (dx * cos(angle) + dy * sin(angle), dy * cos(angle) - dx * sin(angle))
    }

    // MARK: Handles

    enum Handle: CaseIterable, Sendable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

        static let corners: [Handle] = [.topLeft, .topRight, .bottomRight, .bottomLeft]

        /// Where it is, as for `point`.
        var place: (across: Double, down: Double) {
            switch self {
            case .topLeft: return (0, 0)
            case .top: return (0.5, 0)
            case .topRight: return (1, 0)
            case .right: return (1, 0.5)
            case .bottomRight: return (1, 1)
            case .bottom: return (0.5, 1)
            case .bottomLeft: return (0, 1)
            case .left: return (0, 0.5)
            }
        }
    }

    struct Rules: Equatable, Sendable {
        var pageSize: CGSize
        /// Then only the corners make sense as handles. One on a side works, too, and resizes about the middle.
        var keepsProportions = false
        /// No side gets shorter, unless it was before.
        var smallest = 12.0
        /// That much stays on the page both ways, or half of an object that is smaller than twice that.
        var graspable = 24.0
    }

    func position(of handle: Handle) -> CGPoint { point(handle.place.across, handle.place.down) }

    /// The nearest one within reach. With a small object corners go before sides, because they can do more.
    func handle(at point: CGPoint, among handles: [Handle] = Handle.allCases, reach: Double) -> Handle? {
        func nearest(_ handles: [Handle]) -> Handle? {
            handles.map { ($0, MarkGeometry.distance(position(of: $0), point)) }.filter { $0.1 <= reach }.min { $0.1 < $1.1 }?.0
        }
        return nearest(handles.filter(Handle.corners.contains)) ?? nearest(handles)
    }

    // MARK: Changes

    /// `way` is from the place where the drag began, and `self` the placement at that time.
    func moved(by way: CGSize, rules: Rules) -> Placement {
        var moved = self
        moved.origin = CGPoint(x: origin.x + way.width, y: origin.y + way.height)
        return moved.kept(on: rules)
    }

    /// The handle goes along with the finger, and the opposite side stays. The object doesn't turn over.
    func resized(_ handle: Handle, by way: CGSize, rules: Rules) -> Placement {
        let place = handle.place, drag = self.way(from: .zero, to: CGPoint(x: way.width, y: way.height))
        let least = (width: min(rules.smallest, size.width), height: min(rules.smallest, size.height))
        // How much longer the object gets, for each side that the handle pulls.
        var width = size.width + (place.across == 1 ? drag.along : place.across == 0 ? -drag.along : 0)
        var height = size.height + (place.down == 1 ? drag.down : place.down == 0 ? -drag.down : 0)
        if rules.keepsProportions, size.width > 0, size.height > 0 {
            let scale: Double
            if place.across == 0.5 {
                scale = height / size.height
            } else if place.down == 0.5 {
                scale = width / size.width
            } else {
                // The point of the diagonal that is nearest to the finger.
                scale = (width * size.width + height * size.height) / (size.width * size.width + size.height * size.height)
            }
            let kept = max(scale, least.width / size.width, least.height / size.height)
            (width, height) = (size.width * kept, size.height * kept)
        }
        let wanted = CGSize(width: max(width, least.width), height: max(height, least.height))
        func made(_ part: Double) -> Placement {
            var made = self
            made.size = CGSize(
                width: size.width + (wanted.width - size.width) * part, height: size.height + (wanted.height - size.height) * part
            )
            // What stays is on the other side of the handle.
            let fixed = (across: 1 - place.across, down: 1 - place.down), from = point(fixed.across, fixed.down), to = made.point(fixed.across, fixed.down)
            made.origin = CGPoint(x: made.origin.x + from.x - to.x, y: made.origin.y + from.y - to.y)
            return made
        }
        // An object that reaches over the edge could shrink until nothing of it is left on the page.
        let full = made(1)
        guard !full.isGraspable(rules), isGraspable(rules) else { return full }
        return made(Self.most { made($0).isGraspable(rules) })
    }

    /// The nearest place towards the page where there is enough of it to take hold of.
    func kept(on rules: Rules) -> Placement {
        guard !isGraspable(rules) else { return self }
        let middle = center, page = rules.pageSize
        let target = CGPoint(x: min(max(middle.x, 0), page.width), y: min(max(middle.y, 0), page.height))
        func at(_ part: Double) -> Placement {
            var moved = self
            moved.origin = CGPoint(x: origin.x + (target.x - middle.x) * (1 - part), y: origin.y + (target.y - middle.y) * (1 - part))
            return moved
        }
        return at(Self.most { at($0).isGraspable(rules) })
    }

    /// The largest part from 0 to 1 that is possible, if 0 is.
    private static func most(_ isPossible: (Double) -> Bool) -> Double {
        var good = 0.0, bad = 1.0
        for _ in 0..<30 {
            let middle = (good + bad) / 2
            if isPossible(middle) { good = middle } else { bad = middle }
        }
        return good
    }

    private func isGraspable(_ rules: Rules) -> Bool {
        let page = rules.pageSize, all = bounds
        // The edges of the page cut the object.
        var area = corners
        for (isVertical, limit, isLower) in [(false, 0.0, true), (false, Double(page.width), false), (true, 0.0, true), (true, Double(page.height), false)] {
            func depth(_ point: CGPoint) -> Double { (isVertical ? point.y : point.x) * (isLower ? 1 : -1) - (isLower ? limit : -limit) }
            var cut: [CGPoint] = []
            for (index, point) in area.enumerated() {
                let last = area[(index + area.count - 1) % area.count], from = depth(last), to = depth(point)
                if (from < 0) != (to < 0) {
                    let part = from / (from - to)
                    cut.append(CGPoint(x: last.x + (point.x - last.x) * part, y: last.y + (point.y - last.y) * part))
                }
                if to >= 0 { cut.append(point) }
            }
            area = cut
        }
        let left = CGRect(around: area)
        // The centre on the edge has to be enough, and the page can be tiny.
        func least(_ side: Double, _ page: Double) -> Double { min(rules.graspable, side / 2, page / 2) }
        return !left.isNull && left.width >= least(all.width, page.width) - 1e-6 && left.height >= least(all.height, page.height) - 1e-6
    }

    // MARK: What is inside

    /// Where a point of the object is after it was moved from here to `other`.
    func map(_ point: CGPoint, to other: Placement) -> CGPoint {
        let way = way(from: origin, to: point)
        return other.point(size.width > 0 ? way.along / size.width : 0, size.height > 0 ? way.down / size.height : 0)
    }
}

/// A line that is moved as a whole or by one of its ends.
struct LinePlacement: Equatable, Sendable {
    var start: CGPoint, end: CGPoint

    enum Handle: CaseIterable, Sendable { case start, end }

    func handle(at point: CGPoint, reach: Double) -> Handle? {
        let first = MarkGeometry.distance(start, point), second = MarkGeometry.distance(end, point)
        guard min(first, second) <= reach else { return nil }
        // Of a very short line, the end: that is where it was being drawn.
        return first < second ? .start : .end
    }

    /// Its middle stays on the page.
    func moved(by way: CGSize, rules: Placement.Rules) -> LinePlacement {
        let page = rules.pageSize, x = (start.x + end.x) / 2, y = (start.y + end.y) / 2
        let dx = min(max(x + way.width, 0), page.width) - x, dy = min(max(y + way.height, 0), page.height) - y
        return LinePlacement(start: CGPoint(x: start.x + dx, y: start.y + dy), end: CGPoint(x: end.x + dx, y: end.y + dy))
    }

    /// The end stays on the page, and as far from the other one as the rules say.
    func moved(_ handle: Handle, by way: CGSize, rules: Placement.Rules) -> LinePlacement {
        let old = handle == .start ? start : end, other = handle == .start ? end : start, page = rules.pageSize
        var new = CGPoint(x: min(max(old.x + way.width, 0), page.width), y: min(max(old.y + way.height, 0), page.height))
        let length = MarkGeometry.distance(old, other), least = min(rules.smallest, length), now = MarkGeometry.distance(new, other)
        if now < least {
            // In the direction it has now, or had before.
            let from = now > 0.001 ? new : old, far = max(MarkGeometry.distance(from, other), 0.001)
            new = CGPoint(x: other.x + (from.x - other.x) / far * least, y: other.y + (from.y - other.y) / far * least)
        }
        return handle == .start ? LinePlacement(start: new, end: end) : LinePlacement(start: start, end: new)
    }
}

extension Mark {
    /// The frame for moving and resizing it. nil for a mark on text, which stays with its words, and for lines and
    /// arrows, see `linePlacement`.
    var placement: Placement? {
        if kind.isOnText || kind == .line || kind == .arrow { return nil }
        if kind == .stamp { return Placement(corners: points) }
        // A dot has no size without the width of its line.
        let box = kind == .rectangle || kind == .ellipse ? outline : bounds
        return box.isNull ? nil : Placement(box)
    }

    var linePlacement: LinePlacement? {
        guard kind == .line || kind == .arrow, points.count == 2 else { return nil }
        return LinePlacement(start: points[0], end: points[1])
    }

    func placed(from old: Placement, to new: Placement) -> Mark { mapped { old.map($0, to: new) } }

    func placed(_ line: LinePlacement) -> Mark {
        var mark = self
        mark.points = [line.start, line.end]
        return mark
    }
}
