import XCTest

/// Changing a line on the page, and looking for the result with the search, which reads the stored file.
final class EditingTests: TouchTestCase {
    private let old = "Maren Lindqvist"
    private let new = "Maren Lindqvest"
    private let greeting = "Dear members of the society,"

    // MARK: The whole way

    /// From the shelf: the document, Edit, the word, the letters, Done.
    func testATypoIsFixedInFourTouches() throws {
        try start(with: [Sample.invoice])
        see(book(Sample.invoice), "the shelf")
        let begin = Date()
        tap(book(Sample.invoice), "the document")
        tap(app.buttons["Edit"], "Edit")
        touchName()
        see(line, "the line")
        XCTAssertEqual(line.value as? String, old)
        app.typeText(deletes(3) + "est")
        XCTAssertEqual(line.value as? String, new, "the caret was where the finger was")
        finish()
        print(String(format: "MEASURED a typo fixed from the shelf in %.1f s, with the pauses of the test", -begin.timeIntervalSinceNow))

        expectToFind(new, butNot: old)
        goBack()
        tap(book(Sample.invoice), "the document")
        seeReader(Sample.invoice, pages: 1)
        expectToFind(new, butNot: old)
        restart()
        seeReader(Sample.invoice, pages: 1)
        expectToFind(new, butNot: old)
    }

    /// While reading: hold the word, Edit, type over it, Done.
    func testAWordIsReplacedWhileReading() throws {
        try start(with: [Sample.invoice], opening: Sample.invoice)
        seeReader(Sample.invoice, pages: 1)
        page(1, of: 1).coordinate(withNormalizedOffset: CGVector(dx: 196.0 / 595, dy: 216.0 / 842)).press(forDuration: 0.8)
        XCTAssertTrue(app.buttons["Library"].exists, "Holding isn't a tap")
        let edit = app.menuItems["Edit"].firstMatch.exists ? app.menuItems["Edit"].firstMatch : app.buttons.matching(identifier: "Edit").element(boundBy: 1)
        tap(app.menuItems["Edit"].waitForExistence(timeout: 5) ? app.menuItems["Edit"].firstMatch : edit, "Edit in the menu")
        see(line, "the line")
        app.typeText("Holm")
        wait("the word is replaced") { self.line.value as? String == "Maren Holm" }
        finish()
        expectToFind("Maren Holm", butNot: old)
    }

    func testDoubleTapSelectsAWord() throws {
        try openLetter(greeting, at: CGVector(dx: 204.0 / 595, dy: 196.0 / 842))
        // In the middle of "members".
        line.coordinate(withNormalizedOffset: CGVector(dx: 0.36, dy: 0.5)).doubleTap()
        app.typeText("friends")
        wait("the word is replaced") { self.line.value as? String == "Dear friends of the society," }
        finish()
        expectToFind("Dear friends of the society,", butNot: greeting)
    }

