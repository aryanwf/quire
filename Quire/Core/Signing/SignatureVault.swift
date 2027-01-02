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
        /// It has a lock, and the phone has no passcode now. Nothing is lost.
        case needsPasscode
        /// It has no lock, so the app asks "Use your saved signature?" and then calls `readConfirmed`.
        case needsConfirmation
        /// The file or its key couldn't be read this time. Nothing is known to be lost.
        case unavailable
    }

    let id: UUID
    let reason: Reason

    /// Trying again won't help, so offer to remove it. Nothing is ever removed without being asked.
    var isLost: Bool { reason == .keyGone || reason == .damaged }

    var message: String {
        switch reason {
        case .keyGone:
            return "This signature can't be opened, because the iPhone's Keychain no longer has its key. Remove it and save a new one."
        case .damaged: return "This signature is damaged or was changed by something else, so it can't be used. Remove it and save a new one."
        case .tooNew: return "This signature was saved by a newer version of \(AppInfo.name). Update the app to use it."
        case .needsPasscode: return "Set a passcode on this iPhone again to open it."
        case .needsConfirmation: return "Use your saved signature?"
        case .unavailable: return "This signature couldn't be read just now. Try again."
        }
    }
}

struct VaultContents: Equatable, Sendable {
    /// Oldest first.
    var signatures: [SavedSignature] = []
    var unreadable: [UnreadableSignature] = []
    /// How each of `signatures` is protected.
    var locks: [UUID: SignatureLock] = [:]
}

