import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// What a hand means when it draws nearly level, nearly upright or nearly at 45 degrees.
enum LineSnap {
    /// In degrees, to each side.
    static let tolerance = 4.0

    /// The end of a line from `start`, put onto the nearest of the eight directions if it is close to it.
    static func end(from start: CGPoint, to end: CGPoint) -> (point: CGPoint, isSnapped: Bool) {
        let length = MarkGeometry.distance(start, end)
        guard length > 0 else { return (end, false) }
        let angle = atan2(end.y - start.y, end.x - start.x), step = Double.pi / 4, nearest = (angle / step).rounded()
        guard abs(angle - nearest * step) <= tolerance * .pi / 180 else { return (end, false) }
        // As far as the finger went in that direction, so that it stays beside the finger.
        let along = length * cos(angle - nearest * step)
        // Exact, and not off by the last digit of a cosine.
        let directions: [(Double, Double)] = [(1, 0), (0.5.squareRoot(), 0.5.squareRoot()), (0, 1), (-0.5.squareRoot(), 0.5.squareRoot())]
        let index = ((Int(nearest) % 8) + 8) % 8, direction = directions[index % 4], sign = index < 4 ? 1.0 : -1.0
        return (CGPoint(x: start.x + along * direction.0 * sign, y: start.y + along * direction.1 * sign), true)
    }
}

/// A felt marker over a scan. A stripe that was meant to be straight becomes straight.
enum MarkerStripe {
    static let width = 12.0

    /// The ends of the stripe if it is nearly level and nearly straight, otherwise the points as they are.
    static func straightened(_ points: [CGPoint], width: Double = width) -> [CGPoint] {
        guard let first = points.first, let last = points.last, points.count > 2 else { return points }
        let across = last.x - first.x, down = last.y - first.y
        guard abs(across) > 2 * width, abs(down) < abs(across) * 0.14 else { return points }
        guard points.allSatisfy({ MarkGeometry.distance($0, from: first, to: last) <= width * 0.6 }) else { return points }
        guard abs(down) < abs(across) * 0.05 else { return [first, last] }
        let middle = points.reduce(0) { $0 + $1.y } / Double(points.count)
        return [CGPoint(x: first.x, y: middle), CGPoint(x: last.x, y: middle)]
    }
}

/// The colours to choose from, all 0xRRGGBB.
enum MarkColors {
    /// For the pen, shapes, lines on text and stamps.
    static let inks: [UInt32] = [Palette.ink, Palette.oxblood, 0xB3261E, 0x1F4E79, 0x2E6B3E]
    /// For highlights and notes. Light, so that words below stay readable.
    static let markers: [UInt32] = [0xFFE48A, 0xC5E8B0, 0xF8C3D0, 0xB9DBF5, 0xFFD0A0]

    private static let names: [UInt32: String] = [
        Palette.ink: "black", Palette.oxblood: "dark red", 0xB3261E: "red", 0x1F4E79: "blue", 0x2E6B3E: "green",
        0xFFE48A: "yellow", 0xC5E8B0: "green", 0xF8C3D0: "pink", 0xB9DBF5: "blue", 0xFFD0A0: "orange"
    ]

    static func choices(for kind: Mark.Kind) -> [UInt32] { kind == .highlight || kind == .note ? markers : inks }

    /// In small letters. The nearest of the colours above, for those of other programs.
    static func name(_ color: UInt32) -> String {
        if let name = names[color] { return name }
        let parts = parts(color), high = parts.max() ?? 0, low = parts.min() ?? 0
        if high - low < 0.12 { return high < 0.3 ? "black" : high > 0.9 ? "white" : "grey" }
        let hue: Double
        switch high {
        case parts[0]: hue = ((parts[1] - parts[2]) / (high - low) + 6).truncatingRemainder(dividingBy: 6) * 60
        case parts[1]: hue = ((parts[2] - parts[0]) / (high - low) + 2) * 60
        default: hue = ((parts[0] - parts[1]) / (high - low) + 4) * 60
        }
        let bounds: [(Double, String)] = [(18, "red"), (44, "orange"), (70, "yellow"), (165, "green"), (255, "blue"), (290, "purple"), (340, "pink")]
        return bounds.first { hue < $0.0 }?.1 ?? "red"
    }

