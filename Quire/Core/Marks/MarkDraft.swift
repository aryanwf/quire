import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Changes to marks that aren't stored yet, from the oldest to the newest. The page shows them on top of the file.
struct MarkDraft: Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        /// Never given twice in one draft.
        let number: Int
        var change: MarkChange
        /// Why it couldn't be stored, as a sentence. It stays on the page, and isn't tried again without being asked.
        var refusal: String?
    }

    enum Step: Equatable, Sendable {
        /// Show the page of this change again.
        case made(MarkChange)
        /// The change is being stored. Wait for that, then go through the history.
        case waiting
        /// Nothing left here, so the history is next.
        case none
    }

    let id: UUID
    /// SHA-256 of the document that the changes were made to.
    private(set) var base: String
    /// Which page is which in that state, see `PageOrder`.
    private(set) var order: [Int]?
    private(set) var entries: [Entry] = []
    /// How many of the newest ones were taken back.
    private(set) var undone = 0
    /// Storing was tried without anybody asking. It isn't tried again like that, in case it is what ends the app.
    private(set) var isTried = false
    /// Somebody agreed that the document's signature becomes invalid.
    private(set) var breaksSignature = false
    /// The pages as they were drawn on.
    private(set) var sizes: [Int: CGSize] = [:]
    private var next = 0
    /// Numbers of the entries that are on their way to the file.
    private var storing: Set<Int> = []

    // For the file on the disk.
    fileprivate var unwritten: [Line] = []
    /// How long it is. nil if all of it has to be written.
    fileprivate var written: UInt64?

    init(base: String, order: [Int]?) {
        id = UUID()
        self.base = base
        self.order = order
    }

    var isEmpty: Bool { entries.isEmpty }
    /// What the page shows.
    var made: ArraySlice<Entry> { entries.dropLast(undone) }
    var refused: [Entry] { entries.filter { $0.refusal != nil } }
    var canUndo: Bool { undone < entries.count }
    var canRedo: Bool { undone > 0 }

    /// Of both together. While there is a draft, what was undone in the history before can't come back.
    func steps(after history: HistorySteps) -> HistorySteps {
        HistorySteps(canUndo: canUndo || history.canUndo, canRedo: isEmpty ? history.canRedo : canRedo)
    }

    // MARK: Changes

    /// false if it can't be: its numbers make no sense. `pageSize` is that of its page as displayed.
    @discardableResult
    mutating func add(_ change: MarkChange, pageSize: CGSize) -> Bool {
        guard !change.hasImpossibleNumbers, !change.actions.isEmpty else { return false }
        entries.removeLast(undone)
        undone = 0
        let entry = Entry(number: next, change: change)
        next += 1
        entries.append(entry)
        sizes[change.page] = pageSize
        unwritten.append(Line(entry: entry, size: pageSize))
        return true
    }

    mutating func undo() -> Step {
        guard let entry = made.last else { return .none }
        if storing.contains(entry.number) { return .waiting }
        undone += 1
        unwritten.append(Line(undone: undone))
        return .made(entry.change)
    }

    mutating func redo() -> Step {
        guard undone > 0 else { return .none }
        let entry = entries[entries.count - undone]
        if storing.contains(entry.number) { return .waiting }
        undone -= 1
        unwritten.append(Line(undone: undone))
        return .made(entry.change)
    }

    /// Takes a change away that couldn't be stored, and what was done to the same marks since.
    mutating func giveUp(_ number: Int) {
        let given = MarkBatch.related(to: [number], in: entries)
        keep { !given.contains($0.number) }
    }

    /// The changes to a mark that couldn't be stored.
    func refusals(of id: String, onPage page: Int) -> [Int] { refused.filter { $0.change.page == page && $0.change.ids.contains(id) }.map(\.number) }

    // MARK: Showing

    /// The marks of a page with the changes made. `stored` are those in the file, from the lowest to the topmost.
    func marks(onPage page: Int, over stored: [Mark]) -> [Mark] {
        var marks = stored
        for entry in made where entry.change.page == page { entry.change.apply(to: &marks) }
        return marks
    }

    /// The marks of a page that look different in the file, so the page has to be drawn without them.
    func changed(onPage page: Int) -> Set<String> {
        made.reduce(into: []) { if $1.change.page == page { $0.formUnion($1.change.ids) } }
    }

    // MARK: Storing

    /// What to store next, and nothing twice: call `settle` or `cancel` before the next one. nil if there is nothing.
    ///
    /// Changes that were taken back become steps for `redo`. Alone they aren't worth a place in the history, unless the
    /// document is about to change in another way; then pass `includingUndone`. Pass `retrying` when somebody asks to
    /// try again what couldn't be stored.
    mutating func nextBatch(includingUndone: Bool = false, retrying: Bool = false) -> MarkBatch? {
        guard storing.isEmpty else { return nil }
        let left = retrying ? [] : MarkBatch.related(to: Set(refused.map(\.number)), in: entries)
        let made = made.filter { !left.contains($0.number) }, undone = entries.suffix(undone).filter { !left.contains($0.number) }
        guard !made.isEmpty || (includingUndone && !undone.isEmpty) else { return nil }
        let first = MarkBatch.limited(made), rest = first.count == made.count ? MarkBatch.limited(undone, after: first) : []
        storing = Set((first + rest).map(\.number))
        return MarkBatch(draft: id, base: base, made: first, undone: rest, breaksSignature: breaksSignature)
    }

    /// Storing didn't work, and nothing was changed.
    mutating func cancel(_ batch: MarkBatch) { storing = [] }

    mutating func settle(_ result: StoredMarks) {
        storing = []
        base = result.digest
        isTried = false
        for index in entries.indices {
            if let reason = result.refused[entries[index].number] { entries[index].refusal = reason }
        }
        keep { !result.stored.contains($0.number) }
    }

    mutating func noteTrying() {
        isTried = true
        unwritten.append(Line(isTried: true))
    }

    /// After asking. Kept with the draft, in case the app ends before the marks are stored.
    mutating func allowBreakingSignature() {
        guard !breaksSignature else { return }
        breaksSignature = true
        unwritten.append(Line(breaksSignature: true))
    }

    private mutating func keep(_ isKept: (Entry) -> Bool) {
        undone = entries.suffix(undone).filter(isKept).count
        entries = entries.filter(isKept)
        written = nil
    }

    // MARK: Another state of the document

    /// For an empty draft, after the document was changed in another way.
    mutating func begin(on base: String, order: [Int]?) {
        guard isEmpty else { return }
        self = MarkDraft(base: base, order: order)
    }

    fileprivate mutating func forget(_ stored: Set<Int>) {
        if entries.contains(where: { stored.contains($0.number) }) { keep { !stored.contains($0.number) } }
    }

    /// Takes the changes to another state. Possible if that has all their pages, in the same shape.
    fileprivate mutating func move(to base: String, order: [Int]?, pageSizes: [CGSize]) -> Bool {
        let old = PageOrder(self.order), new = PageOrder(order)
        var places: [Int: Int] = [:]
        for page in Set(entries.map(\.change.page)) {
            guard let place = new.place(of: old.number(at: page)), pageSizes.indices.contains(place) else { return false }
            if let size = sizes[page], abs(size.width - pageSizes[place].width) > 0.5 || abs(size.height - pageSizes[place].height) > 0.5 { return false }
            places[page] = place
        }
        for index in entries.indices { entries[index].change.page = places[entries[index].change.page] ?? 0 }
        sizes = sizes.reduce(into: [:]) { moved, size in if let place = places[size.key] { moved[place] = size.value } }
        self.base = base
        self.order = order
        written = nil
        return true
    }

    // MARK: On the disk

    /// One line of the file.
    fileprivate struct Line: Codable, Equatable {
        struct Start: Codable, Equatable {
            var id: UUID
            var base: String
            var order: [Int]?
            var next: Int
        }

        var start: Start?
        var entry: Entry?
        var size: CGSize?
        var undone: Int?
        var isTried: Bool?
        var breaksSignature: Bool?
    }

    fileprivate var lines: [Line] {
        [Line(start: .init(id: id, base: base, order: order, next: next))]
            + entries.map { Line(entry: $0, size: sizes[$0.change.page]) }
            + (undone > 0 ? [Line(undone: undone)] : []) + (isTried ? [Line(isTried: true)] : [])
            + (breaksSignature ? [Line(breaksSignature: true)] : [])
    }

    fileprivate init?(_ lines: [Line], length: UInt64) {
        guard let start = lines.first?.start else { return nil }
        id = start.id
        base = start.base
        order = start.order
        next = start.next
        for line in lines.dropFirst() {
            if let entry = line.entry {
                entries.removeLast(undone)
                undone = 0
                entries.append(entry)
                next = max(next, entry.number + 1)
                if let size = line.size { sizes[entry.change.page] = size }
            }
            if let count = line.undone { undone = min(max(count, 0), entries.count) }
            if let isTried = line.isTried { self.isTried = isTried }
            if line.breaksSignature == true { breaksSignature = true }
        }
        written = length
    }
}

