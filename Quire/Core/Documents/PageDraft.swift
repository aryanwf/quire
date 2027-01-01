import Foundation

/// Changes on the light table that aren't stored yet. Kept on the disk from the first one on, so that nothing is lost
/// if the app ends before they are written and checked.
struct PageDraft: Codable, Equatable, Sendable {
    let arrangement: PageArrangement
    /// Names of the added documents, in the order of the sources.
    var added: [String] = []
    /// SHA-256 of the document that the changes were made to. They mean nothing to any other state.
    let base: String
    /// Storing was tried without anybody asking. It isn't tried again like that, in case it is what ends the app.
    var isTried = false
}

/// The folder holds the draft and copies of the documents that pages were added from.
struct PageDraftStore: Sendable {
    let copy: WorkingCopy

    private var folder: URL { copy.folder.appendingPathComponent("Pages", isDirectory: true) }
    private var draft: URL { folder.appendingPathComponent("Changes.json") }
    private var fileManager: FileManager { .default }

    var exists: Bool { fileManager.fileExists(atPath: draft.path) }

    static func digest(of file: URL) throws -> String { try FileHasher.sizeAndSHA256(of: file).sha256 }

    /// The changes, if they were made to the document as it is now. Reads all of it, so not on the main thread.
    func load() -> PageDraft? {
        guard let data = try? Data(contentsOf: draft), let found = try? JSONDecoder().decode(PageDraft.self, from: data) else { return nil }
        guard (try? Self.digest(of: copy.working)) == found.base, files(of: found).allSatisfy({ fileManager.fileExists(atPath: $0.path) }) else { return nil }
        return found
    }

    func save(_ changes: PageDraft) throws {
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        try AtomicFile.write(JSONEncoder().encode(changes), to: draft)
    }

    func forget() {
        try? fileManager.removeItem(at: draft)
    }

    func files(of draft: PageDraft) -> [URL] { draft.added.map(folder.appendingPathComponent) }

    /// A place for a copy of an added document.
    func newFile() throws -> URL {
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(UUID().uuidString + ".pdf")
    }

    /// Removes what no changes need any more. Only while the document isn't open.
    func tidy() {
        guard let draft = load() else {
            try? fileManager.removeItem(at: folder)
            return
        }
        let needed = Set(draft.added + [self.draft.lastPathComponent])
        for name in (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? [] where !needed.contains(name) {
            try? fileManager.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}
