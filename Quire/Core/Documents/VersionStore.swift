import Foundation

struct DocumentVersion: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let createdAt: Date
    /// What the version is, in the user's words: "Before signing".
    let label: String
    let size: Int64
    /// The page that was changed after this state.
    var page: Int?
    /// What was changed after this state, see `TextChange`.
    var change: String?

    /// Which page is which in this state, see `PageOrder`. nil as long as they are the pages of the original.
    var order: [Int]?

    /// Whether form fields were filled in after this state.
    var isBeforeFilling: Bool { label.hasPrefix(Self.filling) }
    /// `pages` in ascending order.
    static func fillingLabel(pages: [Int]) -> String { filling + (pages.count == 1 ? "page " : "pages ") + PagePlan.description(of: pages) }
    private static let filling = "Before filling in "

    /// Whether the change after this state was made to a line of text, which leaves the pages as they are.
    var isBeforeLineEdit: Bool { label.hasPrefix(Self.lineEdit) }

    /// Whether marks were made, changed or removed after this state.
    var isBeforeMarks: Bool { label.hasPrefix(Self.marks) }

    static func lineEditLabel(page: Int) -> String { lineEdit + "\(page + 1)" }
    static func marksLabel(_ pages: String) -> String { marks + pages }
    private static let lineEdit = "Before editing page "
    private static let marks = "Before marking "
}

struct VersionLimits: Sendable {
    /// Filling in a form makes one for every field, and mustn't push out what was done before. Large files reach `bytes` first.
    var count = 200
    var bytes: Int64 = 500_000_000
    /// Changes of marks that one version may have to make again, and how much space and time they may span.
    var changes = 200
    var changeBytes = 1_000_000
    var changeTime: TimeInterval = 30 * 60
}

struct HistorySteps: Equatable, Sendable {
    var canUndo = false
    var canRedo = false
}

/// A state that undo or redo leads to: a version, with the first of the changes made that are kept with it.
struct HistoryState: Equatable, Hashable, Sendable {
    let version: UUID
    var made = 0
}

/// Without changes it is stored as it always was: as the id of the version alone.
extension HistoryState: Codable {
    private enum CodingKeys: String, CodingKey { case version, made }

    init(from decoder: Decoder) throws {
        if let id = try? decoder.singleValueContainer().decode(UUID.self) {
            self.init(version: id)
        } else {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(version: try values.decode(UUID.self, forKey: .version), made: try values.decode(Int.self, forKey: .made))
        }
    }

    func encode(to encoder: Encoder) throws {
        if made == 0 {
            var value = encoder.singleValueContainer()
            try value.encode(version)
        } else {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(version, forKey: .version)
            try values.encode(made, forKey: .made)
        }
    }
}

/// How to get the state that a step leads to.
struct HistoryTarget: Equatable, Sendable {
    let file: URL
    /// These have to be made to the file first. Empty if it is that state already.
    let changes: [MarkChange]
    /// They were made although that broke a signature.
    let breaksSignature: Bool
    let order: [Int]?
}

/// Says which changes of a draft a version has, in case the app ends before the draft is brought up to date.
struct MarkStamp: Codable, Equatable, Sendable {
    let draft: UUID
    var entries: [Int]
}

/// Earlier states of one document. The original isn't one of them: it is kept separately and never removed.
///
/// An editor calls `commit` with every finished file. The working copy is replaced in one step, and what it was
/// before stays here. One caller at a time per document.
///
/// `Versions/History.json` says which of them undo and redo lead to. It announces a new state before the working copy
/// is replaced, with the digest of the coming file: if the app ends in between, the file itself tells which one counts.
///
/// Every stroke of a pen is a step of its own, but not a file of its own: a version keeps a list of the marks that were
/// made after it, and a step leads to the version with the first so many of them. Making them takes the engine, so
/// whoever calls `undo` gets that state ready first. See `HistoryTarget`.
struct VersionStore: Sendable {
    let copy: WorkingCopy
    var limits = VersionLimits()
    /// For tests: called before and after everything that changes the disk. An error counts as a failure to write.
    var checkpoint: (@Sendable () throws -> Void)?

