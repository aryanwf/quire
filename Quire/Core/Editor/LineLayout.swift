import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Where the caret, the selection and the underlines go while a line is typed. In points on the page as displayed,
/// like the plan it is made from. Places in the text are UTF-16 offsets, as text fields count.
struct LineLayout: Equatable, Sendable {
    struct Caret: Equatable, Sendable {
        /// On the baseline.
        let point: CGPoint
        /// From the baseline to 1 em above it.
        let up: CGPoint
    }

    struct Mark: Equatable, Sendable {
        let text: String
        let place: LetterPlace
    }

    /// The offsets at which a caret can stand, in order, with its place there.
    private let stops: [(offset: Int, caret: Caret)]
    /// Letters that the original font can't draw. They are underlined.
    let foreign: [Mark]
    /// Letters that nothing can draw yet. The page doesn't show them, so the editor does, in a way that can't be
    /// mistaken for the page.
    let missing: [Mark]

    static func == (first: LineLayout, second: LineLayout) -> Bool {
        first.foreign == second.foreign && first.missing == second.missing
            && first.stops.map(\.offset) == second.stops.map(\.offset) && first.stops.map(\.caret) == second.stops.map(\.caret)
    }

    /// nil if the plan has no places. `text` is what was typed, which can have spaces at its ends that the plan leaves out.
    init?(text: String, plan: EditPlan) {
        self.init(text: text, letters: plan.letters, places: plan.places)
    }

    init?(text: String, letters: [PlannedLetter], places: [LetterPlace]) {
        guard let first = places.first, let last = places.last, letters.count == places.count else { return nil }
        let size = hypot(first.up.x, first.up.y)
        let direction = size > 0 ? CGPoint(x: -first.up.y / size, y: first.up.x / size) : CGPoint(x: 1, y: 0)
        let spaces = zip(letters, places).filter { $0.0.text == " " }.map { hypot($0.1.end.x - $0.1.start.x, $0.1.end.y - $0.1.start.y) }.sorted()
        let space = spaces.isEmpty ? size * 0.25 : spaces[spaces.count / 2]

        var stops: [(offset: Int, caret: Caret)] = []
        var offset = 0, letter = 0, used = 0, beyond: CGFloat = 0
        var isLeading = true
        for character in text {
            let isBlank = character.isWhitespace
            if isLeading, isBlank {
                stops.append((offset, Caret(point: first.start, up: first.up)))
            } else {
                isLeading = false
                var needed = String(character).precomposedStringWithCanonicalMapping.unicodeScalars.count
                if letter < letters.count {
                    let place = places[letter], count = max(letters[letter].text.unicodeScalars.count, 1)
                    let share = CGFloat(used) / CGFloat(count)
                    stops.append((offset, Caret(
                        point: CGPoint(x: place.start.x + (place.end.x - place.start.x) * share, y: place.start.y + (place.end.y - place.start.y) * share),
                        up: place.up
                    )))
                    while needed > 0, letter < letters.count {
                        let left = max(letters[letter].text.unicodeScalars.count, 1) - used
                        let taken = min(left, needed)
                        needed -= taken
                        used += taken
                        if taken == left { letter += 1; used = 0 }
                    }
                } else {
                    stops.append((offset, Self.caret(after: last, by: beyond, along: direction)))
                    beyond += space
                }
            }
            offset += character.utf16.count
        }
        stops.append((offset, letter == 0 && used == 0 ? Caret(point: first.start, up: first.up) : Self.caret(after: last, by: beyond, along: direction)))
        self.stops = stops
        let marks = zip(letters, places).map { (step: $0.0.step, mark: Mark(text: $0.0.text, place: $0.1)) }
        foreign = marks.filter { $0.step > .original }.map(\.mark)
        missing = marks.filter { $0.step == .refused }.map(\.mark)
    }

    private static func caret(after place: LetterPlace, by distance: CGFloat, along direction: CGPoint) -> Caret {
        Caret(point: CGPoint(x: place.end.x + direction.x * distance, y: place.end.y + direction.y * distance), up: place.up)
    }

    /// Where carets can stand: the offset, and how far along the line that is.
    var columns: [(offset: Int, distance: CGFloat)] {
        let first = stops[0].caret, size = max(hypot(first.up.x, first.up.y), 0.0001)
        return stops.map { stop in
            let x = stop.caret.point.x - first.point.x, y = stop.caret.point.y - first.point.y
            return (stop.offset, (x * -first.up.y + y * first.up.x) / size)
        }
    }

