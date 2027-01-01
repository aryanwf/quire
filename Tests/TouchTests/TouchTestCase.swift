import XCTest

/// Uses the app through the screen only. The made-up documents lie in the simulator's "On My iPhone", and the same
/// files are in the folder QUIRE_SAMPLES (see scripts/qa/touch.sh).
class TouchTestCase: XCTestCase {
    enum Sample {
        static let lease = "Lease, 14 Alder Street"
        static let invoice = "Invoice 2041"
        static let atlas = "An Atlas of Small Islands"
        static let novel = "The Night Garden"
        static let locked = "Bank Statement"
        static let damaged = "Old Scan"
        /// Hard to edit: letters that its font lacks, something in the way, a picture. Not in "On My iPhone".
        static let letter = "Letter to the Society"
    }

    let app = XCUIApplication()
    private static let patience: TimeInterval = 20

    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: Starting

    /// Starts the app with an empty library, or with these documents already on the shelf, the last one first.
    /// `arguments` are those of ScreenshotScenario, for a state that no finger can hold still.
    func start(with samples: [String] = [], opening document: String? = nil, arguments: [String] = []) throws {
        app.launchArguments = ["-fresh", "YES"] + arguments
        if !samples.isEmpty {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            for (order, name) in samples.enumerated() {
                let place = folder.appendingPathComponent("\(order)")
                try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: sample(name), to: place.appendingPathComponent(name + ".pdf"))
            }
            addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
            app.launchArguments += ["-documents", folder.path]
        }
        if let document { app.launchArguments += ["-document", document] }
        app.launch()
    }

    /// Ends the app and starts it again, the way a person would: nothing is prepared and nothing is cleared.
    func restart() {
        app.terminate()
        app.launchArguments = []
        app.launch()
    }

    func sample(_ name: String) -> URL { folder("QUIRE_SAMPLES").appendingPathComponent(name + ".pdf") }

    /// "On My iPhone", seen from outside.
    var onMyPhone: URL { folder("QUIRE_ON_MY_IPHONE") }

    private func folder(_ variable: String) -> URL {
        guard let path = ProcessInfo.processInfo.environment[variable] else { fatalError("\(variable) isn't set. Run scripts/qa/touch.sh.") }
        return URL(fileURLWithPath: path)
    }

    // MARK: Looking

    func wait(_ what: String, for seconds: TimeInterval = patience, file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: seconds)
        var looks = 1
        while !condition() {
            // A busy machine can take all that time for a single look, which says nothing about the app.
            looks += 1
            guard Date() < deadline || looks < 5 else { return XCTFail("Waited \(Int(seconds)) seconds: \(what)", file: file, line: line) }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        }
    }

    func see(_ element: XCUIElement, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        wait("\(what) is on the screen", file: file, line: line) { element.exists }
    }

    /// Taps something once it lies still. While it slides into place, a finger would miss it too.
    func tap(_ element: XCUIElement, at point: CGVector = CGVector(dx: 0.5, dy: 0.5), _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        var last = CGRect.null
        wait("\(what) can be tapped", file: file, line: line) {
            guard element.exists, element.isHittable else { return false }
            defer { last = element.frame }
            return element.frame == last
        }
        element.coordinate(withNormalizedOffset: point).tap()
    }

    /// Writes over the whole text of a field.
    func replaceText(of field: XCUIElement, _ old: String, with new: String, file: StaticString = #filePath, line: UInt = #line) {
        // Behind the last letter, where the cursor then is.
        tap(field, at: CGVector(dx: 0.97, dy: 0.5), "the field", file: file, line: line)
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count) + new)
    }

    /// Taps the picture of a file. The gap between the picture and the name does nothing in the system's browser.
    func tap(file name: String, in place: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        tap(self.file(name, in: place), at: CGVector(dx: 0.5, dy: 0.25), name, file: file, line: line)
    }

    /// How much of the middle of the screen is darker than half grey.
    func darkness() -> Double {
        guard let image = XCUIScreen.main.screenshot().image.cgImage,
              let part = image.cropping(to: CGRect(x: image.width / 5, y: image.height / 4, width: image.width * 3 / 5, height: image.height * 2 / 5)) else { return 0 }
        var pixels = [UInt8](repeating: 0, count: part.width * part.height)
        let context = CGContext(data: &pixels, width: part.width, height: part.height, bitsPerComponent: 8, bytesPerRow: part.width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        context?.draw(part, in: CGRect(x: 0, y: 0, width: part.width, height: part.height))
        return Double(pixels.lazy.filter { $0 < 128 }.count) / Double(pixels.count)
    }

    // MARK: The library

    var openButton: XCUIElement { app.buttons["Open"] }

    /// A document on the shelf. SwiftUI puts a second button with the same name inside it.
    func book(_ title: String) -> XCUIElement { app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch }

    func choose(_ action: String, for title: String, file: StaticString = #filePath, line: UInt = #line) {
        tap(app.buttons["More for \(title)"], "More for \(title)", file: file, line: line)
        tap(app.buttons[action], action, file: file, line: line)
    }

    // MARK: The system's file picker

    /// A file in the picker or in Files. Its label can go on with the type, the date and the size.
    func file(_ name: String, in place: XCUIElement) -> XCUIElement {
        place.cells.matching(NSPredicate(format: "label BEGINSWITH %@ OR identifier BEGINSWITH %@", name, name)).firstMatch
    }

    /// Goes to "On My iPhone" from wherever the browser was left.
    func browse(_ place: XCUIElement, until arrived: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let location = place.cells.matching(NSPredicate(format: "label BEGINSWITH 'On My iPhone' OR identifier CONTAINS 'On My iPhone'")).firstMatch
        let browse = place.tabBars.buttons["Browse"].firstMatch
        wait("\"On My iPhone\" is shown", for: 40, file: file, line: line) {
            if arrived.exists, arrived.isHittable { return true }
            if location.exists, location.isHittable {
                location.tap()
            } else if browse.exists, browse.isHittable {
                browse.tap()
            }
            return false
        }
    }

    func pick(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        see(openButton, "Open", file: file, line: line)
        openButton.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        choose(file: name, file: file, line: line)
    }

    /// In the system's picker, which is already there. On a new simulator it can ignore taps because the system doesn't
    /// find the file (see scripts/qa/touch.sh). One with a new date is looked up again, so then the tap is repeated.
    func choose(file name: String, file: StaticString = #filePath, line: UInt = #line) {
        let cell = self.file(name, in: app)
        browse(app, until: cell, file: file, line: line)
        for _ in 0..<5 {
            tap(file: name, in: app, file: file, line: line)
            if cell.waitForNonExistence(timeout: 8) { return }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: onMyPhone.appendingPathComponent(name + ".pdf").path)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 3))
        }
    }

    // MARK: The reader

    var pageTab: XCUIElement { app.buttons["Page"] }

    func page(_ number: Int, of count: Int) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Page \(number) of \(count)")).firstMatch
    }

    var currentPage: Int { (pageTab.value as? String).flatMap { Int($0.prefix { $0.isNumber }) } ?? 0 }

    /// The document is open and its page is drawn, not just announced.
    func seeReader(_ title: String, pages: Int, file: StaticString = #filePath, line: UInt = #line) {
        see(app.buttons["Export"], "the reader", file: file, line: line)
        see(app.staticTexts[title], "the title \(title)", file: file, line: line)
        see(page(max(currentPage, 1), of: pages), "a page of \(pages)", file: file, line: line)
        wait("the page is drawn", file: file, line: line) { self.darkness() > 0.003 }
    }

    func goBack(file: StaticString = #filePath, line: UInt = #line) {
        tap(app.buttons["Library"], "Library", file: file, line: line)
        wait("the library is back", file: file, line: line) { !self.app.buttons["Export"].exists && self.openButton.exists }
    }

    // MARK: Failing

    /// Says what was on the screen.
    override func record(_ issue: XCTIssue) {
        var issue = issue
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = "screen"
        issue.add(picture)
        if app.state == .runningForeground {
            let elements = XCTAttachment(string: app.debugDescription)
            elements.name = "elements"
            issue.add(elements)
        }
        super.record(issue)
    }
}
