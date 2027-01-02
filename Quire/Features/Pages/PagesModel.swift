import SwiftUI

/// The light table of one open document: the order of its pages, what is selected, and what is being done. Changes are
/// stored together when the table or the app is left.
@MainActor
@Observable
final class PagesModel {
    /// A document that pages come from. The first one is the open document itself.
    struct Source {
        let file: URL
        let document: any OpenDocument
        let pictures: PagePictures
    }

    struct Work {
        let title: String
        var done = 0
        var count = 0
        var canCancel = true

        var text: String { count > 0 && done > 0 ? "\(title) \(min(done, count)) of \(count)" : "\(title)…" }
    }

    /// Something to say in the dock, until the next step.
    struct Note: Equatable {
        let text: String
        var isProblem = false
        /// A new document that the note is about.
        var document: UUID?
    }

    let document: UUID
    private let versions: VersionStore
    private let drafts: PageDraftStore
    /// The digest of the stored document, for the draft.
    @ObservationIgnored private var base: String?
    /// Which page is which in the stored document, when the table was laid out.
    private let order: [Int]?
    private(set) var arrangement: PageArrangement
    private(set) var sources: [Source]
    private(set) var permissions: PagePermissions?
    /// Why the pages can't be changed, as a sentence.
    private(set) var obstacle: String?
    private(set) var work: Work?
    private(set) var note: Note?
    private(set) var selection: Set<Int> = []
    var columns = 3
    /// A question to answer before the pages can be stored: a signature would break.
    var consent: String?
    /// The grid brings this page onto the screen once.
    @ObservationIgnored private var revealed: Int?
    /// The place in the middle of the screen, so the table looks the same when the document was opened again.
    @ObservationIgnored var middle: Int?
    #if targetEnvironment(simulator)
    @ObservationIgnored weak var grid: PageGridController?
    #endif

    @ObservationIgnored private var steps: [PageArrangement] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var preparing: Task<Void, Never>?
    @ObservationIgnored private var hasEnded = false
    /// Stores marks that are waiting. Returns why the pages can't be taken from the file yet, as a sentence, or nil.
    @ObservationIgnored var beforeChange: (() async -> String?)?
    /// The app was left while something else was being done.
    @ObservationIgnored private var storeLater: LibraryModel?
    private var stepCount = 0
    /// What the stored history can undo and redo, whichever mode it was done in.
    private var stored = HistorySteps()

    init(document id: UUID, copy: WorkingCopy, open document: any OpenDocument) {
        self.document = id
        versions = VersionStore(copy: copy)
        order = versions.pageOrder()
        drafts = PageDraftStore(copy: copy)
        arrangement = PageArrangement(pageCount: document.pageSizes.count)
        sources = [Source(file: copy.working, document: document, pictures: PagePictures(document: document))]
    }

    /// After storing, the same table with the document in its new state.
    func carryOver(from old: PagesModel, note: Note?) {
        columns = old.columns
        revealed = old.middle.map { min($0, items.count - 1) }
        permissions = old.permissions
        self.note = note
        stored = versions.steps()
    }

    func takeRevealed() -> Int? {
        defer { revealed = nil }
        return revealed
    }

    var items: [PageItem] { arrangement.items }
    var hasChanges: Bool { !arrangement.isUnchanged }
    /// Left from an earlier run, and not stored yet.
    var hasDraft: Bool { drafts.exists }
    var canUndo: Bool { canChange && (stepCount > 0 || stored.canUndo) }
    var canRedo: Bool { canChange && !hasChanges && stored.canRedo }
    var isBusy: Bool { work != nil }
    var canChange: Bool { permissions?.canChange == true }
    var canCopy: Bool { permissions?.canCopy == true }
    var isAllSelected: Bool { selection.count == items.count }
    /// Where the first selected page is.
    var selectedPlace: Int? { items.firstIndex { selection.contains($0.id) } }
    /// In the order of the table.
    var selectedItems: [PageItem] { items.filter { selection.contains($0.id) } }

    /// Asked for while the document is read and again by the table, but done once.
    func prepare() async {
        if let preparing { return await preparing.value }
        let task = Task { await lookAtDocument() }
        preparing = task
        await task.value
        preparing = nil
    }

    private func lookAtDocument() async {
        stored = versions.steps()
        guard permissions == nil, obstacle == nil else { return await readBase() }
        do {
            guard sources[0].file.fileSize <= PageWriter.largestTotal else { throw PagesError.failed("This document is too large to change its pages on an iPhone.") }
            let found = try await PageWriter.permissions(of: sources[0].file)
            await readBase()
            if found.canChange { await layOutDraft() }
            permissions = found
            if !found.canChange { obstacle = "The author of this document doesn't allow changes to its pages." }
        } catch is CancellationError {
        } catch {
            obstacle = error.localizedDescription
        }
    }

