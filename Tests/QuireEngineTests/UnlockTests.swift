import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

final class UnlockTests: EngineTestCase {
    private func unlock(_ file: URL, _ word: String) async -> Result<UnlockReceipt, Error> {
        let password = PasswordBuffer(word)
        defer { XCTAssertTrue(password.isWiped) }
        do { return .success(try await PDFUnlocker.unlock(file, to: folder.appendingPathComponent("copy.pdf"), password: password)) } catch { return .failure(error) }
    }

    private var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    func testReadsProtection() async throws {
        let none = try await PDFUnlocker.protection(of: fixture("letter.pdf"))
        XCTAssertEqual(none.state, .none)
        XCTAssertEqual(none.pageCount, 1)
        let locked = try await PDFUnlocker.protection(of: fixture("locked.pdf"))
        XCTAssertEqual(locked.state, .password)
        XCTAssertNil(locked.pageCount)
        let restricted = try await PDFUnlocker.protection(of: fixture("restricted.pdf"))
        XCTAssertEqual(restricted.state, .restricted)
        XCTAssertTrue(restricted.restrictions.contains(.changes))
        XCTAssertFalse(restricted.message.isEmpty)
        do {
            _ = try await PDFUnlocker.protection(of: folder.appendingPathComponent("nothing.pdf"))
            XCTFail("There is no such file")
        } catch { XCTAssertTrue(error is DocumentError) }
    }

    func testUnlocksThenEdits() async throws {
        let locked = try fixture("locked.pdf")
        let original = try Data(contentsOf: locked)
        guard case .failure(UnlockError.wrongPassword) = await unlock(locked, "sesame") else { return XCTFail("That password is wrong") }
        XCTAssertEqual(files, ["locked.pdf"])
        let receipt = try await unlock(locked, "open sesame").get()
        XCTAssertEqual(receipt.pagesChecked, 1)
        XCTAssertEqual(receipt.warnings, [])
        XCTAssertEqual(try Data(contentsOf: locked), original)
        let document = try await QuireEngine(fonts: appFonts()).openDocument(folder.appendingPathComponent("copy.pdf"))
        let plan = try await document.plan(line("Invoice total 120", in: document), text: "Invoice total 345")
        _ = try await document.apply(plan)
        guard case .failure(UnlockError.failed) = await unlock(locked, "open sesame") else { return XCTFail("It must not replace a file") }
    }

    func testRestrictedFilesNeedTheOwnerPassword() async throws {
        let restricted = try fixture("restricted.pdf")
        let document = try await QuireEngine(fonts: appFonts()).openDocument(restricted)
        let state = try await document.state()
        XCTAssertFalse(state.isEditingAllowed)
        let line = try await line("Invoice total 120", in: document)
        XCTAssertEqual(line.refusal?.reason, .noPermission)
        guard case .failure(UnlockError.needsOwnerPassword) = await unlock(restricted, "") else { return XCTFail("The owner password is needed") }
        _ = try await unlock(restricted, "owner").get()
    }

    func testAnEmptyOwnerPassword() async throws {
        let file = try fixture("restricted-empty.pdf")
        let protection = try await PDFUnlocker.protection(of: file)
        XCTAssertEqual(protection.state, .restricted)
        XCTAssertTrue(protection.isOwnerPasswordEmpty)
        XCTAssertEqual(protection.knownWarnings, [])
        _ = try await unlock(file, "").get()
        let unlocked = try await PDFUnlocker.protection(of: folder.appendingPathComponent("copy.pdf"))
        XCTAssertEqual(unlocked.state, .none)
        let other = try await PDFUnlocker.protection(of: fixture("restricted.pdf"))
        XCTAssertFalse(other.isOwnerPasswordEmpty)
    }

    func testWarnsBeforeAndAfter() async throws {
        let file = try fixture("restricted-signed.pdf")
        let protection = try await PDFUnlocker.protection(of: file)
        XCTAssertEqual(protection.state, .restricted)
        XCTAssertEqual(protection.isSigned, true)
        XCTAssertTrue(protection.neededRepair)
        XCTAssertEqual(protection.knownWarnings.count, 2)
        let receipt = try await unlock(file, "owner").get()
        XCTAssertTrue(receipt.warnings.isSuperset(of: [.signed, .damaged]))
        XCTAssertEqual(receipt.warnings.sentences.count, receipt.warnings.contains(.attachments) ? 3 : 2)
    }

    func testSaysWhenNoPasswordHelps() async throws {
        let certificate = try await PDFUnlocker.protection(of: fixture("certificate.pdf"))
        XCTAssertEqual(certificate.state, .unsupported)
        XCTAssertEqual(PDFUnlocker.obstacle(certificate, size: 1000), certificate.message)
        XCTAssertTrue(certificate.message.contains("certificates"))
        let locked = try await PDFUnlocker.protection(of: fixture("locked.pdf"))
        XCTAssertNil(PDFUnlocker.obstacle(locked, size: 1000))
        XCTAssertNotNil(PDFUnlocker.obstacle(locked, size: QuireDocument.largestEditable + 1))
    }

