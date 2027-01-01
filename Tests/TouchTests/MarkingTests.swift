import XCTest

/// Marking by hand. The marks are found again as the elements that VoiceOver reads, which come from the file once it was
/// opened again.
final class MarkingTests: TouchTestCase {
    private static let reviewed = "Reviewed Lease"
    /// Free paper on the invoice.
    private let free = CGVector(dx: 0.3, dy: 0.66)

    // MARK: Reading

    func testAWordIsHighlightedWhileReading() throws {
        try start(with: [Sample.invoice], opening: Sample.invoice)
        seeReader(Sample.invoice, pages: 1)
        holdName()
        tap(menuItem("Highlight"), "Highlight in the menu")
        let mark = self.mark("highlight", "Highlight, yellow: Lindqvist")
        see(mark, "the highlighted word")
        XCTAssertTrue(app.buttons["Contents"].exists, "Nothing else opened")

        restart()
        seeReader(Sample.invoice, pages: 1)
        see(mark, "the highlight after a restart")
        holdName()
        tap(menuItem("Remove highlight"), "Remove highlight in the menu")
        wait("the highlight is gone") { self.marks("highlight").count == 0 }
    }

    func testAMarkShowsItsMenuWhileReading() throws {
        try start(with: [Sample.invoice], opening: Sample.invoice)
        seeReader(Sample.invoice, pages: 1)
        holdName()
        tap(menuItem("Highlight"), "Highlight in the menu")
        let mark = self.mark("highlight", "Highlight, yellow: Lindqvist")
        tap(mark, "the highlight")
        tap(menuItem("Delete"), "Delete in the menu")
        wait("the highlight is gone") { self.marks("highlight").count == 0 }
        XCTAssertTrue(app.buttons["Library"].exists, "The tap was for the mark, not for the controls")
    }

    func testNotesByOthersAndLinksWhileReading() throws {
        try start(with: [Self.reviewed], opening: Self.reviewed)
        seeReader(Self.reviewed, pages: 2)
        let note = mark("note", "Note by Maren: Ask about the lease, 1 answer")
        tap(note, "the note")
        see(app.staticTexts["Maren, 1 answer"], "who wrote it")
        tap(app.buttons["Done"], "Done")
        wait("the note is closed") { !self.app.staticTexts["Maren, 1 answer"].exists }

        // The link lies below a highlight.
        page(1, of: 2).coordinate(withNormalizedOffset: CGVector(dx: 150.0 / 595, dy: 236.0 / 842)).tap()
        let question = app.alerts["Open this link?"]
        see(question, "the question about the link")
        question.buttons["Cancel"].tap()
    }

    // MARK: Drawing

    func testOneFingerDrawsAndTwoMoveThePages() throws {
        try openInvoice()
        draw(from: free, to: CGVector(dx: 0.6, dy: 0.7))
        see(drawing, "the stroke")
        XCTAssertEqual(marks("ink").count, 1)

        let sheet = page(1, of: 1), width = sheet.frame.width
        app.pinch(withScale: 2, velocity: 2)
        wait("the page is larger") { sheet.frame.width > width * 1.3 }
        app.pinch(withScale: 0.2, velocity: -2)
        wait("the page has its size back") { abs(sheet.frame.width - width) < 2 }
        XCTAssertEqual(marks("ink").count, 1, "Two fingers draw nothing")
        tap(app.buttons["Undo"], "Undo")
        wait("the stroke is gone") { self.marks("ink").count == 0 }
    }

    func testAStrokeSurvivesTheEndOfTheApp() throws {
        try openInvoice()
        draw(from: free, to: CGVector(dx: 0.6, dy: 0.7))
        app.terminate()
        restart()
        seeReader(Sample.invoice, pages: 1)
        see(drawing, "the stroke")
    }

    func testAStrokeIsStoredWhenTheReaderCloses() throws {
        try openInvoice()
        draw(from: free, to: CGVector(dx: 0.6, dy: 0.7))
        goBack()
        tap(book(Sample.invoice), "the document")
        seeReader(Sample.invoice, pages: 1)
        see(drawing, "the stroke")
    }

