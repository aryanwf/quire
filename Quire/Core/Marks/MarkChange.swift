import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// One step for undo: what somebody did to the marks of a page at once. Mostly that is one action. The eraser can touch
/// several marks in one go, and a highlight in another colour takes the place of the old one.
struct MarkChange: Codable, Equatable, Sendable {
    var page: Int
    var actions: [MarkAction]
    /// For the history.
    var summary: MarkSummary

    init(page: Int, actions: [MarkAction], summary: MarkSummary) {
        self.page = page
        self.actions = actions
        self.summary = summary
    }

    static func add(_ mark: Mark, page: Int, words: String? = nil) -> MarkChange {
        MarkChange(page: page, actions: [.add(mark)], summary: MarkSummary(kind: mark.kind, verb: .made, words: words ?? mark.text))
    }

    /// Only for a mark of ink.
    static func addStroke(_ stroke: Stroke, to id: String, page: Int) -> MarkChange {
        MarkChange(page: page, actions: [.addStroke(stroke, to: id)], summary: MarkSummary(kind: .ink, verb: .made))
    }

    /// Everything that is different in `new`. nil if nothing is.
    static func change(_ old: Mark, to new: Mark, page: Int, words: String? = nil) -> MarkChange? {
        guard let (edit, verb) = MarkEdit.between(old, new) else { return nil }
        return MarkChange(
            page: page, actions: [.change(old.id, edit)], summary: MarkSummary(kind: old.kind, verb: verb, words: words ?? new.text ?? old.text)
        )
    }

    static func remove(_ mark: Mark, page: Int, words: String? = nil) -> MarkChange {
        MarkChange(page: page, actions: [.remove(mark.id)], summary: MarkSummary(kind: mark.kind, verb: .removed, words: words ?? mark.text))
    }

    /// The marks it has to do with.
    var ids: Set<String> { Set(actions.map(\.id)) }

    /// Makes the change in a list that goes from the lowest to the topmost mark. false, and nothing happens, if the list
    /// doesn't have the marks.
    @discardableResult
    func apply(to marks: inout [Mark]) -> Bool {
        var changed = marks
        for action in actions { guard action.apply(to: &changed) else { return false } }
        marks = changed
        return true
    }

    /// What takes it back, given the marks before it. A mark that was removed comes back on top of the others. nil if a
    /// mark can't be made again from what is known: only the file has the look of stamps and of other programs' marks.
    func inverse(before marks: [Mark]) -> MarkChange? {
        var now = marks, inverse: [MarkAction] = []
        for action in actions {
            let old = now.first { $0.id == action.id }
            guard action.apply(to: &now) else { return nil }
            switch action {
            case .add: inverse.insert(.remove(action.id), at: 0)
            case .addStroke:
                guard let old else { return nil }
                inverse.insert(.change(action.id, MarkEdit(strokes: old.strokes)), at: 0)
            case .change:
                guard let old, let new = now.first(where: { $0.id == action.id }) else { return nil }
                if let (edit, _) = MarkEdit.between(new, old) { inverse.insert(.change(action.id, edit), at: 0) }
            case .remove:
                guard let old, old.kind != .other, old.kind != .stamp || old.shape != nil || old.picture != nil else { return nil }
                inverse.insert(.add(old), at: 0)
            }
        }
        var summary = summary
        switch summary.verb {
        case .made: summary.verb = .removed
        case .removed: summary.verb = .made
        default: break
        }
        return MarkChange(page: page, actions: inverse, summary: summary)
    }

    /// JSON can't hold them, and no page has a place for them.
    var hasImpossibleNumbers: Bool {
        actions.contains { action in
            func isBad(_ points: [CGPoint]) -> Bool { points.contains { !(abs($0.x) < 1e7 && abs($0.y) < 1e7) } }
            func isBad(_ strokes: [Stroke]) -> Bool { strokes.contains { isBad($0.points) || $0.forces?.contains { !$0.isFinite } == true } }
            switch action {
            case .add(let mark):
                return isBad(mark.points) || isBad(mark.strokes) || !mark.width.isFinite || !mark.opacity.isFinite || mark.shape?.isFinite == false
            case .addStroke(let stroke, _): return isBad([stroke])
            case .change(_, let edit):
                return isBad(edit.points ?? []) || isBad(edit.strokes ?? []) || edit.width?.isFinite == false || edit.opacity?.isFinite == false
            case .remove: return false
            }
        }
    }
}

