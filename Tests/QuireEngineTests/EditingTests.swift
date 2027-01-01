import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

final class EditingTests: EngineTestCase {
    func testReadsLines() async throws {
        let document = try await open("letter.pdf")
        let page = try await document.page(0)
        XCTAssertEqual(page.kind, .text)
        XCTAssertEqual(page.lines.map(\.text), ["Statement", "Invoice total 120", "Due within thirty days", "Thank you for reading"])
        let line = page.lines[1]
        XCTAssertTrue(line.isEditable)
        XCTAssertEqual(line.fontName, "InstrumentSans-Regular")
        XCTAssertEqual(line.fontSize, 14, accuracy: 0.01)
        XCTAssertEqual(line.color, 0x0000_00FF)
        XCTAssertEqual(line.baselineStart.x, 72, accuracy: 0.01)
        XCTAssertEqual(line.baselineStart.y, 792 - 640, accuracy: 0.01)
        XCTAssertEqual(line.angle, 0, accuracy: 0.01)
        XCTAssertTrue(line.bounds.contains(CGPoint(x: 80, y: 792 - 643)))
    }

    func testFindsTheTappedLine() async throws {
        let document = try await open("letter.pdf")
        let hit = try await document.line(at: CGPoint(x: 100, y: 792 - 603), onPage: 0)
        XCTAssertEqual(hit?.text, "Due within thirty days")
        let miss = try await document.line(at: CGPoint(x: 500, y: 40), onPage: 0)
        XCTAssertNil(miss)
    }

    func testRotatedPagesUseDisplayedPositions() async throws {
        let document = try await open("rotated.pdf")
        XCTAssertEqual(document.pageSizes, [CGSize(width: 720, height: 540)])
        let line = try await line("Invoice total 120", in: document)
        XCTAssertEqual(line.angle, 90, accuracy: 0.01)
        XCTAssertGreaterThan(line.bounds.height, line.bounds.width)
        let hit = try await document.line(at: CGPoint(x: line.bounds.midX, y: line.bounds.midY), onPage: 0)
        XCTAssertEqual(hit, line)
    }

