import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Something drawn or written on a page with the mark-up tools: a standard annotation in the file.
///
/// Positions are in points from the top left of the page as displayed.
struct Mark: Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// Made by another program, of a kind that can't be made here.
        case other
        case highlight, underline, strikeout, squiggly
        case ink, line, arrow, rectangle, ellipse, note, stamp

        var isOnText: Bool { [.highlight, .underline, .strikeout, .squiggly].contains(self) }
        /// Drawn as a line, so it can be thin.
        var isLine: Bool { [.ink, .line, .arrow, .rectangle, .ellipse].contains(self) }
    }

    /// Unique on its page.
    let id: String
    let kind: Kind
    /// Of a mark on text and a stamp: top left, top right, bottom right, bottom left as its reader sees them, four for
    /// every piece. Of a line: both ends; the head of an arrow is at the second. Of a rectangle and an ellipse: two
    /// opposite corners, in the middle of the line. Of a note: the top left corner of its sign.
    var points: [CGPoint] = []
    /// Of ink.
    var strokes: [Stroke] = []
    /// 0xRRGGBB
    var color: UInt32 = 0
    var opacity = 1.0
    /// Of lines, in points.
    var width = 1.0
    /// Darkens what is below, like a felt marker, instead of covering it.
    var multiplies = false
    /// Of a note, or a comment on any other mark.
    var text: String?
    var author: String?
    /// In whole seconds, as the file has it.
    var modified: Date?
    /// What a stamp shows. Not known for stamps that were read from a file.
    var shape: MarkShape?
    var picture: MarkPicture?

    /// Lets the words below show through.
    var isMarker: Bool { multiplies || kind == .highlight }

    static func newID() -> String { "quire-" + UUID().uuidString.lowercased() }
}

/// One line of a pen, from touching the page to leaving it. A single point is a dot.
struct Stroke: Equatable, Sendable {
    var points: [CGPoint]
    /// 0 to 1, one for every point, if the pen tells.
    var forces: [Double]?
}

/// An outline filled with the colour of its mark, in a box from 0,0 to `size`.
struct MarkShape: Codable, Equatable, Sendable {
    enum Step: Equatable, Sendable {
        case move(CGPoint), line(CGPoint), curve(CGPoint, CGPoint, CGPoint), close
    }

    var steps: [Step]
    var size: CGSize
}

/// JPEG data, or rows of red, green, blue and opacity (not premultiplied).
struct MarkPicture: Equatable, Sendable {
    let data: Data
    let width: Int, height: Int
}

extension Mark {
    /// Four corners for every piece of text, or for the stamp.
    var quads: [[CGPoint]] {
        stride(from: 0, to: points.count - points.count % 4, by: 4).map { Array(points[$0..<$0 + 4]) }
    }

    /// Without the width of its line.
    var outline: CGRect { CGRect(around: strokes.isEmpty ? points : strokes.flatMap(\.points)) }

    /// What it covers. The sign of a note has a size of its own, see `noteSize`.
    var bounds: CGRect {
        switch kind {
        case .note: return points.first.map { CGRect(origin: $0, size: Self.noteSize) } ?? .null
        case .ink, .line, .rectangle, .ellipse: return outline.isNull ? .null : outline.insetBy(dx: -width / 2, dy: -width / 2)
        case .arrow: return outline.isNull ? .null : outline.insetBy(dx: -width * 3, dy: -width * 3)
        default: return outline
        }
    }

    static let noteSize = CGSize(width: 20, height: 20)

    /// The same mark with all its points somewhere else.
    func mapped(_ place: (CGPoint) -> CGPoint) -> Mark {
        var mark = self
        mark.points = points.map(place)
        mark.strokes = strokes.map { Stroke(points: $0.points.map(place), forces: $0.forces) }
        return mark
    }
}

/// A mark that is in the file.
struct PageMark: Identifiable, Equatable, Sendable {
    struct Abilities: OptionSet, Sendable {
        let rawValue: Int

        static let move = Abilities(rawValue: 1 << 0)
        static let resize = Abilities(rawValue: 1 << 1)
        static let recolor = Abilities(rawValue: 1 << 2)
        /// Its text.
        static let write = Abilities(rawValue: 1 << 3)
        static let delete = Abilities(rawValue: 1 << 4)
        static let all: Abilities = [.move, .resize, .recolor, .write, .delete]
    }

    var mark: Mark
    /// Of what is drawn.
    var bounds: CGRect
    /// Empty if it is locked.
    var abilities: Abilities = .all
    /// As in the file, such as "FreeText".
    var subtype = ""
    /// Answers by others. They go when the mark is deleted.
    var replyCount = 0
    var isReply = false

    var id: String { mark.id }