    /// While the document is being read, so that pages can be dragged as soon as the table is there. What a large file
    /// takes in memory for that is spent only when it is needed.
    func prepareEarly() async {
        if sources[0].file.fileSize <= 20 << 20 { await prepare() }
    }

    /// Changes from an earlier run that couldn't be stored without asking.
    private func layOutDraft() async {
        let drafts = drafts
        guard !hasChanges, let draft = await Task.detached(priority: .userInitiated, operation: { drafts.load() }).value else { return }
        var added: [Source] = []
        for file in drafts.files(of: draft) {
            guard let opened = try? await DocumentEngines.current.open(file) else { return }
            added.append(Source(file: file, document: opened, pictures: PagePictures(document: opened)))
        }
        sources += added
        steps = [arrangement]
        stepCount = 1
        arrangement = draft.arrangement
    }

    private func readBase() async {
        guard base == nil else { return }
        let file = sources[0].file
        base = try? await Task.detached(priority: .userInitiated) { try PageDraftStore.digest(of: file) }.value
        if hasChanges { keepDraft() }
    }

    /// Called after every change of the arrangement.
    private func keepDraft() {
        guard hasChanges else { return drafts.forget() }
        // Right after a change was stored it takes a moment. Then `readBase` comes back to this.
        guard let base else { return }
        let added = sources.dropFirst().prefix(arrangement.insertedSources).map(\.file.lastPathComponent)
        try? drafts.save(PageDraft(arrangement: arrangement, added: added, base: base))
    }

    // MARK: Selecting

    func toggle(_ id: Int) {
        if selection.remove(id) == nil { selection.insert(id) }
        note = nil
        Haptics.selection()
    }

    func selectAll() { selection = Set(items.map(\.id)) }
    func selectNone() { selection = [] }

    // MARK: Changing

    private func change(_ announcement: String, reveal: Bool = false, _ body: (inout PageArrangement) -> Set<Int>?) {
        guard !isBusy else { return }
        var next = arrangement
        let selected = body(&next)
        guard next != arrangement else { return }
        steps.append(arrangement)
        stepCount = steps.count
        note = nil
        arrangement = next
        keepDraft()
        if let selected { selection = selected }
        selection.formIntersection(next.items.map(\.id))
        if reveal { revealed = next.items.firstIndex { selected?.contains($0.id) == true } }
        UIAccessibility.post(notification: .announcement, argument: announcement)
    }

    func move(_ ids: Set<Int>, before index: Int) {
        change(ids.count == 1 ? "Moved" : "\(ids.count) pages moved") {
            $0.move(ids, before: index)
            return nil
        }
    }

    func turn(_ ids: Set<Int>) {
        change(ids.count == 1 ? "Turned to the right" : "\(ids.count) pages turned to the right") {
            $0.turn(ids)
            return nil
        }
    }

    func duplicate(_ ids: Set<Int>) {
        change(ids.count == 1 ? "Duplicated" : "\(ids.count) pages duplicated", reveal: true) { $0.duplicate(ids) }
    }

    func delete(_ ids: Set<Int>) {
        guard ids.count < items.count else {
            note = Note(text: "A document needs at least one page.", isProblem: true)
            UIAccessibility.post(notification: .announcement, argument: "A document needs at least one page.")
            Haptics.warning()
            return
        }
        change(ids.count == 1 ? "Page deleted" : "\(ids.count) pages deleted") {
            $0.delete(ids)
            return nil
        }
        Haptics.impact()
    }

    func crop(_ ids: Set<Int>, to area: CGRect?) {
        // What an earlier crop in the file hides can't be shown before the file is written again.
        let isLater = area == nil && selectedItems.contains { $0.crop == .unchanged }
        let whole = isLater ? "The whole page shows once the change is stored" : "The whole page is back"
        change(area == nil ? whole : "Cropped") {
            if let area { $0.crop(ids, to: area) } else { $0.showWhole(ids) }
            return nil
        }
        if isLater { note = Note(text: whole) }
    }

    /// Added pages go behind the selected ones, or to the end, and can be dragged from there.
    var insertionPlace: Int { items.lastIndex { selection.contains($0.id) }.map { $0 + 1 } ?? items.count }

    func insertBlank(at index: Int) {
        let neighbour = items[min(max(index - 1, 0), items.count - 1)]
        let size = sourceSize(of: neighbour).map(neighbour.displayedSize) ?? CGSize(width: 595, height: 842)
        let fits = CGSize(width: min(max(size.width, 3), 14_400), height: min(max(size.height, 3), 14_400))
        change("Blank page added", reveal: true) { $0.insertBlank(size: fits, at: index) }
    }

