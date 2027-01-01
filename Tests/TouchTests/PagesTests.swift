import XCTest

/// Putting pages in order by hand. What the document says afterwards is read in the reader and found by the search,
/// which reads the stored file.
final class PagesTests: TouchTestCase {
    private func openPages(_ title: String = Sample.lease, pages: Int = 12) throws {
        try start(with: [Sample.invoice, title], opening: title)
        seeReader(title, pages: pages)
        tap(app.buttons["Pages"], "Pages")
        see(app.buttons["Add"], "that the pages can be changed")
    }

    private func sheet(_ number: Int) -> XCUIElement { app.descendants(matching: .any)["Page \(number)"].firstMatch }

    /// Going on reading stores the pages.
    private func seeReaderHas(_ pages: Int) {
        tap(app.buttons["Read"], "Read")
        wait("the reader has \(pages) pages", for: 40) { self.pageTab.exists && (self.pageTab.value as? String)?.hasSuffix("of \(pages)") == true }
    }

    private func seeSelected(_ number: Int) {
        wait("page \(number) is selected") { self.sheet(number).isSelected && self.app.buttons["Rotate"].exists }
    }

    func testDraggedPageStaysInItsNewPlace() throws {
        try openPages(Sample.novel, pages: 84)
        // Where the book was last open.
        wait("page 15 is drawn") { self.looks(of: self.sheet(15)) != self.looks(of: self.sheet(14)) }
        let moved = looks(of: sheet(15)), next = looks(of: sheet(16))
        drag(sheet(15), before: sheet(13))
        wait("the page is two places earlier") { self.looks(of: self.sheet(13)) == moved }
        XCTAssertEqual(looks(of: sheet(16)), next, "The others stay in order")
        seeReaderHas(84)

        restart()
        see(app.buttons["Pages"], "the reader")
        tap(app.buttons["Pages"], "Pages")
        wait("the order is the same after a restart") { self.sheet(13).exists && self.looks(of: self.sheet(13)) == moved }
    }

    func testUndoReachesBackBeyondReading() throws {
        try openPages()
        tap(sheet(2), "page 2")
        tap(sheet(3), "page 3")
        seeSelected(3)
        tap(app.buttons["Delete"], "Delete")
        seeReaderHas(10)
        restart()
        seeReader(Sample.lease, pages: 10)
        tap(app.buttons["Pages"], "Pages")
        tap(app.buttons["Undo"], "Undo")
        wait("nothing is left to undo") { !self.app.buttons["Undo"].exists && self.app.buttons["Add"].exists }
        seeReaderHas(12)
        // Edit has the same history.
        tap(app.buttons["Edit"], "Edit")
        tap(app.buttons["Redo"], "Redo")
        seeReaderHas(10)
    }

    func testUndoTakesBackOneStep() throws {
        try openPages()
        tap(sheet(1), "page 1")
        tap(app.buttons["Rotate"], "Rotate")
        wait("it says so") { (self.sheet(1).value as? String)?.contains("Turned") == true }
        tap(app.buttons["Undo"], "Undo")
        wait("the page is upright") { (self.sheet(1).value as? String)?.contains("Turned") != true }
        XCTAssertFalse(app.buttons["Undo"].exists)
        tap(sheet(1), "page 1")
        wait("nothing is selected") { self.app.buttons["Add"].exists }
    }

    func testTheLastPagesCantBeDeleted() throws {
        try openPages()
        choose("Select all", from: "More")
        tap(app.buttons["Delete"], "Delete")
        see(app.staticTexts["A document needs at least one page."], "the reason")
        XCTAssertTrue(sheet(1).exists)
    }

    func testLeavingStoresThePages() throws {
        try openPages()
        tap(sheet(1), "page 1")
        tap(app.buttons["Delete"], "Delete")
        tap(app.buttons["Library"], "Library")
        wait("the library is back", for: 40) { !self.app.buttons["Export"].exists && self.openButton.exists }
        tap(book(Sample.lease), "the document")
        seeReader(Sample.lease, pages: 11)
    }

