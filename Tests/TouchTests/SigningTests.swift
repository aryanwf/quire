import XCTest

/// Signing by hand. `-signature-keys` stands in for the Keychain and Face ID, see SimulatorSignatureKeys.
final class SigningTests: TouchTestCase {
    /// Free paper on the invoice.
    private let free = CGVector(dx: 0.4, dy: 0.66)

    // MARK: The first time

    func testTheFirstSignatureIsDrawnAndStandsWhereTheTapWas() throws {
        try openInvoice()
        see(app.staticTexts["Tap where you want to sign"], "the hint")
        tapPage(free)
        see(paper, "the pad")
        staysOpen(paper, "the pad")
        XCTAssertFalse(app.buttons["Done"].isEnabled, "There is nothing yet")
        write()
        tap(app.buttons["Done"], "Done")
        see(signature, "the signature")
        wait("the pad is gone") { !self.paper.exists }
        XCTAssertTrue(isAt(free), "\(signature.frame)")
        see(app.staticTexts["This is a picture of a signature, not a certified digital one."], "what it is")
        see(app.descendants(matching: .any)["Bottom right corner"].firstMatch, "its handles")
        see(turnHandle, "the handle for turning")
        XCTAssertFalse(app.staticTexts["Tap where you want to sign"].exists)

        // The next one needs no pad, and nobody is asked.
        tap(app.buttons["Done"], "Done")
        let second = CGVector(dx: 0.4, dy: 0.5)
        tapPage(second)
        wait("two signatures") { self.signatures.count == 2 }
        XCTAssertFalse(paper.exists)
    }

    func testClearingAndCancellingThePadPlaceNothing() throws {
        try openInvoice()
        tapPage(free)
        see(paper, "the pad")
        let height = paper.frame
        write()
        XCTAssertEqual(paper.frame, height, "The paper doesn't move while it is written on")
        wait("the strokes are counted") { self.paper.value as? String == "2 strokes" }
        tap(app.buttons["Clear"], "Clear")
        wait("the paper is empty") { self.paper.value as? String == "Empty" && !self.app.buttons["Done"].isEnabled }
        write()
        tap(app.buttons["Cancel"], "Cancel")
        wait("the pad is gone") { !self.paper.exists }
        XCTAssertEqual(signatures.count, 0)
    }

    func testAPulledSheetStaysWhileDrawing() throws {
        try openInvoice()
        tapPage(free)
        see(paper, "the pad")
        let before = paper.frame
        // Downwards, which would close another sheet.
        stroke(from: CGVector(dx: 0.5, dy: 0.1), to: CGVector(dx: 0.5, dy: 0.95))
        wait("the line is there") { self.paper.exists && self.paper.value as? String == "1 stroke" }
        XCTAssertEqual(paper.frame, before)
    }

    // MARK: Typing

    func testATypedSignature() throws {
        try openInvoice()
        tapPage(free)
        tap(app.buttons["Type"], "Type")
        see(nameField, "the field")
        staysOpen(nameField, "the field")
        nameField.typeText("Maren Lindqvist")
        let other = app.buttons["Handwriting 2"]
        wait("the name in both fonts") { other.isEnabled && self.app.buttons["pad Done"].isEnabled }
        tap(other, "the second one")
        wait("it is chosen") { other.isSelected }
        tap(app.buttons["pad Done"], "Done")
        see(signature, "the signature")
        XCTAssertTrue(isAt(free), "\(signature.frame)")
    }

    func testLettersThatAreMissingAreNamed() throws {
        try openInvoice(arguments: ["-screenshot", "sign-missing"])
        see(app.staticTexts["This handwriting has no “М”."].firstMatch, "the letter")
        XCTAssertFalse(app.buttons["Done"].isEnabled)
    }

    // MARK: A photo

    func testAPhoto() throws {
        try openInvoice(arguments: ["-screenshot", "sign-found"])
        let cut = app.descendants(matching: .any)["signature from photo"].firstMatch
        see(cut, "the signature without its paper")
        staysOpen(cut, "the signature")
        tap(app.buttons["Another picture"], "Another picture")
        let choose = app.buttons["Choose a picture"]
        tap(choose, "Choose a picture")
        let cancel = app.buttons["Cancel"].firstMatch
        see(cancel, "the picture picker")
        staysOpen(cancel, "the picture picker")
    }