    /// The file is copied, so it can change afterwards. One that only this app knows is removed then. `preparing` runs first, and
    /// returns what there is to tell about the file.
    func insert(_ file: URL, at index: Int, removingFile: Bool = false, preparing: @escaping @MainActor () async -> String? = { nil }) {
        guard !isBusy else { return }
        run("Adding pages") { [self] in
            defer { if removingFile { try? FileManager.default.removeItem(at: file) } }
            let warning = await preparing()
            let used = sources.prefix(arrangement.insertedSources + 1).reduce(0) { $0 + $1.file.fileSize }
            guard used + file.fileSize <= PageWriter.largestTotal else { throw PagesError.failed("Together these documents would be too large for an iPhone.") }
            let draft = try drafts.newFile()
            do {
                try await Task.detached(priority: .userInitiated) { try FileManager.default.copyItem(at: file, to: draft) }.value
                let allowed = try await PageWriter.permissions(of: draft)
                guard allowed.canCopy, !allowed.isRestricted else {
                    throw PagesError.notAllowed(source: 0, "The author of that document has restricted what may be done with it. Unlock it with its owner password first.")
                }
                let opened = try await DocumentEngines.current.open(draft)
                guard opened.pageSizes.count == allowed.pageCount else { throw PagesError.damaged(source: 0, "That document is damaged, so its pages can't be added.") }
                work = nil
                // Those of insertions that were undone. They can't come back.
                for source in sources.dropFirst(arrangement.insertedSources + 1) { try? FileManager.default.removeItem(at: source.file) }
                sources.removeSubrange((arrangement.insertedSources + 1)...)
                sources.append(Source(file: draft, document: opened, pictures: PagePictures(document: opened)))
                change(opened.pageSizes.count == 1 ? "1 page added" : "\(opened.pageSizes.count) pages added", reveal: true) { $0.insertDocument(pages: Array(opened.pageSizes.indices), at: index) }
                if let warning { note = Note(text: warning) }
            } catch {
                try? FileManager.default.removeItem(at: draft)
                throw error
            }
        }
    }

    func sourceSize(of item: PageItem) -> CGSize? {
        switch item.origin {
        case .blank(let size): return size
        case .page(let source, let number): return sources[source].document.pageSizes[number]
        }
    }

    // MARK: Storing

    func undoStep(in library: LibraryModel) {
        guard !isBusy else { return }
        note = nil
        if let last = steps.popLast() {
            stepCount = steps.count
            withAppAnimation { arrangement = last }
            keepDraft()
            selection.formIntersection(last.items.map(\.id))
            UIAccessibility.post(notification: .announcement, argument: "Undone")
        } else {
            travel("Undoing", "Undone", in: library) { [versions] in _ = try await EditSaver.undo(closed: versions.copy) }
        }
    }

    func redoStep(in library: LibraryModel) {
        travel("Redoing", "Redone", in: library) { [versions] in _ = try await EditSaver.redo(closed: versions.copy) }
    }

    private func travel(_ title: String, _ done: String, in library: LibraryModel, _ step: @escaping @Sendable () async throws -> Void) {
        run(title, canCancel: false) { [self] in
            try await storeMarks()
            try await library.changeHistory(of: document, step)
            await reopen(in: library, note: nil)
            UIAccessibility.post(notification: .announcement, argument: done)
        }
    }

    private func storeMarks() async throws {
        if let reason = await beforeChange?() { throw PagesError.failed(reason) }
    }

    /// Back to how the pages are stored.
    func discard() {
        steps = []
        stepCount = 0
        note = nil
        selection = []
        arrangement = PageArrangement(pageCount: sources[0].document.pageSizes.count)
        keepDraft()
    }

    /// Stores the changes, if there are any. `then` runs once the document is there in its new state. If it can't be
    /// stored, everything stays on the table, and the dock says why.
    func store(in library: LibraryModel, breakingSignature: Bool = false, then: (() -> Void)? = nil) {
        guard consent == nil else { return }
        guard !isBusy else {
            if then == nil { storeLater = library }
            return
        }
        guard hasChanges else {
            steps = []
            stepCount = 0
            then?()
            return
        }
        afterConsent = then
        let arrangement = arrangement, inserted = sources.dropFirst().prefix(arrangement.insertedSources).map(\.file)
        run("Checking page") { [self] in
            do {
                try await storeMarks()
                let receipt = try await library.storePages(
                    arrangement, startingFrom: order, of: document, inserted: Array(inserted), options: breakingSignature ? .breakSignature : [],
                    progress: { [weak self] in self?.progressed($0, $1) }, onStoring: { work = Work(title: "Saving", canCancel: false) }
                )
                let telling: PagesReceipt.Warnings = [.signatureBroken, .damaged, .linksCut, .tagsLost]
                // The person is leaving, and would miss it in the dock. Links to deleted pages aren't worth a question.
                if then != nil, !receipt.warnings.isDisjoint(with: [.damaged, .tagsLost]) { library.notice = receipt.message }
                // Said once for every document, by whoever can be seen saying it.
                let isHere = then == nil && library.reader?.id == document
                let formNotice = isHere ? FormNotices(copy: versions.copy).take(receipt.notices) : []
                let sentences = (receipt.warnings.isDisjoint(with: telling) ? [] : [receipt.message]) + formNotice
                await reopen(in: library, note: sentences.isEmpty ? nil : Note(text: sentences.joined(separator: " ")))
                afterConsent = nil
                // Someone who has gone elsewhere in the meantime stays there.
                if library.reader?.id == document { then?() }
                // In another mode of the same document the dock says it. Nobody would see it in the library.
                if then != nil, library.reader?.id == document { library.reader?.filling.tell(receipt.notices) }
            } catch PagesError.needsConsent(let question) {
                consent = question
            } catch {
                afterConsent = nil
                throw error
            }
        }
    }

