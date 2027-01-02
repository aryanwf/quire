import XCTest

/// Filling in a form on the page. "Membership Form" is made by scripts/qa/sample_library.py.
final class FillingInTests: TouchTestCase {
    private let form = "Membership Form"

    // MARK: Typing

    func testAFieldIsTypedInAndKept() throws {
        try openForm()
        tapField("person.first")
        see(typing, "the keyboard is in the field")
        staysOpen(typing, "the field")
        app.typeText("Maren")
        XCTAssertEqual(typing.value as? String, "Maren")
        tap(bar("Done"), "Done")
        wait("the field is closed") { !self.typing.exists }
        seeValue("person.first", "Maren, required")
        reopen()
        seeValue("person.first", "Maren, required")
    }

    func testNextAndPreviousGoThroughTheForm() throws {
        try openForm()
        tapField("person.first")
        see(typing, "the field")
        app.typeText("Maren")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.exists)
        tap(bar("Next"), "Next")
        wait("the next field") { self.typing.exists && (self.typing.value as? String ?? "").isEmpty && self.fieldName == "Last name" }
        XCTAssertTrue(keyboard.exists, "The keyboard stays")
        // Return does the same.
        app.typeText("Lindqvist\n")
        wait("the cells") { self.fieldName == "Member code" }
        XCTAssertTrue(keyboard.exists)
        tap(bar("Previous"), "Previous")
        wait("back in the field before") { self.typing.value as? String == "Lindqvist" }
        tap(bar("Done"), "Done")
        seeValue("person.first", "Maren, required")
        seeValue("person.last", "Lindqvist, required")
        reopen()
        seeValue("person.first", "Maren, required")
        seeValue("person.last", "Lindqvist, required")
    }

    func testNextGoesToAnotherPage() throws {
        try openForm()
        tapField("notes")
        see(typing, "the field")
        app.typeText("One\nTwo")
        XCTAssertEqual(typing.value as? String, "One\nTwo", "Return begins a new line here")
        tap(bar("Next"), "Next")
        wait("the field on page 2") { self.fieldName == "Reference" }
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        app.typeText("2027-14")
        tap(bar("Done"), "Done")
        seeValue("reference", "2027-14")
    }

    func testCellsHoldOnlyWhatFits() throws {
        try openForm()
        tapField("code")
        see(typing, "the cells")
        app.typeText("12345678")
        XCTAssertEqual(typing.value as? String, "123456")
        see(app.staticTexts["There is room for 6 letters."], "why not more")
        tap(bar("Done"), "Done")
        seeValue("code", "123456, 6 of 6 letters")
        reopen()
        seeValue("code", "123456, 6 of 6 letters")
    }

    func testAMissingLetterIsNamed() throws {
        try openForm()
        tapField("person.first")
        see(typing, "the field")
        app.typeText("Ж")
        let sentence = app.staticTexts["“Ж” isn't in the font of this field."]
        see(sentence, "the letter")
        see(app.buttons["Import font"], "the way to another font")
        staysOpen(sentence, "the sentence")
        tap(bar("Done"), "Done")
        XCTAssertTrue(typing.exists, "It can't be stored like this")
        tap(app.buttons["Put it back"], "Put it back")
        tap(bar("Done"), "Done")
        wait("the field is closed") { !self.typing.exists }
        seeValue("person.first", "empty, required")
    }

    // MARK: Ticking and choosing

    func testBoxesAreTickedWithOneTouch() throws {
        try openForm()
        tapField("rules")
        seeValue("rules", "checked")
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        tapField("pays month")
        seeValue("pays month", "selected")
        tapField("pays year")
        seeValue("pays year", "selected")
        seeValue("pays month", "not selected")
        reopen()
        seeValue("rules", "checked")
        seeValue("pays year", "selected")
        seeValue("pays month", "not selected")
    }

    func testADropDownOpensItsMenu() throws {
        try openForm()
        let field = frame(of: "country")
        tapField("country")
        let norway = app.buttons["Norway"]
        see(norway, "the menu")
        staysOpen(norway, "the menu")
        // At its field, and not in a corner of the screen.
        XCTAssertGreaterThan(norway.frame.maxX, field.minX + 40)
        XCTAssertLessThan(abs(norway.frame.midY - field.midY), 260)
        XCTAssertGreaterThan(norway.frame.minY, field.maxY - 20, "below the field")
        tap(norway, "Norway")
        wait("the menu is gone") { !norway.exists }
        seeValue("country", "Norway")
        tapField("country")
        wait("the present one is ticked") { self.app.buttons["Norway"].isSelected }
        tap(app.buttons["Clear"], "Clear")
        seeValue("country", "empty")
    }

    func testSeveralEntriesOfAList() throws {
        try openForm()
        tapField("interests")
        tap(app.buttons["Roses"], "Roses")
        tap(app.buttons["History"], "History")
        XCTAssertTrue(app.buttons["Bulbs"].exists, "The menu stays for several")
        // Beside it.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.12)).tap()
        seeValue("interests", "Roses, History")
        reopen()
        seeValue("interests", "Roses, History")
    }

    func testAnEntryOfOnesOwn() throws {
        try openForm()
        tapField("notes")
        see(typing, "the field")
        for _ in 0..<2 { tap(bar("Next"), "Next") }
        tap(app.buttons["Other…"], "Other…")
        see(typing, "the field")
        app.typeText("Dr")
        tap(bar("Done"), "Done")
        seeValue("address", "Dr")
    }

    // MARK: Going back

    func testUndoAndRedoWhileReading() throws {
        try openForm()
        XCTAssertFalse(app.buttons["Undo"].exists, "Nothing was filled in yet")
        tapField("rules")
        seeValue("rules", "checked")
        tap(app.buttons["Undo"], "Undo")
        seeValue("rules", "not checked")
        tap(app.buttons["Redo"], "Redo")
        seeValue("rules", "checked")
    }

    // MARK: The app ends

    func testWhatWasBeingTypedIsThereAgain() throws {
        try openForm()
        tapField("person.first")
        see(typing, "the field")
        app.typeText("Mar")
        // Nobody says goodbye to the app.
        app.terminate()
        app.launchArguments = []
        app.launch()
        wait("the field is open with what was typed") { self.typing.exists && self.typing.value as? String == "Mar" }
        staysOpen(typing, "the field")
        app.typeText("en")
        tap(bar("Done"), "Done")
        seeValue("person.first", "Maren, required")
    }

    func testClosingStoresTheOpenField() throws {
        try openForm()
        tapField("person.first")
        see(typing, "the field")
        app.typeText("Maren")
        tap(bar("Next"), "Next")
        app.typeText("Lindqvist")
        tap(bar("Done"), "Done")
        // At once, while it is still being stored.
        goBack()
        tap(book(form), "the document")
        seeReader(form, pages: 2)
        seeValue("person.last", "Lindqvist, required")
        seeValue("person.first", "Maren, required")
    }

    // MARK: Signing

    func testASignatureGoesIntoItsField() throws {
        try openForm(arguments: ["-signature-keys", "open"])
        tapField("signature")
        let sentence = app.staticTexts["This field is for a digital signature. Sign can put a drawn one here."]
        see(sentence, "what the field is for")
        staysOpen(sentence, "the sentence")
        tap(app.buttons["Sign"], "Sign")
        // Fields can be filled in here, too.
        tapField("rules")
        seeValue("rules", "checked")
        tapField("signature")
        let paper = app.descendants(matching: .any)["signature paper"].firstMatch
        see(paper, "the pad")
        for (start, end) in [(CGVector(dx: 0.2, dy: 0.6), CGVector(dx: 0.75, dy: 0.35)), (CGVector(dx: 0.25, dy: 0.35), CGVector(dx: 0.7, dy: 0.6))] {
            paper.coordinate(withNormalizedOffset: start).press(forDuration: 0.05, thenDragTo: paper.coordinate(withNormalizedOffset: end))
        }
        tap(app.buttons["Done"], "Done")
        let signature = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'mark stamp' AND label == 'Stamp: Signature'")).firstMatch
        see(signature, "the signature")
        let box = frame(of: "signature")
        XCTAssertTrue(box.insetBy(dx: -4, dy: -4).contains(signature.frame), "\(signature.frame) in \(box)")
    }

    func testASignedFormAsksOnce() throws {
        try start(with: ["Signed Form"], opening: "Signed Form")
        seeReader("Signed Form", pages: 2)
        tapField("person.first")
        let question = app.staticTexts["Filling this in makes the digital signature invalid."]
        see(question, "the question")
        staysOpen(question, "the question")
        XCTAssertFalse(typing.exists)
        tap(app.buttons["Fill in anyway"], "Fill in anyway")
        see(typing, "the field")
        app.typeText("Maren")
        tap(bar("Done"), "Done")
        seeValue("person.first", "Maren, required")
        tapField("rules")
        seeValue("rules", "checked")
        XCTAssertFalse(question.exists, "Asked only once")
    }

    // MARK: Where nothing can be filled in

    func testADocumentWithoutFieldsShowsNothing() throws {
        try start(with: [Sample.invoice], opening: Sample.invoice)
        seeReader(Sample.invoice, pages: 1)
        XCTAssertEqual(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'field '")).count, 0)
        tap(page(1, of: 1), at: CGVector(dx: 0.5, dy: 0.6), "the page")
        wait("the controls are hidden, as before") { !self.app.buttons["Export"].exists }
    }

    func testARestrictedFormSaysWhy() throws {
        try start(with: ["Restricted Form"], opening: "Restricted Form")
        seeReader("Restricted Form", pages: 2)
        tapField("person.first")
        let sentence = app.staticTexts["The author of this file doesn't allow filling in the form."]
        see(sentence, "why not")
        staysOpen(sentence, "the sentence")
        XCTAssertFalse(typing.exists)
        tap(app.buttons["Enter the owner password"], "Enter the owner password")
        let password = app.secureTextFields.firstMatch
        see(password, "the question for the password")
        staysOpen(password, "the question for the password")
    }

    func testAFormForAdobeOnlySaysSoOnce() throws {
        try start(with: ["Adobe Form"], opening: "Adobe Form")
        let sentence = app.staticTexts["Only Adobe's programs can show and fill in this form."]
        see(sentence, "the explanation")
        staysOpen(sentence, "the explanation")
        tap(app.buttons["OK"], "OK")
        restart()
        seeReader("Adobe Form", pages: 1)
        XCTAssertFalse(sentence.waitForExistence(timeout: 3))
    }

    func testEmptyPaperStillHidesTheControls() throws {
        try openForm()
        tap(page(1, of: 2), at: CGVector(dx: 0.5, dy: 0.79), "free paper")
        wait("the controls are hidden") { !self.app.buttons["Export"].exists }
    }

    // MARK: Doing

    private var typing: XCUIElement { app.descendants(matching: .any)["typing"].firstMatch }
    private var fieldName: String { app.staticTexts["field name"].firstMatch.label }

    /// Above the keyboard, which has keys with the same names.
    private func bar(_ word: String) -> XCUIElement { app.buttons["bar \(word)"] }

    private func field(_ name: String) -> XCUIElement { app.descendants(matching: .any)["field \(name)"].firstMatch }

    private func openForm(arguments: [String] = []) throws {
        try start(with: [form], opening: form, arguments: arguments)
        seeReader(form, pages: 2)
        see(field("person.first"), "the fields")
    }

    /// Everything is read from the file again.
    private func reopen() {
        restart()
        seeReader(form, pages: 2)
        see(field("person.first"), "the fields")
    }

    private func frame(of name: String) -> CGRect { field(name).frame }

    private func tapField(_ name: String) {
        see(field(name), name)
        // A real touch on the page, where the field is.
        var last = CGRect.null
        wait("\(name) lies still") {
            defer { last = self.frame(of: name) }
            return self.frame(of: name) == last
        }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: last.midX, dy: last.midY)).tap()
    }

    private func seeValue(_ name: String, _ value: String, file: StaticString = #filePath, line: UInt = #line) {
        wait("\(name) is \(value)", file: file, line: line) { self.field(name).exists && self.field(name).value as? String == value }
    }

    /// Once, something on the screen closed what came up over it.
    private func staysOpen(_ element: XCUIElement, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 5))
        XCTAssertTrue(element.exists, "\(what) closed by itself", file: file, line: line)
    }
}
