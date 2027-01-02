import Foundation
import XCTest
@testable import QuireCore

final class LockLadderTests: XCTestCase {
    private typealias Circumstances = LockCircumstances

    private static let everything: [LockCircumstances] = {
        var all: [LockCircumstances] = []
        for faceID in Circumstances.Declaration.allCases {
            for biometry in Circumstances.Biometry.allCases {
                for state in Circumstances.BiometryState.allCases {
                    for hasPasscode in [true, false] {
                        for keychain in [Circumstances.Keychain.locks, .keepsOnly, .unusable(-1)] {
                            all.append(Circumstances(
                                faceID: faceID, biometry: biometry, biometryState: state, hasPasscode: hasPasscode, keychain: keychain
                            ))
                        }
                    }
                }
            }
        }
        return all
    }()

    func testEveryCombination() {
        XCTAssertEqual(Self.everything.count, 3 * 3 * 4 * 2 * 3)
        var questions: [SignatureQuestion: Int] = [:], locks: [SignatureLock?: Int] = [:]
        for now in Self.everything {
            questions[now.question, default: 0] += 1
            locks[now.lock, default: 0] += 1
            // Face ID is never touched unless everything allows it.
            if now.faceID != .declared || now.biometry == .none || now.biometryState != .available {
                XCTAssertNotEqual(now.question, .faceOrPasscode, "\(now)")
            }
            if now.faceID != .declared { XCTAssertNotEqual(now.lock, .faceOrPasscode, "\(now)") }
            // No lock is promised that the phone can't keep, and none is left out that it can.
            XCTAssertEqual(now.lock == nil, now.keychain == .unusable(-1), "\(now)")
            XCTAssertEqual(now.question != .confirmation, now.hasPasscode && now.keychain == .locks, "\(now)")
            XCTAssertEqual(now.lock == .faceOrPasscode || now.lock == .passcode, now.question != .confirmation, "\(now)")
        }
        // One lucky set of answers for each biometry, and the rest of those with a passcode and a Keychain that locks.
        XCTAssertEqual(questions, [.faceOrPasscode: 2, .passcode: 34, .confirmation: 180])
        XCTAssertEqual(locks, [.faceOrPasscode: 12, .passcode: 24, .confirmationOnly: 108, nil: 72])
    }

    func testTheStepsByName() {
        let best = Circumstances()
        func question(_ change: (inout LockCircumstances) -> Void) -> SignatureQuestion {
            var now = best
            change(&now)
            return now.question
        }
        XCTAssertEqual(best.question, .faceOrPasscode)
        XCTAssertEqual(question { $0.biometry = .touchID }, .faceOrPasscode)
        XCTAssertEqual(question { $0.faceID = .missing }, .passcode)
        XCTAssertEqual(question { $0.faceID = .unknown }, .passcode)
        for state in [Circumstances.BiometryState.denied, .lockedOut, .notEnrolled] {
            XCTAssertEqual(question { $0.biometryState = state }, .passcode)
        }
        XCTAssertEqual(question { $0.biometry = .none }, .passcode)
        XCTAssertEqual(question { $0.hasPasscode = false }, .confirmation)
        XCTAssertEqual(question { $0.keychain = .keepsOnly }, .confirmation)
    }

    func testOneQuestionForSavedOnes() {
        let none: [SignatureLock] = []
        for now in Self.everything {
            let hasKeys = now.keychain != .unusable(-1)
            XCTAssertEqual(now.question(for: none), .confirmation)
            XCTAssertEqual(now.question(for: [.confirmationOnly]), .confirmation)
            // Never anything but a real question for one with a lock, even where nothing new can be locked.
            for locks in [[SignatureLock.passcode], [.passcode, .faceOrPasscode], [.confirmationOnly, .passcode]] {
                XCTAssertEqual(now.question(for: locks), now.hasPasscode && hasKeys ? .passcode : .confirmation, "\(now)")
            }
            let face = now.question(for: [.faceOrPasscode, .confirmationOnly])
            XCTAssertEqual(face == .confirmation, !(now.hasPasscode && hasKeys), "\(now)")
            if now.question != .confirmation { XCTAssertEqual(face, now.question, "\(now)") }
        }
    }

