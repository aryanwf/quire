import Foundation

/// What the next tap on a page places, and the signatures that can be used without asking again. Lives as long as the
/// document is open and is never written anywhere.
struct SignatureHand: Equatable, Sendable {
    enum Item: String, CaseIterable, Identifiable, Sendable {
        case signature, initials, date

        var id: String { rawValue }
        var title: String { rawValue.capitalized }
        /// nil for the date, which is made new each time.
        var kind: SavedSignature.Kind? {
            switch self {
            case .signature: return .signature
            case .initials: return .initials
            case .date: return nil
            }
        }

        init(_ kind: SavedSignature.Kind) { self = kind == .signature ? .signature : .initials }
    }

    struct Held: Equatable, Identifiable, Sendable {
        let id: UUID
        let kind: SavedSignature.Kind
        let shape: SignatureShape
        /// Saved ones are forgotten when the app goes to the background, because they can be opened again.
        let isSaved: Bool
    }

    enum Step: Equatable, Sendable {
        case place(SignatureShape)
        case date
        /// There are saved ones, which are still locked.
        case open
        case draw
        /// There are saved ones, but none of them can be read.
        case explain
    }

    var item = Item.signature
    /// The newest last.
    private(set) var held: [Held] = []
    private(set) var unreadable: [UnreadableSignature] = []
    /// The saved ones were opened and not forgotten since.
    private(set) var isOpen = false
    private var chosen: [SavedSignature.Kind: UUID] = [:]

    func next(savedCount: Int) -> Step {
        guard let kind = item.kind else { return .date }
        if let current = current(kind) { return .place(current.shape) }
        if savedCount > 0, !isOpen { return .open }
        return isOpen && !unreadable.isEmpty ? .explain : .draw
    }

    /// The one that was chosen, or else the newest.
    func current(_ kind: SavedSignature.Kind) -> Held? {
        let all = held.filter { $0.kind == kind }
        return all.first { $0.id == chosen[kind] } ?? all.last
    }

    mutating func choose(_ id: UUID) {
        guard let found = held.first(where: { $0.id == id }) else { return }
        chosen[found.kind] = id
        item = Item(found.kind)
    }

    /// A new one, which is used from now on. `id` is that of the saved one, if it was saved.
    mutating func add(_ shape: SignatureShape, kind: SavedSignature.Kind, savedAs id: UUID? = nil) {
        let new = Held(id: id ?? UUID(), kind: kind, shape: shape, isSaved: id != nil)
        held.append(new)
        choose(new.id)
    }

    mutating func opened(_ contents: VaultContents) {
        let fresh = held.filter { !$0.isSaved }
        held = contents.signatures.map { Held(id: $0.id, kind: $0.kind, shape: $0.shape, isSaved: true) } + fresh
        unreadable = contents.unreadable
        isOpen = true
    }

    /// The app went to the background. What was never saved can't be had back, so it stays.
    mutating func forgetOpened() {
        held.removeAll(where: \.isSaved)
        unreadable = []
        isOpen = false
    }

    mutating func remove(_ id: UUID) {
        held.removeAll { $0.id == id }
        unreadable.removeAll { $0.id == id }
    }
}
