import Foundation
import LocalAuthentication
import Security
import UIKit

/// The keys as Keychain items that never leave this iPhone. Those with a lock are handed out by iOS itself, and only after
/// Face ID, Touch ID or the passcode.
///
/// They aren't tied to the passcode being set (`WhenPasscodeSet`), because iOS deletes such items when it is turned off.
/// Without a passcode nothing here may look for one with a lock: iOS removes items it believes it can't ever decrypt.
struct KeychainSignatureKeys: SignatureKeys {
    private static let service = "\(UpdateConfig.bundleID).signatures"
    /// The Keychain's calls block, and one that never returns must not hold up the next.
    private static let queue = DispatchQueue(label: "signature-keys", qos: .userInitiated, attributes: .concurrent)
    private static let longestCall = 15.0
    /// Typing a long passcode takes a while, and so does a second try.
    private static let longestQuestion = 120.0

    func circumstances() async -> LockCircumstances {
        let faceID = HostPermissions.faceID
        let unusable = LockCircumstances(faceID: faceID, keychain: .unusable(nil))
        return (try? await Self.run(atMost: Self.longestCall) { Self.look(faceID) }) ?? unusable
    }

    func store(_ key: Data, for id: UUID, lock: SignatureLock) async throws {
        // The first item with a Face ID lock can bring up iOS's question whether the app may use Face ID.
        try await Self.run(atMost: lock == .faceOrPasscode ? Self.longestQuestion : Self.longestCall) {
            let status = Self.add(key, Self.query(id), Self.protection(lock))
            guard status == errSecSuccess else { throw SignatureKeysError.refused(Int(status)) }
            // A lock has to be real: without the person, the key must not come out. Without a lock, it has to.
            let silent = Self.readSilently(Self.query(id))
            guard lock == .confirmationOnly ? silent.key == key : silent.status != errSecSuccess else {
                SecItemDelete(Self.query(id) as CFDictionary)
                throw SignatureKeysError.refused(nil)
            }
        } ifTooLate: {
            SecItemDelete(Self.query(id) as CFDictionary)
        }
    }

    func keys(for locks: [UUID: SignatureLock], asking question: SignatureQuestion, reason: String) async throws -> [UUID: SignatureKey] {
        let mayAskForFace = HostPermissions.faceID == .declared
        let locked = locks.filter { $0.value != .confirmationOnly }
        let open = locks.filter { $0.value == .confirmationOnly }.map(\.key)
        var answers = try await Self.run(atMost: Self.longestCall) {
            var answers: [UUID: SignatureKey] = [:]
            for id in open { answers[id] = Self.readSilently(Self.query(id)).answer }
            for (id, lock) in locked {
                // Without the declaration, even looking for an item with a Face ID lock could end the app.
                let isGone = question != .confirmation && (mayAskForFace || lock == .passcode) && Self.isGone(id)
                answers[id] = isGone ? .gone : .refused
            }
            return answers
        }
        let left = locked.filter { answers[$0.key] == .refused }
        guard question != .confirmation, !left.isEmpty else { return answers }
        let found = try await Self.ask(question, for: left, mayAskForFace: mayAskForFace, reason: reason)
        answers.merge(found) { $1 }
        return answers
    }

    func remove(_ id: UUID) async throws {
        try await Self.run(atMost: Self.longestCall) {
            let status = SecItemDelete(Self.query(id) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw SignatureKeysError.refused(Int(status)) }
        }
    }

    // MARK: Asking