    func testSentencesPromiseNoLockWhereThereIsNone() {
        var all: Set<String> = []
        for inside in [true, false] {
            for lock in SignatureLock.allCases {
                let sentence = lock.sentence(inLiveContainer: inside)
                all.insert(sentence)
                XCTAssertEqual(sentence.contains("opens only with"), lock != .confirmationOnly)
                XCTAssertEqual(sentence.contains("isn't locked"), lock == .confirmationOnly)
                XCTAssertEqual(sentence.contains("Face ID"), lock == .faceOrPasscode)
                XCTAssertEqual(sentence.contains("other app"), inside)
                XCTAssertEqual(sentence.filter { $0 == "." }.count, 1)
            }
        }
        XCTAssertEqual(all.count, 6)
    }

    func testWhatTheHostDeclares() {
        let key = "NSFaceIDUsageDescription"
        let app = "/private/var/containers/Bundle/Application/1/LiveContainer.app"
        let guest = "/private/var/mobile/Containers/Data/Application/2/Documents/Applications/Quire.app"
        func declaration(host: String = app, guest: String? = guest, _ infos: [[String: Any]?]) -> LockCircumstances.Declaration {
            .init(key: key, host: host, guest: guest, infos: infos)
        }
        XCTAssertEqual(declaration([[key: "Why"]]), .declared)
        XCTAssertEqual(declaration(guest: nil, [[key: "Why"]]), .declared)
        XCTAssertEqual(declaration([[key: "Why"], [key: "Why"]]), .declared)
        for bad: [String: Any] in [[:], [key: ""], [key: 1]] {
            XCTAssertEqual(declaration([bad]), .missing)
            XCTAssertEqual(declaration([[key: "Why"], bad]), .missing)
            XCTAssertEqual(declaration([nil, bad]), .missing)
        }
        XCTAssertEqual(declaration([nil]), .unknown)
        XCTAssertEqual(declaration([[key: "Why"], nil]), .unknown)
        XCTAssertEqual(declaration([]), .unknown)
        // Our own Info.plist, or that of something iOS can't have started, says nothing about the host.
        XCTAssertEqual(declaration(host: guest, guest: nil, [[key: "Why"]]), .unknown)
        XCTAssertEqual(declaration(host: app, guest: app, [[key: "Why"]]), .unknown)
    }
}

final class SingleAnswerTests: XCTestCase {
    private struct Late: Error {}

    func testTheFirstAnswerCounts() async throws {
        let value = try await SingleAnswer<Int>.wait(atMost: 5, otherwise: Late()) { answer in
            XCTAssertTrue(answer.finish(.success(1)))
            XCTAssertFalse(answer.finish(.success(2)))
            XCTAssertFalse(answer.finish(.failure(Late())))
        }
        XCTAssertEqual(value, 1)
    }

    func testNoAnswerEnds() async {
        let start = Date()
        do {
            _ = try await SingleAnswer<Int>.wait(atMost: 0.05, otherwise: Late()) { _ in }
            XCTFail("Nothing was thrown")
        } catch {
            XCTAssertTrue(error is Late)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testCancellingEnds() async {
        let task = Task { try await SingleAnswer<Int>.wait(atMost: 60, otherwise: Late()) { _ in } }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Nothing was thrown")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    /// A second resume would end the test run, and a missing one would never let it end.
    func testManyAnswersAtOnce() async throws {
        for round in 0..<500 {
            let accepted = Counter(), all = DispatchGroup()
            let value = try? await SingleAnswer<Int>.wait(atMost: round % 5 == 0 ? 0.0001 : 5, otherwise: Late()) { answer in
                for number in 0..<8 {
                    DispatchQueue.global().async(group: all) { if answer.finish(.success(number)) { accepted.add() } }
                }
            }
            await withCheckedContinuation { done in all.notify(queue: .global()) { done.resume() } }
            XCTAssertEqual(accepted.count, value == nil ? 0 : 1)
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        var count: Int { lock.withLock { value } }
        func add() { lock.withLock { value += 1 } }
    }
}