    /// What `store` was to be followed by, kept while the question about the signature is open.
    @ObservationIgnored private(set) var afterConsent: (() -> Void)?

    func extract(_ items: [PageItem], in library: LibraryModel, titled title: String) {
        makeDocuments([(items, title)], in: library)
    }

    /// New documents on the shelf, made from the pages as they are on the table.
    func makeDocuments(_ parts: [(items: [PageItem], title: String)], in library: LibraryModel) {
        let files = sources.map(\.file)
        run(parts.count == 1 ? "Checking page" : "Making document") { [self] in
            var made: [DocumentRecord] = [], warnings: [String] = []
            try await storeMarks()
            await library.gate.wait(for: document)
            do {
                for (index, part) in parts.enumerated() {
                    if parts.count > 1 { progressed(index + 1, parts.count) }
                    let (record, receipt) = try await library.makeDocument(part.items, from: files, titled: part.title) { [weak self] in
                        if parts.count == 1 { self?.progressed($0, $1) }
                    }
                    made.append(record)
                    if !receipt.message.isEmpty, !warnings.contains(receipt.message) { warnings.append(receipt.message) }
                }
            } catch {
                // All or nothing: half a split document would be confusing.
                for record in made { library.erase(record.id) }
                throw error
            }
            let text = made.count == 1 ? "“\(made[0].title)” is in your library." : "\(made.count) new documents are in your library."
            selection = []
            note = Note(text: ([text] + warnings).joined(separator: " "), document: made.count == 1 ? made[0].id : nil)
            Haptics.success()
            UIAccessibility.post(notification: .announcement, argument: text)
        }
    }

    func cancel() {
        if work?.canCancel == true { task?.cancel() }
    }

    func consentDeclined() {
        consent = nil
        afterConsent = nil
    }

    /// A line was edited, or that was undone.
    func documentChanged() {
        sources[0].pictures.forgetAll()
        stored = versions.steps()
        base = nil
        Task { await readBase() }
    }

    private func reopen(in library: LibraryModel, note: Note?) async {
        // Someone who has gone elsewhere in the meantime stays there.
        if library.reader?.id == document { await library.open(document, inPlace: true) }
        removeAdded()
        guard let reader = library.reader, reader.id == document else { return }
        reader.pages.carryOver(from: self, note: note)
        reader.mode = .pages
    }

    private func progressed(_ done: Int, _ count: Int) {
        guard work != nil else { return }
        work?.done = done
        work?.count = count
    }

    private func run(_ title: String, canCancel: Bool = true, _ body: @escaping @MainActor () async throws -> Void) {
        guard !isBusy else { return }
        note = nil
        work = Work(title: title, canCancel: canCancel)
        let time = BackgroundTime(title)
        task = Task {
            do {
                try await body()
            } catch is CancellationError {
            } catch {
                note = Note(text: error.localizedDescription, isProblem: true)
                Haptics.error()
                UIAccessibility.post(notification: .announcement, argument: error.localizedDescription)
            }
            work = nil
            if let library = storeLater {
                storeLater = nil
                store(in: library)
            }
            if hasEnded, !isBusy, !hasChanges { removeAdded() }
            time.end()
        }
    }

    /// The reader is gone. What is being stored is finished all the same, and still needs its sources.
    func ended() {
        hasEnded = true
        if !isBusy, !hasChanges { removeAdded() }
    }

    /// The copies of documents that pages were taken from.
    private func removeAdded() {
        for source in sources.dropFirst() { try? FileManager.default.removeItem(at: source.file) }
    }
}

/// Time to finish when the app is left. When there is no more, the app is suspended and goes on later.
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

extension URL {
    var fileSize: Int { (try? resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0 }
}
