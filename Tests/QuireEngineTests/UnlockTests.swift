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
