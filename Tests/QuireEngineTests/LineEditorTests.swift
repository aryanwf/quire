import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

final class LineLayoutTests: XCTestCase {
    /// Letters of 10 points on a baseline at y 100, each `width` wide.
    private func layout(_ text: String, _ letters: [String], steps: [Int: FontStep] = [:], up: CGPoint = CGPoint(x: 0, y: -10)) -> LineLayout? {
        let planned = letters.enumerated().map { PlannedLetter(text: $1, step: steps[$0] ?? .kept, fontName: "F", explanation: "") }
        let along = CGPoint(x: -up.y / 2, y: up.x / 2)
        func point(_ index: Int) -> CGPoint { CGPoint(x: 50 + along.x * CGFloat(index), y: 100 + along.y * CGFloat(index)) }
        return LineLayout(text: text, letters: planned, places: letters.indices.map { LetterPlace(start: point($0), end: point($0 + 1), up: up) })
    }

    func testCaretsStandBetweenTheLetters() throws {
        let layout = try XCTUnwrap(layout("Qui", ["Q", "u", "i"]))
        XCTAssertEqual((0...3).map { layout.caret(at: $0).point.x }, [50, 55, 60, 65])
        XCTAssertEqual(layout.caret(at: 99).point.x, 65)
        XCTAssertEqual(layout.columns.map(\.offset), [0, 1, 2, 3])
        XCTAssertEqual(layout.columns.map(\.distance), [0, 5, 10, 15])
        XCTAssertEqual(layout.offset(nearest: CGPoint(x: 56, y: 97)), 1)
        XCTAssertEqual(layout.offset(nearest: CGPoint(x: -500, y: 0)), 0)
        XCTAssertEqual(layout.offset(nearest: CGPoint(x: 500, y: 0)), 3)
    }

    func testLigaturesAndLongLetters() throws {
        // One shape for three letters, a letter typed as two code points, one outside the basic plane.
        let layout = try XCTUnwrap(layout("ffie\u{301}𝒳a", ["ffi", "é", "𝒳", "a"]))
        XCTAssertEqual(layout.caret(at: 1).point.x, 50 + 5.0 / 3, accuracy: 0.001)
        XCTAssertEqual(layout.caret(at: 3).point.x, 55, accuracy: 0.001)
        XCTAssertEqual(layout.caret(at: 5).point.x, 60, accuracy: 0.001)
        XCTAssertEqual(layout.caret(at: 7).point.x, 65, accuracy: 0.001)
        XCTAssertEqual(layout.caret(at: 8).point.x, 70, accuracy: 0.001)
    }

    func testSpacesAtTheEndsCount() throws {
        let layout = try XCTUnwrap(layout("  a b  ", ["a", " ", "b"]))
        XCTAssertEqual((0...7).map { layout.caret(at: $0).point.x }, [50, 50, 50, 55, 60, 65, 70, 75])
        XCTAssertEqual(try XCTUnwrap(self.layout("   ", ["a"])).caret(at: 3).point.x, 50)
    }

    func testTurnedText() throws {
        let layout = try XCTUnwrap(layout("ab ", ["a", "b"], up: CGPoint(x: 10, y: 0)))
        XCTAssertEqual(layout.caret(at: 2).point.y, 110, accuracy: 0.001)
        XCTAssertGreaterThan(layout.caret(at: 3).point.y, 111)
        XCTAssertEqual(layout.caret(at: 3).point.x, 50, accuracy: 0.001)
        XCTAssertEqual(layout.columns[1].distance, 5, accuracy: 0.001)
        XCTAssertEqual(layout.offset(nearest: CGPoint(x: 53, y: 104)), 1)
    }

    func testMarksAndSelection() throws {
        let layout = try XCTUnwrap(layout("abc", ["a", "b", "c"], steps: [0: .original, 1: .completed, 2: .refused]))
        XCTAssertEqual(layout.foreign.map(\.text), ["b", "c"])
        XCTAssertEqual(layout.missing.map(\.text), ["c"])
        XCTAssertNil(layout.corners(of: 1..<1))
        let corners = try XCTUnwrap(layout.corners(of: 1..<3))
        XCTAssertEqual(corners.map(\.x), [55, 65, 65, 55])
        XCTAssertNil(LineLayout(text: "a", letters: [], places: []))
    }