    func testALineIsMovedResizedAndRecoloured() throws {
        try openInvoice()
        tap(app.buttons["Shapes"], "Shapes")
        tap(app.buttons["Box"], "Box")
        draw(from: CGVector(dx: 0.25, dy: 0.6), to: CGVector(dx: 0.6, dy: 0.7))
        let box = mark("rectangle", "Box")
        see(box, "the box")
        let first = box.frame

        // On its edge.
        box.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.01)).tap()
        let corner = app.descendants(matching: .any)["Bottom right corner"].firstMatch
        see(corner, "the handles")
        drag(box, at: CGVector(dx: 0.5, dy: 0.5), by: CGVector(dx: 30, dy: 50))
        wait("the box is further down") { abs(box.frame.minY - first.minY - 50) < 12 && abs(box.frame.width - first.width) < 3 }
        let moved = box.frame
        drag(corner, at: CGVector(dx: 0.5, dy: 0.5), by: CGVector(dx: 40, dy: 30))
        wait("the box is larger") { box.frame.width > moved.width + 25 && box.frame.height > moved.height + 15 && abs(box.frame.minX - moved.minX) < 3 }
        tap(app.buttons["Blue"], "Blue")
        tap(app.buttons["Done"], "Done")
        wait("nothing is selected") { !corner.exists }
        let last = box.frame

        for _ in 0..<3 { tap(app.buttons["Undo"], "Undo") }
        wait("the box is where it was drawn") { self.isSame(box.frame, first) }
        for _ in 0..<3 { tap(app.buttons["Redo"], "Redo") }
        wait("the box is where it was moved") { self.isSame(box.frame, last) }
        restart()
        seeReader(Sample.invoice, pages: 1)
        see(box, "the box after a restart")
        XCTAssertTrue(isSame(box.frame, last), "\(box.frame) \(last)")
    }

    func testTheLastShapeIsReadyTheNextTime() throws {
        try openInvoice()
        tap(app.buttons["Shapes"], "Shapes")
        draw(from: CGVector(dx: 0.25, dy: 0.65), to: CGVector(dx: 0.7, dy: 0.655))
        let line = mark("line", "Line")
        see(line, "the line")
        XCTAssertLessThan(line.frame.height, 8, "Nearly level becomes level")
        tap(app.buttons["Read"], "Read")
        tap(app.buttons["Mark"], "Mark")
        draw(from: CGVector(dx: 0.25, dy: 0.72), to: CGVector(dx: 0.7, dy: 0.72))
        wait("another line") { self.marks("line").count == 2 }
    }

    func testTheHighlighterFollowsTheWords() throws {
        try openInvoice()
        tap(app.buttons["Highlight"], "Highlight")
        draw(from: CGVector(dx: 150.0 / 595, dy: 216.0 / 842), to: CGVector(dx: 210.0 / 595, dy: 216.0 / 842))
        see(mark("highlight", "Highlight, yellow: Maren Lindqvist"), "both words")
        // Where there are none it is a felt marker.
        draw(from: free, to: CGVector(dx: 0.7, dy: 0.665))
        see(mark("ink", "Marker, yellow"), "the marker")
    }

    func testTheEraserTakesWholeStrokesInOneStep() throws {
        try openInvoice()
        draw(from: CGVector(dx: 0.25, dy: 0.62), to: CGVector(dx: 0.7, dy: 0.62))
        draw(from: CGVector(dx: 0.25, dy: 0.72), to: CGVector(dx: 0.7, dy: 0.72))
        wait("the strokes are there") { self.marks("ink").count > 0 }
        tap(app.buttons["Erase"], "Erase")
        draw(from: CGVector(dx: 0.45, dy: 0.58), to: CGVector(dx: 0.45, dy: 0.76))
        wait("both are gone") { self.marks("ink").count == 0 }
        tap(app.buttons["Undo"], "Undo")
        wait("both are back") { self.marks("ink").count > 0 }
    }

    func testAStampIsPlacedAndDeleted() throws {
        try openInvoice()
        tap(app.buttons["Stamp"], "Stamp")
        tap(app.buttons["Approved"], "Approved")
        let stamp = mark("stamp", "Stamp: Approved")
        see(stamp, "the stamp")
        see(app.descendants(matching: .any)["Bottom right corner"].firstMatch, "its handles")
        tap(app.buttons["Done"], "Done")
        restart()
        seeReader(Sample.invoice, pages: 1)
        see(stamp, "the stamp after a restart")
        tap(app.buttons["Mark"], "Mark")
        tap(stamp, "the stamp")
        tap(app.buttons["Delete"], "Delete")
        wait("the stamp is gone") { !stamp.exists }
    }

    // MARK: Notes

    func testANoteIsWrittenReadChangedAndDeleted() throws {
        try openInvoice()
        tap(app.buttons["Note"], "Note")
        page(1, of: 1).coordinate(withNormalizedOffset: free).tap()
        see(words, "the paper")
        app.typeText("Ask Maren")
        tap(app.buttons["Done"], "Done")
        see(mark("note", "Note: Ask Maren"), "the note")

        restart()
        seeReader(Sample.invoice, pages: 1)
        tap(mark("note", "Note: Ask Maren"), "the note")
        see(words, "the paper")
        words.tap()
        app.typeText(" today")
        // Beside the paper, where it is done.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap()
        wait("the paper is gone") { !self.words.exists }
        let note = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'mark note' AND label CONTAINS 'today'")).firstMatch
        see(note, "the new words")
        tap(note, "the note")
        tap(app.buttons["Delete"], "Delete")
        wait("the note is gone") { self.marks("note").count == 0 }
    }

    func testAnEmptyNoteLeavesNothing() throws {
        try openInvoice()
        tap(app.buttons["Note"], "Note")
        page(1, of: 1).coordinate(withNormalizedOffset: free).tap()
        see(words, "the paper")
        tap(app.buttons["Done"], "Done")
        wait("there is no note") { self.marks("note").count == 0 && !self.words.exists }
        XCTAssertFalse(app.buttons["Undo"].exists, "Nothing to undo")
    }

    // MARK: One history

    func testUndoReachesBackBeyondReopening() throws {
        try openInvoice()
        draw(from: free, to: CGVector(dx: 0.6, dy: 0.7))
        see(drawing, "the stroke")
        restart()
        seeReader(Sample.invoice, pages: 1)
        see(drawing, "the stroke")
        tap(app.buttons["Mark"], "Mark")
        tap(app.buttons["Undo"], "Undo")
        wait("the stroke is gone") { self.marks("ink").count == 0 }
        tap(app.buttons["Redo"], "Redo")
        see(drawing, "the stroke again")
    }

    func testMarksLinesAndPagesAreUndoneInTheirOrder() throws {
        try start(with: [Sample.lease], opening: Sample.lease)
        seeReader(Sample.lease, pages: 12)
        tap(app.buttons["Mark"], "Mark")
        draw(from: CGVector(dx: 0.3, dy: 0.05), to: CGVector(dx: 0.7, dy: 0.07), of: 12)
        see(drawing, "the stroke")

        tap(app.buttons["Edit"], "Edit")
        tap(page(1, of: 12), at: CGVector(dx: 190.0 / 595, dy: 145.0 / 842), "the address")
        let line = app.textViews["Line"]
        see(line, "the line")
        app.typeText("x\n")
        wait("the line is part of the page again") { !line.exists && self.app.buttons["Library"].exists }

        tap(app.buttons["Pages"], "Pages")
        see(app.buttons["Add"], "that the pages can be changed")
        tap(app.descendants(matching: .any)["Page 3"].firstMatch, "page 3")
        tap(app.buttons["Delete"], "Delete")
        tap(app.buttons["Mark"], "Mark")
        wait("a page less", for: 40) { self.page(1, of: 11).exists && self.app.buttons["Undo"].exists }
        see(drawing, "the stroke, still on its page")

        tap(app.buttons["Undo"], "Undo")
        wait("the page is back", for: 40) { self.page(1, of: 12).exists && self.app.buttons["Undo"].exists }
        see(drawing, "the stroke")
        tap(app.buttons["Undo"], "Undo")
        wait("the line is as it was") { self.app.buttons["Redo"].isEnabled && self.app.buttons["Undo"].isEnabled }
        see(drawing, "the stroke")
        tap(app.buttons["Undo"], "Undo")
        wait("the stroke is gone") { self.marks("ink").count == 0 }
    }

    func testMarksFollowTheirPage() throws {
        try start(with: [Sample.lease], opening: Sample.lease)
        seeReader(Sample.lease, pages: 12)
        tap(app.buttons["Mark"], "Mark")
        draw(from: CGVector(dx: 0.3, dy: 0.05), to: CGVector(dx: 0.7, dy: 0.07), of: 12)
        tap(app.buttons["Pages"], "Pages")
        see(app.buttons["Add"], "that the pages can be changed")
        let second = app.descendants(matching: .any)["Page 2"].firstMatch
        tap(app.descendants(matching: .any)["Page 1"].firstMatch, "page 1")
        tap(app.buttons["More"], "More")
        tap(app.buttons["Duplicate"], "Duplicate")
        wait("the copy is there") { second.isSelected }
        tap(app.buttons["Delete"], "Delete")
        tap(app.buttons["Read"], "Read")
        wait("the first page is in sight", for: 40) { self.page(1, of: 12).exists && self.pageTab.exists }
        see(drawing, "the stroke on its page")
    }

    // MARK: Questions

    func testASignedDocumentAsksOnce() throws {
        let title = "Agreement"
        try start(with: [title], opening: title)
        seeReader(title, pages: 1)
        tap(app.buttons["Mark"], "Mark")
        draw(from: free, to: CGVector(dx: 0.6, dy: 0.7))
        let question = app.staticTexts["This mark makes the digital signature invalid."]
        see(question, "the question")
        XCTAssertEqual(marks("ink").count, 1, "The stroke stays in sight")
        tap(app.buttons["Cancel"], "Cancel")
        wait("the stroke is gone") { self.marks("ink").count == 0 && !question.exists }

        draw(from: free, to: CGVector(dx: 0.6, dy: 0.7))
        tap(app.buttons["Mark anyway"], "Mark anyway")
        wait("the tools are back") { self.app.buttons["Pen"].exists }
        draw(from: CGVector(dx: 0.3, dy: 0.8), to: CGVector(dx: 0.6, dy: 0.8))
        XCTAssertFalse(question.waitForExistence(timeout: 2), "It asks only once")
    }

    // MARK: Doing

    private var drawing: XCUIElement { mark("ink", "Pen drawing") }
    private var words: XCUIElement { app.descendants(matching: .any).matching(identifier: "note words").firstMatch }

    private func marks(_ kind: String) -> XCUIElementQuery { app.descendants(matching: .any).matching(identifier: "mark \(kind)") }

    private func mark(_ kind: String, _ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label == %@", "mark \(kind)", label)).firstMatch
    }

    private func openInvoice() throws {
        try start(with: [Sample.invoice], opening: Sample.invoice)
        seeReader(Sample.invoice, pages: 1)
        tap(app.buttons["Mark"], "Mark")
        see(app.buttons["Pen"], "the tools")
    }

    /// The customer's second name.
    private func holdName() {
        page(1, of: 1).coordinate(withNormalizedOffset: CGVector(dx: 196.0 / 595, dy: 216.0 / 842)).press(forDuration: 0.8)
    }

    /// In the system's menu for selected text, which calls its items differently from version to version.
    private func menuItem(_ title: String) -> XCUIElement {
        let item = app.menuItems[title].firstMatch
        return item.waitForExistence(timeout: 5) ? item : app.collectionViews.buttons[title].firstMatch
    }

    /// One finger, from one place on the first page to another.
    private func draw(from start: CGVector, to end: CGVector, of pages: Int = 1) {
        let sheet = page(1, of: pages)
        sheet.coordinate(withNormalizedOffset: start).press(forDuration: 0.05, thenDragTo: sheet.coordinate(withNormalizedOffset: end))
    }

    private func drag(_ element: XCUIElement, at place: CGVector, by way: CGVector) {
        let start = element.coordinate(withNormalizedOffset: place)
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(way), withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    private func isSame(_ first: CGRect, _ second: CGRect) -> Bool {
        abs(first.minX - second.minX) < 3 && abs(first.minY - second.minY) < 3 && abs(first.width - second.width) < 3 && abs(first.height - second.height) < 3
    }
}
