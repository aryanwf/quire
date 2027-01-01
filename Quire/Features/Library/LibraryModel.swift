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

    @ObservationIgnored let store: LibraryStore
    @ObservationIgnored let covers: CoverStore
    @ObservationIgnored private let engine: any DocumentEngine
    @ObservationIgnored private var waiting: [URL] = []
    @ObservationIgnored private var isImporting = false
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
            records = await Task.detached(priority: .userInitiated) { store.eraseExpired(store.load()) }.value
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
        for url in DocumentImporter.inboxFiles() { _ = await takeIn(url) }
    }

    // MARK: Opening

    /// Stores a file and opens it. A file that arrives while another one is being stored waits its turn.
    func open(_ url: URL) async { await open([url]) }

    func open(_ urls: [URL]) async {
        waiting += urls
        guard !isImporting else { return }
        isImporting = true
        await load()
        var last: UUID?
        while !waiting.isEmpty {
            let url = waiting.removeFirst()
            busyWith = LibraryStore.title(for: url.lastPathComponent)
            last = await takeIn(url) ?? last
        }
        busyWith = nil
        isImporting = false
        measureStorage()
        if let last { await open(last) }
    }

    func open(_ id: UUID) async {
        guard let record = record(id), busyWith == nil else { return }
        closeReader()
        busyWith = record.title
        UserDefaults.standard.set(id.uuidString, forKey: Self.openingKey)
        defer {
            busyWith = nil
            UserDefaults.standard.removeObject(forKey: Self.openingKey)
        }
        do {
            let copy = try store.copy(of: record)
            let document = try await engine.open(copy.working)
            guard let first = document.pageSizes.first else { throw DocumentError.unreadable("it has no pages") }
            update(id) {
                $0.status = .ready
                $0.problem = nil
                $0.pageCount = document.pageSizes.count
                $0.coverAspect = Double(PageLayout.aspect(first))
                $0.openedAt = Date()
            }
            let session = ReaderSession(record: self.record(id) ?? record, copy: copy, document: document)
            session.onChange = { [weak self] session in
                self?.update(session.id) {
                    $0.position = session.position
                    $0.bookmarks = session.bookmarks
                }
            }
            session.onClose = { [weak self] in self?.closeReader() }
            UserDefaults.standard.set(id.uuidString, forKey: Self.lastDocumentKey)
            withAppAnimation { reader = session }
        } catch {
            update(id) {
                $0.status = (error as? DocumentError) == .needsPassword ? .locked : .unreadable
                $0.problem = error.localizedDescription
            }
            withAppAnimation { blocked = id }
        }
    }

    func closeReader() {
        guard reader != nil || blocked != nil else { return }
        UserDefaults.standard.removeObject(forKey: Self.lastDocumentKey)
        withAppAnimation {
            reader = nil
            blocked = nil
        }
    }

    private func takeIn(_ url: URL) async -> UUID? {
        do {
            let store = store
            let existing = records
            let record = try await Task.detached(priority: .userInitiated) {
                try DocumentImporter.importDocument(at: url, into: store, existing: existing)
            }.value
            records.removeAll { $0.id == record.id }
            records.append(record)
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
        guard let record = record(id) else { return }
        do {
            let store = store
            let copy = try await Task.detached(priority: .userInitiated) { try store.duplicate(record) }.value
            withAppAnimation { records.append(copy) }
            measureStorage()
        } catch {
            message = error.localizedDescription
        }
    }

    func delete(_ id: UUID) {
        if reader?.id == id || blocked == id { closeReader() }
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
            measureStorage()
        } catch {
            message = error.localizedDescription
        }
    }

    func exportCopy(of id: UUID, named name: String) async -> URL? {
        guard let record = record(id) else { return nil }
        do {
            let store = store
            return try await Task.detached(priority: .userInitiated) {
                try store.exportCopy(of: record, named: name, in: FileManager.default.temporaryDirectory.appendingPathComponent("Export", isDirectory: true))
            }.value
        } catch {
            message = error.localizedDescription
            return nil
        }
    }

    private func update(_ id: UUID, _ change: (inout DocumentRecord) -> Void) {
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

extension LibraryStore {
    static var standard: LibraryStore {
        LibraryStore(root: URL.applicationSupportDirectory.appendingPathComponent("Documents", isDirectory: true))
    }
}

enum DocumentImporter {
    /// Reads a file from the picker or "Open in", which can hand over the user's own file (opened in place) or a
    /// copy in this app's Inbox.
    static func importDocument(at url: URL, into store: LibraryStore, existing: [DocumentRecord]) throws -> DocumentRecord {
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
        (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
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