/// Saved signatures, one sealed file each. The key of a file is in the Keychain, so neither is of use alone. How many
/// there are, when their files were written and how they are locked can be seen without a key, nothing else. Use one
/// vault per folder.
///
/// A file names its key, so that a signature can get another key and lock in one step and is never without either.
actor SignatureVault {
    nonisolated let folder: URL
    private let keys: any SignatureKeys
    /// Keys being stored right now, so their files aren't leftovers.
    private var busy: Set<UUID> = []
    /// At most one of these at a time, because each asks the person. Whoever comes in between gets the same answer.
    private var reading: Task<VaultContents, Error>?
    private var raising: Task<Int, Error>?

    private static let suffix = ".signature"
    private static let incoming = ".incoming-"
    private static let removed = ".removed-"
    private static let retired = ".retired-"
    private static let magic = Data("QSIG".utf8)
    private static let version: UInt8 = 2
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

    /// What a file says about its lock. Checked against its seal when it is opened.
    nonisolated func lock(of id: UUID) -> SignatureLock? { try? header(id).get().lock }

    /// Why saving can't be offered here, or nil if it can.
    func savingProblem() async -> SignatureKeysError? {
        guard case .unusable(let code) = await keys.circumstances().keychain else { return nil }
        return .refused(code)
    }

    /// The protection that a signature saved now gets, or nil if it can't be saved.
    func lockForSaving() async -> SignatureLock? { await keys.circumstances().lock }

    /// How the person will be asked, or nil if nothing is saved. After `confirmation`, which the app shows itself, call
    /// `readConfirmed`, otherwise `readAll`.
    func question() async -> SignatureQuestion? {
        let ids = ids
        return ids.isEmpty ? nil : await keys.circumstances().question(for: ids.compactMap(lock(of:)))
    }

    func add(_ shape: SignatureShape, kind: SavedSignature.Kind, date: Date = Date()) async throws -> SavedSignature {
        await removeLeftovers()
        let circumstances = await keys.circumstances()
        guard let lock = circumstances.lock else {
            if case .unusable(let code) = circumstances.keychain { throw SignatureKeysError.refused(code) }
            throw SignatureKeysError.refused(nil)
        }
        let signature = SavedSignature(id: UUID(), date: date, kind: kind, shape: shape)
        let id = signature.id
        busy.insert(id)
        defer { busy.remove(id) }

        // The first key of a signature has its id.
        let (draft, _) = try await prepare(signature, Header(lock: lock, key: id))
        do {
            try FileManager.default.moveItem(at: draft, to: file(id))
            syncFolder()
        } catch {
            await discard(id, draft)
            throw VaultError.cannotStore(error.localizedDescription)
        }
        return signature
    }

    /// Asks the system, once for all, and not at all if nothing with a lock can be opened. Who has confirmed to be the owner
    /// that way also gets those without a lock; otherwise they wait for `readConfirmed`. `reason` is shown to the person.
    /// Throws if the person cancels.
    func readAll(reason: String) async throws -> VaultContents {
        while true {
            if let reading { return try await reading.value }
            guard let raising else { break }
            _ = try? await raising.value
        }
        let task = Task {
            defer { reading = nil }
            return try await openAll(reason: reason)
        }
        reading = task
        return try await task.value
    }

    /// Only after the person has answered "Use your saved signature?" with yes. Asks nothing, and never opens one with a lock.
    func readConfirmed() async throws -> VaultContents {
        await removeLeftovers()
        var (contents, sealed) = readFiles()
        let plain = sealed.filter { $0.value.header.lock == .confirmationOnly }
        let hasPasscode = await keys.circumstances().hasPasscode
        for id in sealed.keys where plain[id] == nil {
            contents.unreadable.append(UnreadableSignature(id: id, reason: hasPasscode ? .unavailable : .needsPasscode))
        }
        sealed = plain
        if !sealed.isEmpty {
            unseal(sealed, try await keys.keys(for: Self.locks(sealed), asking: .confirmation, reason: ""), into: &contents)
        }
        return sorted(contents)
    }

    private func openAll(reason: String) async throws -> VaultContents {
        await removeLeftovers()
        var (contents, sealed) = readFiles()
        guard !sealed.isEmpty else { return sorted(contents) }
        let circumstances = await keys.circumstances()
        let question = circumstances.question(for: sealed.values.map(\.header.lock))
        var answers: [UUID: SignatureKey] = [:]
        if question != .confirmation {
            do {
                answers = try await keys.keys(for: Self.locks(sealed), asking: question, reason: reason)
            } catch let error as SignatureKeysError where error != .cancelled && error != .notConfirmed {
                // Not the person's doing, so it must not keep them from the others.
                if error == .noPasscode { return sorted(withoutAsking(sealed, hasPasscode: false, contents)) }
            }
        }
        // Only a key with a lock proves that the person was asked.
        let isConfirmed = sealed.values.contains { file in
            guard file.header.lock != .confirmationOnly, case .key = answers[file.header.key] else { return false }
            return true
        }
        guard !answers.isEmpty else { return sorted(withoutAsking(sealed, hasPasscode: circumstances.hasPasscode, contents)) }
        if !isConfirmed {
            for (id, file) in sealed where file.header.lock == .confirmationOnly {
                sealed[id] = nil
                contents.unreadable.append(UnreadableSignature(id: id, reason: .needsConfirmation))
            }
        }
        unseal(sealed, answers, into: &contents)
        return sorted(contents)
    }

    private func withoutAsking(_ sealed: [UUID: SealedFile], hasPasscode: Bool, _ contents: VaultContents) -> VaultContents {
        var contents = contents
        contents.unreadable += sealed.map { id, file in
            let isPlain = file.header.lock == .confirmationOnly
            return UnreadableSignature(id: id, reason: isPlain ? .needsConfirmation : hasPasscode ? .unavailable : .needsPasscode)
        }
        return contents
    }

    /// Whether signatures without a lock could get a real one now.
    func canRaise() async -> Bool {
        guard ids.contains(where: { lock(of: $0) == .confirmationOnly }) else { return false }
        let circumstances = await keys.circumstances()
        return circumstances.lock != nil && circumstances.question != .confirmation
    }

    /// Gives all signatures without a lock a real one and returns how many got it. The system asks the person once, and only
    /// what was opened with the new lock replaces the old file. Until then, and if it fails, everything stays as it was.
    func raise(reason: String) async throws -> Int {
        while true {
            if let raising { return try await raising.value }
            guard let reading else { break }
            _ = try? await reading.value
        }
        let task = Task {
            defer { raising = nil }
            return try await replaceLocks(reason: reason)
        }
        raising = task
        return try await task.value
    }

    private func replaceLocks(reason: String) async throws -> Int {
        struct Replacement {
            let id: UUID, oldKey: UUID, newKey: UUID
            let draft: URL
            let secret: Data
        }
        await removeLeftovers()
        let circumstances = await keys.circumstances()
        guard let lock = circumstances.lock, lock != .confirmationOnly, circumstances.question != .confirmation else { return 0 }
        let plain = readFiles().sealed.filter { $0.value.header.lock == .confirmationOnly }
        guard !plain.isEmpty else { return 0 }
        var contents = VaultContents()
        unseal(plain, try await keys.keys(for: Self.locks(plain), asking: .confirmation, reason: ""), into: &contents)

        var replacements: [Replacement] = []
        defer { for replacement in replacements { busy.remove(replacement.newKey) } }
        for signature in contents.signatures {
            let newKey = UUID()
            guard let oldKey = plain[signature.id]?.header.key else { continue }
            busy.insert(newKey)
            do {
                let (draft, secret) = try await prepare(signature, Header(lock: lock, key: newKey))
                replacements.append(Replacement(id: signature.id, oldKey: oldKey, newKey: newKey, draft: draft, secret: secret))
            } catch {
                busy.remove(newKey)
                for replacement in replacements { await discard(replacement.newKey, replacement.draft) }
                throw error
            }
        }
        guard !replacements.isEmpty else { return 0 }
        let answers: [UUID: SignatureKey]
        do {
            let locks = Dictionary(uniqueKeysWithValues: replacements.map { ($0.newKey, lock) })
            answers = try await keys.keys(for: locks, asking: circumstances.question(for: [lock]), reason: reason)
        } catch {
            for replacement in replacements { await discard(replacement.newKey, replacement.draft) }
            throw error
        }
        var count = 0
        for replacement in replacements {
            // It can have been removed while the person was asked.
            guard answers[replacement.newKey] == .key(replacement.secret), (try? header(replacement.id).get())?.key == replacement.oldKey,
                  let marker = try? replace(replacement.id, with: replacement.draft, retiring: replacement.oldKey) else {
                await discard(replacement.newKey, replacement.draft)
                continue
            }
            count += 1
            await discard(replacement.oldKey, marker)
        }
        return count
    }

    /// In one step: a crash leaves the old file with its key or the new one with its key, and a note about the other key.
    private func replace(_ id: UUID, with draft: URL, retiring oldKey: UUID) throws -> URL {
        let marker = file(Self.retired + oldKey.uuidString)
        try write(Data(), to: marker)
        guard rename(draft.path, file(id).path) == 0 else {
            try? FileManager.default.removeItem(at: marker)
            throw VaultError.cannotStore(String(cString: strerror(errno)))
        }
        syncFolder()
        return marker
    }

    /// Writes the file under a name that doesn't count yet, and then stores its key. Wherever this stops, that name leads to
    /// the key, so both can be tidied away. An orphaned key alone couldn't be found again.
    private func prepare(_ signature: SavedSignature, _ header: Header) async throws -> (draft: URL, secret: Data) {
        let draft = file(Self.incoming + header.key.uuidString)
        let key = SymmetricKey(size: .bits256)
        do {
            try prepareFolder()
            try write(Self.seal(signature, header, with: key), to: draft)
            let written = SealedFile(header: header, data: try Data(contentsOf: draft))
            guard try Self.unseal(written, id: signature.id, with: key) == signature else { throw InvalidShape() }
        } catch {
            try? FileManager.default.removeItem(at: draft)
            throw VaultError.cannotStore(error.localizedDescription)
        }
        let secret = key.withUnsafeBytes { Data($0) }
        do {
            try await keys.store(secret, for: header.key, lock: header.lock)
        } catch {
            await discard(header.key, draft)
            throw error
        }
        return (draft, secret)
    }

    /// Works for unreadable ones, too. One that is already gone counts as removed.
    func remove(_ id: UUID) async throws {
        guard ids.contains(id) else { return }
        // If the file can't say, it is most likely still the first key.
        let key = (try? header(id).get())?.key ?? id
        let marker = file(Self.removed + key.uuidString)
        do {
            try? FileManager.default.removeItem(at: marker)
            try FileManager.default.moveItem(at: file(id), to: marker)
            syncFolder()
        } catch {
            throw VaultError.cannotRemove(error.localizedDescription)
        }
        await discard(key, marker)
    }

    func removeAll() async throws {
        for id in ids { try await remove(id) }
    }

    /// Finishes what was interrupted. Only touches keys that a file here names: in LiveContainer, another copy of the
    /// app can keep its keys in the same place.
    func removeLeftovers() async {
        for name in names() {
            guard let prefix = [Self.incoming, Self.removed, Self.retired].first(where: name.hasPrefix) else { continue }
            guard let key = UUID(uuidString: String(name.dropFirst(prefix.count))) else {
                try? FileManager.default.removeItem(at: file(name))
                continue
            }
            if !busy.contains(key) { await discard(key, file(name)) }
        }
    }

    /// Removes a key and then the file that names it. If the Keychain refuses, the file stays, emptied, for the next try.
    /// A key that a signature still uses stays, and so does one if a file can't say which key it uses.
    private func discard(_ key: UUID, _ marker: URL) async {
        do {
            var isUsed = false
            for id in ids {
                switch header(id) {
                case .success(let header): isUsed = isUsed || header.key == key
                case .failure(let problem): if problem.reason != .damaged { throw problem }
                }
            }
            if !isUsed { try await keys.remove(key) }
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

    /// Readable without a key, and checked together with the contents.
    private struct Header: Equatable {
        static let length = 22

        let lock: SignatureLock
        let key: UUID

        var bytes: Data { magic + [version, lock.rawValue] + withUnsafeBytes(of: key.uuid) { Data($0) } }

        init(lock: SignatureLock, key: UUID) {
            self.lock = lock
            self.key = key
        }

        init(_ data: Data) throws {
            let bytes = [UInt8](data.prefix(Self.length))
            guard bytes.count > 4, bytes.prefix(4).elementsEqual(magic) else { throw ReadProblem(reason: .damaged) }
            guard bytes[4] <= version else { throw ReadProblem(reason: .tooNew) }
            guard bytes[4] == version, bytes.count == Self.length, let lock = SignatureLock(rawValue: bytes[5]) else {
                throw ReadProblem(reason: .damaged)
            }
            self.lock = lock
            key = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: 6, as: uuid_t.self)) }
        }
    }

    private struct SealedFile {
        let header: Header
        let data: Data
    }

    private nonisolated func header(_ id: UUID) -> Result<Header, ReadProblem> {
        read(id, upTo: Header.length).map(\.header)
    }

    private nonisolated func read(_ id: UUID, upTo length: Int) -> Result<SealedFile, ReadProblem> {
        do {
            let handle = try FileHandle(forReadingFrom: file(id))
            defer { try? handle.close() }
            let data = try handle.read(upToCount: length) ?? Data()
            return .success(SealedFile(header: try Header(data), data: data))
        } catch {
            return .failure(error as? ReadProblem ?? ReadProblem(reason: .unavailable))
        }
    }

    private func readFiles() -> (contents: VaultContents, sealed: [UUID: SealedFile]) {
        var contents = VaultContents(), sealed: [UUID: SealedFile] = [:]
        for id in ids {
            switch read(id, upTo: Self.largestFile + 1) {
            case .success(let file) where file.data.count <= Self.largestFile: sealed[id] = file
            case .success: contents.unreadable.append(UnreadableSignature(id: id, reason: .damaged))
            case .failure(let problem): contents.unreadable.append(UnreadableSignature(id: id, reason: problem.reason))
            }
        }
        return (contents, sealed)
    }

    private static func locks(_ files: [UUID: SealedFile]) -> [UUID: SignatureLock] {
        Dictionary(files.values.map { ($0.header.key, $0.header.lock) }) { first, _ in first }
    }

    private func unseal(_ files: [UUID: SealedFile], _ answers: [UUID: SignatureKey], into contents: inout VaultContents) {
        // Some can have been removed while the person was asked.
        let left = Set(ids)
        for (id, file) in files where left.contains(id) {
            switch answers[file.header.key] {
            case .key(let key):
                if key.count == 32, let signature = try? Self.unseal(file, id: id, with: SymmetricKey(data: key)) {
                    contents.signatures.append(signature)
                    contents.locks[id] = file.header.lock
                } else {
                    contents.unreadable.append(UnreadableSignature(id: id, reason: .damaged))
                }
            case .gone:
                // It can have got another key in the meantime.
                let isSame = (try? header(id).get())?.key == file.header.key
                contents.unreadable.append(UnreadableSignature(id: id, reason: isSame ? .keyGone : .unavailable))
            case .refused, nil: contents.unreadable.append(UnreadableSignature(id: id, reason: .unavailable))
            }
        }
    }

    private func sorted(_ contents: VaultContents) -> VaultContents {
        var contents = contents
        contents.signatures.sort { ($0.date, $0.id.uuidString) < ($1.date, $1.id.uuidString) }
        contents.unreadable.sort { $0.id.uuidString < $1.id.uuidString }
        return contents
    }

    private nonisolated func names() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    private nonisolated func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    private nonisolated func file(_ id: UUID) -> URL { file(id.uuidString + Self.suffix) }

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

    /// Sealed together with the contents, so a file can't pass for another one, or for one with another lock.
    private static func label(_ id: UUID, _ header: Header) -> Data {
        header.bytes + withUnsafeBytes(of: id.uuid) { Data($0) }
    }

    private static func seal(_ signature: SavedSignature, _ header: Header, with key: SymmetricKey) throws -> Data {
        let payload = try JSONEncoder().encode(Payload(kind: signature.kind, date: signature.date, shape: signature.shape))
        guard let sealed = try AES.GCM.seal(payload, using: key, authenticating: label(signature.id, header)).combined else {
            throw InvalidShape()
        }
        return header.bytes + sealed
    }

    private static func unseal(_ file: SealedFile, id: UUID, with key: SymmetricKey) throws -> SavedSignature {
        let box = try AES.GCM.SealedBox(combined: file.data.dropFirst(Header.length))
        let payload = try JSONDecoder().decode(Payload.self, from: AES.GCM.open(box, using: key, authenticating: label(id, file.header)))
        return SavedSignature(id: id, date: payload.date, kind: payload.kind, shape: payload.shape)
    }
}