    init(mark: Mark, bounds: CGRect? = nil, abilities: Abilities = .all, subtype: String = "", replyCount: Int = 0, isReply: Bool = false) {
        self.mark = mark
        self.bounds = bounds ?? mark.bounds
        self.abilities = abilities
        self.subtype = subtype
        self.replyCount = replyCount
        self.isReply = isReply
    }
}

extension CGRect {
    /// The smallest one that has all the points.
    init(around points: some Sequence<CGPoint>) {
        var box = CGRect.null, isFirst = true
        var left = 0.0, top = 0.0, right = 0.0, bottom = 0.0
        for point in points {
            let x = Double(point.x), y = Double(point.y)
            if isFirst { (left, top, right, bottom) = (x, y, x, y) }
            isFirst = false
            (left, top, right, bottom) = (min(left, x), min(top, y), max(right, x), max(bottom, y))
        }
        if !isFirst { box = CGRect(x: left, y: top, width: right - left, height: bottom - top) }
        self = box
    }
}

// MARK: Storing

/// Older and newer versions of the app read each other's marks: what isn't known is left out, what is missing gets the
/// usual value. Points are one flat list of numbers, which takes a third of the space.
extension Mark: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, kind, points, strokes, color, opacity, width, multiplies, text, author, modified, shape, picture
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        kind = (try? values.decode(Kind.self, forKey: .kind)) ?? .other
        points = CGPoint.list(try values.decodeIfPresent([Double].self, forKey: .points) ?? [])
        strokes = try values.decodeIfPresent([Stroke].self, forKey: .strokes) ?? []
        color = try values.decodeIfPresent(UInt32.self, forKey: .color) ?? 0
        opacity = try values.decodeIfPresent(Double.self, forKey: .opacity) ?? 1
        width = try values.decodeIfPresent(Double.self, forKey: .width) ?? 1
        multiplies = try values.decodeIfPresent(Bool.self, forKey: .multiplies) ?? false
        text = try values.decodeIfPresent(String.self, forKey: .text)
        author = try values.decodeIfPresent(String.self, forKey: .author)
        modified = try values.decodeIfPresent(Date.self, forKey: .modified)
        shape = try values.decodeIfPresent(MarkShape.self, forKey: .shape)
        picture = try values.decodeIfPresent(MarkPicture.self, forKey: .picture)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(kind, forKey: .kind)
        if !points.isEmpty { try values.encode(CGPoint.numbers(points), forKey: .points) }
        if !strokes.isEmpty { try values.encode(strokes, forKey: .strokes) }
        try values.encode(color, forKey: .color)
        try values.encode(opacity, forKey: .opacity)
        try values.encode(width, forKey: .width)
        if multiplies { try values.encode(true, forKey: .multiplies) }
        try values.encodeIfPresent(text, forKey: .text)
        try values.encodeIfPresent(author, forKey: .author)
        try values.encodeIfPresent(modified, forKey: .modified)
        try values.encodeIfPresent(shape, forKey: .shape)
        try values.encodeIfPresent(picture, forKey: .picture)
    }
}

extension Stroke: Codable {
    private enum CodingKeys: String, CodingKey { case points, forces }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        points = CGPoint.list(try values.decode([Double].self, forKey: .points))
        forces = try values.decodeIfPresent([Double].self, forKey: .forces)
        if forces?.count != points.count { forces = nil }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(CGPoint.numbers(points), forKey: .points)
        try values.encodeIfPresent(forces, forKey: .forces)
    }
}

extension MarkShape.Step: Codable {
    /// The number of coordinates says which step it is, apart from a move, which starts with a 0.
    init(from decoder: Decoder) throws {
        let numbers = try decoder.singleValueContainer().decode([Double].self)
        switch numbers.count {
        case 0: self = .close
        case 2: self = .line(CGPoint(x: numbers[0], y: numbers[1]))
        case 3: self = .move(CGPoint(x: numbers[1], y: numbers[2]))
        case 6:
            let points = CGPoint.list(numbers)
            self = .curve(points[0], points[1], points[2])
        default: throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "no such step"))
        }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .move(let point): try value.encode([0, Double(point.x), Double(point.y)])
        case .line(let point): try value.encode(CGPoint.numbers([point]))
        case .curve(let first, let second, let end): try value.encode(CGPoint.numbers([first, second, end]))
        case .close: try value.encode([Double]())
        }
    }
}

extension CGPoint {
    fileprivate static func numbers(_ points: [CGPoint]) -> [Double] { points.flatMap { [Double($0.x), Double($0.y)] } }

    fileprivate static func list(_ numbers: [Double]) -> [CGPoint] {
        stride(from: 0, to: numbers.count - numbers.count % 2, by: 2).map { CGPoint(x: numbers[$0], y: numbers[$0 + 1]) }
    }
}