/// Changes that are stored together.
struct MarkBatch: Equatable, Sendable {
    let draft: UUID
    let base: String
    let made: [MarkDraft.Entry]
    let undone: [MarkDraft.Entry]
    /// See `MarkDraft.allowBreakingSignature`.
    let breaksSignature: Bool

    /// A batch takes one call of the engine and may become one version, so it has an end. See `VersionLimits`.
    static let mostChanges = 200
    static let mostPoints = 30_000

    fileprivate static func limited(_ entries: [MarkDraft.Entry], after first: [MarkDraft.Entry] = []) -> [MarkDraft.Entry] {
        var points = first.reduce(0) { $0 + $1.change.pointCount }, count = first.count
        return Array(entries.prefix { entry in
            count += 1
            points += entry.change.pointCount
            return count == 1 || (count <= mostChanges && points <= mostPoints)
        })
    }

    /// These and everything that has to do with the same marks: a stroke can't be stored without the word it belongs to.
    static func related(to numbers: Set<Int>, in entries: some Sequence<MarkDraft.Entry>) -> Set<Int> {
        let byNumber = Dictionary(uniqueKeysWithValues: entries.map { ($0.number, $0.change) })
        return Set(MarkPlan.related(to: numbers, in: byNumber))
    }
}

/// What came of a batch.
struct StoredMarks: Equatable, Sendable {
    /// Numbers of entries that are in the history now, made or for `redo`.
    var stored: Set<Int>
    /// The others, with the reasons.
    var refused: [Int: String]
    /// SHA-256 of the document now.
    var digest: String
    /// The document's digital signature is invalid now.
    var breaksSignature = false
    /// Answers by others that went with their mark.
    var repliesRemoved = 0
}

