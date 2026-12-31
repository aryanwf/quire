import Foundation
import Observation

@MainActor
@Observable
final class ReaderModel {
    struct Loaded {
        let copy: WorkingCopy
        let document: any OpenDocument
    }

    private(set) var loaded: Loaded?
    private(set) var isOpening = false
    var errorMessage: String?

    @ObservationIgnored private let engine: any DocumentEngine
    @ObservationIgnored private let store: WorkingCopyStore
    @ObservationIgnored private var didRestore = false
    @ObservationIgnored private var waiting: [URL] = []
    private static let lastDocumentKey = "reader.lastDocument"

    init(engine: any DocumentEngine = DocumentEngines.current, store: WorkingCopyStore = .standard) {
        self.engine = engine
        self.store = store
    }

    /// A file that arrives while another one is opening waits its turn. The last one stays on screen.
    func open(_ url: URL) async {
        didRestore = true
        waiting.append(url)
        guard !isOpening else { return }
        isOpening = true
        await openWaitingFiles()
        isOpening = false
    }

    /// Shows the last document again after a relaunch.
    func restoreLastDocument() async {
        guard !didRestore, !isOpening else { return }
        didRestore = true
        guard let text = UserDefaults.standard.string(forKey: Self.lastDocumentKey), let id = UUID(uuidString: text),
              let copy = store.workingCopy(id: id) else { return }
        isOpening = true
        if let document = try? await engine.open(copy.working) {
            loaded = Loaded(copy: copy, document: document)
        }
        await openWaitingFiles()
        isOpening = false
    }

    private func openWaitingFiles() async {
        while !waiting.isEmpty {
            await load(waiting.removeFirst())
        }
    }

    private func load(_ url: URL) async {
        do {
            let store = store
            let copy = try await Task.detached(priority: .userInitiated) {
                try DocumentImporter.importDocument(at: url, into: store)
            }.value
            do {
                loaded = Loaded(copy: copy, document: try await engine.open(copy.working))
            } catch {
                store.remove(copy)
                throw error
            }
            UserDefaults.standard.set(copy.id.uuidString, forKey: Self.lastDocumentKey)
            DocumentImporter.removeFromInbox(url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

extension WorkingCopyStore {
    static var standard: WorkingCopyStore {
        WorkingCopyStore(root: URL.applicationSupportDirectory.appendingPathComponent("Documents", isDirectory: true))
    }
}

enum DocumentImporter {
    /// Reads a file from the picker or "Open in", which can hand over the user's own file (opened in place) or a
    /// copy in this app's Inbox.
    static func importDocument(at url: URL, into store: WorkingCopyStore) throws -> WorkingCopy {
        // false isn't an error: Inbox files, and files inside LiveContainer, need no permission.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var coordinationError: NSError?
        var result: Result<WorkingCopy, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readable in
            result = Result { try store.importDocument(at: readable) }
        }
        if let coordinationError { throw DocumentError.unreadable(coordinationError.localizedDescription) }
        guard let result else { throw DocumentError.unreadable("the file didn't become available") }
        return try result.get()
    }

    /// "Open in" by copy leaves a file in the Inbox that belongs to this app. It may be the only one there is, so
    /// this is called only once the working copy has opened.
    static func removeFromInbox(_ url: URL) {
        let inbox = URL.documentsDirectory.appendingPathComponent("Inbox", isDirectory: true).resolvingSymlinksInPath().path
        if url.resolvingSymlinksInPath().path.hasPrefix(inbox + "/") {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