    func caret(at offset: Int) -> Caret {
        (stops.last { $0.offset <= offset } ?? stops[0]).caret
    }

    /// The place in the text that is nearest to a point on the page.
    func offset(nearest point: CGPoint) -> Int {
        func distance(_ caret: Caret) -> CGFloat {
            let middle = CGPoint(x: caret.point.x + caret.up.x * 0.35, y: caret.point.y + caret.up.y * 0.35)
            return hypot(middle.x - point.x, middle.y - point.y)
        }
        return stops.min { distance($0.caret) < distance($1.caret) }?.offset ?? 0
    }

    /// The corners of the area behind a selection, or nil if it is empty.
    func corners(of range: Range<Int>) -> [CGPoint]? {
        guard !range.isEmpty else { return nil }
        let start = caret(at: range.lowerBound), end = caret(at: range.upperBound)
        guard start.point != end.point else { return nil }
        return [Self.point(start, -0.25), Self.point(end, -0.25), Self.point(end, 0.92), Self.point(start, 0.92)]
    }

    /// The corners of the whole line: along the bottom, then back along the top.
    var outline: [CGPoint] {
        let start = stops[0].caret, end = stops[stops.count - 1].caret
        return [Self.point(start, -0.25), Self.point(end, -0.25), Self.point(end, 0.92), Self.point(start, 0.92)]
    }

    private static func point(_ caret: Caret, _ share: CGFloat) -> CGPoint {
        CGPoint(x: caret.point.x + caret.up.x * share, y: caret.point.y + caret.up.y * share)
    }

    /// The letter a caret stands behind, or the first one.
    static func letter(before offset: Int, in text: String, of letters: [PlannedLetter]) -> PlannedLetter? {
        let lead = text.prefix { $0.isWhitespace }
        var scalars = 0, at = 0
        for character in text {
            guard at + character.utf16.count <= offset else { break }
            at += character.utf16.count
            if at > lead.utf16.count { scalars += String(character).precomposedStringWithCanonicalMapping.unicodeScalars.count }
        }
        var seen = 0
        for letter in letters {
            seen += letter.text.unicodeScalars.count
            if seen >= scalars { return letter }
        }
        return letters.last
    }

    /// The word around a place in the text, for a double tap.
    static func word(at offset: Int, in text: String) -> Range<Int> {
        var words: [(range: Range<Int>, isSpace: Bool)] = []
        var at = 0
        for character in text {
            let end = at + character.utf16.count, isSpace = character.isWhitespace
            if let last = words.last, last.isSpace == isSpace {
                words[words.count - 1].range = last.range.lowerBound..<end
            } else {
                words.append((at..<end, isSpace))
            }
            at = end
        }
        return (words.first { !$0.isSpace && $0.range.lowerBound <= offset && offset <= $0.range.upperBound } ?? words.first { $0.range.contains(offset) })?.range ?? 0..<0
    }
}

enum LineFinder {
    /// The line under a finger. Small text is hard to hit, so the nearest one within reach counts.
    static func line(at point: CGPoint, in lines: [EditableLine], reach: CGFloat) -> EditableLine? {
        lines.map { (line: $0, distance: distance(from: point, to: $0.corners)) }
            .filter { $0.distance.edge <= reach }
            .min { ($0.distance.edge, $0.distance.middle) < ($1.distance.edge, $1.distance.middle) }?.line
    }

    /// To the edge of a rectangle that can be turned, 0 inside it, and to the line through its middle.
    private static func distance(from point: CGPoint, to corners: [CGPoint]) -> (edge: CGFloat, middle: CGFloat) {
        guard corners.count == 4 else { return (.infinity, .infinity) }
        func measure(_ end: CGPoint) -> (length: CGFloat, along: CGFloat) {
            let x = end.x - corners[0].x, y = end.y - corners[0].y, length = hypot(x, y)
            guard length > 0 else { return (0, 0) }
            return (length, ((point.x - corners[0].x) * x + (point.y - corners[0].y) * y) / length)
        }
        let across = measure(corners[1]), up = measure(corners[3])
        func beyond(_ side: (length: CGFloat, along: CGFloat)) -> CGFloat { max(-side.along, side.along - side.length, 0) }
        return (hypot(beyond(across), beyond(up)), abs(up.along - up.length * 0.45))
    }
}