    init(copy: WorkingCopy, limits: VersionLimits = VersionLimits()) {
        self.copy = copy
        self.limits = limits
    }

    private var folder: URL { copy.folder.appendingPathComponent("Versions", isDirectory: true) }
    private var journalFile: URL { folder.appendingPathComponent(Self.journalName) }
    private var fileManager: FileManager { .default }
    private static let journalName = "History.json"

    /// Newest first.
    func list() -> [DocumentVersion] {
        list(described: journal()?.landed?.described)
    }

    func file(of version: DocumentVersion) -> URL { file(of: version.id) }

    /// Whether a version is what the document is now.
    func isCurrent(_ version: DocumentVersion) -> Bool {
        version.size == size(of: copy.working) && fileManager.contentsEqual(atPath: file(of: version).path, andPath: copy.working.path)
    }

    /// Bytes the versions take up. Versions of the same state share one file.
    func storageUsed() -> Int64 {
        var seen: Set<UInt64> = []
        let extras = extras()
        return list().reduce(0) { $0 + storage(of: $1, seen: &seen) + extras[$1.id, default: 0] }
    }

    /// Which page is which now.
    func pageOrder() -> [Int]? { current().order }

    /// The same for a file of this store: a version or the original.
    func pageOrder(of file: URL) -> [Int]? {
        list().first { self.file(of: $0) == file }?.order
    }

    /// For a copy of a document, which has no versions yet but can have other pages than its original.
    func begin(with order: [Int]?) throws {
        guard order != nil else { return }
        try changeDisk { try fileManager.createDirectory(at: folder, withIntermediateDirectories: true) }
        try write(Journal(steps: Steps(order: order)))
    }

    // MARK: Undo and redo

    /// Reads one small file.
    func steps() -> HistorySteps {
        let steps = current()
        return HistorySteps(canUndo: !steps.undo.isEmpty, canRedo: !steps.redo.isEmpty)
    }

    /// The state that `undo` leads to, or one further back. Throws if its changes can't be read. nil when there is none.
    func undoTarget(skipping: Int = 0) throws -> HistoryTarget? { try target { $0.undo.dropLast(skipping).last } }
    func redoTarget(skipping: Int = 0) throws -> HistoryTarget? { try target { $0.redo.dropLast(skipping).last } }

    private func target(_ choose: (Steps) -> HistoryState?) throws -> HistoryTarget? {
        let (steps, landed) = read()
        guard let state = choose(steps) else { return nil }
        let order = list().first { $0.id == state.version }?.order
        guard state.made > 0 else { return HistoryTarget(file: file(of: state.version), changes: [], breaksSignature: false, order: order) }
        let recipe = try recipe(of: state.version, landed: landed)
        guard recipe.changes.count >= state.made else { throw DocumentError.unreadable("the list of its marks is damaged") }
        return HistoryTarget(
            file: file(of: state.version), changes: Array(recipe.changes.prefix(state.made)), breaksSignature: recipe.breaksSignature, order: order
        )
    }

    /// Makes the state before the last change the working copy. false when there is none. If `undoTarget` has changes,
    /// `made` is the file with them. Skipped states are forgotten.
    @discardableResult
    func undo(to made: URL? = nil, skipping: Int = 0, now: Date = Date()) throws -> Bool {
        guard let target = current().undo.dropLast(skipping).last else { return false }
        try replaceWorkingCopy(with: source(target, made), now: now) { steps in
            let present = try keepPresent(steps, label: "Before undoing", now: now)
            steps.undo.removeLast(skipping + 1)
            steps.redo.append(present)
            steps.present = target
            steps.order = pageOrder(of: file(of: target.version))
            return Additions()
        }
        return true
    }

    /// Takes back the last `undo`. false when there is none, or when something was changed since.
    @discardableResult
    func redo(to made: URL? = nil, skipping: Int = 0, now: Date = Date()) throws -> Bool {
        guard let target = current().redo.dropLast(skipping).last else { return false }
        try replaceWorkingCopy(with: source(target, made), now: now) { steps in
            let present = try keepPresent(steps, label: "Before redoing", now: now)
            steps.redo.removeLast(skipping + 1)
            steps.undo.append(present)
            steps.present = target
            steps.order = pageOrder(of: file(of: target.version))
            return Additions()
        }
        return true
    }

