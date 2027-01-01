import XCTest

/// Getting documents into the app, through the system's own screens.
final class OpeningTests: TouchTestCase {
    func testChosenFileOpens() throws {
        try start()
        pick(Sample.lease)
        seeReader(Sample.lease, pages: 12)
    }

    func testCancelledPickerLeavesEverythingAsItWas() throws {
        try start()
        tap(openButton, "Open")
        tap(app.buttons["Cancel"].firstMatch, "Cancel")
        wait("the picker is gone") { !self.app.navigationBars.firstMatch.exists }
        XCTAssertFalse(app.alerts.firstMatch.exists)
        see(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Nothing on the shelf yet'")).firstMatch, "the empty library")

        pick(Sample.invoice)
        seeReader(Sample.invoice, pages: 1)
    }

    func testSecondFileJoinsTheFirst() throws {
        try start()
        pick(Sample.lease)
        seeReader(Sample.lease, pages: 12)
        goBack()
        pick(Sample.invoice)
        seeReader(Sample.invoice, pages: 1)
        goBack()
        see(book(Sample.invoice), "the second document")
        see(book(Sample.lease), "the first document")
    }

    func testLockedFileOpensWithItsPasswordOnly() throws {
        try start()
        pick(Sample.locked)
        let password = app.secureTextFields.firstMatch
        see(password, "the password field")
        goBack()
        wait("the library says so too") { self.book(Sample.locked).value as? String == "Needs its password" }

        tap(book(Sample.locked), "the locked document")
        let sentences = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'password'"))
        let before = sentences.count
        tap(password, "the password field")
        password.typeText("simple\n")
        wait("the wrong password is mentioned") { sentences.count > before }
        XCTAssertTrue(password.exists)

        tap(password, "the password field")
        password.typeText("sample\n")
        seeReader(Sample.locked, pages: 1)
        goBack()
        tap(book(Sample.locked), "the unlocked document")
        seeReader(Sample.locked, pages: 1)
    }

    func testDamagedFileIsKeptAndExplained() throws {
        try start()
        pick(Sample.damaged)
        see(app.staticTexts["This document can't be read"], "the explanation")
        goBack()
        wait("the library says so too") { self.book(Sample.damaged).value as? String == "Can't be read" }
    }

    func testFileFromTheFilesAppOpens() throws {
        try start()
        see(openButton, "the library")

        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        files.launch()
        browse(files, until: file(Sample.invoice, in: files))
        tap(files.buttons["OverflowBarButtonItem"].firstMatch, "the menu")
        tap(files.buttons["Select"].firstMatch, "Select")
        tap(file: Sample.invoice, in: files)
        tap(files.buttons["Share"].firstMatch, "Share")
        let target = files.descendants(matching: .any).matching(NSPredicate(format: "label == 'Quire' OR label == 'Open in Quire'")).firstMatch
        tap(target, "Quire in the share sheet")

        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20), "The app didn't come to the front")
        seeReader(Sample.invoice, pages: 1)
    }

    func testOpenDocumentIsBackAfterARestart() throws {
        try start()
        pick(Sample.novel)
        seeReader(Sample.novel, pages: 84)
        app.swipeUp()
        wait("another page is reached") { self.currentPage > 1 }
        let place = currentPage
        // The place is stored once the page rests.
        wait("the page rests") { !self.pageTab.exists || self.currentPage == place }

        restart()
        see(app.buttons["Export"], "the reader")
        see(app.staticTexts[Sample.novel], "the same document")
        wait("the same page") { self.currentPage == place }

        goBack()
        restart()
        see(openButton, "the library, because the document was closed")
        see(book(Sample.novel), "the document on the shelf")
        XCTAssertFalse(app.buttons["Export"].exists)
    }
}