    func testAPhotoThatIsNotClear() throws {
        try openInvoice(arguments: ["-screenshot", "sign-unclear"])
        let advice = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'The signature isn' OR label BEGINSWITH 'There'")).firstMatch
        see(advice, "the advice")
        XCTAssertTrue(app.buttons["Choose a picture"].exists)
        XCTAssertFalse(app.buttons["Done"].isEnabled)
    }

    // MARK: On the page

    func testASignatureIsMovedTurnedUndoneAndDeleted() throws {
        try openInvoice()
        placeDrawn()
        let first = signature.frame
        let start = signature.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 30, dy: -70)), withVelocity: .slow, thenHoldForDuration: 0.2)
        wait("it is further up") { abs(self.signature.frame.minY - first.minY + 70) < 14 && abs(self.signature.frame.width - first.width) < 3 }
        let moved = signature.frame

        see(turnHandle, "the handle for turning")
        XCTAssertEqual(turnHandle.value as? String, "Straight")
        let knob = turnHandle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        knob.press(forDuration: 0.1, thenDragTo: knob.withOffset(CGVector(dx: 60, dy: -10)), withVelocity: .slow, thenHoldForDuration: 0.2)
        wait("it is turned") { self.signature.frame.height > moved.height + 15 && (self.turnHandle.value as? String)?.hasSuffix("to the left") == true }

        tap(app.buttons["Done"], "Done")
        tap(app.buttons["Undo"], "Undo")
        wait("it is straight") { abs(self.signature.frame.height - moved.height) < 3 }
        tap(app.buttons["Undo"], "Undo")
        wait("it is where it was placed") { abs(self.signature.frame.minY - first.minY) < 3 }
        for _ in 0..<2 { tap(app.buttons["Redo"], "Redo") }
        wait("it is turned again") { self.signature.frame.height > moved.height + 15 }

        // A tap on it selects it, and places nothing.
        tap(signature, "the signature")
        tap(app.buttons["Delete"], "Delete")
        wait("it is gone") { self.signatures.count == 0 }
        tap(app.buttons["Undo"], "Undo")
        see(signature, "the signature again")
    }

    func testASignatureIsThereAfterReopening() throws {
        try openInvoice()
        placeDrawn()
        let placed = signature.frame
        let corner = app.descendants(matching: .any)["Bottom right corner"].firstMatch
        see(corner, "the handles")
        let knob = corner.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        knob.press(forDuration: 0.1, thenDragTo: knob.withOffset(CGVector(dx: 50, dy: 20)), withVelocity: .slow, thenHoldForDuration: 0.2)
        wait("it is larger") { self.signature.frame.width > placed.width + 25 }
        let frame = signature.frame
        XCTAssertEqual(frame.width / frame.height, placed.width / placed.height, accuracy: 0.15 * placed.width / placed.height, "its shape")
        tap(app.buttons["Done"], "Done")
        restart()
        seeReader(Sample.invoice, pages: 1)
        see(signature, "the signature")
        XCTAssertEqual(signature.frame.midX, frame.midX, accuracy: 4)
        XCTAssertEqual(signature.frame.width, frame.width, accuracy: 4)
        tap(app.buttons["Sign"], "Sign")
        // It was never kept, so a new one is needed.
        tapPage(CGVector(dx: 0.4, dy: 0.5))
        see(paper, "the pad")
    }

    func testInitialsAndTheDate() throws {
        try openInvoice()
        tap(app.buttons["Date"], "Date")
        tapPage(free)
        let date = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'mark stamp' AND label MATCHES 'Stamp: .*[0-9].*'")).firstMatch
        see(date, "the date")
        XCTAssertFalse(paper.exists)
        tap(app.buttons["Done"], "Done")
        tap(app.buttons["Initials"], "Initials")
        tapPage(CGVector(dx: 0.4, dy: 0.5))
        see(paper, "the pad")
        write()
        tap(app.buttons["Done"], "Done")
        see(app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'mark stamp' AND label == 'Stamp: Initials'")).firstMatch, "the initials")
    }

    func testASignedDocumentAsksFirst() throws {
        try start(with: ["Agreement"], opening: "Agreement", arguments: ["-signature-keys", "open"])
        seeReader("Agreement", pages: 1)
        tap(app.buttons["Sign"], "Sign")
        tap(app.buttons["Date"], "Date")
        tapPage(free)
        see(app.staticTexts["Signing here makes the digital signature invalid."], "the question")
        XCTAssertTrue(app.buttons["Sign anyway"].exists)
        tap(app.buttons["Cancel"], "Cancel")
        wait("nothing was placed") { self.app.descendants(matching: .any).matching(identifier: "mark stamp").count == 0 }
    }

    // MARK: Saved ones

    func testAKeptSignatureIsOpenedTheNextTime() throws {
        try openInvoice()
        keepOne()
        reopen(keys: "open")
        tapPage(CGVector(dx: 0.4, dy: 0.5))
        wait("another signature, without the pad") { self.signatures.count == 2 }
        XCTAssertFalse(paper.exists)
        tap(app.buttons["Done"], "Done")

        tap(app.buttons["Change"], "Change")
        let saved = app.buttons["Signature"].firstMatch
        see(app.buttons["New signature"], "the saved ones")
        staysOpen(app.buttons["New signature"], "the saved ones")
        XCTAssertTrue(saved.exists)
        tap(app.buttons["Remove"], "Remove")
        let question = app.staticTexts["Remove this signature?"]
        see(question, "the question")
        staysOpen(question, "the question")
        app.buttons.matching(NSPredicate(format: "label == 'Remove'")).allElementsBoundByIndex.last { $0.isHittable }?.tap()
        wait("it is removed") { !self.app.buttons["Remove"].exists }
        XCTAssertEqual(signatures.count, 2, "The document stays as it is")
    }

    /// Nothing is placed and nothing is lost. The place is kept for a new one.
    func testCancellingLeavesTheWayToDrawANewOne() throws {
        try openInvoice()
        keepOne()
        reopen(keys: "cancel")
        let other = CGVector(dx: 0.4, dy: 0.5)
        tapPage(other)
        see(app.buttons["Try again"], "the way to try again")
        XCTAssertEqual(signatures.count, 1)
        tap(app.buttons["Try again"], "Try again")
        see(app.buttons["Draw new"], "the same answer")
        tap(app.buttons["Draw new"], "Draw new")
        see(paper, "the pad")
        write()
        tap(app.buttons["Done"], "Done")
        wait("the new one stands where the tap was") { self.signatures.count == 2 && self.signatures.allElementsBoundByIndex.contains { self.isAt(other, $0) } }
    }

    func testThePlainQuestion() throws {
        try openInvoice(keys: "ask")
        keepOne()
        reopen(keys: "ask")
        tapPage(CGVector(dx: 0.4, dy: 0.5))
        let question = app.alerts["Use your saved signature?"]
        see(question, "the question")
        staysOpen(question, "the question")
        question.buttons["Cancel"].tap()
        see(app.buttons["Try again"], "the way to try again")
        XCTAssertEqual(signatures.count, 1)
        tap(app.buttons["Try again"], "Try again")
        see(question, "the question again")
        question.buttons["Use"].tap()
        wait("the signature stands there") { self.signatures.count == 2 }
        // Only once as long as the app stays in front.
        tap(app.buttons["Done"], "Done")
        tapPage(CGVector(dx: 0.4, dy: 0.35))
        wait("another one") { self.signatures.count == 3 }
        XCTAssertFalse(question.exists)
        tap(app.buttons["Done"], "Done")
        XCUIDevice.shared.press(.home)
        app.activate()
        tapPage(CGVector(dx: 0.7, dy: 0.5))
        see(question, "the question after the app was left")
    }

    func testALockedOneThatCannotBeOpenedNow() throws {
        try openInvoice()
        keepOne()
        reopen(keys: "passcode")
        tapPage(CGVector(dx: 0.4, dy: 0.5))
        see(app.staticTexts["Set a passcode on this iPhone again to open it."], "why not")
        XCTAssertEqual(signatures.count, 1)
        XCTAssertFalse(app.alerts.firstMatch.exists, "A question would be of no use")
        reopen(keys: "open")
        tapPage(CGVector(dx: 0.4, dy: 0.5))
        wait("nothing was lost") { self.signatures.count == 2 }
    }

    /// Saved while nothing could be locked. Now it can, and the list offers it.
    func testSignaturesWithoutALockCanGetOne() throws {
        try openInvoice(keys: "ask")
        keepOne()
        for (keys, answer) in [("unsure", "Your iPhone couldn't confirm that it's you, so your signatures stay locked."), ("open", "Locked.")] {
            reopen(keys: keys)
            tap(app.buttons["Change"], "Change")
            let question = app.alerts["Use your saved signature?"]
            see(question, "the question")
            question.buttons["Use"].tap()
            see(app.staticTexts["These aren't locked yet."], "the offer")
            staysOpen(app.buttons["Lock them"], "the offer")
            tap(app.buttons["Lock them"], "Lock them")
            see(app.staticTexts[answer], "what came of it")
            XCTAssertEqual(app.buttons["Lock them"].exists, keys == "unsure")
        }
        reopen(keys: "open")
        tap(app.buttons["Change"], "Change")
        see(app.buttons["New signature"], "the list, without our own question")
        XCTAssertFalse(app.buttons["Lock them"].waitForExistence(timeout: 2))
    }

    func testWhereNothingCanBeKeptSigningStillWorks() throws {
        try openInvoice(keys: "broken")
        tapPage(free)
        see(paper, "the pad")
        XCTAssertFalse(app.switches["Keep for next time"].isEnabled)
        write()
        tap(app.buttons["Done"], "Done")
        see(signature, "the signature")
    }

    func testSettingsRemoveAll() throws {
        try openInvoice()
        keepOne()
        goBack()
        tap(app.buttons["Settings"], "Settings")
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Saved signatures'")).firstMatch
        see(row, "the row")
        tap(app.buttons["Remove all"], "Remove all")
        let question = app.staticTexts["Remove all saved signatures?"]
        see(question, "the question")
        staysOpen(question, "the question")
        app.buttons.matching(NSPredicate(format: "label == 'Remove all'")).allElementsBoundByIndex.last { $0.isHittable }?.tap()
        wait("the row is gone") { !row.exists }
    }

    // MARK: Doing

    private var paper: XCUIElement { app.descendants(matching: .any)["signature paper"].firstMatch }
    private var nameField: XCUIElement { app.textFields["signature name"].firstMatch }
    private var turnHandle: XCUIElement { app.descendants(matching: .any)["turn"].firstMatch }
    private var signatures: XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'mark stamp' AND label == 'Stamp: Signature'"))
    }
    private var signature: XCUIElement { signatures.firstMatch }

    private func openInvoice(keys: String = "open", arguments: [String] = []) throws {
        try start(with: [Sample.invoice], opening: Sample.invoice, arguments: ["-signature-keys", keys] + arguments)
        if arguments.isEmpty {
            seeReader(Sample.invoice, pages: 1)
            tap(app.buttons["Sign"], "Sign")
        }
    }

    /// Ends the app and starts it again with other answers.
    private func reopen(keys: String) {
        // Whatever was placed is on its way to the file.
        app.terminate()
        app.launchArguments = ["-signature-keys", keys]
        app.launch()
        seeReader(Sample.invoice, pages: 1)
        see(signature, "the first signature")
        tap(app.buttons["Sign"], "Sign")
    }

    private func tapPage(_ place: CGVector) { tap(page(1, of: 1), at: place, "the page") }

    /// Two strokes on the pad.
    private func write() {
        stroke(from: CGVector(dx: 0.2, dy: 0.6), to: CGVector(dx: 0.75, dy: 0.35))
        stroke(from: CGVector(dx: 0.25, dy: 0.35), to: CGVector(dx: 0.7, dy: 0.6))
    }

    private func stroke(from start: CGVector, to end: CGVector) {
        paper.coordinate(withNormalizedOffset: start).press(forDuration: 0.05, thenDragTo: paper.coordinate(withNormalizedOffset: end))
    }

    private func placeDrawn() {
        tapPage(free)
        see(paper, "the pad")
        write()
        tap(app.buttons["Done"], "Done")
        see(signature, "the signature")
        wait("the pad is gone") { !self.paper.exists }
    }

    private func keepOne() {
        tapPage(free)
        see(paper, "the pad")
        write()
        let keep = app.switches["Keep for next time"]
        see(keep, "the switch")
        // The switch itself is at its right end.
        tap(keep, at: CGVector(dx: 0.93, dy: 0.5), "the switch")
        wait("it is on") { keep.value as? String == "1" }
        see(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'so anyone who'")).firstMatch, "what protects it")
        tap(app.buttons["Done"], "Done")
        see(signature, "the signature")
        wait("the pad is gone") { !self.paper.exists }
        tap(app.buttons["Done"], "Done")
    }

    /// Once, something on the screen closed the sheets that came up over it.
    private func staysOpen(_ element: XCUIElement, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 5))
        XCTAssertTrue(element.exists, "\(what) closed by itself", file: file, line: line)
    }

    private func isAt(_ place: CGVector, _ element: XCUIElement? = nil) -> Bool {
        let sheet = page(1, of: 1).frame, frame = (element ?? signature).frame
        return abs(frame.midX - sheet.minX - sheet.width * place.dx) < 6 && abs(frame.midY - sheet.minY - sheet.height * place.dy) < 6
    }
}