enum MarkAction: Equatable, Sendable {
    /// On top of the others.
    case add(Mark)
    /// To ink. Only the new stroke is kept, so that a long word doesn't take more space with every letter.
    case addStroke(Stroke, to: String)
    case change(String, MarkEdit)
    case remove(String)

    var id: String {
        switch self {
        case .add(let mark): return mark.id
        case .addStroke(_, let id), .change(let id, _), .remove(let id): return id
        }
    }

    fileprivate func apply(to marks: inout [Mark]) -> Bool {
        let index = marks.firstIndex { $0.id == id }
        switch self {
        case .add(let mark):
            guard index == nil else { return false }
            marks.append(mark)
        case .addStroke(let stroke, _):
            guard let index, marks[index].kind == .ink else { return false }
            marks[index].strokes.append(stroke)
        case .change(_, let edit):
            guard let index else { return false }
            marks[index] = edit.made(to: marks[index])
        case .remove:
            guard let index else { return false }
            marks.remove(at: index)
        }
        return true
    }
}

/// What becomes different about a mark. nil stays as it is.
struct MarkEdit: Equatable, Sendable {
    var points: [CGPoint]?
    var strokes: [Stroke]?
    var color: UInt32?
    var opacity: Double?
    var width: Double?
    /// "" removes it.
    var text: String?
    var modified: Date?

    var changesShape: Bool { points != nil || strokes != nil }

    func made(to mark: Mark) -> Mark {
        var mark = mark
        if let points { mark.points = points }
        if let strokes { mark.strokes = strokes }
        if let color { mark.color = color }
        if let opacity { mark.opacity = opacity }
        if let width { mark.width = width }
        if let text { mark.text = text.isEmpty ? nil : text }
        if let modified { mark.modified = modified }
        return mark
    }

    static func between(_ old: Mark, _ new: Mark) -> (edit: MarkEdit, verb: MarkSummary.Verb)? {
        var edit = MarkEdit(), verb = MarkSummary.Verb.restyled
        if old.width != new.width { edit.width = new.width }
        if old.color != new.color || old.opacity != new.opacity {
            edit.color = new.color
            edit.opacity = new.opacity
            if old.color != new.color { verb = .recolored }
        }
        if (old.text ?? "") != (new.text ?? "") {
            edit.text = new.text ?? ""
            verb = .rewritten
        }
        if old.points != new.points { edit.points = new.points }
        if old.strokes != new.strokes { edit.strokes = new.strokes }
        if edit.changesShape {
            let from = old.outline, to = new.outline
            let isSameSize = abs(from.width - to.width) < 0.05 && abs(from.height - to.height) < 0.05
            verb = new.strokes.count < old.strokes.count ? .erased : isSameSize ? .moved : .resized
        }
        guard edit != MarkEdit() else { return nil }
        edit.modified = new.modified
        return (edit, verb)
    }
}

// MARK: In words

struct MarkSummary: Codable, Equatable, Sendable {
    enum Verb: String, Codable, Sendable { case made, moved, resized, recolored, restyled, rewritten, erased, removed }

    var kind: Mark.Kind
    var verb: Verb
    /// The words below a highlight, or those of a note.
    var words: String?
    /// How many marks, or strokes of the pen.
    var count = 1
}

extension MarkChange {
    /// "Highlight “autumn meeting”", "3 pen strokes, 2 highlights and 4 more changes". nil if there are none.
    static func describe(_ changes: [MarkChange]) -> String? {
        guard let first = changes.first?.summary else { return nil }
        if changes.count == 1, first.count == 1 { return first.sentence }
        var groups: [MarkSummary] = []
        for summary in changes.map(\.summary) {
            if let index = groups.firstIndex(where: { $0.kind == summary.kind && $0.verb == summary.verb }) {
                groups[index].count += summary.count
                if groups[index].words != summary.words { groups[index].words = nil }
            } else {
                groups.append(summary)
            }
        }
        // What there is most of comes first.
        groups = groups.enumerated().sorted { ($1.element.count, $0.offset) < ($0.element.count, $1.offset) }.map(\.element)
        let named = groups.count > 3 ? 2 : groups.count, rest = groups[named...].reduce(0) { $0 + $1.count }
        let text = groups[..<named].map { $0.count == 1 && groups.count == 1 ? $0.sentence : $0.counted }.joined(separator: ", ")
        return rest == 0 ? text : text + " and \(rest) more changes"
    }

