import Foundation
import Observation

@MainActor
@Observable
final class LibraryModel {
    private(set) var records: [DocumentRecord] = []
    private(set) var isLoaded = false
    private(set) var storageUsed: Int64 = 0
    /// Title of the document being stored or opened.
    private(set) var busyWith: String?
    private(set) var justDeleted: DocumentRecord?
    private(set) var reader: ReaderSession?
    /// A document that is kept but can't be shown.
    private(set) var blocked: UUID?
    var message: String?
    /// Something to know that isn't a failure.
    var notice: String?

    @ObservationIgnored let store: LibraryStore
    @ObservationIgnored let covers: CoverStore
    @ObservationIgnored let engine: any DocumentEngine
    @ObservationIgnored let gate = WriteGate()
    @ObservationIgnored private var waiting: [URL] = []
    @ObservationIgnored private var isImporting = false
    /// What was taken in from the Inbox at launch. The same file can also arrive through `open`.
    @ObservationIgnored private var fromInbox: [String: UUID] = [:]
    /// Copies the file picker made for this app.
    @ObservationIgnored private var pickedCopies: Set<String> = []
    /// Counts openings, so a slow one can't replace a later one.
    @ObservationIgnored private var opening = 0
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var hideUndo: Task<Void, Never>?
    /// The document that was being opened when the app last ended. It isn't opened again without being asked for.
    @ObservationIgnored private let suspect = UserDefaults.standard.string(forKey: LibraryModel.openingKey).flatMap(UUID.init(uuidString:))

    private static let openingKey = "library.openingDocument"
    private static let lastDocumentKey = "reader.lastDocument"

    init(engine: any DocumentEngine = DocumentEngines.current, store: LibraryStore = .standard) {
        self.engine = engine
        self.store = store
        covers = CoverStore(engine: engine)
    }

    var shelf: [DocumentRecord] { records.shelf }
    var recentlyDeleted: [DocumentRecord] { records.recentlyDeleted }

    func record(_ id: UUID) -> DocumentRecord? { records.first { $0.id == id } }

    // MARK: Loading

    func load() async {
        if let loading { return await loading.value }
        let task = Task {
            let store = store
            // Copies that were shared or saved during the last run.
            try? FileManager.default.removeItem(at: LibraryStore.exports)
            records = await Task.detached(priority: .userInitiated) { store.eraseExpired(store.load()) }.value
            await covers.keepOnly(Set(records.map(\.id)))
            isLoaded = true
            await importInbox()
            measureStorage()
        }
        loading = task
        await task.value
    }

    /// Opens what was open when the app last closed.
    func restoreLastDocument() async {
        await load()
        guard reader == nil, blocked == nil, !isImporting,
              let text = UserDefaults.standard.string(forKey: Self.lastDocumentKey), let id = UUID(uuidString: text),
              id != suspect, let record = record(id), record.deletedAt == nil, record.status == .ready || record.status == .new else { return }
        await open(id)
    }

    /// Files from "Open in" that an earlier run couldn't take in.
    private func importInbox() async {
        for url in DocumentImporter.inboxFiles() { fromInbox[Self.key(url)] = await takeIn(url) }
    }

    // MARK: Opening

    /// Stores a file and opens it. A file that arrives while another one is being stored waits its turn.
    func open(_ url: URL) async { await open([url]) }

    /// Opens a copy that the file picker made.
    func open(copy url: URL) async {
        pickedCopies.insert(Self.key(url))
        await open([url])
    }

    private func open(_ urls: [URL]) async {
        waiting += urls
        guard !isImporting else { return }
        isImporting = true
        await load()
        var last: UUID?
        while !waiting.isEmpty {
            let url = waiting.removeFirst()
            busyWith = LibraryStore.title(for: url.lastPathComponent)
            if let id = fromInbox.removeValue(forKey: Self.key(url)), record(id) != nil {
                last = id
            } else {
                last = await takeIn(url) ?? last
            }
        }
        busyWith = nil
        isImporting = false
        measureStorage()
        guard let last else { return }
        if let pages = reader?.pages, pages.isBusy {
            notice = "“\(record(last)?.title ?? "")” is in your library."
        } else if let pages = reader?.pages, pages.hasChanges {
            pages.store(in: self) { Task { await self.open(last) } }
        } else {
            await open(last)
        }
    }