    func testEditSaveAndReopen() async throws {
        let document = try await open("letter.pdf")
        let plan = try await document.plan(line("Invoice total 120", in: document), text: "Invoice total 345")
        XCTAssertTrue(plan.canApply, plan.message)
        XCTAssertEqual(plan.step, .original)
        XCTAssertEqual(plan.fontName, "InstrumentSans-Regular")
        XCTAssertEqual(plan.requiredConsent, [])
        let receipt = try await document.apply(plan)
        XCTAssertTrue(receipt.state.canUndo)
        XCTAssertGreaterThan(receipt.lettersChecked, 0)

        let saved = folder.appendingPathComponent("letter.pdf")
        try await document.save(to: saved)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".") }, [])
        let reopened = try await QuireEngine(fonts: appFonts()).openDocument(saved)
        let line = try await line("Invoice total 345", in: reopened)
        XCTAssertEqual(line.fontName, "InstrumentSans-Regular")
        XCTAssertEqual(line.fontSize, 14, accuracy: 0.01)
        XCTAssertEqual(line.styleCount, 1)
        let others = try await texts(reopened)
        XCTAssertEqual(others, ["Statement", "Invoice total 345", "Due within thirty days", "Thank you for reading"])
    }

    func testCompletesFromTheFullFont() async throws {
        let document = try await open("letter.pdf", fonts: appFonts("InstrumentSans"))
        let plan = try await document.plan(line("Invoice total 120", in: document), text: "Invoice sum 120")
        XCTAssertTrue(plan.canApply, plan.message)
        XCTAssertEqual(plan.step, .completed)
        XCTAssertEqual(plan.letters.filter { $0.step == .completed }.map(\.text), ["m"])
        XCTAssertTrue(plan.consequences.contains(.fontChanged))
        _ = try await document.apply(plan)
        let text = try await texts(document)
        XCTAssertTrue(text.contains("Invoice sum 120"), "\(text)")
    }

    func testOffersAMatchButNeverUsesItUnasked() async throws {
        let document = try await open("letter.pdf", fonts: appFonts("InstrumentSerif"))
        let original = try await line("Invoice total 120", in: document)
        let refused = try await document.plan(original, text: "Invoice sum 120")
        XCTAssertFalse(refused.canApply)
        XCTAssertEqual(refused.refusedLetters.map(\.text), ["m"])
        await assertThrows(.refused(refused.message)) { try await document.apply(refused) }

        let choice = try XCTUnwrap(refused.candidates.first)
        XCTAssertTrue(choice.coversAllLetters && choice.isAllowed)
        XCTAssertEqual(refused.candidates.map(\.score), refused.candidates.map(\.score).sorted())
        let matched = try await document.plan(original, text: "Invoice sum 120", options: EditOptions(match: choice.face))
        XCTAssertTrue(matched.canApply, matched.message)
        XCTAssertEqual(matched.step, .matched)
        _ = try await document.apply(matched)
        let line = try await line("Invoice sum 120", in: document)
        XCTAssertGreaterThan(line.styleCount, 1)
    }

    func testRefusesALetterNothingCanDraw() async throws {
        let document = try await open("letter.pdf")
        let plan = try await document.plan(line("Invoice total 120", in: document), text: "Invoice sum 120")
        XCTAssertFalse(plan.canApply)
        XCTAssertEqual(plan.step, .refused)
        XCTAssertTrue(plan.message.contains("m"), plan.message)
        let state = try await document.state()
        XCTAssertFalse(state.canUndo)
    }

    func testUndoAndRedo() async throws {
        let document = try await open("letter.pdf")
        let before = try await document.renderPage(0, pixelWidth: 612).pixels
        _ = try await document.apply(document.plan(line("Invoice total 120", in: document), text: "Invoice 120"))
        let after = try await document.renderPage(0, pixelWidth: 612).pixels
        XCTAssertNotEqual(before, after)
        let undone = try await document.undo()
        XCTAssertFalse(undone.canUndo)
        XCTAssertTrue(undone.canRedo)
        let restored = try await document.renderPage(0, pixelWidth: 612).pixels
        XCTAssertEqual(before, restored)
        let redone = try await document.redo()
        XCTAssertTrue(redone.canUndo)
        let again = try await texts(document)
        XCTAssertTrue(again.contains("Invoice 120"))
        let same = try await document.redo()
        XCTAssertEqual(same, redone, "nothing left to redo")
    }

    func testOldLinesAndPlansAreRefused() async throws {
        let document = try await open("letter.pdf")
        let first = try await line("Invoice total 120", in: document), second = try await line("Due within thirty days", in: document)
        let plan = try await document.plan(first, text: "Invoice 120"), other = try await document.plan(second, text: "Due thirty days")
        _ = try await document.apply(plan)
        await assertThrows(.outOfDate) { try await document.apply(other) }
        await assertThrows(.outOfDate) { try await document.plan(second, text: "Due") }
        let stranger = try await open("letter.pdf")
        do {
            _ = try await stranger.apply(plan)
            XCTFail("A plan must not reach another document")
        } catch {}
        let fresh = try await line("Due within thirty days", in: document), same = try await open("letter.pdf")
        _ = try await same.apply(same.plan(self.line("Invoice total 120", in: same), text: "Invoice 120"))
        await assertThrows(.outOfDate) { try await same.plan(fresh, text: "Due") }
    }

    func testAsksBeforeCoveringOtherContent() async throws {
        let document = try await open("obstacle.pdf")
        let line = try await line("Invoice total 120", in: document)
        let plan = try await document.plan(line, text: "Invoice total 120 and thirty")
        XCTAssertTrue(plan.canApply, plan.message)
        XCTAssertEqual(plan.requiredConsent, .runOverContent)
        XCTAssertTrue(plan.consequences.contains(.runsOverContent))
        do {
            _ = try await document.apply(plan)
            XCTFail("It needs consent")
        } catch {
            guard case EngineError.needsConsent(.runOverContent, _) = error else { return XCTFail("\(error)") }
        }
        let untouched = try await texts(document)
        XCTAssertTrue(untouched.contains("Invoice total 120"))
        _ = try await document.apply(plan, accepting: .runOverContent)
        let edited = try await texts(document)
        XCTAssertTrue(edited.contains("Invoice total 120 and thirty"))
    }

    func testADraftAsksTheSameAndIsCheckedToo() async throws {
        let document = try await open("obstacle.pdf")
        let plan = try await document.plan(line("Invoice total 120", in: document), text: "Invoice total 120 and thirty", options: EditOptions(isDraft: true))
        XCTAssertEqual(plan.requiredConsent, .runOverContent)
        do {
            _ = try await document.apply(plan)
            XCTFail("It needs consent")
        } catch { guard case EngineError.needsConsent = error else { return XCTFail("\(error)") } }
        let checked = try await document.check(plan)
        XCTAssertTrue(checked.canApply)
        let receipt = try await document.apply(plan, accepting: .runOverContent)
        XCTAssertGreaterThan(receipt.pagesCompared, 0)
    }

    func testNeverLeavesThePage() async throws {
        let document = try await open("letter.pdf")
        let text = "Invoice total 120 " + String(repeating: "and thirty ", count: 12) + "days"
        let plan = try await document.plan(line("Invoice total 120", in: document), text: text)
        XCTAssertFalse(plan.canApply)
        XCTAssertTrue(plan.consequences.contains(.leavesPage))
    }

    func testAlignment() async throws {
        let document = try await open("letter.pdf")
        let line = try await line("Invoice total 120", in: document)
        for (anchor, start, end) in [(LineAnchor.left, true, false), (.right, false, true)] {
            let plan = try await document.plan(line, text: "Invoice 120", options: EditOptions(anchor: anchor))
            XCTAssertEqual(plan.anchor, anchor)
            XCTAssertEqual(abs(plan.newBounds.minX - line.bounds.minX) < 0.1, start)
            XCTAssertEqual(abs(plan.newBounds.maxX - line.bounds.maxX) < 0.1, end)
        }
    }

    func testOddText() async throws {
        let document = try await open("letter.pdf")
        let line = try await line("Invoice total 120", in: document)
        await assertThrows(.refused("The new text contains an unknown letter.")) { try await document.plan(line, text: "Invoice\0 total") }
        for text in ["", " ", "Invoice\ntotal", "שלום", "👩‍👩‍👧", "\u{FFFD}", "e\u{301}", String(repeating: "I", count: 5000)] {
            let plan = try await document.plan(line, text: text)
            guard plan.canApply else { continue }
            _ = try await document.apply(plan, accepting: plan.requiredConsent)
            _ = try await document.undo()
            XCTFail("\(text.prefix(20)) was accepted")
        }
    }

    func testSimpleReplace() async throws {
        let document = try await open("letter.pdf", fonts: appFonts("InstrumentSans"))
        let lines = try await document.lines(onPage: 0)
        let same = try await document.replace(lines[1], with: "Invoice total 345")
        XCTAssertEqual(same, .replaced(font: "InstrumentSans-Regular", source: .original))
        let stale = try await document.replace(lines[1], with: "Invoice")
        XCTAssertEqual(stale, .refused(reason: EngineError.outOfDate.localizedDescription))
        let current = try await document.lines(onPage: 0)
        let completed = try await document.replace(current[1], with: "Invoice sum 345")
        guard case .replaced("InstrumentSans-Regular", .completed(let source)) = completed else { return XCTFail("\(completed)") }
        XCTAssertTrue(source.contains("Instrument Sans"), source)
    }

    func testFailedSaveIsReported() async throws {
        let document = try await open("letter.pdf")
        do {
            try await document.save(to: folder.appendingPathComponent("missing/letter.pdf"))
            XCTFail("Saving into a missing folder can't work")
        } catch let error as EngineError {
            guard case .cannotSave(let message) = error else { return XCTFail("\(error)") }
            XCTAssertFalse(message.isEmpty)
        }
    }

    func testADamagedFileCanStillBeRead() async throws {
        let file = try fixture("letter.pdf")
        var data = try Data(contentsOf: file)
        let count = try XCTUnwrap(data.range(of: Data("/Type /Pages /Count 1".utf8)))
        data[count.upperBound - 1] = UInt8(ascii: "2")
        try data.write(to: file)
        let document = try await QuireEngine(fonts: appFonts()).openDocument(file)
        XCTAssertNil(document.lineEditor)
        let picture = try await document.renderPage(0, pixelWidth: 612)
        XCTAssertGreaterThan(picture.inkedPixels, 100)
    }

    func testALargeFileIsReadFromTheDisk() async throws {
        let file = try fixture("letter.pdf"), fonts = try appFonts()
        let document = try await EngineQueue.shared.run(.editing) { _ in try QuireDocument(file, fonts: fonts, largestEditable: 1000) }
        XCTAssertNil(document.lineEditor)
        let usual = try await open("letter.pdf").renderPage(0, pixelWidth: 612).pixels
        // The app replaces files while they are open. What was opened stays readable.
        try Data("%PDF-1.7 something else".utf8).write(to: file, options: .atomic)
        let picture = try await document.renderPage(0, pixelWidth: 612).pixels
        XCTAssertEqual(picture, usual)
    }

    func testBadFiles() async throws {
        let engine = QuireEngine(fonts: try appFonts())
        let letter = try Data(contentsOf: fixture("letter.pdf"))
        for (name, data) in [("empty", Data()), ("text", Data("hello".utf8)), ("header", Data("%PDF-1.7\n".utf8)), ("half", letter.prefix(letter.count / 2))] {
            let file = folder.appendingPathComponent(name + ".pdf")
            try data.write(to: file)
            if let document = try? await engine.openDocument(file) { _ = try? await document.page(0) }
        }
        do {
            _ = try await engine.openDocument(folder.appendingPathComponent("nothing.pdf"))
            XCTFail("There is no such file")
        } catch { XCTAssertTrue(error is DocumentError) }
        do {
            _ = try await engine.openDocument(fixture("locked.pdf"))
            XCTFail("It needs a password")
        } catch { XCTAssertEqual(error as? DocumentError, .needsPassword) }
    }
}
