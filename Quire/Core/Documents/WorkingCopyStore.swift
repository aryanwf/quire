import Foundation

enum DocumentError: Error, Equatable, LocalizedError {
    case notAPDF
    case unreadable(String)
    case needsPassword
    case cannotStore(String)

    var errorDescription: String? {
        switch self {
        case .notAPDF: return "This file isn't a PDF."
        case .unreadable(let detail): return "This PDF couldn't be read. (\(detail))"
        case .needsPassword: return "This PDF is locked with a password. Opening locked files isn't supported yet."
        case .cannotStore(let detail): return "A working copy couldn't be made, so the file wasn't opened. (\(detail))"
        }
    }
}

struct WorkingCopy: Equatable, Identifiable {
    let id: UUID
    let folder: URL
    let fileName: String

    /// Kept exactly as it was opened. Read-only, never written to.
    var original: URL { folder.appendingPathComponent("Original", isDirectory: true).appendingPathComponent(fileName) }
    /// The file that is shown, edited and exported.
    var working: URL { folder.appendingPathComponent("Working", isDirectory: true).appendingPathComponent(fileName) }
}

/// Copies every opened PDF into the app's own storage, twice: an original to keep and a working copy to change.
/// The file the user picked is only ever read.
struct WorkingCopyStore {
    let root: URL
    private var fileManager: FileManager { .default }

    func importDocument(at source: URL) throws -> WorkingCopy {
        try requirePDF(source)
        let id = UUID()
        let incoming = root.appendingPathComponent(".incoming-\(id.uuidString)", isDirectory: true)
        let draft = WorkingCopy(id: id, folder: incoming, fileName: Self.fileName(for: source))
        let stored = WorkingCopy(id: id, folder: folder(for: id), fileName: draft.fileName)
        do {
            for file in [draft.original, draft.working] {
                try fileManager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            try fileManager.copyItem(at: source, to: draft.original)
            try fileManager.copyItem(at: draft.original, to: draft.working)
            try fileManager.setAttributes([.posixPermissions: NSNumber(value: 0o444)], ofItemAtPath: draft.original.path)
            try fileManager.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: draft.working.path)
            try fileManager.moveItem(at: incoming, to: stored.folder)
        } catch {
            try? fileManager.removeItem(at: incoming)
            throw DocumentError.cannotStore(error.localizedDescription)
        }
        return stored
    }

    func workingCopy(id: UUID) -> WorkingCopy? {
        let folder = folder(for: id)
        let names = (try? fileManager.contentsOfDirectory(atPath: folder.appendingPathComponent("Working").path)) ?? []
        guard let name = names.first(where: { $0.lowercased().hasSuffix(".pdf") }) else { return nil }
        return WorkingCopy(id: id, folder: folder, fileName: name)
    }

    func remove(_ copy: WorkingCopy) {
        try? fileManager.removeItem(at: copy.folder)
    }

    /// Removes other copies that hold no changes. Anything that differs from its original is kept.
    func removeUnchangedCopies(except current: UUID) {
        let folders = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            guard let id = UUID(uuidString: folder.lastPathComponent), id != current, let copy = workingCopy(id: id),
                  fileManager.contentsEqual(atPath: copy.original.path, andPath: copy.working.path) else { continue }
            remove(copy)
        }
    }

    private func folder(for id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func requirePDF(_ url: URL) throws {
        let head: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            head = try handle.read(upToCount: 1024) ?? Data()
        } catch {
            throw DocumentError.unreadable(error.localizedDescription)
        }
        // Readers accept junk before the header, as long as it starts within the first 1024 bytes.
        guard head.range(of: Data("%PDF-".utf8)) != nil else { throw DocumentError.notAPDF }
    }

    private static func fileName(for url: URL) -> String {
        let name = url.lastPathComponent
        return name.lowercased().hasSuffix(".pdf") ? name : name + ".pdf"
    }
}
