import Foundation
import XCTest
@testable import QuireCore

final class SignatureShapeTests: XCTestCase {
    func testSurvivesEncoding() throws {
        let shape = try makeShape(0.1)
        XCTAssertEqual(try SignatureShape(encoded: shape.encoded()), shape)
        XCTAssertEqual(try JSONDecoder().decode(SignatureShape.self, from: JSONEncoder().encode(shape)), shape)
        // A version, two sides, four verbs and five points.
        XCTAssertEqual(shape.encoded().count, 1 + 8 + 4 + 5 * 8)
    }

    func testRefusesShapesThatMakeNoSense() {
        let start = SignatureShape.Step.move(.zero)
        for side in [0, -1, .nan, .infinity, 1e7, 1e300] {
            XCTAssertThrowsError(try SignatureShape(width: side, height: 1, steps: [start]), "\(side)")
            XCTAssertThrowsError(try SignatureShape(width: 1, height: side, steps: [start]), "\(side)")
        }
        XCTAssertThrowsError(try SignatureShape(width: 1, height: 1, steps: []))
        XCTAssertThrowsError(try SignatureShape(width: 1, height: 1, steps: [.line(.zero)]))
        XCTAssertThrowsError(try SignatureShape(width: 1, height: 1, steps: [start, .line(CGPoint(x: 2, y: 0))]))
        for bad in [Double.nan, .infinity, -.infinity, 1e300, -50, 50] {
            let point = CGPoint(x: 0, y: bad)
            XCTAssertThrowsError(try SignatureShape(width: 1, height: 1, steps: [start, .line(point)]), "\(bad)")
            XCTAssertThrowsError(try SignatureShape(width: 1, height: 1, steps: [start, .curve(.zero, point, .zero)]), "\(bad)")
        }
        let many = [SignatureShape.Step](repeating: start, count: SignatureShape.maxSteps)
        XCTAssertNoThrow(try SignatureShape(width: 1, height: 1, steps: many))
        XCTAssertThrowsError(try SignatureShape(width: 1, height: 1, steps: many + [start]))
    }

    func testControlPointsMayLeaveTheBox() {
        XCTAssertNoThrow(try SignatureShape(width: 10, height: 10, steps: [
            .move(.zero), .curve(CGPoint(x: 13, y: -3), CGPoint(x: -3, y: 13), CGPoint(x: 10, y: 10)), .close
        ]))
    }

    func testDamagedBytesNeverCrash() throws {
        let good = try makeShape(3).encoded()
        // Cut between two steps, what is left is a shape of its own. The file's seal is what notices that.
        let wholeLengths: Set<Int> = [18, 27, 52]
        for length in 0..<good.count where !wholeLengths.contains(length) {
            XCTAssertThrowsError(try SignatureShape(encoded: good.prefix(length)), "\(length)")
        }
        var random = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            var bytes = good
            for _ in 0..<Int.random(in: 1...4, using: &random) { bytes[Int.random(in: 0..<bytes.count, using: &random)] = .random(in: 0...255) }
            guard let shape = try? SignatureShape(encoded: bytes) else { continue }
            XCTAssertEqual(try SignatureShape(encoded: shape.encoded()), shape)
        }
        XCTAssertThrowsError(try SignatureShape(encoded: good + [9]))
        // A slice doesn't start at 0.
        XCTAssertNoThrow(try SignatureShape(encoded: (Data([7, 7]) + good).dropFirst(2)))
    }
}