    /// With `inPlace`, the reader stays on the screen until the document is there again in its new state.
    func open(_ id: UUID, inPlace: Bool = false) async {
        guard let record = record(id) else { return }
        opening += 1
        let request = opening
        if !inPlace { closeReader() }
        busyWith = record.title
        // One that is already on the screen has shown that it can be opened. Away from the screen it wouldn't be drawn,
        // and would count as the one that ended the app.
        if !inPlace { UserDefaults.standard.set(id.uuidString, forKey: Self.openingKey) }
        defer { if request == opening { busyWith = nil } }
        do {
            await gate.wait(for: id)
            guard request == opening else { return }
            let copy = try store.copy(of: record)
            let note = try await gate.run(id) { [self] in
                await PageSaver.finish(copy, avoiding: record.lostBookmarks)
                return await finishMarks(of: id, in: copy)
            }
            guard request == opening else { return }
            var mark = Self.mark(copy.working)
            var document = try await engine.open(copy.working)
            // Replaced while it was being read, for example by pages that were being stored.
            while request == opening, mark != Self.mark(copy.working) {
                mark = Self.mark(copy.working)
                document = try await engine.open(copy.working)
            }
            guard request == opening, self.record(id)?.deletedAt == nil else { return }
            guard let first = document.pageSizes.first else { throw DocumentError.unreadable("it has no pages") }
            let order = VersionStore(copy: copy).pageOrder()
            update(id) {
                // Different only if the app ended between storing the pages and noting it.
                $0.pagesMoved(to: order)
                $0.status = .ready
                $0.problem = nil
                $0.pageCount = document.pageSizes.count
                $0.coverAspect = Double(PageLayout.aspect(first))
                $0.openedAt = Date()
            }
            let session = ReaderSession(record: self.record(id) ?? record, copy: copy, document: document, gate: gate) { [weak self] in
                self?.update(id) { $0.editedAt = Date() }
                self?.measureStorage()
            }
            session.onChange = { [weak self] session in
                self?.update(session.id) {
                    $0.position = session.position
                    $0.bookmarks = session.bookmarks
                }
            }
            // Drawing can go wrong too, so the document is trusted only once its first page is on the screen.
            session.onReady = { [weak self] session in
                guard let self, self.reader === session else { return }
                UserDefaults.standard.removeObject(forKey: Self.openingKey)
                Task { await self.covers.trust(session.id) }
            }
            // Of marks that were left over. Once they are on their pages, the dock says more about them.
            session.marking.problem = note
            session.onClose = { [weak self] in self?.closeReader() }
            session.editing.reopen = { [weak self] change in
                guard let self else { return }
                try await self.changeHistory(of: id, change)
                guard let old = self.reader, old.id == id else { return }
                await self.open(id, inPlace: true)
                guard let new = self.reader, new !== old, new.id == id else { return }
                new.mode = old.mode
                // Undo may have been tapped again in the meantime.
                new.marking.travel(old.marking.queue.take())
                new.editing.travel(old.editing.queue.take())
            }
            UserDefaults.standard.set(id.uuidString, forKey: Self.lastDocumentKey)
            if inPlace {
                // It is still the same document, so its signatures stay at hand.
                if let old = reader, old.id == id {
                    session.signing.takeOver(from: old.signing)
                    session.filling.takeOver(from: old.filling)
                }
                reader?.signing.close()
                reader?.filling.close()
                reader?.marking.close()
                reader?.editing.close()
                reader?.pages.ended()
                reader = session
            } else {
                withAppAnimation { reader = session }
            }
        } catch {
            guard request == opening else { return }
            UserDefaults.standard.removeObject(forKey: Self.openingKey)
            // That says nothing about the document.
            if error is CancellationError { return }
            update(id) {
                $0.status = (error as? DocumentError) == .needsPassword ? .locked : .unreadable
                $0.problem = error.localizedDescription
            }
            withAppAnimation {
                reader = nil
                blocked = id
            }
        }
    }

