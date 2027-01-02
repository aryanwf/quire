import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A value for a field that isn't stored in the document yet.
struct FieldDraft: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    /// The number of its page in `PageOrder`, which stays the same while pages are moved.
    let page: Int
    let name: String
    let kind: FormField.Kind
    /// As fractions of the page.
    let place: CGRect
    /// Which of several check boxes or radio buttons it is.
    let choice: String
    fileprivate(set) var value: FieldValue
    /// The texts of the chosen options, so that a number can't come to mean something else.
    fileprivate(set) var chosen: [String]?
    /// The id of the font picked for missing letters.
    fileprivate(set) var match: String?
    /// The keyboard was still open.
    fileprivate(set) var isTyping: Bool

    fileprivate init(field: FormField, page: Int, value: FieldValue, match: String?, isTyping: Bool) {
        id = UUID()
        self.page = page
        name = field.name
        kind = field.kind
        place = field.place
        choice = field.choice
        self.value = value
        chosen = Self.texts(of: value, in: field)
        self.match = match
        self.isTyping = isTyping
    }

    fileprivate static func texts(of value: FieldValue, in field: FormField) -> [String]? {
        guard case .options(let options) = value else { return nil }
        return options.map { field.options.indices.contains($0) ? field.options[$0] : "" }
    }

    fileprivate func isOfSameField(as other: FieldDraft) -> Bool {
        page == other.page && kind == other.kind && name == other.name && (!name.isEmpty || Self.agree(place, other.place, on: CGSize(width: 1_000, height: 1_000)))
    }

    /// Within a point.
    private static func agree(_ first: CGRect, _ second: CGRect, on page: CGSize) -> Bool {
        abs(first.minX - second.minX) * page.width < 1 && abs(first.minY - second.minY) * page.height < 1
            && abs(first.maxX - second.maxX) * page.width < 1 && abs(first.maxY - second.maxY) * page.height < 1
    }

    /// Its field among those of its page. The name can be another one since documents were joined; then the place tells, but
    /// only if it leaves no doubt. nil otherwise: a value in the wrong field would be worse than none.
    func find(in fields: [FormField]) -> FormField? {
        func only(_ fields: [FormField]) -> FormField? { fields.count == 1 ? fields[0] : nil }
        let fields = fields.filter { $0.kind == kind }
        let here = fields.filter { Self.agree($0.place, place, on: $0.pageSize) && (!kind.isSwitch || $0.choice == choice) }
        let named = name.isEmpty ? [] : fields.filter { $0.name == name }
        guard !named.isEmpty else { return only(here) }
        guard Set(named.map(\.number)).count == 1 else { return nil }
        // All of a text field's places show the same value. The page may have been turned or cropped.
        if !kind.isSwitch { return named.first { Self.agree($0.place, place, on: $0.pageSize) } ?? named[0] }
        return only(named.filter { $0.choice == choice }) ?? only(here.filter { $0.name == name })
    }

    /// The value for a field that was found. nil if its options aren't the same ones any more.
    func value(for field: FormField) -> FieldValue? {
        guard case .options(let options) = value, let chosen else { return value.suits(field) ? value : nil }
        if value.suits(field), Self.texts(of: value, in: field) == chosen { return .options(options) }
        var found: [Int] = []
        for text in chosen {
            let places = field.options.indices.filter { field.options[$0] == text }
            guard places.count == 1 else { return nil }
            found.append(places[0])
        }
        return .options(found)
    }
}

/// Values that were typed but aren't in the document yet, from the oldest to the newest. Several can be waiting, because
/// Next stores in the background. They are on the disk from the first letter on, and go once they are in a stored state.
///
/// Can be used from any thread.
struct FormDraftStore: Sendable {
    struct Left: Equatable, Sendable {
        struct Item: Equatable, Sendable {
            let draft: FieldDraft
            let field: FormField
            let value: FieldValue
        }

        /// Store these again, in this order. Open the last one if `isTyping` is set.
        var found: [Item] = []
        /// Their page is gone. Undo can bring it back, so they stay.
        var waiting: [FieldDraft] = []
        /// Their page is there, but it isn't clear which field they belong to. Show them, and call `remove` when they have been
        /// dealt with.
        var lost: [FieldDraft] = []
    }

    let copy: WorkingCopy
    /// For tests: called before and after everything that changes the disk. An error counts as a failure to write.
    var checkpoint: (@Sendable () throws -> Void)?

    /// Typing and storing change the same file from different threads.
    private static let lock = NSLock()