    func testNamesTheRestrictions() {
        func text(_ restrictions: PDFProtection.Restrictions) -> String? {
            PDFProtection(state: .restricted, restrictions: restrictions, isOwnerPasswordEmpty: false, attachmentsOnly: false,
                          neededRepair: false, isSigned: nil, pageCount: 1, message: "").otherRestrictions
        }
        XCTAssertNil(text([.changes, .pageChanges]))
        XCTAssertEqual(text([.changes, .copying]), "Copying text is forbidden too.")
        XCTAssertEqual(text([.printing, .printingWell, .copying, .forms]), "Printing, copying text and filling in forms are forbidden too.")
        XCTAssertEqual(text([.printingWell]), "Printing in full quality is forbidden too.")
    }

    // MARK: The screen's state

    @MainActor
    func testAnAttemptShowsItsProgressAndEnds() async throws {
        let file = try fixture("locked-long.pdf"), output = folder.appendingPathComponent("copy.pdf")
        let unlocking = Unlocking(), wrong = PasswordBuffer("sesame"), right = PasswordBuffer("open sesame")
        func attempt(_ password: PasswordBuffer) {
            unlocking.start(password) { try await PDFUnlocker.unlock(file, to: output, password: $0, progress: $1) }
        }
        attempt(wrong)
        XCTAssertTrue(unlocking.isChecking)
        XCTAssertEqual(unlocking.progressText, "Unlocking…")
        let ignored = PasswordBuffer("open sesame")
        attempt(ignored)
        XCTAssertTrue(ignored.isWiped, "one attempt at a time")
        var isUnlocked = await unlocking.isUnlockedInTheEnd()
        XCTAssertFalse(isUnlocked)
        XCTAssertEqual(unlocking.phase, .asking)
        XCTAssertEqual(unlocking.problem?.contains("isn't the password"), true)
        XCTAssertEqual(unlocking.problem?.contains("sesame"), false)
        XCTAssertTrue(wrong.isWiped)

        attempt(right)
        XCTAssertNil(unlocking.problem)
        var seen: [String] = []
        while unlocking.isChecking {
            if seen.last != unlocking.progressText { seen.append(unlocking.progressText) }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        isUnlocked = await unlocking.isUnlockedInTheEnd()
        XCTAssertTrue(isUnlocked)
        XCTAssertEqual(unlocking.warnings, [])
        XCTAssertTrue(right.isWiped)
        XCTAssertTrue(seen.contains { $0.hasPrefix("Checking page ") && $0.hasSuffix(" of 40") }, "\(seen)")
    }

    @MainActor
    func testCancellingAnAttemptIsNoProblem() async throws {
        let file = try fixture("locked-long.pdf"), output = folder.appendingPathComponent("copy.pdf")
        let unlocking = Unlocking(), password = PasswordBuffer("open sesame")
        unlocking.start(password) { try await PDFUnlocker.unlock(file, to: output, password: $0, progress: $1) }
        while unlocking.fraction == 0, unlocking.isChecking { try await Task.sleep(nanoseconds: 1_000_000) }
        unlocking.cancel()
        let isUnlocked = await unlocking.isUnlockedInTheEnd()
        XCTAssertFalse(isUnlocked)
        XCTAssertEqual(unlocking.phase, .asking)
        XCTAssertNil(unlocking.problem)
        XCTAssertTrue(password.isWiped)
        XCTAssertEqual(files, ["locked-long.pdf"])
    }

    func testCancelling() async throws {
        let file = try fixture("locked.pdf"), output = folder.appendingPathComponent("copy.pdf")
        let task = Task { try await PDFUnlocker.unlock(file, to: output, password: PasswordBuffer("open sesame")) }
        task.cancel()
        do { _ = try await task.value } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertFalse(files.contains { $0.hasPrefix(".quire") })
    }

    func testRemovesLeftovers() throws {
        let inner = folder.appendingPathComponent("A/Working")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        for name in [".quire-unlock-0123456789abcdef", ".quire-save-a1B2c3", ".quire-unlock-mine.pdf", "Keep.pdf"] { try Data("x".utf8).write(to: inner.appendingPathComponent(name)) }
        PDFUnlocker.removeLeftovers(in: folder, from: Date(timeIntervalSinceNow: -3600))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inner.path).count, 4, "a copy being written now stays")
        PDFUnlocker.removeLeftovers(in: folder, from: Date(timeIntervalSinceNow: 60))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inner.path).sorted(), [".quire-unlock-mine.pdf", "Keep.pdf"])
        PDFUnlocker.removeLeftovers(in: folder.appendingPathComponent("missing"), from: Date())
    }
}
