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
    private static let lastDocumentKey = "reader.lastDocument"

    init(engine: any DocumentEngine = DocumentEngines.current, store: WorkingCopyStore = .standard) {
        self.engine = engine
        self.store = store
    }

    func open(_ url: URL) async {
        guard !isOpening else { return }
        didRestore = true
        isOpening = true
        defer { isOpening = false }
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
            store.removeUnchangedCopies(except: copy.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Shows the last document again after a relaunch.
    func restoreLastDocument() async {
        guard !didRestore, !isOpening else { return }
        didRestore = true
        guard let text = UserDefaults.standard.string(forKey: Self.lastDocumentKey), let id = UUID(uuidString: text),
              let copy = store.workingCopy(id: id) else { return }
        isOpening = true
        defer { isOpening = false }
        if let document = try? await engine.open(copy.working) {
            loaded = Loaded(copy: copy, document: document)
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
    /// copy in this app's Inbox. Only the Inbox copy is deleted afterwards.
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
        let copy = try result.get()

        let inbox = URL.documentsDirectory.appendingPathComponent("Inbox", isDirectory: true).resolvingSymlinksInPath().path
        if url.resolvingSymlinksInPath().path.hasPrefix(inbox + "/") {
            try? FileManager.default.removeItem(at: url)
        }
        return copy
    }
}