private extension MarkChange {
    var pointCount: Int {
        actions.reduce(0) { sum, action in
            switch action {
            case .add(let mark): return sum + mark.points.count + mark.strokes.reduce(0) { $0 + $1.points.count } + (mark.shape?.steps.count ?? 0) * 3
            case .addStroke(let stroke, _): return sum + stroke.points.count
            case .change(_, let edit): return sum + (edit.points?.count ?? 0) + (edit.strokes ?? []).reduce(0) { $0 + $1.points.count }
            case .remove: return sum
            }
        }
    }
}

/// Keeps a draft on the disk, in the document's folder. Each change adds one line to a file, so an hour of writing costs no
/// more per stroke than the first minute. A line that was cut off when the app ended is ignored.
struct MarkDraftStore: Sendable {
    struct Found: Equatable, Sendable {
        var draft: MarkDraft?
        /// Something worth telling, as a sentence.
        var note: String?
    }

    let copy: WorkingCopy

    private var folder: URL { copy.folder.appendingPathComponent("Marks", isDirectory: true) }
    private var file: URL { folder.appendingPathComponent("Changes.jsonl") }
    private static let aside = "Aside-"
    private var fileManager: FileManager { .default }

    /// A draft, or one that was put aside.
    var exists: Bool { fileManager.fileExists(atPath: folder.path) }

    static let asideNote = "Some marks were made on pages that have changed since, so they aren't shown. They are kept, and come back together with those pages."

    /// An empty draft for the document as it is now. Reads all of it, so not on the main thread.
    func begin() throws -> MarkDraft {
        MarkDraft(base: try PageDraftStore.digest(of: copy.working), order: VersionStore(copy: copy).pageOrder())
    }

