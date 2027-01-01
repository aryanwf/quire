import XCTest

/// The way to a new version, up to where LiveContainer would be needed.
final class UpdateTests: TouchTestCase {
    private func startWithNewVersion() throws {
        let manifest = #"{"version":"9.9.9","build":999,"size":4200000,"sha256":"-","notes":"- **sample:** Placeholder note"}"#
        let bytes = Data(manifest.utf8).map { String(format: "%02x", $0) }.joined()
        try start(arguments: ["-update.cachedManifest", "<\(bytes)>"])
    }

    private func button(_ beginning: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", beginning)).firstMatch
    }

    private func seeUpdatePage(file: StaticString = #filePath, line: UInt = #line) {
        see(app.buttons["Update now"], "the update page", file: file, line: line)
        stays(app.buttons["Update now"], "the update page", file: file, line: line)
    }

    /// A page that closes by itself is there for a moment.
    private func stays(_ element: XCUIElement, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let end = Date(timeIntervalSinceNow: 4)
        while Date() < end {
            XCTAssertTrue(element.exists, "\(what) closed by itself", file: file, line: line)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
        }
    }

    func testUpdatePageFromSettingsStaysOpen() throws {
        try startWithNewVersion()
        tap(app.buttons["Settings"], "Settings")
        tap(button("Updates"), "Updates")
        tap(button("Update to 9.9.9"), "the new version")
        seeUpdatePage()

        tap(app.buttons["Close"], "Close")
        wait("the update page is gone") { !self.app.buttons["Update now"].exists }
        see(button("Check for updates"), "the page it was opened from")

        tap(button("Update to 9.9.9"), "the new version again")
        tap(app.buttons["Update now"], "Update now")
        // In the simulator there is no LiveContainer to install it.
        let reason = button("Copy details")
        see(reason, "why it can't be installed here")
        stays(reason, "the reason")
    }

    func testUpdatePageFromTheLibraryStaysOpen() throws {
        try startWithNewVersion()
        tap(button("Update available"), at: CGVector(dx: 0.3, dy: 0.5), "the note about the new version")
        seeUpdatePage()
        tap(app.buttons["Close"], "Close")
        see(openButton, "the library")
    }
}