    func testLeavingTheAppStoresThePages() throws {
        try openPages()
        tap(sheet(1), "page 1")
        tap(app.buttons["Delete"], "Delete")
        XCUIDevice.shared.press(.home)
        wait("the app is in the background") { self.app.state != .runningForeground }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 5))
        restart()
        seeReader(Sample.lease, pages: 11)
    }

    func testKilledWithChangesOnTheTable() throws {
        try openPages()
        tap(sheet(1), "page 1")
        tap(app.buttons["Delete"], "Delete")
        see(app.buttons["Undo"], "that it is deleted")
        app.terminate()
        restart()
        seeReader(Sample.lease, pages: 11)
        tap(app.buttons["Pages"], "Pages")
        tap(app.buttons["Undo"], "Undo")
        wait("nothing is left to undo") { !self.app.buttons["Undo"].exists && self.app.buttons["Add"].exists }
        seeReaderHas(12)
    }

    /// A thousand pages take seconds to write and check.
    func testKilledWhileStoringALongDocument() throws {
        try openPages(Sample.atlas, pages: 1000)
        tap(sheet(143), "page 143, where it was last open")
        tap(app.buttons["Delete"], "Delete")
        see(app.buttons["Undo"], "that it is deleted")
        tap(app.buttons["Read"], "Read")
        see(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Checking page' OR label BEGINSWITH 'Saving'")).firstMatch, "that it is being stored")
        app.terminate()
        restart()
        wait("the document is there without the page", for: 120) { self.pageTab.exists && (self.pageTab.value as? String)?.hasSuffix("of 999") == true }
    }

    /// Holding lifts a page here. While reading it selects words.
    func testHoldingMeansOneThingInEachPlace() throws {
        try openPages()
        let edit = app.menuItems["Edit"].firstMatch, before = looks(of: sheet(2))
        sheet(2).press(forDuration: 1)
        XCTAssertFalse(edit.waitForExistence(timeout: 2), "No words are selected on the table")
        XCTAssertEqual(looks(of: sheet(2)), before, "It was put back where it was")
        XCTAssertTrue(app.buttons["Add"].exists, "Holding doesn't select the page")
        tap(app.buttons["Read"], "Read")
        seeReader(Sample.lease, pages: 12)
        // The title: "Residential Lease".
        page(1, of: 12).coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.13)).press(forDuration: 0.8)
        XCTAssertTrue(edit.waitForExistence(timeout: 10), "The word is selected")
        XCTAssertTrue(app.buttons["Library"].exists)
    }

    func testReadingGoesOnAtTheSelectedPage() throws {
        try openPages()
        tap(sheet(4), "page 4")
        tap(app.buttons["Rotate"], "Rotate")
        tap(app.buttons["Read"], "Read")
        wait("page 4", for: 40) { self.pageTab.exists && self.currentPage == 4 }
        tap(app.buttons["Pages"], "Pages")
        see(sheet(2), "page 2")
        sheet(2).doubleTap()
        wait("page 2") { self.pageTab.exists && self.currentPage == 2 }
    }

    func testExtractedPagesAreANewDocument() throws {
        try openPages()
        tap(sheet(2), "page 2")
        tap(sheet(3), "page 3")
        choose("Extract as a new document", from: "More")
        // The library behind has one too.
        let open = app.buttons.matching(identifier: "Open")
        wait("the new document is there") { open.count > 1 }
        tap(open.element(boundBy: open.count - 1), "Open")
        seeReader(Sample.lease + ", pages 2–3", pages: 2)
        goBack()
        tap(book(Sample.lease), "the document it came from")
        seeReader(Sample.lease, pages: 12)
    }

    func testPagesFromTheLibrary() throws {
        try openPages()
        choose("PDF from the library", from: "Add")
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", Sample.invoice)).firstMatch, "the invoice")
        wait("the new page is there") { self.sheet(13).exists && self.sheet(13).isSelected }
        seeReaderHas(13)
    }

    func testPagesFromFiles() throws {
        try openPages()
        choose("PDF from Files", from: "Add")
        choose(file: Sample.invoice)
        wait("the new page is there") { self.sheet(13).exists && self.sheet(13).isSelected }
        seeReaderHas(13)
    }

    func testSelectedPagesMoveTogether() throws {
        try openPages(Sample.novel, pages: 84)
        wait("page 15 is drawn") { self.looks(of: self.sheet(15)) != self.looks(of: self.sheet(14)) }
        let chapter = looks(of: sheet(15)), first = looks(of: sheet(13))
        tap(sheet(15), "page 15")
        tap(sheet(18), "page 18")
        drag(sheet(15), before: sheet(13))
        wait("both are in front") { self.looks(of: self.sheet(13)) == chapter && self.looks(of: self.sheet(15)) == first }
        tap(app.buttons["Undo"], "Undo")
        wait("both are back") { self.looks(of: self.sheet(15)) == chapter && self.looks(of: self.sheet(13)) == first }
    }

    func testBookmarkFollowsItsPage() throws {
        try start(with: [Sample.lease], opening: Sample.lease)
        seeReader(Sample.lease, pages: 12)
        let bookmark = app.buttons["Bookmark"]
        tap(bookmark, "Bookmark")
        wait("the bookmark is set") { bookmark.value as? String == "On" }
        tap(app.buttons["Pages"], "Pages")
        see(app.buttons["Add"], "that the pages can be changed")
        wait("the first page is bookmarked") { (self.sheet(1).value as? String)?.contains("Bookmarked") == true }
        drag(sheet(1), before: sheet(6))
        wait("the bookmark went along") { (1...6).contains { (self.sheet($0).value as? String)?.contains("Bookmarked") == true && $0 > 2 } }
        seeReaderHas(12)
        tap(app.buttons["Pages"], "Pages")
        wait("it stays on its page") { self.sheet(1).exists && (self.sheet(1).value as? String)?.contains("Bookmarked") != true }
        tap(app.buttons["Undo"], "Undo")
        wait("both are back") { (self.sheet(1).value as? String)?.contains("Bookmarked") == true }
    }

    func testSplit() throws {
        try openPages()
        choose("Split into documents", from: "More")
        see(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Makes 2 new documents'")).firstMatch, "what will happen")
        tap(app.buttons["Split"], "Split")
        see(app.staticTexts["2 new documents are in your library."], "the result")
        goBack()
        see(book(Sample.lease + ", pages 1–6"), "the first part")
        see(book(Sample.lease + ", pages 7–12"), "the second part")
    }

    func testJoin() throws {
        try start(with: [Sample.invoice, Sample.lease])
        choose("Join with others", for: Sample.lease)
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND value == 'Not chosen'", Sample.invoice)).firstMatch, "the invoice")
        tap(app.buttons["Join"], "Join")
        let title = "\(Sample.lease) and \(Sample.invoice)"
        wait("the new document", for: 40) { self.book(title).exists }
        tap(book(title), "the new document")
        seeReader(title, pages: 13)
    }

    func testCrop() throws {
        try openPages()
        tap(sheet(1), "page 1")
        choose("Crop", from: "More")
        let edge = app.descendants(matching: .any)["Bottom edge"]
        see(edge, "the edge of the frame")
        edge.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        wait("something is cut off") { edge.value as? String != "0 percent cut off" }
        tap(app.buttons["Crop"], "Crop")
        wait("the page says so") { (self.sheet(1).value as? String)?.contains("Cropped") == true }
    }

    func testPinchChangesTheSize() throws {
        try openPages()
        let width = sheet(1).frame.width
        app.collectionViews.firstMatch.pinch(withScale: 2, velocity: 2)
        wait("the pages are larger") { self.sheet(1).exists && self.sheet(1).frame.width > width * 1.3 }
    }

    // MARK: Helpers

    /// The simulator sometimes loses a touch on a menu that has just opened. A person would touch it again.
    private func choose(_ item: String, from menu: String) {
        tap(app.buttons[menu], menu)
        let choice = app.buttons[item]
        tap(choice, item)
        if !choice.waitForNonExistence(timeout: 3) { tap(choice, item) }
    }

    /// Holds a page until it lifts, carries it to the place of another one and lets go.
    private func drag(_ page: XCUIElement, before other: XCUIElement) {
        let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.9, thenDragTo: other.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)), withVelocity: .slow, thenHoldForDuration: 0.6)
    }

    /// A coarse picture of a page, without its number and its border: the same for the same page, different for others.
    private func looks(of page: XCUIElement) -> [Int] {
        guard page.exists, let image = page.screenshot().image.cgImage else { return [] }
        let part = CGRect(x: image.width / 10, y: image.height / 10, width: image.width * 8 / 10, height: image.height * 6 / 10)
        guard let cut = image.cropping(to: part) else { return [] }
        var pixels = [UInt8](repeating: 0, count: 64)
        let context = CGContext(data: &pixels, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 8,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        context?.interpolationQuality = .medium
        context?.draw(cut, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        return pixels.map { Int($0) / 24 }
    }
}
