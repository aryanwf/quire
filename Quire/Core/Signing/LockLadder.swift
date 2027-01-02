import Foundation

/// How a saved signature is protected. Decided when it is saved, and part of its file.
enum SignatureLock: UInt8, CaseIterable, Sendable {
    /// iOS gives out the key only after Face ID, Touch ID or the passcode.
    case faceOrPasscode = 1
    /// The same, without Face ID or Touch ID: the app that runs this one doesn't declare Face ID.
    case passcode = 2
    /// Only a question of our own. Nothing holds back whoever has the unlocked iPhone in hand.
    case confirmationOnly = 3

    /// One sentence for the screen. Promises nothing that isn't true.
    func sentence(inLiveContainer: Bool) -> String {
        switch (self, inLiveContainer) {
        case (.faceOrPasscode, false):
            return "It's stored encrypted on this iPhone and opens only with Face ID, Touch ID or your passcode, so anyone who knows the "
                + "passcode can open it too."
        case (.passcode, false):
            return "It's stored encrypted on this iPhone and opens only with your passcode, so anyone who knows the passcode can open it too."
        case (.confirmationOnly, false):
            return "It stays on this iPhone but isn't locked, so anyone who uses your unlocked iPhone can use it."
        case (.faceOrPasscode, true):
            return "It opens only with Face ID, Touch ID or your passcode, but other apps in LiveContainer can ask for those too, delete it or "
                + "change \(AppInfo.name) itself, so save it only if you trust every app in there."
        case (.passcode, true):
            return "It opens only with your passcode, but other apps in LiveContainer can ask for that too, delete it or change \(AppInfo.name) "
                + "itself, so save it only if you trust every app in there."
        case (.confirmationOnly, true):
            return "It isn't locked, so anyone who uses your unlocked iPhone and every other app in LiveContainer can use, change or delete it."
        }
    }
}

/// How the person is asked before saved signatures are used.
enum SignatureQuestion: CaseIterable, Sendable {
    /// iOS asks for Face ID or Touch ID, and for the passcode if that doesn't work.
    case faceOrPasscode
    /// iOS asks for the passcode and leaves Face ID alone.
    case passcode
    /// The app asks "Use your saved signature?".
    case confirmation
}

/// What the phone and the app that runs this one allow right now.
struct LockCircumstances: Equatable, Sendable {
    enum Declaration: CaseIterable, Sendable {
        case declared, missing, unknown
    }

    enum Biometry: CaseIterable, Sendable {
        case none, touchID, faceID
    }

    enum BiometryState: CaseIterable, Sendable {
        case available, notEnrolled, lockedOut, denied
    }

    enum Keychain: Equatable, Sendable {
        case locks
        /// It keeps keys, but not behind a lock.
        case keepsOnly
        /// The number is the system's own error code.
        case unusable(Int?)
    }

    var faceID = Declaration.declared
    var biometry = Biometry.faceID
    var biometryState = BiometryState.available
    var hasPasscode = true
    var keychain = Keychain.locks

    /// The best that can be had here now.
    var question: SignatureQuestion {
        guard hasPasscode, keychain == .locks else { return .confirmation }
        return canAskForFace ? .faceOrPasscode : .passcode
    }

    /// What a signature saved now gets, or nil if it can't be saved. Too many wrong faces today are no reason to do
    /// without Face ID for ever, so this looks only at what stays.
    var lock: SignatureLock? {
        switch keychain {
        case .unusable: return nil
        case .keepsOnly: return .confirmationOnly
        case .locks:
            guard hasPasscode else { return .confirmationOnly }
            return faceID == .declared ? .faceOrPasscode : .passcode
        }
    }

    /// One question for all of these. `confirmation` if none of them has a lock, or none can be opened now. A Keychain
    /// that can't lock anything new is still asked for what it has locked before.
    func question(for locks: some Sequence<SignatureLock>) -> SignatureQuestion {
        let locks = Set(locks)
        if case .unusable = keychain { return .confirmation }
        guard hasPasscode, locks.contains(where: { $0 != .confirmationOnly }) else { return .confirmation }
        // A face doesn't open what wants the passcode, but the passcode opens both.
        return canAskForFace && !locks.contains(.passcode) ? .faceOrPasscode : .passcode
    }

    /// Asking for Face ID without the declaration can end the app, and whether it is there isn't always known.
    private var canAskForFace: Bool { faceID == .declared && biometry != .none && biometryState == .available }
}

extension LockCircumstances.Declaration {
    /// `infos` are the Info.plists of everything iOS may hold responsible, nil for one that can't be read.
    init(key: String, host: String, guest: String?, infos: [[String: Any]?]) {
        // iOS runs apps only from here. Any other place means that something else is running this app, and that its
        // Info.plist says nothing.
        guard host.contains("/Bundle/Application/"), host != guest, !infos.isEmpty else {
            self = .unknown
            return
        }
        let answers = infos.map { info in info.map { ($0[key] as? String)?.isEmpty == false } }
        if answers.contains(false) {
            self = .missing
        } else {
            self = answers.contains(nil) ? .unknown : .declared
        }
    }
}