    /// Makes the working copy one that opens without a password and can be changed. The original stays as it is. Open
    /// the document afterwards. nil if an earlier attempt did it already.
    ///
    /// Throws `UnlockError`, for example when the password is wrong, or `CancellationError`. The password is wiped.
    func unlock(_ id: UUID, password: PasswordBuffer, progress: @escaping Unlocking.Progress = { _, _ in }) async throws -> UnlockReceipt? {
        defer { password.wipe() }
        guard let record = record(id) else { throw DocumentError.unreadable("its file is missing") }
        let receipt = try await gate.unlock(store.copy(of: record), password: password, progress: progress)
        measureStorage()
        if self.record(id)?.status == .locked {
            update(id) {
                $0.status = .new
                $0.problem = nil
            }
        }
        return receipt
    }

    func lockedFile(_ id: UUID) async -> LockedFile {
        guard let record = record(id), let copy = try? store.copy(of: record) else { return LockedFile(protection: nil, obstacle: nil) }
        // Reading the protection takes the whole file into memory.
        guard store.workingSize(of: record) <= QuireDocument.largestEditable else {
            return LockedFile(protection: nil, obstacle: record.status == .unreadable ? nil : PDFUnlocker.tooLarge)
        }
        let protection = try? await PDFUnlocker.protection(of: copy.working)
        return LockedFile(protection: protection, obstacle: protection.flatMap(PDFUnlocker.obstacle))
    }

    func closeReader() {
        guard reader != nil || blocked != nil else { return }
        UserDefaults.standard.removeObject(forKey: Self.lastDocumentKey)
        UserDefaults.standard.removeObject(forKey: Self.openingKey)
        reader?.signing.close()
        reader?.filling.close()
        reader?.marking.close()
        reader?.editing.close()
        reader?.pages.ended()
        withAppAnimation {
            reader = nil
            blocked = nil
        }
    }

    private func takeIn(_ url: URL) async -> UUID? {
        let isCopy = pickedCopies.remove(Self.key(url)) != nil
        // Stored or refused, the picker's copy is done with. The chosen file is still where it was.
        defer { if isCopy { try? FileManager.default.removeItem(at: url) } }
        do {
            let store = store
            let existing = records
            let record = try await Task.detached(priority: .userInitiated) {
                try DocumentImporter.importDocument(at: url, isCopy: isCopy, into: store, existing: existing)
            }.value
            if self.record(record.id) == nil {
                records.append(record)
            } else {
                // Its bookmarks or title may have changed during the import, so only the deletion is taken back.
                update(record.id) { $0.deletedAt = nil }
            }
            // The library has the file now, whether it can be shown or not.
            DocumentImporter.removeFromInbox(url)
            return record.id
        } catch {
            message = error.localizedDescription
            return nil
        }
    }

    // MARK: Changing

    func rename(_ id: UUID, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { update(id) { $0.title = title } }
    }

    func duplicate(_ id: UUID) async {
        await gate.wait(for: id)
        guard let record = record(id) else { return }
        do {
            let store = store
            let (copy, note) = try await withAllMarks(of: record) { _ in
                try await Task.detached(priority: .userInitiated) { try store.duplicate(record) }.value
            }
            if let note { notice = note }
            withAppAnimation { records.append(copy) }
            measureStorage()
        } catch {
            message = error.localizedDescription
        }
    }

    func delete(_ id: UUID) {
        if reader?.id == id || blocked == id { closeReader() }
        opening += 1
        busyWith = nil
        withAppAnimation {
            update(id) { $0.deletedAt = Date() }
            justDeleted = record(id)
        }
        Haptics.impact()
        hideUndo?.cancel()
        hideUndo = Task {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { withAppAnimation { justDeleted = nil } }
        }
    }

    func putBack(_ id: UUID) {
        withAppAnimation {
            update(id) { $0.deletedAt = nil }
            if justDeleted?.id == id { justDeleted = nil }
        }
    }