    init(copy: WorkingCopy) { self.copy = copy }

    private var file: URL { copy.folder.appendingPathComponent("Fields.json") }

    /// Cheap. Without any there is no need to read the form.
    var exists: Bool { FileManager.default.fileExists(atPath: file.path) }

    func list() throws -> [FieldDraft] { try Self.lock.withLock { try read() } }

    /// Pages that a value waits for. New pages must not get their numbers.
    var pageNumbers: [Int] { ((try? list()) ?? []).map(\.page) }

    /// Keeps what the field is to be filled in with. Call it for every letter. A newer value replaces an older one of the same
    /// field, also if that is being stored right now. `field` has to be from the form as it is now.
    @discardableResult
    func keep(_ value: FieldValue, for field: FormField, match: String? = nil, isTyping: Bool = false) throws -> FieldDraft {
        let page = PageOrder(VersionStore(copy: copy).pageOrder()).number(at: field.page)
        var draft = FieldDraft(field: field, page: page, value: value, match: match, isTyping: isTyping)
        return try Self.lock.withLock {
            var drafts = try read()
            // Switches of a group change each other, so the steps that led there count.
            if let index = drafts.lastIndex(where: { $0.isOfSameField(as: draft) }), !draft.kind.isSwitch || drafts[index].value == value && drafts[index].choice == draft.choice {
                var old = drafts.remove(at: index)
                (old.value, old.chosen, old.match, old.isTyping) = (draft.value, draft.chosen, match, isTyping)
                draft = old
            }
            drafts.append(draft)
            try write(drafts)
            return draft
        }
    }

    /// Call it when the value is in a stored state of the document, not before. If something else was typed since, that stays.
    func finish(_ draft: FieldDraft) throws {
        try Self.lock.withLock {
            let drafts = try read()
            guard let index = drafts.firstIndex(where: { $0.id == draft.id }), drafts[index].value == draft.value, drafts[index].match == draft.match else { return }
            // What was done to the same field before it is out of date as well.
            try write(drafts.enumerated().filter { $0.offset > index || !$0.element.isOfSameField(as: draft) }.map(\.element))
        }
    }

    /// Gives a value up.
    func remove(_ draft: FieldDraft) throws {
        try Self.lock.withLock { try write(read().filter { $0.id != draft.id }) }
    }

    /// Looks for the fields of all values. One that is in the document already, because the app ended between storing it and
    /// saying so, is finished here. `form` has to be that of the document as it is now.
    func resume(in form: DocumentForm) throws -> Left {
        guard exists else { return Left() }
        let order = PageOrder(VersionStore(copy: copy).pageOrder())
        return try Self.lock.withLock {
            let drafts = try read()
            var left = Left(), done: Set<UUID> = [], isOpen: Set<Int> = []
            for draft in drafts {
                guard let page = order.place(of: draft.page) else {
                    left.waiting.append(draft)
                    continue
                }
                guard let field = draft.find(in: form.page(page).fields), let value = draft.value(for: field) else {
                    left.lost.append(draft)
                    continue
                }
                // After a switch that still has to be stored, the next one of its group does as well.
                if value.isValue(of: field), !isOpen.contains(field.number) {
                    done.insert(draft.id)
                } else {
                    isOpen.insert(field.number)
                    left.found.append(.init(draft: draft, field: field, value: value))
                }
            }
            if !done.isEmpty { try? write(drafts.filter { !done.contains($0.id) }) }
            return left
        }
    }

    // MARK: The file

    /// Throws if the file is there but can't be read now, so that it isn't replaced by one without its values.
    private func read() throws -> [FieldDraft] {
        guard exists else { return [] }
        let data = try Data(contentsOf: file)
        if let drafts = try? JSONDecoder().decode([FieldDraft].self, from: data) { return drafts }
        // Perhaps by a newer version of the app. Nothing that was typed is thrown away.
        try changeDisk { try FileManager.default.moveItem(at: file, to: copy.folder.appendingPathComponent("Fields-\(UUID().uuidString).json")) }
        return []
    }

    private func write(_ drafts: [FieldDraft]) throws {
        if drafts.isEmpty {
            if exists { try changeDisk { try FileManager.default.removeItem(at: file) } }
        } else {
            try changeDisk { try AtomicFile.write(JSONEncoder().encode(drafts), to: file) }
        }
    }

    private func changeDisk(_ change: () throws -> Void) throws {
        try checkpoint?()
        try change()
        try? checkpoint?()
    }
}
