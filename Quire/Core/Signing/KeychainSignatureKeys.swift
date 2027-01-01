import Foundation
import LocalAuthentication
import Security

/// The keys as Keychain items that iOS itself hands out only after Face ID, Touch ID or the passcode. They never leave
/// this iPhone, and iOS deletes them when the passcode is turned off.
struct KeychainSignatureKeys: SignatureKeys {
    private static let service = "\(UpdateConfig.bundleID).signatures"
    /// The Keychain's calls block, some of them until the person has answered.
    private static let queue = DispatchQueue(label: "signature-keys", qos: .userInitiated)

    func problem() async -> SignatureKeysError? {
        guard HostPermissions.canAskForFaceID else { return .notPossibleHere }
        return try? await Self.run { Self.passcodeProblem() }
    }

    func store(_ key: Data, for id: UUID) async throws {
        try await Self.run {
            var item = Self.query(id)
            item[kSecAttrAccessControl as String] = try Self.accessControl()
            item[kSecValueData as String] = key
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else { throw Self.passcodeProblem() ?? SignatureKeysError.refused(Int(status)) }
            #if !targetEnvironment(simulator)
            // The lock has to be real: without the person, the key must not come out.
            var locked = Self.query(id)
            locked[kSecReturnData as String] = true
            if Self.statusWithoutAsking(locked) == errSecSuccess {
                SecItemDelete(Self.query(id) as CFDictionary)
                throw SignatureKeysError.refused(nil)
            }
            #endif
        }
    }

    func keys(for ids: [UUID], reason: String) async throws -> [UUID: SignatureKey] {
        guard HostPermissions.canAskForFaceID else { throw SignatureKeysError.notPossibleHere }
        var answers = Dictionary(ids.map { ($0, SignatureKey.gone) }, uniquingKeysWith: { first, _ in first })
        let left = try await Self.run { ids.filter { Self.statusWithoutAsking(Self.query($0)) != errSecItemNotFound } }
        guard !left.isEmpty else { return answers }

        // Asked once, and good for every item until it is invalidated.
        nonisolated(unsafe) let context = LAContext()
        defer { context.invalidate() }
        let access = try Self.accessControl()
        do {
            // An empty reason would end the app.
            let reason = reason.isEmpty ? "Open your saved signatures" : reason
            guard try await context.evaluateAccessControl(access, operation: .useItem, localizedReason: reason) else {
                throw SignatureKeysError.notConfirmed
            }
        } catch let error as SignatureKeysError {
            throw error
        } catch {
            throw Self.problem(from: error)
        }
        let found = try await Self.run { try left.map { ($0, try Self.read($0, with: context)) } }
        for (id, answer) in found { answers[id] = answer }
        return answers
    }

    func remove(_ id: UUID) async throws {
        try await Self.run {
            let status = SecItemDelete(Self.query(id) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw SignatureKeysError.refused(Int(status)) }
        }
    }

    private static func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString
        ]
    }

    private static func accessControl() throws -> SecAccessControl {
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, nil) else {
            throw SignatureKeysError.refused(nil)
        }
        return access
    }

    private static func read(_ id: UUID, with context: LAContext) throws -> SignatureKey {
        var item = query(id)
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        item[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        switch SecItemCopyMatching(item as CFDictionary, &result) {
        case errSecSuccess: return (result as? Data).map(SignatureKey.key) ?? .refused
        case errSecItemNotFound: return .gone
        case errSecUserCanceled: throw SignatureKeysError.cancelled
        default: return .refused
        }
    }

    /// Any answer but "not found" means that the item is there. Looking for one can ask for Face ID, unless forbidden.
    private static func statusWithoutAsking(_ query: [String: Any]) -> OSStatus {
        let silent = LAContext()
        silent.interactionNotAllowed = true
        var query = query
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext as String] = silent
        var result: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &result)
    }

    private static func passcodeProblem() -> SignatureKeysError? {
        var error: NSError?
        if LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) { return nil }
        return error.map(problem) ?? .refused(nil)
    }

    private static func problem(from error: Error) -> SignatureKeysError {
        guard let known = error as? LAError else { return .refused((error as NSError).code) }
        switch known.code {
        case .userCancel, .appCancel, .systemCancel: return .cancelled
        case .passcodeNotSet: return .noPasscode
        case .authenticationFailed, .biometryLockout, .userFallback: return .notConfirmed
        default: return .refused(known.code.rawValue)
        }
    }

    private static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }
}