    private static func parts(_ color: UInt32) -> [Double] { [16, 8, 0].map { Double(color >> UInt32($0) & 0xFF) / 255 } }

    /// The lines on the sign of a note, as the engine draws them on a sheet of this colour.
    static func noteLines(on color: UInt32) -> UInt32 {
        let parts = [16, 8, 0].map { Double(color >> UInt32($0) & 0xFF) }
        let isLight = 0.3 * parts[0] + 0.59 * parts[1] + 0.11 * parts[2] > 90, goal = isLight ? 0.0 : 255.0, share = isLight ? 0.68 : 0.72
        return parts.reduce(0) { $0 << 8 | UInt32(($1 * (1 - share) + goal * share).rounded()) }
    }
}

extension PageMark {
    /// What VoiceOver says where the mark is. `words` are those of the document below it.
    func spoken(words: String? = nil) -> String {
        let by = mark.author.map { " by \($0)" } ?? ""
        func line(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let comment = mark.text.map(line).flatMap { $0.isEmpty ? nil : $0 }
        var said: String
        switch mark.kind {
        case .note: return "Note\(by): \(comment ?? "empty")" + answers
        case .stamp: return comment.map { "Stamp: \($0)" } ?? "Stamp"
        case .highlight: said = "Highlight, \(MarkColors.name(mark.color))"
        case .underline, .squiggly: said = "Underline"
        case .strikeout: said = "Strikethrough"
        case .ink: said = mark.multiplies ? "Marker, \(MarkColors.name(mark.color))" : "Pen drawing"
        case .line: said = "Line"
        case .arrow: said = "Arrow"
        case .rectangle: said = "Box"
        case .ellipse: said = "Oval"
        case .other: said = subtype == "FreeText" ? "Text" : "Mark"
        }
        if let words = words.map(line), !words.isEmpty { said += ": \(words)" }
        if let comment { said += mark.kind == .other ? ": \(comment)" : ". Comment\(by): \(comment)" }
        return said + answers
    }

    private var answers: String { replyCount == 0 ? "" : replyCount == 1 ? ", 1 answer" : ", \(replyCount) answers" }

    /// Whether it has a comment, or can get one. The text of a stamp only says what it shows, and that of a text box is on the page.
    var takesNote: Bool {
        guard mark.kind != .stamp, subtype != "FreeText" else { return false }
        return mark.text != nil || abilities.contains(.write)
    }

    /// What of a mark that isn't in the file yet can be changed: the same as afterwards.
    init(new mark: Mark) {
        var abilities = Abilities.all
        if mark.kind == .stamp { abilities.remove(.recolor) }
        if mark.kind == .note { abilities.remove(.resize) }
        if mark.kind.isOnText { abilities.subtract([.move, .resize]) }
        self.init(mark: mark, abilities: abilities)
    }

    /// The same after a change. What it covers is known for the kinds that can be made here; of others it moves along.
    func changed(to new: Mark) -> PageMark {
        guard new != mark else { return self }
        var changed = self
        changed.mark = new
        switch new.kind {
        case .other: if new.points.count > 1 { changed.bounds = CGRect(around: new.points) }
        case .note:
            if let from = mark.points.first, let to = new.points.first { changed.bounds = bounds.offsetBy(dx: to.x - from.x, dy: to.y - from.y) }
        default: if new.points != mark.points || new.strokes != mark.strokes || new.width != mark.width { changed.bounds = new.bounds }
        }
        return changed
    }

    /// The frame for moving it by hand. nil for marks on text, lines and arrows.
    var frame: Placement? {
        if mark.kind == .other { return bounds.isNull || bounds.isEmpty ? nil : Placement(bounds) }
        if mark.kind == .note { return bounds.isNull ? nil : Placement(bounds) }
        return mark.placement ?? (mark.kind == .stamp && !bounds.isNull ? Placement(bounds) : nil)
    }

    /// The mark in another place. Of other programs' marks only the bounds are known, so those are what changes.
    func placed(from old: Placement, to new: Placement) -> Mark {
        guard mark.kind == .other else { return mark.placed(from: old, to: new) }
        var placed = mark
        placed.points = [new.bounds.origin, CGPoint(x: new.bounds.maxX, y: new.bounds.maxY)]
        return placed
    }
}