    private func source(_ state: HistoryState, _ made: URL?) throws -> URL {
        if state.made == 0 { return file(of: state.version) }
        guard let made else { throw DocumentError.unreadable("its marks have to be made first") }
        return made
    }

    /// The state before the oldest edit of a line that only such edits, marks and filled-in fields lead back to, so its pages are still the
    /// same ones. nil when there is no such edit.
    func stateBeforeLineEdits() -> URL? {
        let versions = Dictionary(uniqueKeysWithValues: list().map { ($0.id, $0) })
        let states = current().undo.reversed().prefix { state in
            versions[state.version].map { $0.isBeforeLineEdit || $0.isBeforeMarks || $0.isBeforeFilling } ?? false
        }
        return states.last { $0.made == 0 && versions[$0.version]?.isBeforeLineEdit == true }.map { file(of: $0.version) }
    }

    // MARK: Changing

    /// Keeps the current working copy as a version. If it already is one, that one is returned.
    @discardableResult
    func create(label: String, now: Date = Date()) throws -> DocumentVersion {
        if let same = list().first(where: isCurrent) { return same }
        let version = try store(label: label, page: nil, change: nil, now: now, sharing: nil)
        prune()
        return version
    }

    /// Makes a finished file the working copy and keeps the previous state as a version. That is one step for `undo`,
    /// unless `isUndoable` is false: then undo and redo start again with the new file. Pass `order` if the pages changed.
    @discardableResult
    func commit(
        fileAt newFile: URL, label: String, page: Int? = nil, change: String? = nil, order: [Int]? = nil, isUndoable: Bool = true, now: Date = Date()
    ) throws -> DocumentVersion {
        guard WorkingCopyStore.looksLikePDF(newFile) else { throw DocumentError.notAPDF }
        if isUndoable, fileManager.contentsEqual(atPath: newFile.path, andPath: copy.working.path) {
            return try create(label: label, now: now)
        }
        var previous: DocumentVersion?
        try replaceWorkingCopy(with: newFile, now: now) { steps in
            let (version, isDescribed) = try keepForUndo(steps, label: label, page: page, change: change, now: now)
            previous = version
            steps = Steps(undo: isUndoable ? steps.undo + [HistoryState(version: version.id)] : [], order: order ?? steps.order)
            return Additions(described: isDescribed ? nil : version)
        }
        guard let previous else { throw DocumentError.cannotStore("its earlier state is missing") }
        return previous
    }

    /// Makes a file with more changes to marks the working copy, each of them one step for `undo`. `undone` are changes that
    /// followed and were taken back already: `redo` leads to them. Without a file, and with nothing in `made`, only
    /// those are added. Returns the digest of the file.
    ///
    /// Marks that follow each other share one version, and one line in the history, up to the limits.
    @discardableResult
    func commitMarks(
        fileAt newFile: URL?, made: [MarkChange], undone: [MarkChange] = [], stamp: MarkStamp? = nil, breaksSignature: Bool = false, now: Date = Date()
    ) throws -> String {
        guard !(made + undone).isEmpty, made.isEmpty == (newFile == nil) else { throw DocumentError.cannotStore("there is nothing to store") }
        return try replaceWorkingCopy(with: newFile ?? copy.working, now: now) { steps in
            var start = 0, recipe = MarkRecipe(changes: made + undone, breaksSignature: breaksSignature, stamp: stamp)
            var additions = Additions(), id: UUID
            if let state = steps.present, let (version, grown) = grown(state, by: recipe, now: now) {
                (start, recipe, id) = (state.made, grown, state.version)
                additions.described = described(version, Array(grown.changes.prefix(start + made.count)), now: now)
            } else {
                let changes = made.isEmpty ? undone : made, pages = Set(changes.map(\.page))
                let (version, isDescribed) = try keepForUndo(
                    steps, label: MarkChange.label(changes), page: pages.min(), change: MarkChange.describe(changes), now: now
                )
                if !isDescribed { additions.described = version }
                id = version.id
            }
            additions.recipe = try write(recipe, for: id)
            let end = start + made.count
            steps = Steps(
                undo: steps.undo + (start..<end).map { HistoryState(version: id, made: $0) },
                redo: (end + 1..<max(end + 1, recipe.changes.count + 1)).reversed().map { HistoryState(version: id, made: $0) },
                present: HistoryState(version: id, made: end), order: steps.order
            )
            return additions
        }
    }

