import XCTest

/// Changing a line, and looking for the result with the search, which reads the stored file.
final class EditingTests: TouchTestCase {
    private let old = "Maren Lindqvist"
    private let new = "Maren Holm"

    func testEditedLineStays() throws {
        try openInvoice()
        openLine()
        type(new, over: old)
        tap(app.buttons["Apply"], "Apply")
        wait("the editor is gone") { !self.app.buttons["Apply"].exists }
        expectToFind(new, butNot: old)

        goBack()
        tap(book(Sample.invoice), "the document")
        seeReader(Sample.invoice, pages: 1)
        expectToFind(new, butNot: old)

        restart()
        seeReader(Sample.invoice, pages: 1)
        expectToFind(new, butNot: old)
    }

    func testUndoBringsTheLineBack() throws {
        try openInvoice()
        openLine()
        type(new, over: old)
        tap(app.buttons["Apply"], "Apply")
        wait("the editor is gone") { !self.app.buttons["Apply"].exists }
        let undo = app.buttons["Undo"]
        tap(undo, "Undo")
        wait("nothing is left to undo") { !undo.exists || !undo.isEnabled }
        expectToFind(old, butNot: new)
    }

    func testLetterTheFontLacksIsRefused() throws {
        try openInvoice()
        openLine()
        type("Maren Ж", over: old)
        see(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Ж'")).firstMatch, "a message that names the letter")
        XCTAssertFalse(app.buttons["Apply"].isEnabled, "A missing letter can't be applied")
        tap(app.buttons["Close"], "Close")
        expectToFind(old, butNot: "Ж")
    }

    private func openInvoice() throws {
        try start(with: [Sample.invoice], opening: Sample.invoice)
        seeReader(Sample.invoice, pages: 1)
    }

    /// Touches the customer's name on the page.
    private func openLine() {
        tap(app.buttons["Edit"], "Edit")
        tap(page(1, of: 1), at: CGVector(dx: 170 / 595.0, dy: 216 / 842.0), "the name on the page")
    }

    private func type(_ text: String, over old: String) {
        let field = app.textFields.matching(NSPredicate(format: "value == %@", old)).firstMatch
        see(field, "the line in the editor")
        replaceText(of: field, old, with: text)
        // The return key puts the keyboard away.
        app.typeText("\n")
    }

    private func expectToFind(_ words: String, butNot others: String, file: StaticString = #filePath, line: UInt = #line) {
        tap(app.buttons["Read"], "Read", file: file, line: line)
        tap(app.buttons["Search"], "Search", file: file, line: line)
        let field = app.textFields["Search this document"]
        see(field, "the search field", file: file, line: line)
        let hits = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Page 1. '"))
        field.typeText(words)
        wait("\(words) is found", file: file, line: line) { hits.count > 0 }
        tap(app.buttons["Clear"], "Clear", file: file, line: line)
        tap(field, "the search field", file: file, line: line)
        field.typeText(others)
        see(app.staticTexts["Not in this document"], "that \(others) isn't there", file: file, line: line)
        tap(app.buttons["Done"], "Done", file: file, line: line)
    }
}