    /// One answer for the question and everything read after it. It also ends when the app is left, because the system
    /// doesn't always reply then.
    private static func ask(
        _ question: SignatureQuestion, for locks: [UUID: SignatureLock], mayAskForFace: Bool, reason: String
    ) async throws -> [UUID: SignatureKey] {
        // Passcode alone if that is the question, so that Face ID isn't touched at all.
        let access = try accessControl(question == .faceOrPasscode ? .userPresence : .devicePasscode)
        // An empty reason would end the app.
        let reason = reason.isEmpty ? "Open your saved signatures" : reason
        // Good for every item until it is invalidated, which also ends whatever still waits for it.
        nonisolated(unsafe) let context = LAContext()
        nonisolated(unsafe) var observers: [NSObjectProtocol] = []
        defer {
            context.invalidate()
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
        }
        return try await SingleAnswer.wait(atMost: longestQuestion, otherwise: SignatureKeysError.cancelled) { answer in
            // Not `willResignActive`: the question itself makes the app inactive.
            for name in [
                UIApplication.didEnterBackgroundNotification, UIApplication.protectedDataWillBecomeUnavailableNotification,
                .NSExtensionHostDidEnterBackground
            ] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                    answer.finish(.failure(SignatureKeysError.cancelled))
                })
            }
            context.evaluateAccessControl(access, operation: .useItem, localizedReason: reason) { isConfirmed, error in
                guard isConfirmed else {
                    answer.finish(.failure(error.map(problem) ?? SignatureKeysError.notConfirmed))
                    return
                }
                queue.async { answer.finish(Result { try read(locks, with: context, mayAskForFace: mayAskForFace) }) }
            }
        }
    }

    private static func read(
        _ locks: [UUID: SignatureLock], with context: LAContext, mayAskForFace: Bool
    ) throws -> [UUID: SignatureKey] {
        var answers: [UUID: SignatureKey] = [:]
        for (id, lock) in locks {
            var item = query(id)
            item[kSecUseAuthenticationContext as String] = context
            let isSilent = lock == .faceOrPasscode && !mayAskForFace
            let result = isSilent ? readSilently(item) : readData(item)
            if result.status == errSecUserCanceled { throw SignatureKeysError.cancelled }
            // Skipped items look as if they didn't exist.
            answers[id] = isSilent && result.status != errSecSuccess ? .refused : result.answer
        }
        return answers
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

    // MARK: Looking around

    private static func look(_ faceID: LockCircumstances.Declaration) -> LockCircumstances {
        var found = LockCircumstances(faceID: faceID, biometry: .none, biometryState: .available, hasPasscode: true, keychain: .keepsOnly)
        let plain = probe(protection(.confirmationOnly))
        guard plain.status == errSecSuccess, plain.comesOut else {
            found.keychain = .unusable(plain.status == errSecSuccess ? nil : Int(plain.status))
            return found
        }
        if faceID == .declared {
            let context = LAContext()
            var error: NSError?
            let isAvailable = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
            switch context.biometryType {
            case .none: found.biometry = .none
            case .touchID: found.biometry = .touchID
            default: found.biometry = .faceID
            }
            if !isAvailable {
                switch (error as? LAError)?.code {
                case .biometryNotEnrolled: found.biometryState = .notEnrolled
                case .biometryLockout: found.biometryState = .lockedOut
                default: found.biometryState = .denied
                }
            }
            error = nil
            let canAsk = LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
            found.hasPasscode = canAsk || (error as? LAError)?.code != .passcodeNotSet
        } else {
            // Without the declaration, even `canEvaluatePolicy` has ended apps. iOS keeps such an item only if there is a
            // passcode, so the Keychain can tell as well.
            found.hasPasscode = probe([kSecAttrAccessible as String: kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly]).status == errSecSuccess
        }
        if found.hasPasscode {
            // The passcode's lock stands for both: trying the other one could bring up a question.
            let locked = probe(protection(.passcode))
            if locked.status == errSecSuccess, !locked.comesOut { found.keychain = .locks }
        }
        return found
    }

    /// Stores something worthless and removes it again.
    private static func probe(_ protection: [String: Any]?) -> (status: OSStatus, comesOut: Bool) {
        var item = query(UUID())
        item[kSecAttrService as String] = service + ".probe"
        let secret = Data("probe".utf8)
        let status = add(secret, item, protection)
        guard status == errSecSuccess else { return (status, false) }
        defer { SecItemDelete(item as CFDictionary) }
        return (status, readSilently(item).key == secret)
    }

    // MARK: Items

    private struct Reading {
        let status: OSStatus
        let key: Data?

        var answer: SignatureKey {
            if let key { return .key(key) }
            return status == errSecItemNotFound ? .gone : .refused
        }
    }

    private static func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString
        ]
    }

    /// nil if iOS can't make such a lock.
    private static func protection(_ lock: SignatureLock) -> [String: Any]? {
        switch lock {
        case .confirmationOnly: return [kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        case .faceOrPasscode: return (try? accessControl(.userPresence)).map { [kSecAttrAccessControl as String: $0] }
        case .passcode: return (try? accessControl(.devicePasscode)).map { [kSecAttrAccessControl as String: $0] }
        }
    }

    private static func accessControl(_ flags: SecAccessControlCreateFlags) throws -> SecAccessControl {
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, nil) else {
            throw SignatureKeysError.refused(nil)
        }
        return access
    }

    private static func add(_ key: Data, _ item: [String: Any], _ protection: [String: Any]?) -> OSStatus {
        guard let protection else { return errSecParam }
        var item = item.merging(protection) { $1 }
        item[kSecValueData as String] = key
        return SecItemAdd(item as CFDictionary, nil)
    }

    private static func readData(_ item: [String: Any]) -> Reading {
        var item = item
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        return Reading(status: status, key: status == errSecSuccess ? result as? Data : nil)
    }

    /// The Keychain itself leaves out what would need a question, so Face ID isn't even considered.
    private static func readSilently(_ item: [String: Any]) -> Reading {
        var item = item
        item[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUISkip
        return readData(item)
    }

    /// Any answer but "not found" means that the item is there. Looking for one can ask for Face ID, unless forbidden.
    private static func isGone(_ id: UUID) -> Bool {
        let silent = LAContext()
        silent.interactionNotAllowed = true
        var item = query(id)
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        item[kSecUseAuthenticationContext as String] = silent
        var result: CFTypeRef?
        return SecItemCopyMatching(item as CFDictionary, &result) == errSecItemNotFound
    }

    /// Off the main thread. If it takes too long, `ifTooLate` cleans up once it is done after all.
    private static func run<T: Sendable>(
        atMost seconds: Double, _ work: @escaping @Sendable () throws -> T, ifTooLate: @escaping @Sendable () -> Void = {}
    ) async throws -> T {
        try await SingleAnswer.wait(atMost: seconds, otherwise: SignatureKeysError.refused(nil)) { answer in
            queue.async {
                if !answer.finish(Result { try work() }) { ifTooLate() }
            }
        }
    }
}