    /// Which changes of a draft are in the history already.
    func storedEntries(of draft: UUID) -> Set<Int> {
        let landed = journal()?.landed
        return list().reduce(into: []) { found, version in
            guard fileManager.fileExists(atPath: recipeFile(of: version.id, landed: landed).path),
                  let stamp = try? recipe(of: version.id, landed: landed).stamp, stamp.draft == draft else { return }
            found.formUnion(stamp.entries)
        }
    }

    /// Brings a version back. The current state is kept as a version first, and `undo` leads back to it.
    func restore(_ version: DocumentVersion, label: String = "Before restoring", now: Date = Date()) throws {
        try restore(file(of: version), present: version.id, label: label, now: now)
    }

    func restoreOriginal(label: String = "Before restoring the original", now: Date = Date()) throws {
        try restore(copy.original, present: nil, label: label, now: now)
    }

    func remove(_ version: DocumentVersion) throws {
        // The description goes first: a version without one isn't listed.
        try changeDisk { try fileManager.removeItem(at: description(of: version.id)) }
        try? changeDisk { try fileManager.removeItem(at: file(of: version)) }
        for name in names() where name.hasPrefix(version.id.uuidString + ".") { removeFile(named: name) }
    }

    private func restore(_ source: URL, present: UUID?, label: String, now: Date) throws {
        if fileManager.contentsEqual(atPath: source.path, andPath: copy.working.path) { return }
        try replaceWorkingCopy(with: source, now: now) { steps in
            let (version, isDescribed) = try keepForUndo(steps, label: label, page: nil, change: nil, now: now)
            steps = Steps(
                undo: steps.undo + [HistoryState(version: version.id)], present: present.map { HistoryState(version: $0) }, order: pageOrder(of: source)
            )
            return Additions(described: isDescribed ? nil : version)
        }
    }

    // MARK: The journal

    private struct Steps: Codable, Equatable {
        /// The next one is the last.
        var undo: [HistoryState] = []
        var redo: [HistoryState] = []
        /// What the working copy was made from, if it is known.
        var present: HistoryState?
        /// Of the working copy, as in `DocumentVersion.order`.
        var order: [Int]?
    }

    private struct Journal: Codable {
        struct Pending: Codable {
            var steps: Steps
            /// SHA-256 of the working copy that these steps belong to.
            var digest: String
            /// A version that gets a new description with this change.
            var described: DocumentVersion?
            var recipe: NewRecipe?
        }

        /// A version's new list of changes, in a file of its own until this change is made.
        struct NewRecipe: Codable {
            var version: UUID
            var name: String
        }

        var steps: Steps
        var pending: Pending?
        /// The pending change, if the working copy was replaced before the app ended.
        var landed: Pending?

        private enum CodingKeys: String, CodingKey { case steps, pending }
    }

    /// What a change adds to the versions, apart from new ones.
    private struct Additions {
        var described: DocumentVersion?
        var recipe: Journal.NewRecipe?
    }

    private func journal() -> Journal? {
        guard let data = try? Data(contentsOf: journalFile), var journal = try? JSONDecoder().decode(Journal.self, from: data) else { return nil }
        if let pending = journal.pending, (try? digest(of: copy.working)) == pending.digest {
            journal.landed = pending
            journal.steps = pending.steps
        }
        return journal
    }

    private func current() -> Steps { read().steps }

    private func read() -> (steps: Steps, landed: Journal.Pending?) {
        let journal = journal()
        return (reachable(journal?.steps ?? inherited(), landed: journal?.landed), journal?.landed)
    }

