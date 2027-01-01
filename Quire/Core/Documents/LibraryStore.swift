import Foundation

/// The library on disk: one folder per document, holding its files, its versions and its record.
struct LibraryStore: Sendable {
    static let deletedDocumentsAreKeptFor: TimeInterval = 30 * 24 * 3600

    let root: URL
    private var files: WorkingCopyStore { WorkingCopyStore(root: root) }
    private var fileManager: FileManager { .default }

    /// Every document, including the deleted ones that can still come back. Documents without a readable record get a new one.
    func load() -> [DocumentRecord] {
        files.removeLeftovers()
        return files.storedIDs().compactMap { id in
            guard let copy = files.workingCopy(id: id) else { return nil }
            if let data = try? Data(contentsOf: recordURL(id)), let record = try? Self.decoder.decode(DocumentRecord.self, from: data),
               record.id == id {
                return record
            }
            let attributes = try? fileManager.attributesOfItem(atPath: copy.original.path)
            let record = DocumentRecord(id: id, title: Self.title(for: copy.fileName), addedAt: attributes?[.modificationDate] as? Date ?? Date())
            try? save(record)
            return record
        }
    }

    func save(_ record: DocumentRecord) throws {
        try AtomicFile.write(Self.encoder.encode(record), to: recordURL(record.id))
    }

    func copy(of record: DocumentRecord) throws -> WorkingCopy {
        guard let copy = files.workingCopy(id: record.id) else { throw DocumentError.unreadable("its file is missing") }
        return copy
    }

    /// Stores the copy of a file that someone chose. Inside LiveContainer the file picker offers folders and
    /// files of every kind. What isn't a PDF by its name or its content is refused: it is still where it was.
    func importChosenCopy(at source: URL, existing: [DocumentRecord] = [], now: Date = Date()) throws -> DocumentRecord {
        guard source.pathExtension.lowercased() == "pdf" || WorkingCopyStore.looksLikePDF(source) else { throw DocumentError.notAPDF }
        return try importDocument(at: source, existing: existing, now: now)
    }

    /// Stores a file. The same file opened again brings back the document that is already there, unless that one was edited.
    func importDocument(at source: URL, named title: String? = nil, existing: [DocumentRecord] = [], now: Date = Date()) throws -> DocumentRecord {
        if var known = existing.first(where: { $0.editedAt == nil && isSameFile($0, source) }) {
            if known.deletedAt != nil {
                known.deletedAt = nil
                try save(known)
            }
            return known
        }
        let copy = try files.importDocument(at: source, named: title.map(Self.exportName))
        var record = DocumentRecord(id: copy.id, title: title ?? Self.title(for: copy.fileName), addedAt: now)
        if !WorkingCopyStore.looksLikePDF(copy.original) {
            record.status = .unreadable
            record.problem = DocumentError.notAPDF.localizedDescription
        }
        // Without a record the document is still found by `load`.
        try? save(record)
        return record
    }

    func duplicate(_ record: DocumentRecord, now: Date = Date()) throws -> DocumentRecord {
        let copy = try files.duplicate(self.copy(of: record))
        var duplicate = DocumentRecord(id: copy.id, title: record.title + " copy", addedAt: now)
        duplicate.editedAt = record.editedAt
        duplicate.status = record.status
        duplicate.problem = record.problem
        duplicate.pageCount = record.pageCount
        duplicate.coverAspect = record.coverAspect
        duplicate.position = record.position
        duplicate.bookmarks = record.bookmarks
        duplicate.lostBookmarks = record.lostBookmarks
        duplicate.order = record.order
        // Without it, the copy's pages would count as those of the original.
        try VersionStore(copy: copy).begin(with: record.order)
        try save(duplicate)
        return duplicate
    }

    /// Removes a document for good, with its original and its versions.
    func erase(_ id: UUID) throws {
        try files.remove(id)
    }

    /// Erases documents that were deleted more than 30 days ago. Returns what is left.
    func eraseExpired(_ records: [DocumentRecord], now: Date = Date()) -> [DocumentRecord] {
        records.filter { record in
            guard let deletedAt = record.deletedAt, now.timeIntervalSince(deletedAt) > Self.deletedDocumentsAreKeptFor else { return true }
            return (try? erase(record.id)) == nil
        }
    }

    /// Bytes a document takes up. An unedited working copy shares its storage with the original, so it counts once.
    func storageUsed(by record: DocumentRecord) -> Int64 {
        guard let copy = files.workingCopy(id: record.id) else { return 0 }
        return size(of: copy.original) + (record.editedAt == nil ? 0 : size(of: copy.working)) + VersionStore(copy: copy).storageUsed()
    }

    func workingSize(of record: DocumentRecord) -> Int64 {
        files.workingCopy(id: record.id).map { size(of: $0.working) } ?? 0
    }

    /// A copy of the current state under the given name, for sharing and saving elsewhere.
    func exportCopy(of record: DocumentRecord, named name: String, in folder: URL) throws -> URL {
        let target = folder.appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(Self.exportName(name))
        try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.copyItem(at: copy(of: record).working, to: target)
        return target
    }

    static func title(for fileName: String) -> String {
        let name = fileName.lowercased().hasSuffix(".pdf") ? String(fileName.dropLast(4)) : fileName
        let title = name.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Untitled" : title
    }

    /// A file name every system accepts.
    static func exportName(_ title: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        var name = title.components(separatedBy: forbidden).joined(separator: "-").trimmingCharacters(in: .whitespaces)
        if name.lowercased().hasSuffix(".pdf") { name.removeLast(4) }
        while name.hasPrefix(".") { name.removeFirst() }
        // File systems limit names to 255 bytes.
        while name.utf8.count > 200 { name.removeLast() }
        name = name.trimmingCharacters(in: .whitespaces)
        return (name.isEmpty ? "Untitled" : name) + ".pdf"
    }

    private func isSameFile(_ record: DocumentRecord, _ source: URL) -> Bool {
        guard let copy = files.workingCopy(id: record.id) else { return false }
        return size(of: copy.original) == size(of: source) && fileManager.contentsEqual(atPath: copy.original.path, andPath: source.path)
    }

    private func size(of url: URL) -> Int64 {
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func recordURL(_ id: UUID) -> URL {
        files.folder(for: id).appendingPathComponent("Record.json")
    }

    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()
}
