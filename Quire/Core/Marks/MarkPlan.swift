import Foundation

/// The fewest operations that make a list of changes. Ten strokes of a word are one new annotation, not one that is
/// written again nine times.
struct MarkPlan: Equatable, Sendable {
    struct Operation: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case add(Mark)
            case change(String, MarkEdit)
            case remove(String)
        }

        let page: Int
        fileprivate(set) var kind: Kind
        /// The places of the changes it comes from.
        fileprivate(set) var changes: Set<Int>
    }

    private(set) var operations: [Operation] = []
    /// Changes that can't be made, because a mark isn't there, with everything that has to do with the same marks.
    /// Then there are no operations.
    private(set) var impossible: Set<Int> = []

    private struct Place: Hashable {
        let page: Int
        let id: String
    }

    /// `stored` gives the marks of a page in the file. It is only asked when a stroke is added to one of them.
    init(_ changes: [MarkChange], stored: (Int) throws -> [Mark]) rethrows {
        var made: [Operation?] = [], last: [Place: Int] = [:], pages: [Int: [Mark]] = [:]
        for (index, change) in changes.enumerated() {
            for action in change.actions {
                let place = Place(page: change.page, id: action.id)
                func append(_ kind: Operation.Kind) {
                    last[place] = made.count
                    made.append(Operation(page: change.page, kind: kind, changes: [index]))
                }
                guard let found = last[place], var operation = made[found] else {
                    switch action {
                    case .add(let mark): append(.add(mark))
                    case .change(let id, let edit): append(.change(id, edit))
                    case .remove(let id): append(.remove(id))
                    case .addStroke(let stroke, let id):
                        if pages[change.page] == nil { pages[change.page] = try stored(change.page) }
                        if let mark = pages[change.page]?.first(where: { $0.id == id && $0.kind == .ink }) {
                            append(.change(id, MarkEdit(strokes: mark.strokes + [stroke])))
                        } else {
                            impossible.insert(index)
                        }
                    }
                    continue
                }
                operation.changes.insert(index)
                switch (operation.kind, action) {
                case (.add(let mark), .addStroke(let stroke, _)):
                    var mark = mark
                    mark.strokes.append(stroke)
                    operation.kind = .add(mark)
                case (.add(let mark), .change(_, let edit)): operation.kind = .add(edit.made(to: mark))
                case (.add, .remove):
                    // It never gets into the file.
                    made[found] = nil
                    last[place] = nil
                    continue
                case (.change(let id, var old), .addStroke(let stroke, _)):
                    if old.strokes == nil {
                        if pages[change.page] == nil { pages[change.page] = try stored(change.page) }
                        guard let mark = pages[change.page]?.first(where: { $0.id == id && $0.kind == .ink }) else {
                            impossible.insert(index)
                            continue
                        }
                        old.strokes = mark.strokes
                    }
                    old.strokes?.append(stroke)
                    operation.kind = .change(id, old)
                case (.change(let id, let old), .change(_, let edit)): operation.kind = .change(id, old.followed(by: edit))
                case (.change, .remove(let id)): operation.kind = .remove(id)
                case (.remove, .add(let mark)):
                    append(.add(mark))
                    continue
                case (.remove, _), (_, .add):
                    impossible.insert(index)
                    continue
                }
                made[found] = operation
            }
        }
        if impossible.isEmpty {
            operations = made.compactMap { $0 }
        } else {
            impossible = Set(Self.related(to: impossible, in: Dictionary(uniqueKeysWithValues: changes.enumerated().map { ($0, $1) })))
        }
    }

    static func related<Key: Hashable>(to keys: Set<Key>, in changes: [Key: MarkChange]) -> Set<Key> {
        var found = keys, places: Set<Place> = [], isGrowing = true
        for key in keys { if let change = changes[key] { places.formUnion(Self.placesOf(change)) } }
        while isGrowing, !places.isEmpty {
            isGrowing = false
            for (key, change) in changes where !found.contains(key) && !places.isDisjoint(with: Self.placesOf(change)) {
                found.insert(key)
                places.formUnion(Self.placesOf(change))
                isGrowing = true
            }
        }
        return found
    }

    private static func placesOf(_ change: MarkChange) -> Set<Place> { Set(change.ids.map { Place(page: change.page, id: $0) }) }
}

private extension MarkEdit {
    func followed(by next: MarkEdit) -> MarkEdit {
        MarkEdit(
            points: next.points ?? points, strokes: next.strokes ?? strokes, color: next.color ?? color, opacity: next.opacity ?? opacity,
            width: next.width ?? width, text: next.text ?? text, modified: next.modified ?? modified
        )
    }
}