    /// Without a journal, only the state before an edit is known to be the last step. Undoing, unlocking and restoring
    /// left versions as well, and those don't lead back.
    private func inherited() -> Steps {
        guard let newest = list(described: nil).first(where: { !isCurrent($0) }), newest.isBeforeLineEdit || newest.isBeforeMarks || newest.isBeforeFilling else { return Steps() }
        return Steps(undo: [HistoryState(version: newest.id)])
    }

    /// Steps lead through one state after the other, so they end at the first one that is gone.
    private func reachable(_ steps: Steps, landed: Journal.Pending? = nil) -> Steps {
        var known: [UUID: (version: Bool, recipe: Bool)] = [:]
        func exists(_ state: HistoryState) -> Bool {
            let id = state.version, found = known[id] ?? (
                fileManager.fileExists(atPath: description(of: id).path) && fileManager.fileExists(atPath: file(of: id).path),
                fileManager.fileExists(atPath: recipeFile(of: id, landed: landed).path)
            )
            known[id] = found
            return found.version && (state.made == 0 || found.recipe)
        }
        return Steps(
            undo: steps.undo.reversed().prefix(while: exists).reversed(), redo: steps.redo.reversed().prefix(while: exists).reversed(),
            present: steps.present.flatMap { exists($0) ? $0 : nil }, order: steps.order
        )
    }

    /// `change` keeps the present state, and says what belongs to the new one. Returns the digest of the working copy.
    @discardableResult
    private func replaceWorkingCopy(with source: URL, now: Date, _ change: (inout Steps) throws -> Additions) throws -> String {
        guard WorkingCopyStore.looksLikePDF(source) else { throw DocumentError.unreadable("this version is missing or damaged") }
        // What an interrupted change left to do. From here on its entry in the journal is no longer needed.
        if let landed = journal()?.landed { try add(Additions(described: landed.described, recipe: landed.recipe)) }
        let before = current(), known = Set(list().map(\.id))
        var steps = before
        do {
            let additions = try change(&steps), digest = try digest(of: source)
            try write(Journal(steps: before, pending: .init(steps: steps, digest: digest, described: additions.described, recipe: additions.recipe)))
            if source != copy.working { try changeDisk { try AtomicFile.copy(source, to: copy.working) } }
            // The change is made. If one of these fails, the pending entry still says all of it.
            do {
                try add(additions)
                prune()
                try write(Journal(steps: reachable(steps)))
                removeUnused(steps)
            } catch {}
            return digest
        } catch {
            try? write(Journal(steps: before))
            for version in list() where !known.contains(version.id) { try? remove(version) }
            removeIncomplete()
            throw error
        }
    }

    private func add(_ additions: Additions) throws {
        if let described = additions.described { try write(described) }
        guard let recipe = additions.recipe else { return }
        let file = folder.appendingPathComponent(recipe.name)
        // Gone if it was moved before the app ended.
        guard fileManager.fileExists(atPath: file.path) else { return }
        try changeDisk { try AtomicFile.move(file, to: recipeFile(of: recipe.version, landed: nil)) }
    }

    // MARK: Changes of marks

    private struct MarkRecipe: Codable {
        var changes: [MarkChange]
        var breaksSignature: Bool
        var stamp: MarkStamp?
    }

    private func recipeFile(of id: UUID, landed: Journal.Pending?) -> URL {
        if let recipe = landed?.recipe, recipe.version == id {
            let file = folder.appendingPathComponent(recipe.name)
            if fileManager.fileExists(atPath: file.path) { return file }
        }
        return folder.appendingPathComponent(id.uuidString + ".marks.json")
    }

    private func recipe(of id: UUID, landed: Journal.Pending?) throws -> MarkRecipe {
        do {
            return try MarkPictures(folder: folder).decoder.decode(MarkRecipe.self, from: Data(contentsOf: recipeFile(of: id, landed: landed)))
        } catch {
            throw DocumentError.unreadable("the list of its marks is damaged")
        }
    }

