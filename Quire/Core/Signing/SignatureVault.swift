#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum VaultError: Error, Equatable, LocalizedError {
    case cannotStore(String)
    case cannotRemove(String)

    var errorDescription: String? {
        switch self {
        case .cannotStore(let detail): return "The signature couldn't be saved: \(detail)"
        case .cannotRemove(let detail): return "The signature couldn't be removed: \(detail)"
        }
    }
}

struct UnreadableSignature: Equatable, Identifiable, Sendable {
    enum Reason: Sendable {
        case keyGone, damaged, tooNew
        /// The file or its key couldn't be read this time.
        case unavailable
    }

    let id: UUID
    let reason: Reason

    /// Trying again won't help, so offer to remove it.
    var isLost: Bool { reason == .keyGone || reason == .damaged }

    var message: String {
        switch reason {
        case .keyGone:
            return "This signature can't be opened any more, because its key is no longer on this iPhone. "
                + "That happens when the passcode is turned off, for example. Remove it and save a new one."
        case .damaged: return "This signature is damaged or was changed by something else, so it can't be used. Remove it and save a new one."
        case .tooNew: return "This signature was saved by a newer version of \(AppInfo.name). Update the app to use it."
        case .unavailable: return "This signature couldn't be read just now. Try again."
        }
    }
}

struct VaultContents: Equatable, Sendable {
    /// Oldest first.
    var signatures: [SavedSignature] = []
    var unreadable: [UnreadableSignature] = []
}

