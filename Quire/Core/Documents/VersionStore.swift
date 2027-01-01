import Foundation

struct DocumentVersion: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let createdAt: Date
    /// What the version is, in the user's words: "Before signing".
    let label: String
    let size: Int64
}

struct VersionLimits: Sendable {
    var count = 20
    var bytes: Int64 = 500_000_000
}

/// Earlier states of one document. The original isn't one of them: it is kept separately and never removed.
///
/// An editor calls `commit` with every finished file. The working copy is replaced in one step, and what it was
/// before stays here. One caller at a time per document.
struct VersionStore: Sendable {
    let copy: WorkingCopy
    var limits = VersionLimits()

    private var folder: URL { copy.folder.appendingPathComponent("Versions", isDirectory: true) }
    private var fileManager: FileManager { .default }

    /// Newest first.
    func list() -> [DocumentVersion] {
        let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.compactMap { name in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let version = try? JSONDecoder().decode(DocumentVersion.self, from: data),
                  fileManager.fileExists(atPath: file(of: version).path) else { return nil }
            return version
        }
        .sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
    }

    func file(of version: DocumentVersion) -> URL {
        folder.appendingPathComponent(version.id.uuidString + ".pdf")
    }

    /// Keeps the current working copy as a version. If it is already the newest version, that one is returned.
    @discardableResult
    func create(label: String, now: Date = Date()) throws -> DocumentVersion {
        try create(label: label, now: now, protecting: nil)
    }

    /// Makes a finished file the working copy and keeps the previous state as a version.
    @discardableResult
    func commit(fileAt newFile: URL, label: String, now: Date = Date()) throws -> DocumentVersion {
        guard WorkingCopyStore.looksLikePDF(newFile) else { throw DocumentError.notAPDF }
        let previous = try create(label: label, now: now)
        try AtomicFile.copy(newFile, to: copy.working)
        return previous
    }

    /// Brings a version back. The current state is kept as a version first, so a restore can be undone.
    func restore(_ version: DocumentVersion, label: String = "Before restoring", now: Date = Date()) throws {
        guard WorkingCopyStore.looksLikePDF(file(of: version)) else { throw DocumentError.unreadable("this version is missing or damaged") }
        _ = try create(label: label, now: now, protecting: version.id)
        try AtomicFile.copy(file(of: version), to: copy.working)
    }

    func restoreOriginal(label: String = "Before restoring the original", now: Date = Date()) throws {
        try create(label: label, now: now)
        try AtomicFile.copy(copy.original, to: copy.working)
    }

    func remove(_ version: DocumentVersion) throws {
        // The description goes first: a version without one isn't listed.
        try fileManager.removeItem(at: description(of: version.id))
        try? fileManager.removeItem(at: file(of: version))
    }

    private func create(label: String, now: Date, protecting protected: UUID?) throws -> DocumentVersion {
        let versions = list()
        if let newest = versions.first, fileManager.contentsEqual(atPath: file(of: newest).path, andPath: copy.working.path) {
            return newest
        }
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        removeIncomplete(keeping: versions)
        let size = (try fileManager.attributesOfItem(atPath: copy.working.path)[.size] as? NSNumber)?.int64Value ?? 0
        // Never older than the newest one, even if the clock was set back.
        let date = max(now, versions.first.map { $0.createdAt.addingTimeInterval(0.001) } ?? now)
        let version = DocumentVersion(id: UUID(), createdAt: date, label: label, size: size)
        do {
            try AtomicFile.copy(copy.working, to: file(of: version))
            try AtomicFile.write(JSONEncoder().encode(version), to: description(of: version.id))
        } catch {
            try? fileManager.removeItem(at: file(of: version))
            throw error
        }
        prune(protecting: protected)
        return version
    }

    /// Drops the oldest versions beyond the limits. The newest one always stays.
    private func prune(protecting protected: UUID?) {
        var bytes: Int64 = 0
        for (index, version) in list().enumerated() {
            bytes += version.size
            guard index > 0, version.id != protected, index >= limits.count || bytes > limits.bytes else { continue }
            if (try? remove(version)) != nil { bytes -= version.size }
        }
    }

    private func removeIncomplete(keeping versions: [DocumentVersion]) {
        let known = Set(versions.map(\.id.uuidString))
        for name in (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        where !known.contains((name as NSString).deletingPathExtension) {
            try? fileManager.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private func description(of id: UUID) -> URL {
        folder.appendingPathComponent(id.uuidString + ".json")
    }
}
