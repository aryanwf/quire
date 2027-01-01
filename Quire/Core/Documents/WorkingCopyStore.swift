import Foundation

enum DocumentError: Error, Equatable, LocalizedError {
    case notAPDF
    case unreadable(String)
    case needsPassword
    case cannotStore(String)

    var errorDescription: String? {
        switch self {
        case .notAPDF: return "This file isn't a PDF."
        case .unreadable(let detail): return "This PDF couldn't be read: \(Self.ended(detail))"
        case .needsPassword: return "This PDF is locked with a password."
        case .cannotStore(let detail): return "The file couldn't be stored: \(Self.ended(detail))"
        }
    }

    private static func ended(_ detail: String) -> String {
        detail.hasSuffix(".") ? detail : detail + "."
    }
}

struct WorkingCopy: Equatable, Identifiable, Sendable {
    let id: UUID
    let folder: URL
    let fileName: String

    /// Kept exactly as it was opened. Read-only, never written to.
    var original: URL { folder.appendingPathComponent("Original", isDirectory: true).appendingPathComponent(fileName) }
    /// The file that is shown, edited and exported.
    var working: URL { folder.appendingPathComponent("Working", isDirectory: true).appendingPathComponent(fileName) }
}

/// Copies every opened file into the app's own storage, twice: an original to keep and a working copy to change.
/// The file the user picked is only ever read. Nothing is refused here, because the file may be the only one there
/// is: whether it can be shown is decided later, when it is safe.
struct WorkingCopyStore: Sendable {
    let root: URL
    private var fileManager: FileManager { .default }

    func importDocument(at source: URL, named name: String? = nil) throws -> WorkingCopy {
        try requireFile(source)
        return try store(original: source, working: source, fileName: name ?? Self.fileName(for: source))
    }

    func duplicate(_ copy: WorkingCopy) throws -> WorkingCopy {
        try store(original: copy.original, working: copy.working, fileName: copy.fileName)
    }

    /// Finds a document's files. A missing working copy is made again from the original.
    func workingCopy(id: UUID) -> WorkingCopy? {
        let folder = folder(for: id)
        if let name = storedFile(in: folder.appendingPathComponent("Working")) {
            return WorkingCopy(id: id, folder: folder, fileName: name)
        }
        guard let name = storedFile(in: folder.appendingPathComponent("Original")) else { return nil }
        let copy = WorkingCopy(id: id, folder: folder, fileName: name)
        do {
            try fileManager.createDirectory(at: copy.working.deletingLastPathComponent(), withIntermediateDirectories: true)
            try AtomicFile.copy(copy.original, to: copy.working)
            return copy
        } catch {
            return nil
        }
    }

    func storedIDs() -> [UUID] {
        ((try? fileManager.contentsOfDirectory(atPath: root.path)) ?? []).compactMap(UUID.init(uuidString:))
    }

    /// Removes what an interrupted import or removal left behind.
    func removeLeftovers() {
        for name in (try? fileManager.contentsOfDirectory(atPath: root.path)) ?? []
        where name.hasPrefix(".incoming-") || name.hasPrefix(".removed-") {
            try? fileManager.removeItem(at: root.appendingPathComponent(name))
        }
        for id in storedIDs() {
            for folder in [folder(for: id), folder(for: id).appendingPathComponent("Working")] {
                for name in (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(AtomicFile.draftPrefix) {
                    try? fileManager.removeItem(at: folder.appendingPathComponent(name))
                }
            }
        }
    }

    func remove(_ id: UUID) throws {
        // Renamed first, so an interrupted removal can't leave half a document on the shelf.
        let removed = root.appendingPathComponent(".removed-\(id.uuidString)", isDirectory: true)
        try? fileManager.removeItem(at: removed)
        try fileManager.moveItem(at: folder(for: id), to: removed)
        try? fileManager.removeItem(at: removed)
    }

    func folder(for id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// Readers accept junk before the header, as long as it starts within the first 1024 bytes.
    static func looksLikePDF(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 1024)) ?? Data()
        return head.range(of: Data("%PDF-".utf8)) != nil
    }

    private func store(original: URL, working: URL, fileName: String) throws -> WorkingCopy {
        let id = UUID()
        let incoming = root.appendingPathComponent(".incoming-\(id.uuidString)", isDirectory: true)
        let draft = WorkingCopy(id: id, folder: incoming, fileName: fileName)
        let stored = WorkingCopy(id: id, folder: folder(for: id), fileName: fileName)
        do {
            for file in [draft.original, draft.working] {
                try fileManager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            try AtomicFile.copy(original, to: draft.original)
            // Copied from our own copy when it can be: the source may change in between.
            try AtomicFile.copy(working == original ? draft.original : working, to: draft.working)
            try fileManager.setAttributes([.posixPermissions: NSNumber(value: 0o444)], ofItemAtPath: draft.original.path)
            try fileManager.moveItem(at: incoming, to: stored.folder)
        } catch {
            try? fileManager.removeItem(at: incoming)
            throw DocumentError.cannotStore(error.localizedDescription)
        }
        return stored
    }

    private func storedFile(in folder: URL) -> String? {
        ((try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? [])
            .first { !$0.hasPrefix(AtomicFile.draftPrefix) && $0 != ".DS_Store" }
    }

    private func requireFile(_ url: URL) throws {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            _ = try handle.read(upToCount: 1)
        } catch {
            throw DocumentError.unreadable(error.localizedDescription)
        }
    }

    private static func fileName(for url: URL) -> String {
        let name = url.lastPathComponent
        var stem = name.lowercased().hasSuffix(".pdf") ? String(name.dropLast(4)) : name
        // File systems limit names to 255 bytes.
        while stem.utf8.count > 250 { stem.removeLast() }
        return stem + ".pdf"
    }
}
