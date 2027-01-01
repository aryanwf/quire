import XCTest

/// Looking after the documents on the shelf, and taking them elsewhere.
final class LibraryTests: TouchTestCase {
    func testRename() throws {
        try start(with: [Sample.lease])
        choose("Rename", for: Sample.lease)
        let question = app.alerts["Rename"]
        see(question, "the question")
        replaceText(of: question.textFields.firstMatch, Sample.lease, with: "Our flat")
        question.buttons["Rename"].tap()
        see(book("Our flat"), "the new name")
        XCTAssertFalse(book(Sample.lease).exists)
        restart()
        see(book("Our flat"), "the new name after a restart")
    }

    func testDuplicate() throws {
        try start(with: [Sample.lease])
        choose("Duplicate", for: Sample.lease)
        see(book(Sample.lease + " copy"), "the copy")
        see(book(Sample.lease), "the document")
        tap(book(Sample.lease + " copy"), "the copy")
        seeReader(Sample.lease + " copy", pages: 12)
    }

    func testDeleteAndUndo() throws {
        try start(with: [Sample.lease, Sample.invoice])
        delete(Sample.invoice)
        tap(app.buttons["Undo"], "Undo")
        see(book(Sample.invoice), "the document after Undo")

        delete(Sample.invoice)
        let deleted = app.buttons["Recently deleted"]
        wait("the way to the deleted documents") {
            if !deleted.exists || !deleted.isHittable { self.app.swipeUp() }
            return deleted.exists && deleted.isHittable
        }
        deleted.tap()
        tap(app.buttons["Put back \(Sample.invoice)"], "Put back")
        tap(app.buttons["Close"], "Close")
        see(book(Sample.invoice), "the document after Put back")
    }

    private func delete(_ title: String) {
        choose("Delete", for: title)
        let question = app.alerts.firstMatch
        see(question, "the question")
        question.buttons["Delete"].tap()
        wait("the document is gone") { !self.book(title).exists }
    }

    func testShare() throws {
        try start(with: [Sample.lease])
        choose("Share", for: Sample.lease)
        let sheet = app.otherElements["ActivityListView"]
        see(sheet, "the share sheet")
        see(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "14 Alder Street")).firstMatch, "the file's name")
        see(app.cells["Copy"], "the system's actions for a file")
    }

    func testExportSavesTheSameFile() throws {
        let saved = onMyPhone.appendingPathComponent("Signed lease.pdf")
        try? FileManager.default.removeItem(at: saved)
        addTeardownBlock { try? FileManager.default.removeItem(at: saved) }

        try start(with: [Sample.lease], opening: Sample.lease)
        seeReader(Sample.lease, pages: 12)
        tap(app.buttons["Export"], "Export")
        let name = app.textFields["Name"]
        replaceText(of: name, Sample.lease, with: "Signed lease\n")
        tap(app.buttons["Save"], "Save")

        browse(app, until: file(Sample.invoice, in: app))
        tap(app.navigationBars.buttons["Save"].firstMatch, "Save in the system's screen")
        wait("the export is finished") { !self.app.buttons["Share"].exists && self.app.buttons["Contents"].exists }
        wait("the file is there") { FileManager.default.contentsEqual(atPath: saved.path, andPath: self.sample(Sample.lease).path) }
    }
}