final class SignatureVaultTests: TemporaryFolderTestCase {
    private let keys = FakeKeys()
    private var store: URL { folder.appendingPathComponent("Signatures") }
    private func vault(_ place: URL? = nil) -> SignatureVault { SignatureVault(folder: place ?? store, keys: keys) }
    private func files(_ place: URL? = nil) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: (place ?? store).path)) ?? []).sorted()
    }

    func testSavesAndReadsAskingOnce() async throws {
        let vault = vault()
        XCTAssertTrue(vault.isEmpty)
        let second = try await vault.add(makeShape(2), kind: .initials, date: Date(timeIntervalSince1970: 200.123456))
        let first = try await vault.add(makeShape(1), kind: .signature, date: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(vault.count, 2)
        XCTAssertEqual(keys.questions, [])

        let contents = try await self.vault().readAll(reason: "Sign")
        XCTAssertEqual(contents, VaultContents(signatures: [first, second]))
        XCTAssertEqual(keys.questions, ["Sign"])
        XCTAssertEqual(keys.stored.values.map(\.count), [32, 32])
        XCTAssertEqual(Set(keys.stored.values).count, 2)
    }

    func testAsksNothingWhenThereIsNothing() async throws {
        let contents = try await vault().readAll(reason: "Sign")
        XCTAssertEqual(contents, VaultContents())
        XCTAssertEqual(keys.questions, [])
        XCTAssertFalse(exists("Signatures"))
    }

    func testFilesSayNothing() async throws {
        let shape = try makeShape(5)
        let signature = try await vault().add(shape, kind: .initials)
        XCTAssertEqual(files(), ["\(signature.id.uuidString).signature"])
        let data = try Data(contentsOf: store.appendingPathComponent(files()[0]))
        let encoded = shape.encoded()
        for secret in [Data("initials".utf8), Data("shape".utf8), encoded, encoded.dropFirst(9), encoded.base64EncodedData()] {
            XCTAssertNil(data.range(of: secret.prefix(16)))
        }
        let key = try XCTUnwrap(keys.stored[signature.id])
        XCTAssertNil(data.range(of: key))
    }

    func testEveryChangedByteIsNoticed() async throws {
        let vault = vault()
        let signature = try await vault.add(makeShape(1), kind: .signature)
        let file = store.appendingPathComponent(files()[0])
        let good = try Data(contentsOf: file)
        for index in good.indices {
            var bad = good
            bad[index] ^= 1
            try bad.write(to: file)
            let contents = try await vault.readAll(reason: "Sign")
            XCTAssertEqual(contents.signatures, [], "byte \(index)")
            XCTAssertEqual(contents.unreadable.map(\.id), [signature.id])
        }
        for bad in [Data(), good.prefix(4), good.prefix(5), good.prefix(20), good.dropLast(), good + [0], Data(count: 6 << 20)] {
            try bad.write(to: file)
            let contents = try await vault.readAll(reason: "Sign")
            XCTAssertEqual(contents, VaultContents(unreadable: [UnreadableSignature(id: signature.id, reason: .damaged)]), "\(bad.count)")
        }
        try good.write(to: file)
        let contents = try await vault.readAll(reason: "Sign")
        XCTAssertEqual(contents.signatures, [signature])
    }

    func testSwappedFilesAndKeysAreRefused() async throws {
        let vault = vault()
        let first = try await vault.add(makeShape(1), kind: .signature).id, second = try await vault.add(makeShape(2), kind: .signature).id
        let one = store.appendingPathComponent("\(first.uuidString).signature"), two = store.appendingPathComponent("\(second.uuidString).signature")
        let data = try Data(contentsOf: one)
        try Data(contentsOf: two).write(to: one)
        try data.write(to: two)
        var contents = try await vault.readAll(reason: "Sign")
        XCTAssertEqual(contents.unreadable.map(\.reason), [.damaged, .damaged])
        // Even with the matching keys, the files name other ids.
        keys.change { $0 = [first: $0[second]!, second: $0[first]!] }
        contents = try await vault.readAll(reason: "Sign")
        XCTAssertEqual(contents.unreadable.map(\.reason), [.damaged, .damaged])
        keys.change { $0[first] = Data([1, 2, 3]) }
        contents = try await vault.readAll(reason: "Sign")
        XCTAssertEqual(contents.signatures, [])
    }

    func testLostKeyIsReportedAndCanBeRemoved() async throws {
        let vault = vault()
        let lost = try await vault.add(makeShape(1), kind: .signature), kept = try await vault.add(makeShape(2), kind: .signature)
        keys.change { $0[lost.id] = nil }
        var contents = try await vault.readAll(reason: "Sign")
        XCTAssertEqual(contents.signatures, [kept])
        XCTAssertEqual(contents.unreadable, [UnreadableSignature(id: lost.id, reason: .keyGone)])
        XCTAssertTrue(contents.unreadable[0].isLost)
        XCTAssertEqual(vault.count, 2, "Nothing is removed without being asked")
        try await vault.remove(lost.id)
        contents = try await vault.readAll(reason: "Sign")
        XCTAssertEqual(contents, VaultContents(signatures: [kept]))
    }

    func testFileOfANewerVersionIsKept() async throws {
        let vault = vault()
        _ = try await vault.add(makeShape(1), kind: .signature)
        let file = store.appendingPathComponent(files()[0])
        var data = try Data(contentsOf: file)
        data[4] = 2
        try data.write(to: file)
        let contents = try await vault.readAll(reason: "Sign")
        XCTAssertEqual(contents.unreadable.map(\.reason), [.tooNew])
        XCTAssertFalse(contents.unreadable[0].isLost)
        XCTAssertEqual(keys.questions, [])
    }

    func testRefusedKeyIsNotCalledLost() async throws {
        let vault = vault()
        let signature = try await vault.add(makeShape(1), kind: .signature)
        keys.unreadable = [signature.id]
        let contents = try await vault.readAll(reason: "Sign")
        XCTAssertEqual(contents.unreadable, [UnreadableSignature(id: signature.id, reason: .unavailable)])
        XCTAssertFalse(contents.unreadable[0].isLost)
    }

    func testCancellingLeavesEverything() async throws {
        let vault = vault()
        let signature = try await vault.add(makeShape(1), kind: .signature)
        for failure in [SignatureKeysError.cancelled, .notConfirmed, .noPasscode, .notPossibleHere, .refused(-25291)] {
            keys.readFailure = failure
            await assertFails(failure) { _ = try await vault.readAll(reason: "Sign") }
        }
        keys.readFailure = nil
        let contents = try await vault.readAll(reason: "Sign")
        XCTAssertEqual(contents.signatures, [signature])
    }

    func testNothingIsLeftWhenSavingIsNotPossible() async throws {
        let vault = vault(), shape = try makeShape(1)
        keys.currentProblem = .noPasscode
        let problem = await vault.savingProblem()
        XCTAssertEqual(problem, .noPasscode)
        await assertFails(.noPasscode) { _ = try await vault.add(shape, kind: .signature) }
        keys.currentProblem = nil
        for half in [false, true] {
            keys.storeFailure = (.refused(-34018), half)
            await assertFails(.refused(-34018)) { _ = try await vault.add(shape, kind: .signature) }
            XCTAssertEqual(files(), [])
            XCTAssertEqual(keys.stored, [:])
        }
    }

    func testFolderThatCannotBeWritten() async throws {
        try write("a file", to: "Signatures")
        do {
            _ = try await vault().add(makeShape(1), kind: .signature)
            XCTFail("Nothing was thrown")
        } catch {
            guard case VaultError.cannotStore = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(keys.stored, [:])
    }

    /// The disk as it is while the key is stored and removed, before and after: what a crash would leave behind.
    func testCrashWhileAddingLeavesNothing() async throws {
        let crashes = Crashes(of: store, in: folder)
        keys.onStore = { crashes.copyDisk() }
        _ = try await vault().add(makeShape(1), kind: .signature)
        XCTAssertEqual(crashes.copies.count, 2)
        for copy in crashes.copies {
            XCTAssertEqual(files(copy).count, 1)
            let after = vault(copy)
            XCTAssertTrue(after.isEmpty)
            let contents = try await after.readAll(reason: "Sign")
            XCTAssertEqual(contents, VaultContents())
            XCTAssertEqual(files(copy), [])
            XCTAssertEqual(keys.stored, [:])
        }
        XCTAssertEqual(keys.questions, [])
    }

    func testCrashWhileRemovingLeavesNothing() async throws {
        let vault = vault(), signature = try await vault.add(makeShape(1), kind: .signature)
        let key = keys.stored
        let crashes = Crashes(of: store, in: folder)
        keys.onRemove = { crashes.copyDisk() }
        try await vault.remove(signature.id)
        keys.onRemove = nil
        XCTAssertEqual(files(), [])
        XCTAssertEqual(crashes.copies.count, 2)
        for copy in crashes.copies {
            keys.change { $0 = key }
            let after = self.vault(copy)
            XCTAssertTrue(after.isEmpty)
            await after.removeLeftovers()
            XCTAssertEqual(files(copy), [])
            XCTAssertEqual(keys.stored, [:])
        }
    }

    func testRefusedRemovalIsTriedAgain() async throws {
        let vault = vault(), signature = try await vault.add(makeShape(1), kind: .signature)
        keys.removeFailure = .refused(-25291)
        try await vault.remove(signature.id)
        XCTAssertTrue(vault.isEmpty)
        XCTAssertEqual(files().count, 1)
        XCTAssertEqual(try Data(contentsOf: store.appendingPathComponent(files()[0])), Data(), "The drawing is gone at once")
        keys.removeFailure = nil
        await vault.removeLeftovers()
        XCTAssertEqual(files(), [])
        XCTAssertEqual(keys.stored, [:])
    }

    func testTidyingLeavesOthersAlone() async throws {
        let foreign = UUID()
        keys.change { $0[foreign] = Data(count: 32) }
        let vault = vault(), signature = try await vault.add(makeShape(1), kind: .signature)
        try write("x", to: "Signatures/notes.txt")
        try write("x", to: "Signatures/.incoming-nonsense")
        await vault.removeLeftovers()
        XCTAssertEqual(files(), ["\(signature.id.uuidString).signature", "notes.txt"].sorted())
        XCTAssertEqual(vault.ids, [signature.id])
        try await vault.removeAll()
        XCTAssertEqual(files(), ["notes.txt"])
        XCTAssertEqual(Set(keys.stored.keys), [foreign])
        try await vault.remove(signature.id)
    }

    func testTidyingDuringSavingKeepsTheNewOne() async throws {
        let vault = vault()
        keys.pause = 20_000_000
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 1...8 { group.addTask { _ = try await vault.add(makeShape(Double(number)), kind: .signature) } }
            for _ in 1...8 { group.addTask { await vault.removeLeftovers() } }
            try await group.waitForAll()
        }
        let contents = try await vault.readAll(reason: "Sign")
        XCTAssertEqual(contents.signatures.count, 8)
        XCTAssertEqual(contents.unreadable, [])
    }

    func testMessagesNameNoSecrets() {
        let id = UUID()
        for reason in [UnreadableSignature.Reason.keyGone, .damaged, .tooNew, .unavailable] {
            XCTAssertFalse(UnreadableSignature(id: id, reason: reason).message.contains(id.uuidString))
        }
        XCTAssertEqual(
            SignatureKeysError.refused(-25291).errorDescription,
            "The iPhone's Keychain didn't work, so this can't be done right now. (-25291)"
        )
    }

    private func assertFails(_ expected: SignatureKeysError, _ work: () async throws -> Void, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("Nothing was thrown", line: line)
        } catch {
            XCTAssertEqual(error as? SignatureKeysError, expected, line: line)
        }
    }
}