    func testWordsForADoubleTap() {
        XCTAssertEqual(LineLayout.word(at: 2, in: "Invoice total"), 0..<7)
        XCTAssertEqual(LineLayout.word(at: 7, in: "Invoice total"), 0..<7)
        XCTAssertEqual(LineLayout.word(at: 13, in: "Invoice total"), 8..<13)
        XCTAssertEqual(LineLayout.word(at: 2, in: "a   b"), 1..<4)
        XCTAssertEqual(LineLayout.word(at: 0, in: ""), 0..<0)
    }

    func testTheLetterAtTheCaret() {
        let letters = ["ffi", " ", "b"].map { PlannedLetter(text: $0, step: .kept, fontName: $0, explanation: "") }
        XCTAssertEqual(LineLayout.letter(before: 1, in: "ffi b", of: letters)?.text, "ffi")
        XCTAssertEqual(LineLayout.letter(before: 0, in: "ffi b", of: letters)?.text, "ffi")
        XCTAssertEqual(LineLayout.letter(before: 5, in: "ffi b", of: letters)?.text, "b")
        XCTAssertEqual(LineLayout.letter(before: 9, in: " ffi b  ", of: letters)?.text, "b")
    }
}

final class LineCameraTests: XCTestCase {
    func testZoomsUntilTheTextIsReadable() {
        func zoom(_ size: CGFloat, _ length: CGFloat, current: CGFloat = 1) -> CGFloat { LineCamera.zoom(fontSize: size, length: length, room: 350, current: current, most: 8) }
        XCTAssertEqual(zoom(40, 200), 1, "large titles stay")
        XCTAssertEqual(zoom(9.5, 100), 2)
        XCTAssertEqual(zoom(9.5, 230), 350 / 230, accuracy: 0.001, "the whole line, as long as it is readable")
        XCTAssertEqual(zoom(5, 340), 2.6, accuracy: 0.001, "a long line in small print")
        XCTAssertEqual(zoom(0.5, 20), 8)
        XCTAssertEqual(zoom(9.5, 100, current: 4), 4, "never further away")
        XCTAssertEqual(zoom(0, 100, current: 1.5), 1.5)
    }

    func testMovesAsLittleAsNeeded() {
        func shift(_ low: CGFloat, _ high: CGFloat, _ focus: CGFloat) -> CGFloat { LineCamera.shift(low: low, high: high, focus: focus, start: 20, end: 380) }
        XCTAssertEqual(shift(50, 300, 60), 0)
        XCTAssertEqual(shift(300, 400, 310), -20)
        XCTAssertEqual(shift(-10, 100, 50), 30)
        for focus in stride(from: CGFloat(0), through: 1000, by: 50) {
            let moved = focus + shift(0, 1000, focus)
            XCTAssertTrue((20...380).contains(moved), "\(focus)")
        }
    }

