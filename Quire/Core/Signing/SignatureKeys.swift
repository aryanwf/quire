import Foundation

/// Why the keys can't be used. Never says anything about a signature or its key.
enum SignatureKeysError: Error, Equatable, LocalizedError {
    case cancelled
    case notConfirmed
    /// Nothing can be locked on a phone without a passcode, so saving isn't offered.
    case noPasscode
    /// The app that runs this one doesn't declare Face ID, and iOS can end an app that asks for it anyway.
    case notPossibleHere
    /// The number is the system's own error code.
    case refused(Int?)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "Your signatures stay locked."
        case .notConfirmed: return "Your iPhone couldn't confirm that it's you, so your signatures stay locked."
        case .noPasscode: return "Signatures can only be saved on an iPhone with a passcode. Set one in Settings first."
        case .notPossibleHere: return "Signatures can't be locked with Face ID here, so they can't be saved."
        case .refused(let code):
            return "The iPhone's Keychain didn't work, so this can't be done right now." + (code.map { " (\($0))" } ?? "")
        }
    }
}

enum SignatureKey: Equatable, Sendable {
    case key(Data)
    /// The Keychain no longer has it.
    case gone
    /// It is there, but this one couldn't be read.
    case refused
}

/// Keeps the key of every saved signature, each behind a lock that only the owner of the phone opens.
protocol SignatureKeys: Sendable {
    /// Why nothing can be saved here, or nil if it can. Asks the person nothing.
    func problem() async -> SignatureKeysError?
    /// Asks the person nothing.
    func store(_ key: Data, for id: UUID) async throws
    /// Asks the person once for all of them, and not at all if none is left. Answers for every id.
    func keys(for ids: [UUID], reason: String) async throws -> [UUID: SignatureKey]
    /// Asks the person nothing. A key that is already gone counts as removed.
    func remove(_ id: UUID) async throws
}