private func makeShape(_ size: Double) throws -> SignatureShape {
    try SignatureShape(width: size, height: size / 2, steps: [
        .move(.zero), .line(CGPoint(x: size, y: 0)),
        .curve(CGPoint(x: size, y: size / 3), CGPoint(x: size / 7, y: size / 2), CGPoint(x: 0, y: size / 2)), .close
    ])
}

private final class Crashes: @unchecked Sendable {
    private let source: URL, folder: URL
    private(set) var copies: [URL] = []

    init(of source: URL, in folder: URL) {
        self.source = source
        self.folder = folder
    }

    func copyDisk() {
        let copy = folder.appendingPathComponent("crash-\(copies.count)")
        do {
            try FileManager.default.copyItem(at: source, to: copy)
            copies.append(copy)
        } catch {
            XCTFail("\(error)")
        }
    }
}

private final class FakeKeys: SignatureKeys, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [UUID: Data] = [:]
    private var asked: [String] = []

    var currentProblem, readFailure, removeFailure: SignatureKeysError?
    /// Whether the key was stored all the same.
    var storeFailure: (SignatureKeysError, stored: Bool)?
    var unreadable: Set<UUID> = []
    /// Called before and after the change.
    var onStore, onRemove: (() -> Void)?
    var pause: UInt64 = 0

    var stored: [UUID: Data] { lock.withLock { items } }
    var questions: [String] { lock.withLock { asked } }
    func change(_ edit: (inout [UUID: Data]) -> Void) { lock.withLock { edit(&items) } }

    func problem() async -> SignatureKeysError? { currentProblem }

    func store(_ key: Data, for id: UUID) async throws {
        if pause > 0 { try await Task.sleep(nanoseconds: pause) }
        onStore?()
        if let storeFailure {
            if storeFailure.stored { change { $0[id] = key } }
            throw storeFailure.0
        }
        change { $0[id] = key }
        onStore?()
    }

    func keys(for ids: [UUID], reason: String) async throws -> [UUID: SignatureKey] {
        let items = stored
        if ids.contains(where: { items[$0] != nil }) { lock.withLock { asked.append(reason) } }
        if let readFailure { throw readFailure }
        return Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, unreadable.contains(id) ? .refused : items[id].map(SignatureKey.key) ?? .gone)
        })
    }

    func remove(_ id: UUID) async throws {
        onRemove?()
        if let removeFailure { throw removeFailure }
        change { $0[id] = nil }
        onRemove?()
    }
}