    func testTheNextLineOpensWithoutClosingTheKeyboard() throws {
        try openLetter(greeting, at: CGVector(dx: 204.0 / 595, dy: 196.0 / 842))
        app.typeText(deletes(1) + ".")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.exists)
        // The line below it is twice its height away.
        line.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 2.2)).tap()
        wait("the next line") { (self.line.value as? String)?.hasPrefix("the autumn meeting") == true }
        XCTAssertTrue(keyboard.exists)
        finish()
        XCTAssertTrue(app.buttons["Undo"].exists, "the first line was stored")
        expectToFind("Dear members of the society.", butNot: greeting)
    }

    func testPuttingTheLineBackLeavesTheDocumentAlone() throws {
        try openInvoice()
        touchName()
        see(line, "the line")
        app.typeText(" and company")
        tap(app.buttons["Font"], "the label")
        tap(app.buttons["Put the line back"], "Put the line back")
        wait("the line is as it was") { self.line.value as? String == self.old }
        tap(app.buttons["Bring my change back"], "Bring my change back")
        wait("the words are back") { self.line.value as? String == self.old + " and company" }
        tap(app.buttons["Put the line back"], "Put the line back")
        finish()
        XCTAssertFalse(app.buttons["Undo"].exists)
        expectToFind(old, butNot: "and company")
    }

    func testTouchingBesideTheLineMeansDone() throws {
        try openInvoice()
        touchName()
        see(line, "the line")
        app.typeText(deletes(3) + "est")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.1)).tap()
        seeEditingEnd()
        expectToFind(new, butNot: old)
    }

    // MARK: Letters

    func testAMissingLetterWaitsForAChoice() throws {
        try openLetter(greeting, at: CGVector(dx: 204.0 / 595, dy: 196.0 / 842))
        app.typeText(deletes(greeting.count) + "Dear Quiet members,")
        let question = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Font' AND value CONTAINS '“Q” isn' AND value CONTAINS 'Choose a match'")).firstMatch
        see(question, "what is missing")
        tap(done, "Done")
        see(question, "the question, still there")

        let closest = app.buttons["Instrument Serif Regular"]
        tap(closest, "the closest font")
        see(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Font' AND value CONTAINS '“Q” from '")).firstMatch, "which font draws the letter")
        finish()
        expectToFind("Dear Quiet members,", butNot: greeting)
    }

    func testLetterTheFontLacksIsNamedAndNotApplied() throws {
        try openInvoice()
        touchName()
        see(line, "the line")
        app.typeText(" Ж")
        let question = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Font' AND value CONTAINS '“Ж” isn'")).firstMatch
        see(question, "the letter's name")
        tap(done, "Done")
        see(question, "the question, still there")
        XCTAssertTrue(line.exists, "A missing letter can't be applied")
        tap(question, "the label")
        tap(app.buttons["Put the line back"], "Put the line back")
        finish()
        XCTAssertFalse(app.buttons["Undo"].exists, "nothing was stored")
        expectToFind(old, butNot: "Ж")
    }

    func testALetterNobodyHasIsRefused() throws {
        try openInvoice()
        touchName()
        see(line, "the line")
        app.typeText(" שלום")
        see(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Font' AND value CONTAINS 'be added yet'")).firstMatch, "what is missing")
        tap(done, "Done")
        XCTAssertTrue(line.exists, "It can't be put on the page")
        app.typeText(deletes(5))
        finish()
        expectToFind(old, butNot: "שלום")
    }

    // MARK: Consequences and refusals

    func testAsksBeforeCoveringSomething() throws {
        try openLetter("Seats 24", at: CGVector(dx: 127.0 / 595, dy: 436.0 / 842))
        app.typeText(" and more")
        see(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'runs over something else'")).firstMatch, "the consequence, before anything happens")
        tap(done, "Done")
        XCTAssertTrue(line.exists, "nothing happens without an answer")
        tap(app.buttons["Apply anyway"], "Apply anyway")
        seeEditingEnd()
        expectToFind("24 and more", butNot: "24 and morex")
    }

    func testAPictureSaysWhyItStays() throws {
        try start(with: [Sample.letter], opening: Sample.letter)
        seeReader(Sample.letter, pages: 3)
        tap(app.buttons["Edit"], "Edit")
        app.swipeUp()
        wait("the picture is on the screen") { self.page(2, of: 3).exists && self.page(2, of: 3).frame.minY < self.app.frame.midY }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap()
        see(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'This page is a picture'")).firstMatch, "the reason")
        XCTAssertFalse(line.exists)
    }

    // MARK: The way back

    func testUndoRedoAndHistoryOutliveTheDocument() throws {
        try openInvoice()
        touchName()
        see(line, "the line")
        app.typeText(deletes(3) + "est\n")
        seeEditingEnd()
        restart()
        seeReader(Sample.invoice, pages: 1)
        tap(app.buttons["Edit"], "Edit")
        tap(app.buttons["Undo"], "Undo")
        wait("nothing is left to undo") { !self.app.buttons["Undo"].exists && self.app.buttons["Redo"].exists }
        expectToFind(old, butNot: new)
        tap(app.buttons["Edit"], "Edit")
        tap(app.buttons["Redo"], "Redo")
        wait("nothing is left to redo") { self.app.buttons["Undo"].exists && !self.app.buttons["Redo"].exists }
        expectToFind(new, butNot: old)

        tap(app.buttons["Edit"], "Edit")
        tap(app.buttons["More"], "More")
        tap(app.buttons["Earlier versions"], "Earlier versions")
        tap(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'original'")).firstMatch, "the original")
        tap(app.buttons["Restore this version"], "Restore")
        wait("the reader is back") { self.app.buttons["Undo"].exists && self.app.buttons["Undo"].isHittable }
        expectToFind(old, butNot: new)
    }

    // MARK: Interruptions

    func testAnUnfinishedLineComesBack() throws {
        try openInvoice()
        touchName()
        see(line, "the line")
        app.typeText(deletes(3) + "es")
        XCUIDevice.shared.press(.home)
        wait("the app is in the background") { self.app.state != .runningForeground }
        restart()
        see(line, "the line, open again")
        XCTAssertEqual(line.value as? String, "Maren Lindqves")
        app.typeText("t\n")
        seeEditingEnd()
        expectToFind(new, butNot: old)
    }

    func testTurningThePhoneKeepsTheLine() throws {
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        try openInvoice()
        touchName()
        see(line, "the line")
        app.typeText(deletes(3))
        XCUIDevice.shared.orientation = .landscapeLeft
        wait("the phone lies on its side") { self.app.frame.width > self.app.frame.height }
        app.typeText("est")
        XCTAssertEqual(line.value as? String, new)
        XCUIDevice.shared.orientation = .portrait
        wait("the phone stands") { self.app.frame.width < self.app.frame.height }
        finish()
        expectToFind(new, butNot: old)
    }

    // MARK: Doing

    private var line: XCUIElement { app.textViews["Line"] }

    private func deletes(_ count: Int) -> String { String(repeating: XCUIKeyboardKey.delete.rawValue, count: count) }

    private func openInvoice() throws {
        try start(with: [Sample.invoice], opening: Sample.invoice)
        seeReader(Sample.invoice, pages: 1)
        tap(app.buttons["Edit"], "Edit")
    }

    private func openLetter(_ text: String, at place: CGVector) throws {
        try start(with: [Sample.letter], opening: Sample.letter)
        seeReader(Sample.letter, pages: 3)
        tap(app.buttons["Edit"], "Edit")
        tap(page(1, of: 3), at: place, text)
        see(line, "the line")
        XCTAssertEqual(line.value as? String, text)
    }

    /// Touches the end of the customer's name.
    private func touchName(file: StaticString = #filePath, line: UInt = #line) {
        tap(page(1, of: 1), at: CGVector(dx: 224.0 / 595, dy: 216.0 / 842), "the name on the page", file: file, line: line)
    }

    /// The return key of the keyboard has nearly the same name.
    private var done: XCUIElement { app.buttons.matching(NSPredicate(format: "label == 'Done' AND identifier != 'Done'")).firstMatch }

    private func finish(file: StaticString = #filePath, line: UInt = #line) {
        tap(done, "Done", file: file, line: line)
        seeEditingEnd(file: file, line: line)
    }

    private func seeEditingEnd(file: StaticString = #filePath, line: UInt = #line) {
        wait("the line is part of the page again", file: file, line: line) { !self.line.exists && self.app.buttons["Library"].exists }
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
