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
    var count = 20
    var bytes: Int64 = 500_000_000
}

struct HistorySteps: Equatable, Sendable {
    var canUndo = false
    var canRedo = false
}

/// Earlier states of one document. The original isn't one of them: it is kept separately and never removed.
///
/// An editor calls `commit` with every finished file. The working copy is replaced in one step, and what it was
/// before stays here. One caller at a time per document.
///
/// `Versions/History.json` says which of them undo and redo lead to. It announces a new state before the working copy
/// is replaced, with the digest of the coming file: if the app ends in between, the file itself tells which one counts.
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
        return list().reduce(0) { $0 + storage(of: $1, seen: &seen) }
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

    /// The state that `undo` leads to.
    func undoFile() -> URL? { current().undo.last.map(file) }
    func redoFile() -> URL? { current().redo.last.map(file) }

    /// Makes the state before the last change the working copy. false when there is none.
    @discardableResult
    func undo(now: Date = Date()) throws -> Bool {
        guard let target = current().undo.last else { return false }
        try replaceWorkingCopy(with: file(of: target), now: now) { steps in
            let present = try keepPresent(steps, label: "Before undoing", now: now)
            steps.undo.removeLast()
            steps.redo.append(present.id)
            steps.present = target
            steps.order = pageOrder(of: file(of: target))
            return nil
        }
        return true
    }

    /// Takes back the last `undo`. false when there is none, or when something was changed since.
    @discardableResult
    func redo(now: Date = Date()) throws -> Bool {
        guard let target = current().redo.last else { return false }
        try replaceWorkingCopy(with: file(of: target), now: now) { steps in
            let present = try keepPresent(steps, label: "Before redoing", now: now)
            steps.redo.removeLast()
            steps.undo.append(present.id)
            steps.present = target
            steps.order = pageOrder(of: file(of: target))
            return nil
        }
        return true
    }

    /// The oldest state that only edits of lines lead back to, so its pages are still the same ones. nil when the last
    /// change was something else, or when nothing was changed.
    func stateBeforeLineEdits() -> URL? {
        let versions = Dictionary(uniqueKeysWithValues: list().map { ($0.id, $0) })
        return current().undo.reversed().prefix { versions[$0]?.isBeforeLineEdit == true }.last.map(file)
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
            steps = Steps(undo: isUndoable ? steps.undo + [version.id] : [], order: order ?? steps.order)
            return isDescribed ? nil : version
        }
        guard let previous else { throw DocumentError.cannotStore("its earlier state is missing") }
        return previous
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
    }

    private func restore(_ source: URL, present: UUID?, label: String, now: Date) throws {
        if fileManager.contentsEqual(atPath: source.path, andPath: copy.working.path) { return }
        try replaceWorkingCopy(with: source, now: now) { steps in
            let (version, isDescribed) = try keepForUndo(steps, label: label, page: nil, change: nil, now: now)
            steps = Steps(undo: steps.undo + [version.id], present: present, order: pageOrder(of: source))
            return isDescribed ? nil : version
        }
    }

    // MARK: The journal

    private struct Steps: Codable, Equatable {
        /// The next one is the last.
        var undo: [UUID] = []
        var redo: [UUID] = []
        /// The version that the working copy was made from, if any.
        var present: UUID?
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
        }

        var steps: Steps
        var pending: Pending?
        /// The pending change, if the working copy was replaced before the app ended.
        var landed: Pending?

        private enum CodingKeys: String, CodingKey { case steps, pending }
    }

    private func journal() -> Journal? {
        guard let data = try? Data(contentsOf: journalFile), var journal = try? JSONDecoder().decode(Journal.self, from: data) else { return nil }
        if let pending = journal.pending, (try? digest(of: copy.working)) == pending.digest {
            journal.landed = pending
            journal.steps = pending.steps
        }
        return journal
    }

    private func current() -> Steps { reachable(journal()?.steps ?? inherited()) }

    /// Without a journal, only the state before an edit is known to be the last step. Undoing, unlocking and restoring
    /// left versions as well, and those don't lead back.
    private func inherited() -> Steps {
        guard let newest = list(described: nil).first(where: { !isCurrent($0) }), newest.isBeforeLineEdit else { return Steps() }
        return Steps(undo: [newest.id])
    }

    /// Steps lead through one state after the other, so they end at the first one that is gone.
    private func reachable(_ steps: Steps) -> Steps {
        func exists(_ id: UUID) -> Bool {
            fileManager.fileExists(atPath: description(of: id).path) && fileManager.fileExists(atPath: file(of: id).path)
        }
        return Steps(
            undo: steps.undo.reversed().prefix(while: exists).reversed(), redo: steps.redo.reversed().prefix(while: exists).reversed(),
            present: steps.present.flatMap { exists($0) ? $0 : nil }, order: steps.order
        )
    }

    /// `change` keeps the present state and returns the version whose description changes with it, if any.
    private func replaceWorkingCopy(with source: URL, now: Date, _ change: (inout Steps) throws -> DocumentVersion?) throws {
        guard WorkingCopyStore.looksLikePDF(source) else { throw DocumentError.unreadable("this version is missing or damaged") }
        // What an interrupted change left to do. From here on its entry in the journal is no longer needed.
        if let described = journal()?.landed?.described { try write(described) }
        let before = current(), known = Set(list().map(\.id))
        var steps = before
        do {
            let described = try change(&steps)
            try write(Journal(steps: before, pending: .init(steps: steps, digest: digest(of: source), described: described)))
            try changeDisk { try AtomicFile.copy(source, to: copy.working) }
            // The change is made. If one of these fails, the pending entry still says all of it.
            do {
                if let described { try write(described) }
                prune()
                try write(Journal(steps: reachable(steps)))
            } catch {}
        } catch {
            try? write(Journal(steps: before))
            for version in list() where !known.contains(version.id) { try? remove(version) }
            throw error
        }
    }

    // MARK: Keeping states

    /// For undo and redo: the version the working copy came from keeps its description, because the same change follows.
    private func keepPresent(_ steps: Steps, label: String, now: Date) throws -> DocumentVersion {
        let same = list().filter(isCurrent)
        if let version = same.first(where: { $0.id == steps.present }) ?? same.first(where: { !(steps.undo + steps.redo).contains($0.id) }) {
            return version
        }
        return try store(label: label, page: nil, change: nil, now: now, sharing: same.first)
    }

    /// For a new change. A version that no step needs is used again, but its new description has to wait for the change.
    private func keepForUndo(
        _ steps: Steps, label: String, page: Int?, change: String?, now: Date
    ) throws -> (version: DocumentVersion, isDescribed: Bool) {
        let same = list().filter(isCurrent)
        let free = same.filter { !steps.undo.contains($0.id) }
        if let version = free.first(where: { $0.id == steps.present }) ?? free.first {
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
        for (index, version) in list().enumerated() {
            let added = storage(of: version, seen: &seen)
            bytes += added
            guard index > 0, index >= limits.count || bytes > limits.bytes else { continue }
            if (try? remove(version)) != nil { bytes -= added }
        }
    }

    private func removeIncomplete() {
        let known = Set(list().map(\.id.uuidString))
        for name in (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        where name != Self.journalName && !known.contains((name as NSString).deletingPathExtension) {
            try? changeDisk { try fileManager.removeItem(at: folder.appendingPathComponent(name)) }
        }
    }

    // MARK: Files

    private func list(described: DocumentVersion?) -> [DocumentVersion] {
        let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") && $0 != Self.journalName }.compactMap { name in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let version = try? JSONDecoder().decode(DocumentVersion.self, from: data),
                  fileManager.fileExists(atPath: file(of: version).path) else { return nil }
            return version.id == described?.id ? described : version
        }
        .sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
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
