import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

final class SavingTests: EngineTestCase {
    private func stored(_ name: String) throws -> WorkingCopy {
        try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: fixture(name))
    }

    func testAnEditIsStoredWithTheStateBeforeIt() async throws {
        let copy = try stored("letter.pdf"), versions = VersionStore(copy: copy)
        let original = try Data(contentsOf: copy.original)
        let document = try await QuireEngine(fonts: appFonts()).openDocument(copy.working)
        let saver = EditSaver(editor: document, copy: copy)

        _ = try await saver.apply(document.plan(line("Invoice total 120", in: document), text: "Invoice total 345"))
        XCTAssertEqual(versions.list().map(\.label), ["Before editing page 1"])
        XCTAssertEqual(try Data(contentsOf: versions.file(of: versions.list()[0])), original)
        XCTAssertEqual(try Data(contentsOf: copy.original), original)
        let reopened = try await QuireEngine(fonts: appFonts()).openDocument(copy.working)
        let edited = try await texts(reopened)
        XCTAssertTrue(edited.contains("Invoice total 345"))

        let state = try await saver.undo()
        XCTAssertFalse(state.canUndo)
        XCTAssertEqual(try Data(contentsOf: copy.working), original)
        XCTAssertEqual(versions.list().count, 2)
        _ = try await saver.undo()
        XCTAssertEqual(versions.list().count, 2, "nothing left to undo")
    }

    func testTheSameTextChangesNothing() async throws {
        let copy = try stored("letter.pdf")
        let document = try await QuireEngine(fonts: appFonts()).openDocument(copy.working), saver = EditSaver(editor: document, copy: copy)
        _ = try await saver.apply(document.plan(line("Invoice total 120", in: document), text: "Invoice total 345"))
        _ = try await saver.apply(document.plan(line("Invoice total 345", in: document), text: "Invoice total 345"))
        XCTAssertEqual(VersionStore(copy: copy).list().count, 1)
        let after = try await texts(document)
        XCTAssertTrue(after.contains("Invoice total 345"))
    }

    func testAnEditThatCantBeStoredIsTakenBack() async throws {
        let copy = try stored("letter.pdf")
        let document = try await QuireEngine(fonts: appFonts()).openDocument(copy.working), saver = EditSaver(editor: document, copy: copy)
        let plan = try await document.plan(line("Invoice total 120", in: document), text: "Invoice total 345")
        func allow(_ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: copy.folder.path)
        }
        try allow(0o555)
        defer { try? allow(0o755) }
        do {
            _ = try await saver.apply(plan)
            XCTFail("The folder is read-only")
        } catch { guard case EngineError.cannotSave = error else { return XCTFail("\(error)") } }
        let text = try await texts(document)
        XCTAssertTrue(text.contains("Invoice total 120"), "screen and file agree")
        XCTAssertEqual(try Data(contentsOf: copy.working), try Data(contentsOf: copy.original))
    }

    func testAnEditIsFinishedEvenIfNobodyWaits() async throws {
        let copy = try stored("letter.pdf")
        let document = try await QuireEngine(fonts: appFonts()).openDocument(copy.working), saver = EditSaver(editor: document, copy: copy)
        let plan = try await document.plan(line("Invoice total 120", in: document), text: "Invoice total 345")
        let task = Task { try await saver.apply(plan) }
        task.cancel()
        _ = try await task.value
        let reopened = try await QuireEngine(fonts: appFonts()).openDocument(copy.working)
        let text = try await texts(reopened)
        XCTAssertTrue(text.contains("Invoice total 345"))
    }

    func testUnlockingKeepsTheLockedOriginal() async throws {
        let copy = try stored("locked.pdf")
        do {
            _ = try await PDFUnlocker.unlock(copy, password: PasswordBuffer("wrong"))
            XCTFail("That password is wrong")
        } catch { guard case UnlockError.wrongPassword = error else { return XCTFail("\(error)") } }
        XCTAssertEqual(try Data(contentsOf: copy.working), try Data(contentsOf: copy.original))
        _ = try await PDFUnlocker.unlock(copy, password: PasswordBuffer("open sesame"))
        let document = try await QuireEngine(fonts: appFonts()).openDocument(copy.working)
        XCTAssertEqual(document.pageSizes.count, 1)
        do {
            _ = try await QuireEngine(fonts: appFonts()).openDocument(copy.original)
            XCTFail("The original stays locked")
        } catch { XCTAssertEqual(error as? DocumentError, .needsPassword) }
        let drafts = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
        XCTAssertFalse(drafts.contains { $0.hasPrefix(".quire-edit-") })
    }
}
