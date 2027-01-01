import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

/// Undo, redo and restoring, with the real engine and files.
final class UndoTests: EngineTestCase {
    private func stored(_ name: String = "letter.pdf") throws -> WorkingCopy {
        try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: fixture(name))
    }

    private func open(_ copy: WorkingCopy) async throws -> (document: QuireDocument, saver: EditSaver) {
        let document = try await QuireEngine(fonts: appFonts()).openDocument(copy.working)
        return (document, EditSaver(editor: document, copy: copy))
    }

    @discardableResult
    private func edit(_ old: String, to new: String, _ opened: (document: QuireDocument, saver: EditSaver)) async throws -> EditReceipt {
        try await opened.saver.apply(opened.document.plan(line(old, in: opened.document), text: new))
    }

    /// The screen and the file have to say the same.
    private func assertShows(
        _ text: String, _ opened: (document: QuireDocument, saver: EditSaver), file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let shown = try await texts(opened.document), stored = try await texts(open(opened.saver.copy).document)
        XCTAssertTrue(shown.contains(text), "\(text) isn't shown", file: file, line: line)
        XCTAssertEqual(shown, stored, file: file, line: line)
    }

    func testUndoAndRedoAfterReopening() async throws {
        let copy = try stored()
        let first = try await open(copy)
        let receipt = try await edit("Invoice total 120", to: "Invoice total 345", first)
        XCTAssertTrue(receipt.state.canUndo)
        try await edit("Invoice total 345", to: "Invoice total 543", first)

        let second = try await open(copy)
        XCTAssertEqual(second.saver.steps(), HistorySteps(canUndo: true, canRedo: false))
        var state = try await second.saver.undo()
        XCTAssertTrue(state.canUndo && state.canRedo)
        try await assertShows("Invoice total 345", second)
        state = try await second.saver.undo()
        XCTAssertFalse(state.canUndo)
        XCTAssertEqual(try Data(contentsOf: copy.working), try Data(contentsOf: copy.original))

        let third = try await open(copy)
        XCTAssertEqual(third.saver.steps(), HistorySteps(canUndo: false, canRedo: true))
        let nothing = try await third.saver.undo()
        XCTAssertFalse(nothing.canUndo)
        _ = try await third.saver.redo()
        state = try await third.saver.redo()
        XCTAssertTrue(state.canUndo && !state.canRedo)
        try await assertShows("Invoice total 543", third)
        XCTAssertEqual(VersionStore(copy: copy).list().count, 3, "no state is stored twice")
    }

    func testVersionsSayWhatWasChanged() async throws {
        let copy = try stored(), opened = try await open(copy), versions = VersionStore(copy: copy)
        try await edit("Invoice total 120", to: "Invoice total 345", opened)
        let version = try XCTUnwrap(versions.list().first)
        XCTAssertEqual(version.page, 0)
        XCTAssertEqual(version.change, "“Invoice total 120” → “Invoice total 345”")
        try await edit("Invoice total 345", to: "Invoice total 543", opened)
        let before = try await QuireEngine(fonts: appFonts()).openDocument(XCTUnwrap(versions.stateBeforeLineEdits()))
        let text = try await texts(before)
        XCTAssertTrue(text.contains("Invoice total 120"))
    }

    func testRestoringCanBeUndone() async throws {
        let copy = try stored(), opened = try await open(copy)
        try await edit("Invoice total 120", to: "Invoice total 345", opened)
        try await edit("Invoice total 345", to: "Invoice total 543", opened)
        let version = VersionStore(copy: copy).list()[0]
        _ = try await opened.saver.restore(version)
        try await assertShows("Invoice total 345", opened)
        let state = try await opened.saver.restore(version)
        XCTAssertTrue(state.canUndo)
        _ = try await opened.saver.undo()
        try await assertShows("Invoice total 543", opened)
        _ = try await opened.saver.restoreOriginal()
        try await assertShows("Invoice total 120", opened)
        // Lines can be edited in the state that came back.
        try await edit("Invoice total 120", to: "Invoice total 534", opened)
        try await assertShows("Invoice total 534", opened)
        _ = try await opened.saver.undo()
        _ = try await opened.saver.undo()
        try await assertShows("Invoice total 543", opened)
    }

    func testWhatCantBeStoredIsTakenBack() async throws {
        let copy = try stored(), opened = try await open(copy)
        try await edit("Invoice total 120", to: "Invoice total 345", opened)
        try await edit("Invoice total 345", to: "Invoice total 543", opened)
        _ = try await opened.saver.undo()
        let version = try XCTUnwrap(VersionStore(copy: copy).list().last)
        func allow(_ mode: Int) throws {
            let folder = copy.working.deletingLastPathComponent().path
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: folder)
        }
        try allow(0o555)
        defer { try? allow(0o755) }
        let changes: [() async throws -> EditingState] = [
            opened.saver.undo, opened.saver.redo, opened.saver.restoreOriginal, { try await opened.saver.restore(version) }
        ]
        for change in changes {
            do {
                _ = try await change()
                XCTFail("The folder is read-only")
            } catch { guard case EngineError.cannotSave = error else { return XCTFail("\(error)") } }
            try await assertShows("Invoice total 345", opened)
            XCTAssertEqual(opened.saver.steps(), HistorySteps(canUndo: true, canRedo: true))
            XCTAssertEqual(VersionStore(copy: copy).list().count, 3)
        }
        try allow(0o755)
        _ = try await opened.saver.redo()
        try await assertShows("Invoice total 543", opened)
    }

    func testOtherPagesNeedReopening() async throws {
        let copy = try stored(), versions = VersionStore(copy: copy)
        try versions.commit(fileAt: fixture("hundred-pages.pdf"), label: "Before adding pages")
        let opened = try await open(copy)
        await assertThrows(.needsReopening) { try await opened.saver.undo() }
        await assertThrows(.needsReopening) { try await opened.saver.restoreOriginal() }
        XCTAssertEqual(opened.saver.steps(), HistorySteps(canUndo: true, canRedo: false))
        XCTAssertEqual(opened.document.pageSizes.count, 100)
        XCTAssertEqual(versions.list().count, 1)

        XCTAssertTrue(try versions.undo())
        let reopened = try await open(copy)
        XCTAssertEqual(reopened.document.pageSizes.count, 1)
        XCTAssertEqual(reopened.saver.steps(), HistorySteps(canUndo: false, canRedo: true))
        await assertThrows(.needsReopening) { try await reopened.saver.redo() }
        XCTAssertTrue(try versions.redo())
        XCTAssertEqual(versions.list().count, 2)
    }

    func testUnlockingEmptiesUndo() async throws {
        let copy = try stored("locked.pdf")
        _ = try await PDFUnlocker.unlock(copy, password: PasswordBuffer("open sesame"))
        let opened = try await open(copy)
        XCTAssertEqual(opened.saver.steps(), HistorySteps())
        try await edit("Invoice total 120", to: "Invoice total 345", opened)
        _ = try await opened.saver.undo()
        XCTAssertEqual(opened.saver.steps(), HistorySteps(canUndo: false, canRedo: true))
        try await assertShows("Invoice total 120", opened)

        let locked = try XCTUnwrap(VersionStore(copy: copy).list().last)
        do {
            _ = try await opened.saver.restore(locked)
            XCTFail("It needs its password")
        } catch { XCTAssertEqual(error as? DocumentError, .needsPassword) }
        try await assertShows("Invoice total 120", opened)
    }

    func testADamagedVersionIsNotShown() async throws {
        let copy = try stored(), opened = try await open(copy), versions = VersionStore(copy: copy)
        try await edit("Invoice total 120", to: "Invoice total 345", opened)
        try Data("%PDF- nothing".utf8).write(to: versions.file(of: versions.list()[0]))
        do {
            _ = try await opened.saver.undo()
            XCTFail("The version is damaged")
        } catch { guard case DocumentError.unreadable = error else { return XCTFail("\(error)") } }
        try await assertShows("Invoice total 345", opened)
        _ = try await opened.saver.restoreOriginal()
        try await assertShows("Invoice total 120", opened)
    }
}
