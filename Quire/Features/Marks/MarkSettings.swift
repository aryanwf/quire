import Foundation

enum MarkTool: String, CaseIterable, Codable {
    case pen, highlight, line, arrow, rectangle, ellipse, note, stamp, erase

    static let shapes: [MarkTool] = [.line, .arrow, .rectangle, .ellipse]

    var isShape: Bool { Self.shapes.contains(self) }
    /// One finger draws, and two move the pages. With the other tools a tap is all there is to do, so one finger still scrolls.
    var usesFinger: Bool { self != .note && self != .stamp }
    var hasColor: Bool { self != .stamp && self != .erase }

    var title: String {
        switch self {
        case .rectangle: return "Box"
        case .ellipse: return "Oval"
        default: return rawValue.capitalized
        }
    }

    var kind: Mark.Kind {
        switch self {
        case .pen, .erase: return .ink
        case .highlight: return .highlight
        case .line: return .line
        case .arrow: return .arrow
        case .rectangle: return .rectangle
        case .ellipse: return .ellipse
        case .note: return .note
        case .stamp: return .stamp
        }
    }
}

/// The last tool, and how each of them draws.
struct MarkSettings: Codable, Equatable {
    var tool = MarkTool.pen
    var shape = MarkTool.line
    private var styles: [String: PenStyle] = [:]

    struct Width: Hashable {
        let width: Double
        let name: String
    }

    static let widths = [Width(width: 1, name: "Thin"), Width(width: 2, name: "Medium"), Width(width: 4, name: "Thick")]
    private static let key = "marks.settings"

    /// The nearest of them, for lines of other programs.
    static func name(of width: Double) -> String { nearest(width).name }
    static func next(after width: Double) -> Double { widths[((widths.firstIndex(of: nearest(width)) ?? 0) + 1) % widths.count].width }
    private static func nearest(_ width: Double) -> Width { widths.min { abs($0.width - width) < abs($1.width - width) } ?? widths[0] }

    /// All shapes look alike, and marks on text have a colour for each kind.
    private static func name(_ kind: Mark.Kind) -> String {
        [.line, .arrow, .rectangle, .ellipse].contains(kind) ? "shape" : kind.rawValue
    }

    subscript(_ kind: Mark.Kind) -> PenStyle {
        get { styles[Self.name(kind)] ?? Self.usual(kind) }
        set { styles[Self.name(kind)] = newValue }
    }

    private static func usual(_ kind: Mark.Kind) -> PenStyle {
        switch kind {
        case .highlight, .note: return PenStyle(color: MarkColors.markers[0])
        case .ink: return PenStyle(color: MarkColors.inks[0], width: 2)
        case .underline, .squiggly: return PenStyle(color: MarkColors.inks[3])
        default: return PenStyle(color: MarkColors.inks[1], width: 2)
        }
    }

    static func load() -> MarkSettings {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(MarkSettings.self, from: $0) } ?? MarkSettings()
    }

    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key) }
}
