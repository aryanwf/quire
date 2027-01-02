import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The way through a form with Previous and Next, and from a finger to a field.
struct FieldOrder: Sendable {
    /// Everything that can be filled in, across all pages. Of a group of radio buttons only one: the one that is on, or the first.
    let stops: [FormField]
    private let fields: [FormField]
    /// Places in `stops`, by the number of the group.
    private let groups: [Int: Int]

    init(_ form: DocumentForm) {
        var stops: [FormField] = [], groups: [Int: Int] = [:]
        for field in form.fields where field.canFill {
            guard field.kind == .radioButton else {
                stops.append(field)
                continue
            }
            if let place = groups[field.number] {
                if field.isOn, !stops[place].isOn { stops[place] = field }
            } else {
                groups[field.number] = stops.count
                stops.append(field)
            }
        }
        self.stops = stops
        self.groups = groups
        fields = form.fields
    }

    /// nil at the end. Also from a field that can't be filled in, and from any button of a group.
    func next(after field: FormField) -> FormField? {
        if let place = place(of: field) { return stops.indices.contains(place + 1) ? stops[place + 1] : nil }
        return stops.first { firstID(of: $0) > field.id }
    }

    func previous(before field: FormField) -> FormField? {
        if let place = place(of: field) { return place > 0 ? stops[place - 1] : nil }
        return stops.last { firstID(of: $0) < field.id }
    }

    /// The stop to begin with on a page, or on the next one that has any.
    func first(fromPage page: Int) -> FormField? { stops.first { $0.page >= page } }

    private func place(of field: FormField) -> Int? {
        if field.kind == .radioButton { return groups[field.number] }
        // They are in the order of their ids, apart from radio buttons.
        return stops.firstIndex { $0.id == field.id }
    }

    private func firstID(of stop: FormField) -> Int {
        guard stop.kind == .radioButton else { return stop.id }
        return fields.first { $0.number == stop.number && $0.canFill }?.id ?? stop.id
    }

    /// The smallest target for a finger.
    static let target = 44.0

    /// The field at a point of a page, in points from its top left. `scale` is how many points of the screen one point of the
    /// page takes up.
    ///
    /// Where fields overlap, the smallest counts, then the topmost. Beside a small field the nearest one that can be filled in
    /// counts, as far as its target reaches.
    static func field(at point: CGPoint, in fields: [FormField], scale: Double) -> FormField? {
        func size(_ field: FormField) -> Double { field.area.width * field.area.height }
        var hit: FormField?
        for field in fields where field.area.insetBy(dx: -0.01, dy: -0.01).contains(point) {
            if let best = hit, size(best) < size(field) { continue }
            hit = field
        }
        if let hit { return hit }
        guard scale > 0 else { return nil }
        let reach = target / scale
        var near: FormField?, least = Double.infinity
        for field in fields where field.canFill {
            let area = field.area
            let goal = area.insetBy(dx: min(0, (area.width - reach) / 2), dy: min(0, (area.height - reach) / 2))
            guard goal.contains(point) else { continue }
            let distance = hypot(max(area.minX - point.x, 0, point.x - area.maxX), max(area.minY - point.y, 0, point.y - area.maxY))
            if let best = near, distance > least || (distance == least && size(best) < size(field)) { continue }
            (near, least) = (field, distance)
        }
        return near
    }
}