    /// Writes what is new, in a fraction of a millisecond. It survives the end of the app; only an iPhone that loses its power
    /// can lose the last seconds. If this fails, the next call tries again.
    func save(_ draft: inout MarkDraft) throws {
        if draft.isEmpty {
            forget()
            draft.written = nil
            draft.unwritten = []
            return
        }
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = MarkPictures(folder: folder).encoder
        func data(_ lines: [MarkDraft.Line]) throws -> Data { try lines.reduce(into: Data()) { $0 += try encoder.encode($1) + [UInt8(ascii: "\n")] } }
        if let written = draft.written, let handle = try? FileHandle(forUpdating: file) {
            defer { try? handle.close() }
            if try handle.seekToEnd() >= written {
                // What a failed attempt left behind goes.
                try handle.truncate(atOffset: written)
                let new = try data(draft.unwritten)
                try handle.write(contentsOf: new)
                draft.written = written + UInt64(new.count)
                draft.unwritten = []
                return
            }
        }
        let all = try data(draft.lines)
        try AtomicFile.write(all, to: file)
        draft.written = UInt64(all.count)
        draft.unwritten = []
    }

    /// Has the iPhone write down what `save` gave it, so that it survives a loss of power, too. Takes some milliseconds.
    func flush() {
        guard let handle = try? FileHandle(forUpdating: file) else { return }
        try? handle.synchronize()
        try? handle.close()
    }

    /// The changes that aren't in the document yet. `pageSizes` are those of the document as displayed now. Reads all of
    /// it, so not on the main thread.
    ///
    /// Changes that were made to another state follow their pages. If one of those is gone or has another shape, for
    /// example because it was turned, all of them are put aside until the document is back in the state they belong to.
    func load(pageSizes: [CGSize]) -> Found {
        guard exists, let digest = try? PageDraftStore.digest(of: copy.working) else { return Found() }
        let versions = VersionStore(copy: copy), order = versions.pageOrder()
        var note: String?
        if fileManager.fileExists(atPath: file.path) {
            if var draft = read(file) {
                draft.forget(versions.storedEntries(of: draft.id))
                if draft.isEmpty {
                    try? fileManager.removeItem(at: file)
                } else if draft.base == digest || draft.move(to: digest, order: order, pageSizes: pageSizes) {
                    if draft.written == nil { try? save(&draft) }
                    return Found(draft: draft)
                } else {
                    // As it was, but without what is stored.
                    if draft.written == nil { try? save(&draft) }
                    putAside(draft.id)
                    note = Self.asideNote
                }
            } else {
                putAside(UUID())
                note = "Marks that weren't stored yet can't be read any more."
            }
        }
        for name in names() where name.hasPrefix(Self.aside) {
            guard let draft = read(folder.appendingPathComponent(name)), draft.base == digest else { continue }
            guard (try? AtomicFile.move(folder.appendingPathComponent(name), to: file)) != nil else { continue }
            return Found(draft: draft)
        }
        if names().isEmpty { try? fileManager.removeItem(at: folder) }
        return Found(note: note)
    }

    /// Whether some marks aren't in the document, perhaps because they were put aside. Changes nothing. Reads files, so not on
    /// the main thread.
    var hasLeftover: Bool {
        guard exists else { return false }
        let versions = VersionStore(copy: copy)
        return names().filter { $0.hasSuffix(".jsonl") }.contains { name in
            guard var draft = read(folder.appendingPathComponent(name), keepsDamaged: false) else { return false }
            draft.forget(versions.storedEntries(of: draft.id))
            return !draft.made.isEmpty
        }
    }

    /// Gives up all changes, except those that were put aside.
    func forget() {
        try? fileManager.removeItem(at: file)
        if !names().contains(where: { $0.hasPrefix(Self.aside) }) { try? fileManager.removeItem(at: folder) }
    }

    private func putAside(_ id: UUID) { try? AtomicFile.move(file, to: folder.appendingPathComponent("\(Self.aside)\(id.uuidString).jsonl")) }

    private func names() -> [String] { (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? [] }

    private func read(_ file: URL, keepsDamaged: Bool = true) -> MarkDraft? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let decoder = MarkPictures(folder: folder).decoder
        var lines: [MarkDraft.Line] = [], length = 0
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast() {
            guard let decoded = try? decoder.decode(MarkDraft.Line.self, from: line) else { break }
            lines.append(decoded)
            length += line.count + 1
        }
        // More than a torn end: nothing that was drawn is thrown away.
        if keepsDamaged, data[(data.startIndex + length)...].contains(UInt8(ascii: "\n")) {
            try? fileManager.copyItem(at: file, to: folder.appendingPathComponent("\(Self.aside)\(UUID().uuidString).jsonl"))
        }
        return MarkDraft(lines, length: UInt64(length))
    }
}