    func erase(_ id: UUID) {
        do {
            try store.erase(id)
            withAppAnimation {
                records.removeAll { $0.id == id }
                if justDeleted?.id == id { justDeleted = nil }
            }
            Task { await covers.remove(id) }
            measureStorage()
        } catch {
            message = error.localizedDescription
        }
    }

    func exportCopy(of id: UUID, named name: String) async -> SharedFile? {
        await gate.wait(for: id)
        guard let record = record(id) else { return nil }
        do {
            let store = store
            let (url, note) = try await withAllMarks(of: record) { _ in
                try await Task.detached(priority: .userInitiated) { try store.exportCopy(of: record, named: name, in: LibraryStore.exports) }.value
            }
            return SharedFile(url: url, note: note)
        } catch {
            message = error.localizedDescription
            return nil
        }
    }

    /// Changes whenever the file is replaced.
    nonisolated static func mark(_ file: URL) -> [String] {
        let attributes = (try? FileManager.default.attributesOfItem(atPath: file.path)) ?? [:]
        return [FileAttributeKey.size, .modificationDate, .systemFileNumber].map { "\(attributes[$0] ?? "")" }
    }

    private static func key(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }

    /// Puts a file that the app made on the shelf. The file is copied.
    func add(_ file: URL, titled title: String) async throws -> DocumentRecord {
        let store = store
        let record = try await Task.detached(priority: .userInitiated) { try store.importDocument(at: file, named: title) }.value
        withAppAnimation { records.append(record) }
        measureStorage()
        return record
    }

    func update(_ id: UUID, _ change: (inout DocumentRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        var record = records[index]
        change(&record)
        guard record != records[index] else { return }
        records[index] = record
        do {
            try store.save(record)
        } catch {
            message = "The change couldn't be stored. (\(error.localizedDescription))"
        }
    }

    private func measureStorage() {
        let store = store
        let records = records
        Task { storageUsed = await Task.detached(priority: .utility) { records.reduce(0) { $0 + store.storageUsed(by: $1) } }.value }
    }
}

/// What is known about a protected file before anyone enters a password.
struct LockedFile {
    let protection: PDFProtection?
    /// Why no password would help, as a sentence.
    let obstacle: String?
}

extension LibraryStore {
    static var standard: LibraryStore {
        LibraryStore(root: URL.applicationSupportDirectory.appendingPathComponent("Documents", isDirectory: true))
    }

    /// Where copies for sharing and saving wait. Inside LiveContainer all apps share one temporary folder, hence the name.
    static var exports: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(UpdateConfig.bundleID).export", isDirectory: true)
    }
}

enum DocumentImporter {
    /// Reads a file from the picker or "Open in", which can hand over the user's own file (opened in place) or a
    /// copy in this app's Inbox.
    static func importDocument(at url: URL, isCopy: Bool, into store: LibraryStore, existing: [DocumentRecord]) throws -> DocumentRecord {
        // Nobody else knows a copy of our own, so there is nothing to ask for or to coordinate with.
        if isCopy { return try store.importChosenCopy(at: url, existing: existing) }

        // false isn't an error: Inbox files, and files inside LiveContainer, need no permission.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var coordinationError: NSError?
        var result: Result<DocumentRecord, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readable in
            result = Result { try store.importDocument(at: readable, existing: existing) }
        }
        if let coordinationError { throw DocumentError.unreadable(coordinationError.localizedDescription) }
        guard let result else { throw DocumentError.unreadable("the file didn't become available") }
        return try result.get()
    }

    static func inboxFiles() -> [URL] {
        // Names that start with a dot count too: "...And Justice.pdf" is somebody's document.
        ((try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.isDirectoryKey])) ?? []).filter {
            $0.lastPathComponent != ".DS_Store" && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
        }
    }

    /// "Open in" by copy leaves a file in the Inbox that belongs to this app. It may be the only one there is, so
    /// this is called only once the library has stored it.
    static func removeFromInbox(_ url: URL) {
        if url.resolvingSymlinksInPath().path.hasPrefix(inbox.path + "/") {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static var inbox: URL {
        URL.documentsDirectory.appendingPathComponent("Inbox", isDirectory: true).resolvingSymlinksInPath()
    }
}