/// Saved signatures, one sealed file each. The key of a file is in the Keychain, so neither is of use alone. How many
/// there are and when their files were written can be seen without a key, nothing else. Use one vault per folder.
actor SignatureVault {
    nonisolated let folder: URL
    private let keys: any SignatureKeys
    /// Being added or removed right now, so their files aren't leftovers.
    private var busy: Set<UUID> = []

    private static let suffix = ".signature"
    private static let incoming = ".incoming-"
    private static let removed = ".removed-"
    private static let magic = Data("QSIG".utf8)
    private static let version: UInt8 = 1
    private static let largestFile = 5 << 20

    static var standardFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Signatures", isDirectory: true)
    }

    init(folder: URL = SignatureVault.standardFolder, keys: any SignatureKeys) {
        self.folder = folder
        self.keys = keys
    }

    nonisolated var ids: [UUID] {
        names().compactMap { $0.hasSuffix(Self.suffix) ? UUID(uuidString: String($0.dropLast(Self.suffix.count))) : nil }
    }
    nonisolated var count: Int { ids.count }
    nonisolated var isEmpty: Bool { ids.isEmpty }

    /// Why saving can't be offered here, or nil if it can.
    func savingProblem() async -> SignatureKeysError? { await keys.problem() }

    func add(_ shape: SignatureShape, kind: SavedSignature.Kind, date: Date = Date()) async throws -> SavedSignature {
        await removeLeftovers()
        if let problem = await keys.problem() { throw problem }
        let signature = SavedSignature(id: UUID(), date: date, kind: kind, shape: shape)
        let id = signature.id
        busy.insert(id)
        defer { busy.remove(id) }

        // The file comes first, under a name that doesn't count yet. Wherever this stops, that name leads to the key,
        // so both can be tidied away. An orphaned key alone couldn't be found again.
        let draft = file(Self.incoming + id.uuidString)
        let key = SymmetricKey(size: .bits256)
        do {
            try prepareFolder()
            try write(Self.seal(signature, with: key), to: draft)
            guard try Self.unseal(Data(contentsOf: draft), id: id, with: key) == signature else { throw InvalidShape() }
        } catch {
            try? FileManager.default.removeItem(at: draft)
            throw VaultError.cannotStore(error.localizedDescription)
        }
        do {
            try await keys.store(key.withUnsafeBytes { Data($0) }, for: id)
        } catch {
            await discard(id, draft)
            throw error
        }
        do {
            try FileManager.default.moveItem(at: draft, to: file(id))
            syncFolder()
        } catch {
            await discard(id, draft)
            throw VaultError.cannotStore(error.localizedDescription)
        }
        return signature
    }

    /// Asks the person once, and not at all if there is nothing that could be opened. `reason` is shown to them.
    func readAll(reason: String) async throws -> VaultContents {
        await removeLeftovers()
        var contents = VaultContents()
        var sealed: [UUID: Data] = [:]
        for id in ids {
            switch read(id) {
            case .success(let data): sealed[id] = data
            case .failure(let problem): contents.unreadable.append(UnreadableSignature(id: id, reason: problem.reason))
            }
        }
        let answers = sealed.isEmpty ? [:] : try await keys.keys(for: Array(sealed.keys), reason: reason)
        for (id, data) in sealed {
            switch answers[id] {
            case .key(let key):
                if key.count == 32, let signature = try? Self.unseal(data, id: id, with: SymmetricKey(data: key)) {
                    contents.signatures.append(signature)
                } else {
                    contents.unreadable.append(UnreadableSignature(id: id, reason: .damaged))
                }
            case .gone: contents.unreadable.append(UnreadableSignature(id: id, reason: .keyGone))
            case .refused, nil: contents.unreadable.append(UnreadableSignature(id: id, reason: .unavailable))
            }
        }
        contents.signatures.sort { ($0.date, $0.id.uuidString) < ($1.date, $1.id.uuidString) }
        contents.unreadable.sort { $0.id.uuidString < $1.id.uuidString }
        return contents
    }

    /// Works for unreadable ones, too. One that is already gone counts as removed.
    func remove(_ id: UUID) async throws {
        guard ids.contains(id) else { return }
        busy.insert(id)
        defer { busy.remove(id) }
        let marker = file(Self.removed + id.uuidString)
        do {
            try? FileManager.default.removeItem(at: marker)
            try FileManager.default.moveItem(at: file(id), to: marker)
            syncFolder()
        } catch {
            throw VaultError.cannotRemove(error.localizedDescription)
        }
        await discard(id, marker)
    }

    func removeAll() async throws {
        for id in ids { try await remove(id) }
    }

    /// Finishes what was interrupted. Only touches keys that a file here names: in LiveContainer, another copy of the
    /// app can keep its keys in the same place.
    func removeLeftovers() async {
        for name in names() {
            guard let prefix = [Self.incoming, Self.removed].first(where: name.hasPrefix) else { continue }
            guard let id = UUID(uuidString: String(name.dropFirst(prefix.count))) else {
                try? FileManager.default.removeItem(at: file(name))
                continue
            }
            if !busy.contains(id) { await discard(id, file(name)) }
        }
    }

    /// Removes a key and then the file that names it. If the Keychain refuses, the file stays, emptied, for the next try.
    private func discard(_ id: UUID, _ marker: URL) async {
        do {
            try await keys.remove(id)
            try FileManager.default.removeItem(at: marker)
        } catch {
            if let handle = try? FileHandle(forWritingTo: marker) {
                try? handle.truncate(atOffset: 0)
                try? handle.close()
            }
        }
    }

    // MARK: Files

    private struct ReadProblem: Error {
        let reason: UnreadableSignature.Reason
    }

    private func read(_ id: UUID) -> Result<Data, ReadProblem> {
        do {
            let handle = try FileHandle(forReadingFrom: file(id))
            defer { try? handle.close() }
            let data = try handle.read(upToCount: Self.largestFile + 1) ?? Data()
            guard data.count <= Self.largestFile, data.count > Self.magic.count, data.prefix(Self.magic.count) == Self.magic else {
                return .failure(ReadProblem(reason: .damaged))
            }
            let version = data[data.startIndex + Self.magic.count]
            guard version == Self.version else { return .failure(ReadProblem(reason: version > Self.version ? .tooNew : .damaged)) }
            return .success(data)
        } catch {
            return .failure(ReadProblem(reason: .unavailable))
        }
    }

    private nonisolated func names() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    private func file(_ id: UUID) -> URL { file(id.uuidString + Self.suffix) }

    /// The contents are sealed anyway, so a disk that knows neither file protection nor backups is no reason to fail.
    private func prepareFolder() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #if os(iOS)
        // New files take over the protection of their folder.
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: folder.path)
        #endif
        #if canImport(Darwin)
        var folder = folder, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        #endif
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .withoutOverwriting)
        #if os(iOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.synchronize()
        syncFolder()
    }

    /// Puts new and changed names on the disk, so that a power cut can't undo them after the key has changed.
    private func syncFolder() {
        let descriptor = open(folder.path, O_RDONLY)
        guard descriptor >= 0 else { return }
        fsync(descriptor)
        close(descriptor)
    }

    // MARK: Sealing

    private struct Payload: Codable {
        let kind: SavedSignature.Kind
        let date: Date
        let shape: SignatureShape
    }

    /// Checked together with the contents, so a file can't pass for another one or for another version.
    private static func label(_ id: UUID) -> Data {
        magic + [version] + withUnsafeBytes(of: id.uuid) { Data($0) }
    }

    private static func seal(_ signature: SavedSignature, with key: SymmetricKey) throws -> Data {
        let payload = try JSONEncoder().encode(Payload(kind: signature.kind, date: signature.date, shape: signature.shape))
        guard let sealed = try AES.GCM.seal(payload, using: key, authenticating: label(signature.id)).combined else { throw InvalidShape() }
        return magic + [version] + sealed
    }

    private static func unseal(_ data: Data, id: UUID, with key: SymmetricKey) throws -> SavedSignature {
        let box = try AES.GCM.SealedBox(combined: data.dropFirst(magic.count + 1))
        let payload = try JSONDecoder().decode(Payload.self, from: AES.GCM.open(box, using: key, authenticating: label(id)))
        return SavedSignature(id: id, date: payload.date, kind: payload.kind, shape: payload.shape)
    }
}
