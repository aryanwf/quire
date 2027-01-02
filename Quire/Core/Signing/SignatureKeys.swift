import Foundation

/// Why the keys can't be used now. Never says anything about a signature or its key, and never means that one is lost.
enum SignatureKeysError: Error, Equatable, LocalizedError {
    /// By the person, or because the app was left or nothing answered. The next try asks again.
    case cancelled
    case notConfirmed
    case noPasscode
    /// The number is the system's own error code.
    case refused(Int?)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "Nothing was opened. Your signatures are still there."
        case .notConfirmed: return "Your iPhone couldn't confirm that it's you, so your signatures stay locked."
        case .noPasscode: return "Set a passcode on this iPhone again to open your locked signatures."
        case .refused(let code):
            return "The iPhone's Keychain didn't work, so this can't be done right now." + (code.map { " (\($0))" } ?? "")
        }
    }
}

enum SignatureKey: Equatable, Sendable {
    case key(Data)
    /// The Keychain says that it doesn't have it.
    case gone
    /// It couldn't be read now, for whatever reason.
    case refused
}

/// Keeps the key of every saved signature. Everything here ends after a while, whatever the system does.
protocol SignatureKeys: Sendable {
    /// Asks the person nothing.
    func circumstances() async -> LockCircumstances
    /// Asks the person nothing. Throws if the key can't be kept in just this way.
    func store(_ key: Data, for id: UUID, lock: SignatureLock) async throws
    /// Answers for every id. Unless the question is `confirmation`, the system asks the person, once for all of them,
    /// and not at all if no key with a lock is left. With `confirmation`, those with a lock are refused.
    func keys(for locks: [UUID: SignatureLock], asking question: SignatureQuestion, reason: String) async throws -> [UUID: SignatureKey]
    /// Asks the person nothing. A key that is already gone counts as removed.
    func remove(_ id: UUID) async throws
}