    /// In a new file: until the change is made, the old list counts.
    private func write(_ recipe: MarkRecipe, for id: UUID) throws -> Journal.NewRecipe {
        let pictures = MarkPictures(folder: folder, prefix: id.uuidString + ".") { data, file in
            try changeDisk { try AtomicFile.write(data, to: file) }
        }
        let new = Journal.NewRecipe(version: id, name: "\(id.uuidString).marks-\(UUID().uuidString)"), data = try pictures.encoder.encode(recipe)
        try changeDisk { try AtomicFile.write(data, to: folder.appendingPathComponent(new.name)) }
        return new
    }

    /// The version of the present state with more changes in its list, unless that gets too long. Otherwise a few minutes
    /// with the pen, stored at every pause, would push everything else out of the history.
    private func grown(_ state: HistoryState, by new: MarkRecipe, now: Date) -> (DocumentVersion, MarkRecipe)? {
        guard state.made > 0, state.made + new.changes.count <= limits.changes, let version = list().first(where: { $0.id == state.version }),
              abs(now.timeIntervalSince(version.createdAt)) <= limits.changeTime, var recipe = try? recipe(of: state.version, landed: nil),
              recipe.changes.count >= state.made else { return nil }
        recipe.changes = recipe.changes.prefix(state.made) + new.changes
        recipe.breaksSignature = recipe.breaksSignature || new.breaksSignature
        if let stamp = new.stamp {
            recipe.stamp = MarkStamp(draft: stamp.draft, entries: (recipe.stamp?.draft == stamp.draft ? recipe.stamp?.entries ?? [] : []) + stamp.entries)
        }
        guard let size = try? JSONEncoder().encode(recipe.changes).count, size <= limits.changeBytes else { return nil }
        return (version, recipe)
    }

    private func described(_ version: DocumentVersion, _ changes: [MarkChange], now: Date) -> DocumentVersion {
        DocumentVersion(
            id: version.id, createdAt: list().first?.id == version.id ? version.createdAt : nextDate(now), label: MarkChange.label(changes),
            size: version.size, page: changes.map(\.page).min(), change: MarkChange.describe(changes), order: version.order
        )
    }

    /// Lists that no step needs any more.
    private func removeUnused(_ steps: Steps) {
        let used = Set((steps.undo + steps.redo + [steps.present].compactMap { $0 }).filter { $0.made > 0 }.map(\.version.uuidString))
        for name in names() where name.hasSuffix(".marks.json") || name.hasSuffix(".picture") {
            if !used.contains(Self.owner(of: name)) { removeFile(named: name) }
        }
    }

    // MARK: Keeping states

    /// For undo and redo: the version the working copy came from keeps its description, because the same change follows.
    private func keepPresent(_ steps: Steps, label: String, now: Date) throws -> HistoryState {
        // Its version and the changes describe it.
        if let present = steps.present, present.made > 0 { return present }
        let same = list().filter(isCurrent), needed = Set((steps.undo + steps.redo).map(\.version))
        if let version = same.first(where: { $0.id == steps.present?.version }) ?? same.first(where: { !needed.contains($0.id) }) {
            return HistoryState(version: version.id)
        }
        return HistoryState(version: try store(label: label, page: nil, change: nil, now: now, sharing: same.first).id)
    }

    /// For a new change. A version that no step needs is used again, but its new description has to wait for the change.
    private func keepForUndo(
        _ steps: Steps, label: String, page: Int?, change: String?, now: Date
    ) throws -> (version: DocumentVersion, isDescribed: Bool) {
        let same = list().filter(isCurrent)
        let needed = Set(steps.undo.map(\.version)), free = same.filter { !needed.contains($0.id) }
        if let version = free.first(where: { $0.id == steps.present?.version }) ?? free.first {
            let date = nextDate(now)
            return (DocumentVersion(id: version.id, createdAt: date, label: label, size: version.size, page: page, change: change, order: version.order), false)
        }
        return (try store(label: label, page: page, change: change, now: now, sharing: same.first), true)
    }

