import XCTest
@testable import QuireCore

/// Who is asked before saved signatures are used, and what the answers lead to.
final class SavedOpeningTests: TemporaryFolderTestCase {
    private let keys = OpeningKeys()
    private lazy var vault = SignatureVault(folder: folder.appendingPathComponent("Signatures"), keys: keys)
    private let questions = Questions()

    private func open(answer: Bool = true) async -> SavedOpening {
        let questions = questions
        return await SavedOpening.open(vault, reason: "Use your saved signatures") { question in
            questions.add(question)
            return answer
        }
    }

    @discardableResult
    private func save() async throws -> SavedSignature {
        let shape = try SignatureShape(width: 10, height: 4, steps: [.move(.zero), .line(CGPoint(x: 10, y: 4)), .line(CGPoint(x: 0, y: 4)), .close])
        return try await vault.add(shape, kind: .signature)
    }

    private func signatures(_ result: SavedOpening) -> [SavedSignature]? {
        if case .opened(let contents) = result { return contents.signatures }
        return nil
    }

    private func sentence(_ result: SavedOpening) -> String? {
        if case .locked(let sentence) = result { return sentence }
        return nil
    }

    func testNothingSavedAsksNothing() async {
        let result = await open()
        XCTAssertEqual(result, .opened(VaultContents()))
        XCTAssertEqual(questions.all, [])
        XCTAssertEqual(keys.asked, 0)
    }

    func testTheSystemAsksWhereItCan() async throws {
        let saved = try await save(), result = await open()
        XCTAssertEqual(signatures(result)?.map(\.id), [saved.id])
        XCTAssertEqual(keys.asked, 1)
        XCTAssertEqual(questions.all, [], "no second question")
    }

    func testCancellingLosesNothing() async throws {
        let saved = try await save()
        for error in [SignatureKeysError.cancelled, .notConfirmed] {
            keys.failure = error
            let result = await open()
            XCTAssertEqual(sentence(result), error.localizedDescription)
        }
        keys.failure = nil
        let again = await open()
        XCTAssertEqual(signatures(again)?.map(\.id), [saved.id])
    }

    func testThePlainQuestionIsAskedOnceAndItsAnswerCounts() async throws {
        keys.now = LockCircumstances(keychain: .keepsOnly)
        let saved = try await save(), refused = await open(answer: false)
        XCTAssertNotNil(sentence(refused))
        XCTAssertEqual(questions.all, [SavedOpening.question])
        let accepted = await open()
        XCTAssertEqual(signatures(accepted)?.map(\.id), [saved.id])
        XCTAssertEqual(questions.all.count, 2)
        XCTAssertEqual(keys.asked, 0)
    }

    /// The passcode was turned off. A question would be of no use, because no answer opens anything.
    func testLockedOnesThatCannotBeOpenedNow() async throws {
        let saved = try await save()
        keys.now = LockCircumstances(hasPasscode: false, keychain: .keepsOnly)
        let result = await open()
        XCTAssertEqual(sentence(result), UnreadableSignature(id: saved.id, reason: .needsPasscode).message)
        XCTAssertEqual(questions.all, [])
        keys.now = LockCircumstances()
        let again = await open()
        XCTAssertEqual(signatures(again)?.map(\.id), [saved.id])
    }

    func testOnesWithAndWithoutALock() async throws {
        let locked = try await save()
        keys.now = LockCircumstances(keychain: .keepsOnly)
        let plain = try await save()
        keys.now = LockCircumstances()
        let both = await open()
        XCTAssertEqual(signatures(both).map { Set($0.map(\.id)) }, [locked.id, plain.id])
        XCTAssertEqual(questions.all, [])
        keys.now = LockCircumstances(hasPasscode: false, keychain: .keepsOnly)
        let one = await open()
        XCTAssertEqual(signatures(one)?.map(\.id), [plain.id])
        XCTAssertEqual(questions.all.count, 1)
    }

    func testTheOfferOfARealLock() async throws {
        let none = await LockOffer.find(in: vault)
        XCTAssertNil(none)
        keys.now = LockCircumstances(keychain: .keepsOnly)
        let plain = try await save(), impossible = await LockOffer.find(in: vault)
        XCTAssertNil(impossible, "nothing can be locked yet")

        keys.now = LockCircumstances()
        let offer = await LockOffer.find(in: vault)
        XCTAssertEqual(offer, LockOffer(sentence: "These aren't locked yet."))
        XCTAssertEqual(keys.asked, 0, "the offer itself asks nothing")
        keys.failure = .cancelled
        let cancelled = await LockOffer.accept(in: vault)
        XCTAssertEqual(cancelled, offer)
        keys.failure = .notConfirmed
        let refused = await LockOffer.accept(in: vault)
        XCTAssertEqual(refused, LockOffer(sentence: SignatureKeysError.notConfirmed.localizedDescription))
        XCTAssertEqual(vault.lock(of: plain.id), .confirmationOnly, "as it was")

        keys.failure = nil
        try await save()
        let mixed = await LockOffer.find(in: vault)
        XCTAssertEqual(mixed, LockOffer(sentence: "Some of these aren't locked yet."))
        let done = await LockOffer.accept(in: vault)
        XCTAssertEqual(done, LockOffer(sentence: "Locked.", canLock: false))
        XCTAssertEqual(vault.lock(of: plain.id), .faceOrPasscode)
        let opened = await open()
        XCTAssertEqual(signatures(opened)?.count, 2)
        XCTAssertEqual(questions.all, [])
    }

    /// Shown in the list, where it can be removed.
    func testALostOneIsNoReasonToTryAgain() async throws {
        let saved = try await save()
        keys.clear()
        let result = await open()
        guard case .opened(let contents) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(contents.signatures, [])
        XCTAssertEqual(contents.unreadable, [UnreadableSignature(id: saved.id, reason: .keyGone)])
    }
}

private final class Questions: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    var all: [String] { lock.withLock { texts } }
    func add(_ text: String) { lock.withLock { texts.append(text) } }
}

private final class OpeningKeys: SignatureKeys, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [UUID: Data] = [:]
    private var count = 0
    var now = LockCircumstances()
    var failure: SignatureKeysError?
    /// How often the system asked.
    var asked: Int { lock.withLock { count } }

    func clear() { lock.withLock { items = [:] } }
    func circumstances() async -> LockCircumstances { now }
    func store(_ key: Data, for id: UUID, lock: SignatureLock) async throws { self.lock.withLock { items[id] = key } }

    func keys(for locks: [UUID: SignatureLock], asking question: SignatureQuestion, reason: String) async throws -> [UUID: SignatureKey] {
        let items = lock.withLock { () -> [UUID: Data] in
            if question != .confirmation { count += 1 }
            return self.items
        }
        if question != .confirmation, let failure { throw failure }
        return locks.reduce(into: [:]) { answers, next in
            let isRefused = question == .confirmation && next.value != .confirmationOnly
            answers[next.key] = isRefused ? .refused : items[next.key].map(SignatureKey.key) ?? .gone
        }
    }

    func remove(_ id: UUID) async throws { lock.withLock { items[id] = nil } }
}