    func testStripAroundALine() {
        let page = CGSize(width: 600, height: 800)
        XCTAssertEqual(LineCamera.strip(around: [CGRect(x: 100, y: 200, width: 50, height: 10)], fontSize: 10, angle: 0, page: page), CGRect(x: 0, y: 194.0 / 800, width: 1, height: 22.0 / 800))
        let sideways = LineCamera.strip(around: [CGRect(x: 100, y: 200, width: 10, height: 50)], fontSize: 10, angle: -90, page: page)
        XCTAssertEqual(sideways.height, 1)
        XCTAssertLessThan(sideways.width, 0.05)
        XCTAssertEqual(LineCamera.strip(around: [CGRect(x: 100, y: 200, width: 50, height: 50)], fontSize: 10, angle: 45, page: page).width, 142.0 / 600, accuracy: 0.001)
        XCTAssertEqual(LineCamera.strip(around: [], fontSize: 10, angle: 0, page: page), CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    func testPartsStayInsideThePageAndTheMemory() throws {
        let size = CGSize(width: 612, height: 792)
        let part = try XCTUnwrap(PagePart(area: CGRect(x: 0, y: 0.5, width: 1, height: 0.02), of: size, pageWidth: 3600))
        XCTAssertEqual(part.pageWidth, 3600)
        XCTAssertEqual(part.pageHeight, 4659)
        XCTAssertEqual(part.area.minY, 0.5, accuracy: 0.001)
        XCTAssertEqual(part.area.maxY, 0.52, accuracy: 0.001)
        let large = try XCTUnwrap(PagePart(area: CGRect(x: -1, y: -1, width: 9, height: 9), of: size, pageWidth: 9600))
        XCTAssertLessThanOrEqual(large.width * large.height, 7_600_000)
        XCTAssertEqual(large.width, large.pageWidth)
        XCTAssertEqual(large.height, large.pageHeight)
        XCTAssertNil(PagePart(area: .zero, of: size, pageWidth: 100))
        XCTAssertNil(PagePart(area: CGRect(x: 2, y: 0, width: 1, height: 1), of: size, pageWidth: 100))
        XCTAssertNil(PagePart(area: CGRect(x: 0, y: 0, width: 1, height: 1), of: size, pageWidth: .nan))
    }
}

final class EditWordsTests: XCTestCase {
    private func letter(_ text: String, _ step: FontStep = .refused) -> PlannedLetter { PlannedLetter(text: text, step: step, fontName: "F", explanation: "") }

    func testFontNamesReadLikeNames() {
        for (name, wanted) in [
            ("InstrumentSans-Regular", "Instrument Sans"), ("TimesNewRomanPSMT", "Times New Roman"), ("TimesNewRomanPS-BoldItalicMT", "Times New Roman Bold Italic"),
            ("GaramondPremrPro-It", "Garamond Premr Pro It"), ("CMR10", "CMR10"), ("Helvetica", "Helvetica"), ("ArialMT", "Arial"), ("Arial,Bold", "Arial Bold"),
            ("TT1A2o00", "TT1A2o00"), ("DejaVuSans", "Deja Vu Sans"), ("IBMPlexSans-Medium", "IBM Plex Sans Medium"), ("", "This font"), ("F", "F"), ("Times-Roman", "Times")
        ] { XCTAssertEqual(FontLabel.readable(name), wanted) }
    }

    func testMissingLettersAreNamed() {
        XCTAssertEqual(FontLabel.quoted([letter("Q")]), "“Q”")
        XCTAssertEqual(FontLabel.quoted([letter("Q"), letter("Q"), letter("Z")]), "“Q” and “Z”")
        XCTAssertEqual(FontLabel.quoted("QZJ".map { letter(String($0)) }), "“Q”, “Z” and “J”")
        XCTAssertEqual(FontLabel.quoted("QZJX7".map { letter(String($0)) }), "“Q”, “Z” and 3 more")
    }

    func testSizesStepToRoundNumbers() {
        XCTAssertEqual(LineSize.step(from: 11, by: 1), 11.5)
        XCTAssertEqual(LineSize.step(from: 11, by: -1), 10.5)
        XCTAssertEqual(LineSize.step(from: 10.91, by: 1), 11)
        XCTAssertEqual(LineSize.step(from: 10.909, by: -1), 10.5)
        XCTAssertEqual(LineSize.step(from: 16, by: 1), 17)
        XCTAssertEqual(LineSize.step(from: 16, by: -1), 15.5)
        XCTAssertEqual(LineSize.step(from: 23.9, by: -1), 23)
        XCTAssertEqual(LineSize.step(from: 2, by: -1), 2)
        XCTAssertEqual(LineSize.step(from: 400, by: 1), 400)
    }

    func testColoursAreOfferedOnceAndNamed() {
        let choices = LineColors.choices(original: 0x010101, page: [0x6E1F2A, 0x000000, 0x0000FF])
        XCTAssertEqual(choices.prefix(3), [0x010101, 0x6E1F2A, 0x0000FF])
        XCTAssertEqual(Set(choices).count, choices.count)
        XCTAssertFalse(choices.contains(0))
        for (color, name) in [(0x000000, "Black"), (0xFFFFFF, "White"), (0x6E1F2A, "Dark red"), (0x1F4E79, "Dark blue"), (0x2E6B3E, "Dark green"), (0xFF0000, "Red"), (0x808080, "Grey")] as [(UInt32, String)] {
            XCTAssertEqual(LineColors.name(color), name)
        }
    }
}

@MainActor
final class LineSessionTests: EngineTestCase {
    private var copy: WorkingCopy!

    private func begin(_ text: String = "Invoice total 120", in file: String = "letter.pdf", fonts: FontLibrary? = nil) async throws -> (LineSession, QuireDocument) {
        copy = try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: fixture(file))
        let document = try await QuireEngine(fonts: fonts ?? appFonts()).openDocument(copy.working)
        return (try await session(text, in: document), document)
    }

    private func session(_ text: String, in document: QuireDocument, resuming draft: LineDraft? = nil) async throws -> LineSession {
        let session = try await LineSession(line: line(text, in: document), pageSize: document.pageSizes[0], editor: document, drafts: LineDraftStore(copy: copy), resuming: draft)
        let saver = EditSaver(editor: document, copy: copy)
        session.store = { _ = try await saver.apply($0, accepting: $1) }
        session.shown(pageWidth: 1224, isNight: false)
        return session
    }

    private func type(_ text: String, _ session: LineSession) { session.type(text, selection: text.utf16.count..<text.utf16.count) }

    func testAnUnchangedLineShowsThePageItself() async throws {
        let (session, _) = try await begin()
        await session.settle()
        XCTAssertNil(session.picture)
        XCTAssertNotNil(session.layout)
        XCTAssertEqual(session.label.text, "Instrument Sans – Original")
        XCTAssertFalse(session.isChanged)
        await session.finish()
        XCTAssertEqual(session.phase, .closed)
        XCTAssertEqual(VersionStore(copy: copy).list(), [])
    }

    func testTheCheckedPictureIsWhatThePageBecomes() async throws {
        let (session, document) = try await begin()
        type("Invoice total 345", session)
        await session.settle()
        let picture = try XCTUnwrap(session.picture)
        XCTAssertEqual(picture.kind, .checked)
        XCTAssertTrue(session.isSettled)
        await session.finish()
        XCTAssertEqual(session.phase, .closed)
        let part = picture.part
        let page = try await document.renderRegion(CGRect(x: part.left, y: part.top, width: part.width, height: part.height), ofPage: 0, pixelWidth: part.pageWidth)
        XCTAssertEqual(page.pixels, picture.image.pixels)
        let reopened = try await QuireEngine(fonts: appFonts()).openDocument(copy.working)
        let stored = try await texts(reopened)
        XCTAssertTrue(stored.contains("Invoice total 345"))
    }

    func testTheSketchLooksLikeTheResult() async throws {
        for file in ["letter.pdf", "rotated.pdf"] {
            let (session, document) = try await begin(in: file)
            await session.settle()
            let plan = try await document.plan(session.line, text: "Invoice 345 total")
            let part = try XCTUnwrap(PagePart(area: LineCamera.strip(around: [session.line.bounds], fontSize: 14, angle: session.line.angle, page: document.pageSizes[0]), of: document.pageSizes[0], pageWidth: 1224))
            let sketch = try await document.sketch(plan, on: document.backdrop(for: session.line, part: part))
            let checked = try await document.check(plan)
            XCTAssertTrue(checked.canApply)
            let picture = try await document.picture(of: checked, part: part)
            let (first, second) = (sketch.inkedPixels, picture.inkedPixels)
            XCTAssertGreaterThan(second, 500)
            XCTAssertLessThan(abs(first - second), second / 8, file)
            let state = try await document.state()
            XCTAssertFalse(state.canUndo, "looking changes nothing")
        }
    }

    func testSizeAndColourAreStoredWithTheText() async throws {
        let (session, document) = try await begin()
        session.choose(size: 18)
        session.choose(color: 0x6E1F2A)
        XCTAssertTrue(session.isChanged)
        await session.settle()
        XCTAssertEqual(session.picture?.kind, .checked)
        type("Invoice total 345", session)
        await session.finish()
        XCTAssertEqual(session.phase, .closed, session.problem ?? session.refusal ?? "")
        let reopened = try await QuireEngine(fonts: appFonts()).openDocument(copy.working)
        let line = try await line("Invoice total 345", in: reopened)
        XCTAssertEqual(line.fontSize, 18, accuracy: 0.01)
        XCTAssertEqual(line.color, 0x6E1F_2AFF)
        XCTAssertEqual(line.fontName, "InstrumentSans-Regular")
        XCTAssertEqual(line.baselineStart.x, 72, accuracy: 0.01)
        let others = try await document.page(0).lines.filter { $0.text != line.text }
        XCTAssertEqual(others.map(\.fontSize), [30, 14, 14])
        XCTAssertEqual(Set(others.map(\.color)), [0x0000_00FF])
    }

    func testAnAbsurdSizeIsRefused() async throws {
        let (session, _) = try await begin()
        for size in [0.2, 400, 5000, -3] {
            session.choose(size: size)
            await session.settle()
            XCTAssertNotNil(session.refusal, "\(size)")
            XCTAssertNotEqual(session.picture?.kind, .checked)
        }
        session.choose(size: nil)
        await session.settle()
        XCTAssertNil(session.refusal)
    }

    /// Turning the phone takes the zoom away and brings it back.
    func testDoneWorksAfterThePageChangedItsSizeAndBack() async throws {
        let (session, _) = try await begin()
        type("Invoice total 345", session)
        await session.settle()
        session.shown(pageWidth: 600, isNight: false)
        session.shown(pageWidth: 1224, isNight: false)
        await session.finish()
        XCTAssertEqual(session.phase, .closed)
        XCTAssertEqual(VersionStore(copy: copy).list().count, 1)
    }

    func testFastTypingEndsWithTheLastWord() async throws {
        let (session, _) = try await begin()
        for count in 1...17 {
            type(String("Invoice total 345".prefix(count)), session)
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        await session.finish()
        XCTAssertEqual(session.phase, .closed)
        let reopened = try await QuireEngine(fonts: appFonts()).openDocument(copy.working)
        let stored = try await texts(reopened)
        XCTAssertTrue(stored.contains("Invoice total 345"), "\(stored)")
        XCTAssertEqual(VersionStore(copy: copy).list().count, 1)
    }

    func testAMissingLetterWaitsForAChoice() async throws {
        let (session, _) = try await begin(fonts: appFonts("InstrumentSerif"))
        type("Invoice sum 120", session)
        await session.settle()
        XCTAssertEqual(session.label.text, "“m” isn't in this font – Choose a match")
        XCTAssertEqual(session.label.action, .chooseMatch)
        XCTAssertEqual(session.layout?.missing.map(\.text), ["m"])
        XCTAssertEqual(session.picture?.kind, .sketch)
        await session.finish()
        XCTAssertEqual(session.phase, .typing, "nothing happens without a choice")
        XCTAssertEqual(VersionStore(copy: copy).list(), [])

        session.choose(try XCTUnwrap(session.candidates.first).face)
        await session.settle()
        XCTAssertEqual(session.picture?.kind, .checked)
        XCTAssertEqual(session.layout?.foreign.map(\.text), ["m"], "still underlined")
        XCTAssertEqual(session.layout?.missing, [])
        XCTAssertFalse(session.candidates.isEmpty, "another one can be tried")
        XCTAssertTrue(session.label.text.hasPrefix("Instrument Sans – “m” from Instrument Serif"), session.label.text)
        await session.finish()
        XCTAssertEqual(session.phase, .closed)
    }

    func testWithoutAnyFontItOffersToImportOne() async throws {
        let (session, _) = try await begin()
        type("Invoice sum 120", session)
        await session.settle()
        XCTAssertEqual(session.label.action, .importFont)
    }

    func testNoFontIsOfferedForLettersThatNoneCanGive() async throws {
        let (session, _) = try await begin(fonts: appFonts("Instrument"))
        for letter in ["ש", "😀", "ن"] {
            type("Invoice total 120 " + letter, session)
            await session.settle()
            XCTAssertEqual(session.label.text, "“\(letter)” – Can't be added yet")
            XCTAssertEqual(session.candidates, [])
            await session.finish()
            XCTAssertEqual(session.phase, .typing)
        }
        XCTAssertEqual(VersionStore(copy: copy).list(), [])
    }

    func testAsksBeforeCoveringSomething() async throws {
        let (session, _) = try await begin(in: "obstacle.pdf")
        type("Invoice total 120 and thirty", session)
        await session.settle()
        XCTAssertEqual(session.notes.filter(\.needsConsent).map(\.text), ["The text runs over something else."])
        await session.finish()
        XCTAssertEqual(session.phase, .asking)
        type("Invoice total 120 and", session)
        XCTAssertEqual(session.phase, .typing, "typing answers the question too")
        type("Invoice total 120 and thirty", session)
        await session.finish()
        await session.finish(accepting: true)
        XCTAssertEqual(session.phase, .closed)
        XCTAssertEqual(VersionStore(copy: copy).list().count, 1)
    }

    func testARefusalIsNeverShownOnThePage() async throws {
        let (session, _) = try await begin()
        for text in ["", "   ", "Invoice total 120 " + String(repeating: "and thirty ", count: 12) + "days"] {
            type(text, session)
            await session.settle()
            XCTAssertEqual(session.standIn, text)
            XCTAssertEqual(session.picture?.kind, .backdrop)
            XCTAssertNotNil(session.refusal)
            await session.finish()
            XCTAssertEqual(session.phase, .typing)
        }
        type("Invoice total 120", session)
        await session.settle()
        XCTAssertNil(session.refusal)
        XCTAssertNil(session.standIn)
        XCTAssertNil(session.picture)
    }

    func testAFailedStoreKeepsTheWords() async throws {
        let (session, document) = try await begin()
        type("Invoice total 345", session)
        await session.settle()
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o555)], ofItemAtPath: copy.folder.path)
        await session.finish()
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: copy.folder.path)
        XCTAssertEqual(session.phase, .typing)
        XCTAssertNotNil(session.problem)
        XCTAssertEqual(session.text, "Invoice total 345")
        let before = try await texts(document)
        XCTAssertTrue(before.contains("Invoice total 120"))
        await session.finish()
        XCTAssertEqual(session.phase, .closed, "the second try works without typing anything")
        let after = try await texts(document)
        XCTAssertTrue(after.contains("Invoice total 345"))
    }

    func testNothingIsStoredAfterTheReaderHasLeft() async throws {
        let (session, document) = try await begin()
        type("Invoice total 345", session)
        let finishing = Task { await session.finish() }
        await Task.yield()
        session.keepDraft()
        session.leave()
        await finishing.value
        XCTAssertEqual(session.phase, .closed)
        XCTAssertEqual(VersionStore(copy: copy).list(), [])
        let found = try await LineDraftStore(copy: copy).resume(with: document)
        XCTAssertEqual(found?.draft.text, "Invoice total 345")
        XCTAssertEqual(found?.line.text, "Invoice total 120")
    }

    func testADraftSurvivesAPageThatCantBeRead() async throws {
        let (session, document) = try await begin()
        type("Invoice total 345", session)
        session.keepDraft()
        let drafts = LineDraftStore(copy: copy!)
        let reading = Task { try await drafts.resume(with: document) }
        reading.cancel()
        _ = try? await reading.value
        XCTAssertNotNil(drafts.load())
        session.leave()
        _ = try await document.apply(document.plan(line("Invoice total 120", in: document), text: "Invoice 120"))
        let gone = try await drafts.resume(with: document)
        XCTAssertNil(gone?.draft)
        XCTAssertNil(drafts.load(), "its line is gone")
    }

    func testNothingCanBeTypedWhileStoring() async throws {
        let (session, _) = try await begin()
        session.store = { [weak session] _, _ in
            session?.type("Too late", selection: 0..<0)
            XCTAssertEqual(session?.text, "Invoice total 345")
            session?.leave()
            XCTAssertEqual(session?.phase, .saving, "what has begun is finished")
        }
        type("Invoice total 345", session)
        await session.finish()
        XCTAssertEqual(session.phase, .closed)
    }

    func testAnInterruptedLineComesBack() async throws {
        let (session, document) = try await begin()
        session.choose(.right)
        type("Invoice total 34", session)
        session.keepDraft()
        let draft = try XCTUnwrap(LineDraftStore(copy: copy).load())
        let lines = try await document.page(0).lines
        XCTAssertEqual(draft.find(in: lines)?.text, "Invoice total 120")
        let again = try await self.session("Invoice total 120", in: document, resuming: draft)
        XCTAssertEqual(again.text, "Invoice total 34")
        XCTAssertEqual(again.options.anchor, .right)
        XCTAssertTrue(again.isChanged)
        type("Invoice total 345", again)
        await again.finish()
        XCTAssertEqual(again.phase, .closed)
        XCTAssertNil(LineDraftStore(copy: copy).load(), "it is stored now")
        let changed = try await document.page(0).lines
        XCTAssertNil(draft.find(in: changed))
    }

    func testPuttingALineBackLosesNothing() async throws {
        let (session, _) = try await begin()
        type("Invoice total 345", session)
        session.choose(.right)
        session.putBack()
        XCTAssertEqual(session.text, "Invoice total 120")
        XCTAssertFalse(session.isChanged)
        XCTAssertTrue(session.canBringBack)
        session.bringBack()
        XCTAssertEqual(session.text, "Invoice total 345")
        XCTAssertEqual(session.options.anchor, .right)
        XCTAssertFalse(session.canBringBack)
        session.putBack()
        await session.finish()
        XCTAssertEqual(session.phase, .closed)
        XCTAssertEqual(VersionStore(copy: copy).list(), [])
    }

    /// From a key to the picture on the page, without the screen's own part.
    func testEveryKeystrokeShowsAtOnceAndNothingJumps() async throws {
        let (session, document) = try await begin()
        await session.settle()
        var times: [TimeInterval] = []
        var text = "Invoice total 120"
        let part = try XCTUnwrap(PagePart(area: LineCamera.strip(around: [session.line.bounds], fontSize: 14, angle: 0, page: document.pageSizes[0]), of: document.pageSizes[0], pageWidth: 1836))
        let backdrop = try await document.backdrop(for: session.line, part: part)
        for letter in " due in thirty days" {
            text.append(letter)
            let start = Date()
            let plan = try await document.plan(session.line, text: text)
            _ = try await document.sketch(plan, on: backdrop)
            times.append(-start.timeIntervalSinceNow)
        }
        let plan = try await document.plan(session.line, text: text)
        let sketch = try await document.sketch(plan, on: backdrop).pixels
        let picture = try await document.picture(of: document.check(plan), part: part).pixels
        // Ink of one picture without any in the other one within a pixel would be seen as a jump.
        func strangers(_ first: [UInt8], _ second: [UInt8]) -> Int {
            func dark(_ pixels: [UInt8], _ x: Int, _ y: Int) -> Bool { pixels[(y * part.width + x) * 4] < 110 }
            var count = 0
            for y in 1..<part.height - 1 {
                for x in 1..<part.width - 1 where dark(first, x, y) {
                    let isNear = (-1...1).contains { dy in (-1...1).contains { dx in second[((y + dy) * part.width + x + dx) * 4] < 170 } }
                    if !isNear { count += 1 }
                }
            }
            return count
        }
        XCTAssertEqual(strangers(sketch, picture), 0)
        XCTAssertEqual(strangers(picture, sketch), 0)
        times.sort()
        print(String(format: "MEASURED a keystroke, planned and drawn at 3x: %.0f ms, at most %.0f ms", times[times.count / 2] * 1000, (times.last ?? 0) * 1000))
    }

    func testCancellingForgetsEverything() async throws {
        let (session, document) = try await begin()
        type("Invoice total 345", session)
        session.keepDraft()
        session.cancel()
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertNil(LineDraftStore(copy: copy).load())
        let state = try await document.state()
        XCTAssertFalse(state.canUndo)
        XCTAssertEqual(try Data(contentsOf: copy.working), try Data(contentsOf: copy.original))
    }

    func testFollowsADocumentThatChangedMeanwhile() async throws {
        let (session, document) = try await begin()
        _ = try await document.apply(document.plan(line("Thank you for reading", in: document), text: "Thank you"))
        type("Invoice total 345", session)
        await session.finish()
        XCTAssertEqual(session.phase, .closed, session.problem ?? "")
        let after = try await texts(document)
        XCTAssertTrue(after.contains("Invoice total 345") && after.contains("Thank you"))
    }

    func testFindsTheLineUnderAFinger() async throws {
        let document = try await open("letter.pdf")
        let lines = try await document.page(0).lines
        XCTAssertEqual(LineFinder.line(at: CGPoint(x: 80, y: 148), in: lines, reach: 0)?.text, "Invoice total 120")
        XCTAssertEqual(LineFinder.line(at: CGPoint(x: 60, y: 160), in: lines, reach: 20)?.text, "Invoice total 120")
        XCTAssertNil(LineFinder.line(at: CGPoint(x: 60, y: 300), in: lines, reach: 20))
    }
}
