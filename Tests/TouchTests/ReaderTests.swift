import XCTest

/// Reading, by hand.
final class ReaderTests: TouchTestCase {
    private func read(_ title: String = Sample.novel, pages: Int = 84) throws {
        try start(with: [title], opening: title)
        seeReader(title, pages: pages)
    }

    private var middle: XCUICoordinate { app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.45)) }

    func testTapHidesAndShowsTheControls() throws {
        try read()
        middle.tap()
        wait("the controls are gone") { !self.app.buttons["Library"].exists && !self.app.buttons["Contents"].exists }
        middle.tap()
        see(app.buttons["Library"], "the controls")
        see(app.buttons["Contents"], "the tools")
    }

    func testScrollingMovesThroughThePages() throws {
        try read()
        let before = currentPage
        app.swipeUp()
        wait("a later page") { self.currentPage > before }
        let after = currentPage
        app.swipeDown()
        wait("an earlier page") { self.currentPage < after }
    }

    func testDoubleTapAndPinchZoom() throws {
        try read(Sample.lease, pages: 12)
        let sheet = page(1, of: 12)
        let width = sheet.frame.width
        middle.doubleTap()
        wait("the page is larger") { sheet.frame.width > width * 2 }
        XCTAssertTrue(app.buttons["Library"].exists, "A double tap isn't a tap")
        middle.doubleTap()
        wait("the page has its size back") { abs(sheet.frame.width - width) < 2 }

        // Two fingers far apart need the whole screen.
        middle.tap()
        wait("the controls are gone") { !self.app.buttons["Library"].exists }
        app.pinch(withScale: 2, velocity: 2)
        wait("the page is larger") { sheet.frame.width > width * 1.3 }
        app.pinch(withScale: 0.2, velocity: -2)
        wait("the page has its size back") { abs(sheet.frame.width - width) < 2 }
    }

    func testPageTabTravels() throws {
        try read()
        let start = pageTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)))
        wait("the middle of the book") { (20...70).contains(self.currentPage) }
        see(page(currentPage, of: 84), "the page the tab names")

        tap(pageTab, "the page tab")
        let question = app.alerts["Go to page"]
        see(question, "the question")
        question.textFields.firstMatch.typeText("7")
        question.buttons["Go"].tap()
        wait("page 7") { self.currentPage == 7 }
    }

    func testSearchFindsWords() throws {
        try read()
        tap(app.buttons["Search"], "Search")
        let field = app.textFields["Search this document"]
        see(field, "the search field")
        field.typeText("lanterns")
        let count = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH 'places'")).firstMatch
        see(count, "the number of places")
        let hit = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Page ' AND label CONTAINS[c] 'lanterns'")).firstMatch
        tap(hit, "the first place")

        let position = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '1 of '")).firstMatch
        see(position, "the first place on its page")
        tap(app.buttons["Next"], "Next")
        see(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '2 of '")).firstMatch, "the second place")
        tap(app.buttons["All places"], "All places")
        see(count, "the list")
        tap(app.buttons["Done"], "Done")
        see(app.buttons["Contents"], "the tools")
    }

    func testContentsAndBookmarks() throws {
        try read()
        tap(app.buttons["Contents"], "Contents")
        tap(app.buttons["Glass, page 27"], "a chapter")
        wait("the chapter") { self.currentPage == 27 }

        let bookmark = app.buttons["Bookmark"]
        tap(bookmark, "Bookmark")
        wait("the bookmark is set") { bookmark.value as? String == "On" }
        app.swipeUp()
        wait("another page") { self.currentPage != 27 && bookmark.value as? String == "Off" }

        tap(app.buttons["Contents"], "Contents")
        tap(app.buttons["Page 27, page 27"], "the bookmark in the list")
        wait("the bookmarked page") { self.currentPage == 27 && bookmark.value as? String == "On" }
        tap(bookmark, "Bookmark")
        wait("the bookmark is gone") { bookmark.value as? String == "Off" }
    }

    func testNightDarkensThePage() throws {
        try read()
        XCTAssertLessThan(darkness(), 0.5)
        let night = app.buttons["Night reading"]
        tap(night, "Night")
        wait("the page is dark") { self.darkness() > 0.8 }
        XCTAssertEqual(night.value as? String, "On")
        tap(night, "Night")
        wait("the page is light") { self.darkness() < 0.5 }
    }

    func testPagesShowsAndOpensAPage() throws {
        try read()
        tap(app.buttons["Pages"], "Pages")
        let sheet = app.descendants(matching: .any)["Page 17"].firstMatch
        see(sheet, "page 17")
        sheet.doubleTap()
        wait("page 17") { self.pageTab.exists && self.currentPage == 17 }

        tap(app.buttons["Pages"], "Pages")
        see(sheet, "the pages around the current one")
        tap(app.buttons["Read"], "Read")
        wait("still page 17") { self.pageTab.exists && self.currentPage == 17 }
    }

    func testBothWaysBackToTheLibrary() throws {
        try read()
        goBack()
        tap(book(Sample.novel), "the document")
        seeReader(Sample.novel, pages: 84)
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
        edge.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)))
        wait("the library is back") { !self.app.buttons["Export"].exists && self.openButton.exists }
    }
}
