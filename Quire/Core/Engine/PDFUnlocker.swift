import CQuireCore
import Foundation

/// How a file is protected. Read without a password.
struct PDFProtection: Equatable, Sendable {
    enum State: Sendable {
        case none
        /// Needs a password to open.
        case password
        /// Opens freely, but only the owner password lifts its restrictions.
        case restricted
        /// Certificates, rights management or an unknown scheme.
        case unsupported
        case damaged
    }

    struct Restrictions: OptionSet, Sendable {
        let rawValue: UInt32

        static let printing = Restrictions(rawValue: 1 << 0)
        static let printingWell = Restrictions(rawValue: 1 << 1)
        static let changes = Restrictions(rawValue: 1 << 2)
        static let copying = Restrictions(rawValue: 1 << 3)
        static let comments = Restrictions(rawValue: 1 << 4)
        static let forms = Restrictions(rawValue: 1 << 5)
        static let pageChanges = Restrictions(rawValue: 1 << 6)
    }

    let state: State
    let restrictions: Restrictions
    /// Restricted, but without an owner password: an empty one unlocks it.
    let isOwnerPasswordEmpty: Bool
    let attachmentsOnly: Bool
    /// The file is readable only after rebuilding its index. Parts may be missing.
    let neededRepair: Bool
    /// nil until the file is unlocked, if it can't be known before.
    let isSigned: Bool?
    let pageCount: Int?
    /// One plain sentence.
    let message: String
}

struct UnlockReceipt: Equatable, Sendable {
    struct Warnings: OptionSet, Sendable {
        let rawValue: UInt32

        /// The copy's digital signatures are no longer valid.
        static let signed = Warnings(rawValue: 1 << 0)
        /// The original is damaged or needed repair. The copy may have the same faults.
        static let damaged = Warnings(rawValue: 1 << 1)
        /// Parts such as attached files could be read by only one reader.
        static let attachments = Warnings(rawValue: 1 << 2)
    }

    let pagesChecked: Int
    let warnings: Warnings
    let message: String
}

enum UnlockError: Error, Equatable, LocalizedError {
    /// Ask again. Nothing was written.
    case wrongPassword(String)
    /// The password opens the file, but lifting its restrictions takes the owner password.
    case needsOwnerPassword(String)
    case notEncrypted(String)
    case unsupported(String)
    case damaged(String)
    case diskFull(String)
    /// The copy differed from the original, so it was dropped.
    case failedCheck(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .wrongPassword(let message), .needsOwnerPassword(let message), .notEncrypted(let message), .unsupported(let message),
             .damaged(let message), .diskFull(let message), .failedCheck(let message), .failed(let message): return message
        }
    }
}

/// A password in memory that can be overwritten. The text field's own `String` can't be, so let go of it as soon
/// as this exists.
final class PasswordBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let bytes: UnsafeMutableBufferPointer<UInt8>
    private var length: Int

    init(_ password: String) {
        var password = password
        (bytes, length) = password.withUTF8 { text in
            let copy = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(text.count, 1))
            copy.initialize(repeating: 0)
            _ = copy.update(fromContentsOf: text)
            return (copy, text.count)
        }
    }

    deinit {
        wipe()
        bytes.deallocate()
    }

    func wipe() {
        lock.withLock {
            // `memset_s` isn't everywhere, and a plain loop before freeing memory may be optimised away.
            for index in bytes.indices { withUnsafeMutablePointer(to: &bytes[index], Self.clear) }
            length = 0
        }
    }

    var isWiped: Bool { lock.withLock { length == 0 && bytes.allSatisfy { $0 == 0 } } }

    func withBytes<R>(_ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
        try lock.withLock { try body(UnsafeBufferPointer(rebasing: UnsafeBufferPointer(bytes)[..<length])) }
    }

    @inline(never)
    private static func clear(_ byte: UnsafeMutablePointer<UInt8>) { byte.pointee = 0 }
}

/// Makes a copy that opens without a password. It takes the right password; nothing is guessed or worked around.
enum PDFUnlocker {
    static func protection(of url: URL) async throws -> PDFProtection {
        try await onOwnThread { _ in
            var protection = qc_protection()
            let status = url.withUnsafeFileSystemRepresentation { path in
                path.map { qc_protection_read($0, &protection) } ?? QC_ERR_FILE
            }
            guard status == QC_OK else { throw DocumentError.unreadable(String(engine: qc_status_text(status))) }
            return PDFProtection(protection)
        }
    }

