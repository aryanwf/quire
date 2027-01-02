import Foundation

/// The way to the saved signatures: who asks, and what an answer means. Everything the screens know about it is here.
enum SavedOpening: Equatable, Sendable {
    case opened(VaultContents)
    /// Nothing can be used now, and nothing is lost. The sentence says why.
    case locked(String)

    static let question = "Use your saved signature?"

    /// Asks the person once at most: the system does, or `confirm` with a question of our own where nothing can be locked. Always
    /// ends, and never throws anything away.
    static func open(_ vault: SignatureVault, reason: String, confirm: (String) async -> Bool) async -> SavedOpening {
        do {
            guard let asked = await vault.question() else { return .opened(VaultContents()) }
            if asked == .confirmation { return result(try await confirmed(vault, VaultContents(), confirm)) }
            let contents = try await vault.readAll(reason: reason)
            return result(try await confirmed(vault, contents, confirm, isNeeded: contents.signatures.isEmpty && contents.waits))
        } catch {
            return .locked(error.localizedDescription)
        }
    }

    /// Without one that the answer could open, there is no question.
    private static func confirmed(
        _ vault: SignatureVault, _ contents: VaultContents, _ confirm: (String) async -> Bool, isNeeded: Bool = true
    ) async throws -> VaultContents {
        guard isNeeded else { return contents }
        if vault.ids.contains(where: { vault.lock(of: $0) == .confirmationOnly }) {
            guard await confirm(question) else { throw SignatureKeysError.cancelled }
        }
        return try await vault.readConfirmed()
    }

    /// One that can't be opened now is worth another try. What is lost for good is shown in the list, where it can be removed.
    private static func result(_ contents: VaultContents) -> SavedOpening {
        if contents.signatures.isEmpty, let waiting = contents.unreadable.first(where: { [.needsPasscode, .unavailable, .needsConfirmation].contains($0.reason) }) {
            return .locked(waiting.reason == .needsConfirmation ? SignatureKeysError.cancelled.localizedDescription : waiting.message)
        }
        return .opened(contents)
    }
}

private extension VaultContents {
    var waits: Bool { unreadable.contains { $0.reason == .needsConfirmation } }
}

/// The offer to give a real lock to signatures that were saved without one, for example because a passcode was set since.
struct LockOffer: Equatable, Sendable {
    let sentence: String
    /// There is still something to lock.
    var canLock = true

    /// nil if there is nothing to lock, or no way to. Asks nothing.
    static func find(in vault: SignatureVault) async -> LockOffer? {
        guard await vault.canRaise() else { return nil }
        let isForAll = vault.ids.allSatisfy { vault.lock(of: $0) == .confirmationOnly }
        return LockOffer(sentence: isForAll ? "These aren't locked yet." : "Some of these aren't locked yet.")
    }

    /// The system asks once. Whatever goes wrong, every signature stays as it was. nil if there is nothing to say any more.
    static func accept(in vault: SignatureVault) async -> LockOffer? {
        do {
            let count = try await vault.raise(reason: "Lock your saved signatures")
            guard await find(in: vault) != nil else { return count > 0 ? LockOffer(sentence: "Locked.", canLock: false) : nil }
            return LockOffer(sentence: count > 0 ? "Some of these couldn't be locked." : "These couldn't be locked. They stay as they were.")
        } catch SignatureKeysError.cancelled {
            return await find(in: vault)
        } catch {
            return LockOffer(sentence: error.localizedDescription)
        }
    }
}