    /// "Before marking page 2"
    static func label(_ changes: [MarkChange]) -> String {
        let pages = Set(changes.map(\.page)).sorted()
        switch pages.count {
        case 0, 1: return DocumentVersion.marksLabel("page \((pages.first ?? 0) + 1)")
        case 2, 3: return DocumentVersion.marksLabel("pages " + PagePlan.description(of: pages))
        default: return DocumentVersion.marksLabel("\(pages.count) pages")
        }
    }
}

extension MarkSummary {
    /// "Note “Ask Maren” moved"
    var sentence: String {
        let noun = nouns.one, name = words.map { noun + " " + TextChange.quote($0) } ?? noun
        switch verb {
        case .made: return name
        case .rewritten: return words == nil ? "The text of \(article) \(noun.lowercased())" : "\(noun) changed to \(TextChange.quote(words ?? ""))"
        default: return name + " " + ending
        }
    }

    /// "3 highlights moved"
    fileprivate var counted: String {
        let noun = (count == 1 ? nouns.one : nouns.many).lowercased()
        return "\(count) \(noun)" + (ending.isEmpty ? "" : " " + ending)
    }

    private var article: String { "aeiou".contains(nouns.one.lowercased().prefix(1)) ? "an" : "a" }

    private var ending: String {
        switch verb {
        case .made: return ""
        case .moved: return "moved"
        case .resized: return "resized"
        case .recolored: return "in another colour"
        case .restyled: return "with another look"
        case .rewritten: return "with other words"
        case .erased: return "erased"
        case .removed: return "removed"
        }
    }

    private var nouns: (one: String, many: String) {
        switch kind {
        case .ink: return verb == .made || verb == .erased ? ("Pen stroke", "Pen strokes") : ("Drawing", "Drawings")
        case .highlight: return ("Highlight", "Highlights")
        case .underline, .squiggly: return ("Underline", "Underlines")
        case .strikeout: return ("Strikethrough", "Strikethroughs")
        case .line: return ("Line", "Lines")
        case .arrow: return ("Arrow", "Arrows")
        case .rectangle: return ("Rectangle", "Rectangles")
        case .ellipse: return ("Ellipse", "Ellipses")
        case .note: return ("Note", "Notes")
        case .stamp: return ("Stamp", "Stamps")
        case .other: return ("Mark", "Marks")
        }
    }
}

// MARK: Storing

private extension MarkShape {
    var isFinite: Bool {
        size.width.isFinite && size.height.isFinite && steps.allSatisfy { step in
            switch step {
            case .move(let point), .line(let point): return point.x.isFinite && point.y.isFinite
            case .curve(let first, let second, let end): return [first, second, end].allSatisfy { $0.x.isFinite && $0.y.isFinite }
            case .close: return true
            }
        }
    }
}

extension MarkAction: Codable {
    private enum CodingKeys: String, CodingKey { case add, stroke, change, remove, id }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let mark = try values.decodeIfPresent(Mark.self, forKey: .add) {
            self = .add(mark)
        } else if let stroke = try values.decodeIfPresent(Stroke.self, forKey: .stroke) {
            self = .addStroke(stroke, to: try values.decode(String.self, forKey: .id))
        } else if let edit = try values.decodeIfPresent(MarkEdit.self, forKey: .change) {
            self = .change(try values.decode(String.self, forKey: .id), edit)
        } else {
            self = .remove(try values.decode(String.self, forKey: .remove))
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .add(let mark): try values.encode(mark, forKey: .add)
        case .addStroke(let stroke, let id):
            try values.encode(stroke, forKey: .stroke)
            try values.encode(id, forKey: .id)
        case .change(let id, let edit):
            try values.encode(edit, forKey: .change)
            try values.encode(id, forKey: .id)
        case .remove(let id): try values.encode(id, forKey: .remove)
        }
    }
}

extension MarkEdit: Codable {}
