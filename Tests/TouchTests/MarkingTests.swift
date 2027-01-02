import UIKit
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
        draw(from: CGVector(dx: 0.3, dy: 0.35), to: CGVector(dx: 0.7, dy: 0.65))
        see(drawing, "the stroke")
        XCTAssertEqual(marks("ink").count, 1)

        let sheet = page(1, of: 1), width = sheet.frame.width
        app.pinch(withScale: 2, velocity: 2)
        wait("the page is larger") { sheet.frame.width > width * 1.3 }
        var frame = CGRect.null
        wait("the page rests") {
            defer { frame = drawing.frame }
            return drawing.frame == frame
        }
        // Fingers that close begin at the corners of what is pinched. Those of the screen lie on the bars, so this is the stroke
        // in the middle of the page.
        XCTAssertTrue(app.frame.insetBy(dx: 0, dy: 130).contains(frame), "The stroke lies between the bars")
        drawing.pinch(withScale: 0.2, velocity: -2)
        wait("the page has its size back") { abs(sheet.frame.width - width) < 2 }
        XCTAssertEqual(strokes, 1, "Two fingers draw nothing")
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
        wait("the box is blue") { self.app.buttons["Blue"].isSelected }
        let width = app.buttons["Width"]
        wait("the width in a word") { width.exists && width.value as? String == "Medium" }
        tap(width, "the width")
        wait("the next width") { width.value as? String == "Thick" }
        let last = box.frame
        tap(page(1, of: 1), at: CGVector(dx: 0.12, dy: 0.5), "the page beside the box")
        wait("nothing is selected") { !corner.exists && self.app.buttons["Pen"].exists }

        // Moved, resized, coloured and made thicker. All four taps count, however quick they are.
        let undo = app.buttons["Undo"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        for _ in 0..<4 { undo.tap() }
        wait("the box is where it was drawn") { self.isSame(box.frame, first) }
        for _ in 0..<4 { tap(app.buttons["Redo"], "Redo") }
        wait("the box is where it was moved") { self.isSame(box.frame, last) && !self.app.buttons["Redo"].isEnabled }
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
        wait("the strokes are there") { self.strokes == 2 }
        tap(app.buttons["Erase"], "Erase")
        draw(from: CGVector(dx: 0.45, dy: 0.58), to: CGVector(dx: 0.45, dy: 0.76))
        wait("both are gone") { self.strokes == 0 }
        tap(app.buttons["Undo"], "Undo")
        wait("both are back with one tap") { self.strokes == 2 }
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

    /// The stroke is stored two seconds later, and the row above the modes changes meanwhile.
    func testThePicturePickerStaysOpenWhileMarksAreStored() throws {
        try openInvoice()
        draw(from: CGVector(dx: 0.3, dy: 0.5), to: CGVector(dx: 0.6, dy: 0.55))
        tap(app.buttons["Stamp"], "Stamp")
        tap(app.buttons["Picture"], "Picture")
        let cancel = app.buttons["Cancel"].firstMatch
        see(cancel, "the picture picker")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 6))
        XCTAssertTrue(cancel.exists, "the picker closed by itself")
        tap(cancel, "Cancel")
        wait("the picker is closed") { !cancel.exists }
        see(drawing, "the stroke")
    }

    // MARK: The dock

    func testWordsInTheDockKeepApart() throws { try checkDock(size: 14, arguments: []) }

    /// Set for the whole app, as if it was chosen in the system's settings.
    func testWordsInTheDockKeepApartInTheLargestType() throws {
        // The dock grows no further than that.
        let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityLarge)
        try checkDock(
            size: UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 14, compatibleWith: traits),
            arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        )
    }

    private func checkDock(size: CGFloat, arguments: [String]) throws {
        try start(with: [Sample.invoice], opening: Sample.invoice, arguments: arguments)
        seeReader(Sample.invoice, pages: 1)
        tap(app.buttons["Mark"], "Mark")
        see(app.buttons["Pen"], "the tools")
        checkRow("the tools", size, has: ["Pen", "Highlight", "Shapes"])
        app.buttons["Shapes"].tap()
        see(app.buttons["Arrow"], "the shapes")
        checkRow("the shapes", size, has: ["Tools", "Line", "Arrow", "Box", "Oval"])

        draw(from: CGVector(dx: 0.3, dy: 0.5), to: CGVector(dx: 0.6, dy: 0.6))
        let line = marks("line").firstMatch
        see(line, "the line")
        tap(line, "the line")
        see(app.buttons["Delete"], "what can be done with the line")
        checkRow("a selected line", size, has: ["Delete"])
        app.buttons["Delete"].tap()
        wait("the line is gone") { !line.exists }

        let color = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Colour, '")).firstMatch
        see(color, "the colour")
        // In the largest type it lies behind the edge, and a tap by name brings it in first.
        color.tap()
        see(app.buttons["Width"], "the colours")
        checkRow("the colours", size, has: ["Width"])
        app.buttons["Blue"].firstMatch.tap()

        see(app.buttons["Tools"], "Tools")
        app.buttons["Tools"].tap()
        see(app.buttons["Stamp"], "Stamp")
        app.buttons["Stamp"].tap()
        see(app.buttons["Approved"], "the stamps")
        checkRow("the stamps", size, has: ["Tools", "Approved", "Draft", "Paid", "Confidential", "Picture"])
    }

    /// Everything in the row above the modes has room for its word, beside the next one and inside the dock. What moves sideways
    /// may go on behind the edge.
    private func checkRow(_ name: String, _ size: CGFloat, has words: [String], file: StaticString = #filePath, line: UInt = #line) {
        let first = app.buttons["Read"].frame, last = app.buttons["Pages"].frame
        let dock = first.union(last)
        // A row gives way to the next one within a moment, in which both are there.
        var looks: [[CGRect]] = [[], []]
        wait("\(name) lie still", file: file, line: line) {
            looks = [looks[1], app.buttons.allElementsBoundByIndex.map(\.frame)]
            return looks[0] == looks[1]
        }
        let row = app.buttons.allElementsBoundByIndex.map { (label: $0.label, word: $0.value as? String, frame: $0.frame) }
            .filter { $0.frame.midY < first.minY && $0.frame.midY > first.minY - 70 && $0.frame.height < 100 }.sorted { $0.frame.minX < $1.frame.minX }
        for word in words { XCTAssertTrue(row.contains { $0.label == word }, "\(word) is in \(name)", file: file, line: line) }
        for (part, next) in zip(row, row.dropFirst()) {
            XCTAssertLessThanOrEqual(part.frame.maxX, next.frame.minX + 1, "\(part.label) runs into \(next.label) in \(name)", file: file, line: line)
        }
        for part in row {
            XCTAssertGreaterThanOrEqual(part.frame.width, 43.5, "\(part.label) is too narrow to touch in \(name)", file: file, line: line)
            guard words.contains(part.label) else { continue }
            // The app's own type isn't known here. The system's is a little wider.
            let text = part.label == "Width" ? part.word ?? "" : part.label
            let needed = (text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: .medium)]).width * 0.9
            XCTAssertGreaterThanOrEqual(part.frame.width, needed, "\(text) is wider than its button in \(name)", file: file, line: line)
        }
        guard let start = row.first, let end = row.last, !app.scrollViews.buttons[start.label].exists else { return }
        XCTAssertGreaterThanOrEqual(start.frame.minX, dock.minX - 1, "\(start.label) leaves the dock in \(name)", file: file, line: line)
        XCTAssertLessThanOrEqual(end.frame.maxX, dock.maxX + 1, "\(end.label) leaves the dock in \(name)", file: file, line: line)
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
        see(app.keyboards.firstMatch, "the keyboard")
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

    /// As soon as the paper is there, and again and again.
    func testTouchingTheWordsBringsTheKeyboardEveryTime() throws {
        try openInvoice()
        tap(app.buttons["Note"], "Note")
        page(1, of: 1).coordinate(withNormalizedOffset: free).tap()
        see(words, "the paper")
        // Numbers, which no keyboard corrects.
        app.typeText("1")
        tap(app.buttons["Done"], "Done")
        var written = "1"
        for letter in ["2", "3", "4", "5", "6"] {
            wait("the keyboard is gone") { !self.app.keyboards.firstMatch.exists && !self.words.exists }
            tap(mark("note", "Note: " + written), "the note")
            see(words, "the paper")
            words.tap()
            see(app.keyboards.firstMatch, "the keyboard after touching \"\(written)\"")
            app.typeText(letter)
            // Where the finger was, the letter goes: before or behind the others.
            let old = written
            wait("\(letter) is written") { (self.words.value as? String).map { $0.count == old.count + 1 && $0.contains(letter) } ?? false }
            written = words.value as? String ?? ""
            tap(app.buttons["Done"], "Done")
        }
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

    func testQuickTapsGoThroughTheStoredHistory() throws {
        try openInvoice()
        for height in [0.6, 0.68, 0.76] { draw(from: CGVector(dx: 0.25, dy: height), to: CGVector(dx: 0.7, dy: height)) }
        wait("three strokes") { self.strokes == 3 }
        restart()
        seeReader(Sample.invoice, pages: 1)
        wait("three strokes from the file") { self.strokes == 3 }
        tap(app.buttons["Mark"], "Mark")
        see(app.buttons["Undo"], "Undo")
        let undo = app.buttons["Undo"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        for _ in 0..<3 { undo.tap() }
        wait("all three are gone", for: 40) { self.strokes == 0 }
    }

    func testMarksLinesAndPagesAreUndoneInTheirOrder() throws {
        let address = "14 Alder Street, second floor"
        try start(with: [Sample.lease], opening: Sample.lease)
        seeReader(Sample.lease, pages: 12)
        tap(app.buttons["Mark"], "Mark")
        draw(from: CGVector(dx: 0.3, dy: 0.05), to: CGVector(dx: 0.7, dy: 0.07), of: 12)
        see(drawing, "the stroke")

        go(to: "Edit")
        openAddress(of: 12)
        XCTAssertEqual(line.value as? String, address)
        app.typeText("x")
        wait("a letter more") { (self.line.value as? String)?.count == address.count + 1 }
        app.typeText("\n")
        wait("the line is part of the page again") { !self.line.exists && self.app.buttons["Library"].exists }

        go(to: "Pages")
        see(app.buttons["Add"], "that the pages can be changed")
        tap(sheet(3), "page 3")
        tap(app.buttons["Delete"], "Delete")
        go(to: "Mark", for: 40)
        wait("a page less", for: 40) { self.page(1, of: 11).exists && self.app.buttons["Undo"].exists }
        see(drawing, "the stroke, still on its page")

        tap(app.buttons["Undo"], "Undo")
        wait("the page is back", for: 40) { self.page(1, of: 12).exists && self.app.buttons["Undo"].exists }
        see(drawing, "the stroke")

        tap(app.buttons["Undo"], "Undo")
        go(to: "Edit", for: 40)
        openAddress(of: 12)
        XCTAssertEqual(line.value as? String, address, "The line is as it was")
        app.typeText("\n")
        wait("the line is closed") { !self.line.exists && self.app.buttons["Library"].exists }

        go(to: "Mark")
        see(drawing, "the stroke, which came first")
        tap(app.buttons["Undo"], "Undo")
        wait("the stroke is gone") { self.marks("ink").count == 0 }
    }

    /// The page itself is moved and deleted, and not a copy of it. Its bookmark says where it is.
    func testMarksFollowTheirPage() throws {
        try start(with: [Sample.lease], opening: Sample.lease)
        seeReader(Sample.lease, pages: 12)
        tap(app.buttons["Bookmark"], "Bookmark")
        tap(app.buttons["Mark"], "Mark")
        draw(from: CGVector(dx: 0.3, dy: 0.05), to: CGVector(dx: 0.7, dy: 0.07), of: 12)
        see(drawing, "the stroke")
        go(to: "Pages")
        see(app.buttons["Add"], "that the pages can be changed")
        wait("the first page is bookmarked") { self.isBookmarked(1) }
        let start = sheet(1).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.9, thenDragTo: sheet(6).coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)), withVelocity: .slow, thenHoldForDuration: 0.6)
        wait("the page is somewhere else") { (3...6).contains { self.isBookmarked($0) } }
        let place = (3...6).first { isBookmarked($0) } ?? 0

        go(to: "Read", for: 40)
        travel(to: 1)
        wait("the first page is another one, without the stroke") { self.page(1, of: 12).exists && self.marks("ink").count == 0 }
        travel(to: place)
        wait("the stroke went along") { self.drawing.exists && self.page(place, of: 12).frame.contains(self.drawing.frame) }
        restart()
        seeReader(Sample.lease, pages: 12)
        travel(to: place)
        wait("the stroke is there after a restart") { self.drawing.exists && self.page(place, of: 12).frame.contains(self.drawing.frame) }

        go(to: "Pages")
        see(sheet(place), "the page")
        tap(sheet(place), "the page")
        tap(app.buttons["Delete"], "Delete")
        go(to: "Read", for: 40)
        wait("a page less", for: 40) { self.pageTab.exists && (self.pageTab.value as? String)?.hasSuffix("of 11") == true }
        for number in [place, max(place - 2, 1), 1] {
            travel(to: number)
            wait("no stroke near page \(number)") { self.page(number, of: 11).exists && self.marks("ink").count == 0 }
        }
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

    func testTheQuestionIsAskedWhileReadingToo() throws {
        let title = "Agreement"
        try start(with: [title], opening: title)
        seeReader(title, pages: 1)
        // "The fee is 400 a year."
        page(1, of: 1).coordinate(withNormalizedOffset: CGVector(dx: 103.0 / 595, dy: 176.0 / 842)).press(forDuration: 0.8)
        tap(menuItem("Highlight"), "Highlight in the menu")
        let question = app.staticTexts["This mark makes the digital signature invalid."]
        see(question, "the question, without going to Mark")
        tap(app.buttons["Export"], "Export")
        XCTAssertFalse(app.buttons["Save"].waitForExistence(timeout: 2), "Nothing goes on before it is answered")
        tap(app.buttons["Cancel"], "Cancel")
        wait("the tools are back") { self.app.buttons["Contents"].exists && self.marks("highlight").count == 0 }
    }

    // MARK: Looks

    /// The words below a highlight that isn't in the file yet show through it, by day and at night.
    func testWordsStayReadableBelowAnUnsavedHighlight() throws {
        try start(with: [Sample.letter], opening: Sample.letter, arguments: ["-page", "1", "-screenshot", "mark-blend"])
        try checkWordsByDay(try colorsOfHighlight())
    }

    func testWordsStayReadableBelowAnUnsavedHighlightAtNight() throws {
        try start(with: [Sample.letter], opening: Sample.letter, arguments: ["-page", "1", "-screenshot", "mark-blend", "-night", "YES"])
        try checkWordsAtNight(try colorsOfHighlight())
    }

    /// The same while the finger is still on the page, which a test can't keep there.
    func testWordsStayReadableBelowTheFinger() throws {
        for scenario in ["mark-live", "mark-live-marker"] { try checkWordsByDay(try colorsOfLine(scenario, [])) }
    }

    func testWordsStayReadableBelowTheFingerAtNight() throws {
        for scenario in ["mark-live", "mark-live-marker"] { try checkWordsAtNight(try colorsOfLine(scenario, ["-night", "YES"])) }
    }

    private typealias Colors = (darkest: Int, lightest: Int, ground: (red: Int, blue: Int))

    private func checkWordsByDay(_ colors: Colors) throws {
        XCTAssertLessThan(colors.darkest, 90, "The letters are still dark")
        XCTAssertGreaterThan(colors.ground.red, 220, "The paper is yellow")
        XCTAssertLessThan(colors.ground.blue, 190, "The paper is yellow")
    }

    private func checkWordsAtNight(_ colors: Colors) throws {
        XCTAssertGreaterThan(colors.lightest, 150, "The letters are still light")
        XCTAssertLessThan(colors.ground.red, 110, "The paper is still dark")
        XCTAssertGreaterThan(colors.ground.red, colors.ground.blue + 25, "The paper is a dark yellow")
    }

    private func colorsOfHighlight(file: StaticString = #filePath, line: UInt = #line) throws -> Colors {
        let mark = marks("highlight").firstMatch
        see(mark, "the highlight", file: file, line: line)
        wait("the page is drawn", file: file, line: line) { self.darkness() > 0.003 }
        // Until the page rests and its picture is there.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 2))
        return try colors(in: mark.frame.insetBy(dx: 2, dy: 1))
    }

    /// Of a line that isn't a mark yet, so nothing says where it is. The words lie where sample_library.py puts them.
    private func colorsOfLine(_ scenario: String, _ arguments: [String], file: StaticString = #filePath, line: UInt = #line) throws -> Colors {
        try start(with: [Sample.letter], opening: Sample.letter, arguments: ["-page", "1", "-screenshot", scenario] + arguments)
        // Chosen right after the line was drawn.
        wait("the highlighter is in the hand", file: file, line: line) { self.app.buttons["Highlight"].exists && self.app.buttons["Highlight"].isSelected }
        wait("the page is drawn", file: file, line: line) { self.darkness() > 0.003 }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 2))
        let sheet = page(1, of: 3).frame
        // Well inside "autumn meeting" and "your letters".
        let part = scenario == "mark-live" ? CGRect(x: 100, y: 221, width: 60, height: 10) : CGRect(x: 135, y: 252, width: 44, height: 8)
        return try colors(in: CGRect(
            x: sheet.minX + part.minX / 595 * sheet.width, y: sheet.minY + part.minY / 842 * sheet.height, width: part.width / 595 * sheet.width, height: part.height / 842 * sheet.height
        ))
    }

    /// Of a part of the screen: its darkest and its lightest place, and the colour that it has most of.
    private func colors(in area: CGRect) throws -> Colors {
        let screen = XCUIScreen.main.screenshot().image, scale = screen.scale
        let image = try XCTUnwrap(screen.cgImage?.cropping(to: CGRect(x: area.minX * scale, y: area.minY * scale, width: area.width * scale, height: area.height * scale)))
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = CGContext(data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var lights: [Int] = [], counts: [Int: Int] = [:]
        for start in stride(from: 0, to: pixels.count, by: 4) {
            let red = Int(pixels[start]), green = Int(pixels[start + 1]), blue = Int(pixels[start + 2])
            lights.append((red * 3 + green * 6 + blue) / 10)
            counts[red << 8 | blue, default: 0] += 1
        }
        let ground = counts.max { $0.value < $1.value }?.key ?? 0
        return (lights.min() ?? 0, lights.max() ?? 0, (ground >> 8, ground & 0xFF))
    }

    // MARK: Doing

    /// In all pen drawings near the screen, as VoiceOver says it.
    private var strokes: Int {
        marks("ink").allElementsBoundByIndex.reduce(0) { $0 + ((($1.value as? String)?.split(separator: " ").first).flatMap { Int($0) } ?? 0) }
    }

    private var line: XCUIElement { app.textViews["Line"] }

    private func sheet(_ number: Int) -> XCUIElement { app.descendants(matching: .any)["Page \(number)"].firstMatch }

    private func isBookmarked(_ number: Int) -> Bool { sheet(number).exists && (sheet(number).value as? String)?.contains("Bookmarked") == true }

    /// The line below the title of the lease.
    private func openAddress(of pages: Int) {
        tap(page(1, of: pages), at: CGVector(dx: 190.0 / 595, dy: 145.0 / 842), "the address")
        see(line, "the line")
    }

    /// While something is being stored the modes don't answer, and a person would touch them again.
    private func go(to mode: String, for seconds: TimeInterval = 20) {
        let button = app.buttons[mode]
        wait("\(mode) is chosen", for: seconds) {
            if button.exists, button.isSelected { return true }
            if button.exists, button.isHittable, button.isEnabled { button.tap() }
            return button.exists && button.isSelected
        }
    }

    private func travel(to number: Int) {
        tap(pageTab, "the page tab")
        let question = app.alerts["Go to page"]
        see(question, "the question")
        question.textFields.firstMatch.typeText("\(number)")
        question.buttons["Go"].tap()
        wait("page \(number)") { self.pageTab.exists && self.currentPage == number }
    }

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
