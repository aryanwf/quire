import Foundation

/// The saved signatures, as the screens see them. Nothing else in the app talks to the vault.
@MainActor
final class SavedSignatures {
    /// For the switch on the pad: whether a signature can be kept here, and what protects it then, or why not.
    struct Keeping: Equatable {
        let isPossible: Bool
        let sentence: String
    }

    static let shared = SavedSignatures()

    private let vault: SignatureVault

    private init() {
        #if targetEnvironment(simulator)
        vault = SignatureVault(keys: SimulatorSignatureKeys.chosen ?? KeychainSignatureKeys())
        #else
        vault = SignatureVault(keys: KeychainSignatureKeys())
        #endif
    }

    var count: Int { vault.count }

    /// Asks nothing.
    func keeping() async -> Keeping {
        guard let lock = await vault.lockForSaving() else {
            let problem = await vault.savingProblem() ?? .refused(nil)
            return Keeping(isPossible: false, sentence: problem.localizedDescription)
        }
        return Keeping(isPossible: true, sentence: lock.sentence(inLiveContainer: HostPermissions.isInsideAnotherApp))
    }

    func keep(_ shape: SignatureShape, kind: SavedSignature.Kind) async throws -> UUID { try await vault.add(shape, kind: kind).id }

    func open(confirm: @escaping @MainActor (String) async -> Bool) async -> SavedOpening {
        await SavedOpening.open(vault, reason: "Use your saved signatures") { await confirm($0) }
    }

    func lockOffer() async -> LockOffer? { await LockOffer.find(in: vault) }
    func lockAll() async -> LockOffer? { await LockOffer.accept(in: vault) }

    func remove(_ id: UUID) async throws { try await vault.remove(id) }
    func removeAll() async throws { try await vault.removeAll() }
}

#if targetEnvironment(simulator)
/// Stands in for the Keychain and Face ID in touch tests and screenshots: `-signature-keys open` answers every question with
/// yes, `cancel` with no, `unsure` doesn't recognise anyone, `ask` can't lock anything, `passcode` has locked ones but no passcode any more, and `broken` can't
/// keep anything. The keys lie open in the settings, which is fine for made-up signatures only.
struct SimulatorSignatureKeys: SignatureKeys {
    private enum Way: String { case open, cancel, unsure, ask, passcode, broken }

    private let way: Way
    private static let store = "simulator.signature-keys"

    static var chosen: SimulatorSignatureKeys? {
        UserDefaults.standard.string(forKey: "signature-keys").flatMap(Way.init(rawValue:)).map { SimulatorSignatureKeys(way: $0) }
    }

    func circumstances() async -> LockCircumstances {
        switch way {
        case .open, .cancel, .unsure: return LockCircumstances()
        case .ask: return LockCircumstances(keychain: .keepsOnly)
        case .passcode: return LockCircumstances(hasPasscode: false, keychain: .keepsOnly)
        case .broken: return LockCircumstances(keychain: .unusable(-34018))
        }
    }

    func store(_ key: Data, for id: UUID, lock: SignatureLock) async throws { change { $0[id.uuidString] = key } }

    func keys(for locks: [UUID: SignatureLock], asking question: SignatureQuestion, reason: String) async throws -> [UUID: SignatureKey] {
        if way == .cancel, question != .confirmation { throw SignatureKeysError.cancelled }
        if way == .unsure, question != .confirmation { throw SignatureKeysError.notConfirmed }
        let keys = all
        return locks.reduce(into: [:]) { answers, next in
            let isRefused = question == .confirmation && next.value != .confirmationOnly
            answers[next.key] = isRefused ? .refused : keys[next.key.uuidString].map(SignatureKey.key) ?? .gone
        }
    }

    func remove(_ id: UUID) async throws { change { $0[id.uuidString] = nil } }

    private var all: [String: Data] { UserDefaults.standard.dictionary(forKey: Self.store) as? [String: Data] ?? [:] }
    private func change(_ work: (inout [String: Data]) -> Void) {
        var keys = all
        work(&keys)
        UserDefaults.standard.set(keys, forKey: Self.store)
    }
}
#endif