    /// Writes an unlocked copy to `output`, which must not exist yet. The original is only read. The password is
    /// wiped when this returns or throws, so a second try needs a new one.
    ///
    /// Throws `UnlockError`, or `CancellationError`. In both cases no copy is left behind.
    static func unlock(
        _ url: URL, to output: URL, password: PasswordBuffer, progress: @escaping @Sendable (_ pagesDone: Int, _ pageCount: Int) -> Void = { _, _ in }
    ) async throws -> UnlockReceipt {
        defer { password.wipe() }
        return try await onOwnThread { flag in
            let watcher = Watcher(flag: flag, progress: progress)
            var result = qc_unlock_result()
            let status = password.withBytes { bytes in
                url.withUnsafeFileSystemRepresentation { path in
                    output.withUnsafeFileSystemRepresentation { outputPath in
                        withExtendedLifetime(watcher) {
                            qc_unlock_file(path, outputPath, bytes.baseAddress, bytes.count, { context, done, count in
                                guard let context else { return 0 }
                                let watcher = Unmanaged<Watcher>.fromOpaque(context).takeUnretainedValue()
                                if watcher.flag.isCancelled { return 1 }
                                watcher.progress(Int(done), Int(count))
                                return 0
                            }, Unmanaged.passUnretained(watcher).toOpaque(), &result)
                        }
                    }
                }
            }
            let message = String(fixed: result.message)
            switch status {
            case QC_UNLOCK_OK:
                return UnlockReceipt(pagesChecked: Int(result.pages_checked), warnings: .init(rawValue: result.warnings), message: message)
            case QC_UNLOCK_CANCELLED: throw CancellationError()
            case QC_UNLOCK_WRONG_PASSWORD: throw UnlockError.wrongPassword(message)
            case QC_UNLOCK_NEEDS_OWNER: throw UnlockError.needsOwnerPassword(message)
            case QC_UNLOCK_NOT_ENCRYPTED: throw UnlockError.notEncrypted(message)
            case QC_UNLOCK_UNSUPPORTED: throw UnlockError.unsupported(message)
            case QC_UNLOCK_DAMAGED: throw UnlockError.damaged(message)
            case QC_UNLOCK_DISK_FULL: throw UnlockError.diskFull(message)
            case QC_UNLOCK_CHECK_FAILED: throw UnlockError.failedCheck(message)
            default: throw UnlockError.failed(message.isEmpty ? "The copy couldn't be made." : message)
            }
        }
    }

    /// If the app is closed while a copy or a document is being written, a hidden file with its content stays behind.
    /// Call this at launch for every folder that is written to. Files from after `launch` are left alone.
    static func removeLeftovers(in folder: URL, from launch: Date) {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])
        while let file = files?.nextObject() as? URL {
            guard file.lastPathComponent.range(of: "^\\.quire-(unlock-[0-9a-f]{16}|save-[A-Za-z0-9]{6}|edit-[0-9A-F-]{36})$", options: .regularExpression) != nil,
                  let changed = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  changed < launch else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private final class Watcher {
        let flag: CancelFlag
        let progress: @Sendable (Int, Int) -> Void

        init(flag: CancelFlag, progress: @escaping @Sendable (Int, Int) -> Void) {
            self.flag = flag
            self.progress = progress
        }
    }

    /// Unlocking takes long and gives way after every page, so it has a thread of its own and drawing goes on.
    private static func onOwnThread<T: Sendable>(_ work: @escaping @Sendable (CancelFlag) throws -> T) async throws -> T {
        let flag = CancelFlag()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                Thread.startEngineThread(named: "unlock") { continuation.resume(with: Result { try work(flag) }) }
            }
        } onCancel: {
            flag.cancel()
        }
    }
}

private extension PDFProtection {
    init(_ protection: qc_protection) {
        switch protection.state {
        case QC_PROTECTION_NONE: state = .none
        case QC_PROTECTION_PASSWORD: state = .password
        case QC_PROTECTION_RESTRICTED: state = .restricted
        case QC_PROTECTION_DAMAGED: state = .damaged
        default: state = .unsupported
        }
        restrictions = Restrictions(rawValue: protection.forbids)
        isOwnerPasswordEmpty = protection.owner_password_empty != 0
        attachmentsOnly = protection.attachments_only != 0
        neededRepair = protection.needed_repair != 0
        isSigned = protection.is_signed < 0 ? nil : protection.is_signed != 0
        pageCount = protection.page_count < 0 ? nil : Int(protection.page_count)
        message = String(fixed: protection.message)
    }
}

private extension String {
    /// A C array of characters, which Swift sees as a tuple.
    init<Characters>(fixed characters: Characters) {
        self = withUnsafeBytes(of: characters) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