    private func store(label: String, page: Int?, change: String?, now: Date, sharing same: DocumentVersion?) throws -> DocumentVersion {
        try changeDisk { try fileManager.createDirectory(at: folder, withIntermediateDirectories: true) }
        removeIncomplete()
        let version = DocumentVersion(id: UUID(), createdAt: nextDate(now), label: label, size: size(of: copy.working), page: page, change: change, order: pageOrder())
        do {
            try changeDisk {
                if let same, (try? fileManager.linkItem(at: file(of: same), to: file(of: version))) != nil { return }
                try AtomicFile.copy(copy.working, to: file(of: version))
            }
            try write(version)
        } catch {
            try? fileManager.removeItem(at: file(of: version))
            throw error
        }
        return version
    }

    /// Never older than the newest one, even if the clock was set back.
    private func nextDate(_ now: Date) -> Date {
        max(now, list().first.map { $0.createdAt.addingTimeInterval(0.001) } ?? now)
    }

    /// Drops the oldest versions beyond the limits. The newest one always stays.
    private func prune() {
        var bytes: Int64 = 0
        var seen: Set<UInt64> = []
        let extras = extras()
        for (index, version) in list().enumerated() {
            let added = storage(of: version, seen: &seen) + extras[version.id, default: 0]
            bytes += added
            guard index > 0, index >= limits.count || bytes > limits.bytes else { continue }
            if (try? remove(version)) != nil { bytes -= added }
        }
    }

    private func removeIncomplete() {
        let known = Set(list().map(\.id.uuidString)), new = journal()?.landed?.recipe?.name
        for name in names() where name != Self.journalName && name != new {
            if !known.contains(Self.owner(of: name)) || name.contains(".marks-") { removeFile(named: name) }
        }
    }

    // MARK: Files

    private func list(described: DocumentVersion?) -> [DocumentVersion] {
        names().filter { $0.hasSuffix(".json") && UUID(uuidString: String($0.dropLast(5))) != nil }.compactMap { name in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let version = try? JSONDecoder().decode(DocumentVersion.self, from: data),
                  fileManager.fileExists(atPath: file(of: version).path) else { return nil }
            return version.id == described?.id ? described : version
        }
        .sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
    }

    private func names() -> [String] { (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? [] }

    /// The id of the version that a file belongs to.
    private static func owner(of name: String) -> String { String(name.prefix { $0 != "." }) }

    private func removeFile(named name: String) {
        try? changeDisk { try fileManager.removeItem(at: folder.appendingPathComponent(name)) }
    }

    /// Bytes that lists of changes and their pictures take up, by version.
    private func extras() -> [UUID: Int64] {
        names().filter { $0.hasSuffix(".marks.json") || $0.hasSuffix(".picture") }.reduce(into: [:]) { sizes, name in
            if let id = UUID(uuidString: Self.owner(of: name)) { sizes[id, default: 0] += size(of: folder.appendingPathComponent(name)) }
        }
    }

    private func write(_ version: DocumentVersion) throws {
        try changeDisk { try AtomicFile.write(JSONEncoder().encode(version), to: description(of: version.id)) }
    }

    private func write(_ journal: Journal) throws {
        try changeDisk { try AtomicFile.write(JSONEncoder().encode(journal), to: journalFile) }
    }

    private func changeDisk(_ change: () throws -> Void) throws {
        try checkpoint?()
        try change()
        try? checkpoint?()
    }

    private func digest(of url: URL) throws -> String {
        do {
            return try FileHasher.sizeAndSHA256(of: url).sha256
        } catch {
            throw DocumentError.unreadable("its file is missing or damaged")
        }
    }

    private func size(of url: URL) -> Int64 {
        ((try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func storage(of version: DocumentVersion, seen: inout Set<UInt64>) -> Int64 {
        let number = ((try? fileManager.attributesOfItem(atPath: file(of: version).path))?[.systemFileNumber] as? NSNumber)?.uint64Value
        if let number, !seen.insert(number).inserted { return 0 }
        return version.size
    }

    private func file(of id: UUID) -> URL {
        folder.appendingPathComponent(id.uuidString + ".pdf")
    }

    private func description(of id: UUID) -> URL {
        folder.appendingPathComponent(id.uuidString + ".json")
    }
}
