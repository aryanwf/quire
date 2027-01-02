import XCTest
@testable import QuireCore

/// What filling in on the page needs to know without a screen.
final class FillingTests: TemporaryFolderTestCase {
    private func copy() throws -> WorkingCopy {
        try write("%PDF- original", to: "A.pdf")
        return try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: folder.appendingPathComponent("A.pdf"))
    }

    private let half: (Character) -> Double = { _ in 0.5 }

    // MARK: Fonts

    func testFontsAreFoundByTheirNames() {
        let arial = FieldFace("ABCDEF+Arial-BoldMT"), times = FieldFace("Times-Italic"), courier = FieldFace("Courier"), sans = FieldFace("MSSansSerif")
        XCTAssertEqual(arial.name, "Arial-BoldMT")
        XCTAssertEqual(arial.systemNames, ["Arial-BoldMT", "Helvetica-Bold"])
        XCTAssertEqual(times.systemNames.first, "TimesNewRomanPS-ItalicMT")
        XCTAssertEqual(courier.systemNames.first, "Courier")
        XCTAssertEqual(sans.kind, .sans)
        XCTAssertEqual(FieldFace("").systemNames.first, "Helvetica")
        XCTAssertEqual(FieldFace("Abc+Font").name, "Abc+Font", "not the mark of a subset")
    }

    // MARK: Places

    func testOneLineStandsInTheMiddle() {
        let layout = FieldLayout(field("a", at: CGRect(x: 0, y: 0, width: 200, height: 20)), text: "Anna", width: half)
        XCTAssertEqual(layout.size, 12)
        XCTAssertEqual(layout.border, 1)
        XCTAssertEqual(layout.margin, 2)
        // The middle of the font's box is the middle of the field.
        XCTAssertEqual(layout.baseline - 0.949 * 12, 20 - (layout.baseline + 0.207 * 12), accuracy: 1e-9)
    }

    func testTurnedFieldsAreMeasuredUpright() {
        let layout = FieldLayout(field("a", at: CGRect(x: 0, y: 0, width: 20, height: 200), rotation: 90), text: "", width: half)
        XCTAssertEqual(layout.box, CGSize(width: 200, height: 20))
    }

    func testAutomaticSizesFollowTheText() {
        let box = CGRect(x: 0, y: 0, width: 100, height: 23.12)
        func size(_ text: String, _ traits: FormField.Traits = [], most: Int? = nil) -> Double {
            FieldLayout(field("a", at: box, traits: traits.union(.autoSize), maxLength: most), text: text, width: half).size
        }
        XCTAssertEqual(size("A"), (23.12 - 3) / 1.156, accuracy: 1e-9, "as high as the box")
        XCTAssertEqual(size(String(repeating: "a", count: 20)), 96 / 10, accuracy: 1e-9, "as long as the box")
        XCTAssertEqual(size(String(repeating: "a", count: 500)), 4, "never unreadable")
        XCTAssertEqual(size("123", .comb, most: 20), 10, accuracy: 1e-9, "as wide as a cell")
        XCTAssertEqual(size("one", .multiline), 12)
        XCTAssertLessThan(size("one\ntwo\nthree", .multiline), 12)
        XCTAssertEqual(FieldLayout(field("a", at: box), text: String(repeating: "a", count: 500), width: half).size, 12, "a fixed size stays")
    }

    func testLinesAreCountedAsTheyWrap() {
        func lines(_ text: String, _ room: Double) -> Int { FieldLayout.lines(text, room: room, width: half) }
        XCTAssertEqual(lines("", 5), 1)
        XCTAssertEqual(lines("one two", 5), 1)
        XCTAssertEqual(lines("one two", 2), 2)
        XCTAssertEqual(lines("one two three four", 5), 2)
        XCTAssertEqual(lines("one two three four", 4.5), 3)
        XCTAssertEqual(lines("abcdefgh", 2), 2, "a word that is longer than the line")
        XCTAssertEqual(lines("a\n\nb", 2), 3)
    }

    func testLettersStandInTheirCells() {
        let widths = [4.0, 6, 5]
        func middles(_ alignment: FormField.Alignment) -> [Double] {
            let (lead, gaps) = FieldLayout.cells(widths, cell: 20, count: 9, alignment: alignment)
            var x = lead
            return zip(widths, gaps).map { width, gap in
                defer { x += width + gap }
                return x + width / 2
            }
        }
        XCTAssertEqual(middles(.left), [10, 30, 50])
        XCTAssertEqual(middles(.center), [70, 90, 110])
        XCTAssertEqual(middles(.right), [130, 150, 170])
        XCTAssertEqual(FieldLayout.cells([], cell: 20, count: 9, alignment: .right).lead, 170, "the caret waits in the last cell")
    }

    func testPaperIsWhatMostOfAFieldShows() {
        XCTAssertNil(FieldTint.paper([]))
        XCTAssertEqual(FieldTint.paper([0xFFFFFF, 0xFFFFFF, 0xFEFEFE, 0x000000, 0x000000]), 0xFFFFFF)
        XCTAssertEqual(FieldTint.paper([0xDDEEFF, 0xDDEEFF, 0x000000]), 0xDDEEFF)
    }

    // MARK: Typing

    private func inserted(_ new: String, _ range: NSRange, _ old: String, _ field: FormField) -> String { FieldTyping.insertion(of: new, in: range, of: old, field: field).text }

    func testPastingOnOneLine() {
        let end = NSRange(location: 0, length: 0)
        XCTAssertEqual(inserted("one\r\ntwo\n", end, "", field("a")), "one two")
        XCTAssertEqual(inserted("one\ntwo\n", end, "", field("a", traits: .multiline)), "one\ntwo\n")
        XCTAssertEqual(inserted("\n", end, "", field("a")), "")
    }

    func testTheLimitCountsLikeTheEngine() {
        let code = field("a", maxLength: 5)
        XCTAssertEqual(inserted("12345678", NSRange(location: 0, length: 0), "", code), "12345")
        XCTAssertEqual(inserted("xyz", NSRange(location: 1, length: 1), "1234", code), "xy", "what it replaces makes room")
        XCTAssertEqual(inserted("", NSRange(location: 0, length: 1), "12345678", code), "", "deleting always works")
        let family = FieldTyping.insertion(of: "👩‍👧", in: NSRange(location: 3, length: 0), of: "123", field: code)
        XCTAssertEqual(family.text, "", "three, and there is room for two")
        XCTAssertTrue(family.isCut)
        XCTAssertEqual(inserted("e\u{301}e\u{301}", NSRange(location: 3, length: 0), "123", code), "e\u{301}e\u{301}")
        XCTAssertFalse(FieldTyping.insertion(of: "12", in: NSRange(location: 0, length: 0), of: "", field: code).isCut)
    }

    func testLettersThatWerePutTogetherAreCutAtTheCaret() {
        var found = FieldTyping.limited("東京都x", most: 3, caret: 3)
        XCTAssertEqual(found.text, "東京x")
        XCTAssertEqual(found.caret, 2)
        found = FieldTyping.limited("abcd", most: 2, caret: 0)
        XCTAssertEqual(found.text, "ab")
        XCTAssertEqual(FieldTyping.limited("abcd", most: nil, caret: 4).text, "abcd")
        XCTAssertEqual(FieldTyping.limited("ab", most: 2, caret: 99).caret, 99, "nothing to do")
    }

    func testTheKeyboardHelpsWithoutHarm() {
        XCTAssertEqual(FieldTyping.keyboard(for: field("a"), name: "First name"), .init())
        XCTAssertEqual(FieldTyping.keyboard(for: field("a"), name: "E-mail address").kind, .email)
        XCTAssertEqual(FieldTyping.keyboard(for: field("a"), name: "ZIP code").kind, .numbers)
        XCTAssertEqual(FieldTyping.keyboard(for: field("a", traits: .comb, maxLength: 9), name: "Member").capitals, .none)
        XCTAssertTrue(FieldTyping.keyboard(for: field("a", traits: .multiline), name: "Notes").corrects)
        XCTAssertFalse(FieldTyping.keyboard(for: field("a", traits: .multiline, maxLength: 20), name: "Codes").corrects)
    }

    // MARK: The way

    func testNextLeavesOutWhatIsTicked() {
        let page = form([
            field("a"), field("b", kind: .checkBox), field("c", kind: .radioButton, choice: "x"), field("c", kind: .radioButton, choice: "y"),
            field("d", kind: .dropDown, options: ["x"]), field("e", canFill: false), field("f", page: 2), field("g", page: 2, kind: .checkBox)
        ])
        let order = FieldOrder(page)
        XCTAssertEqual(order.typed(from: page.fields[0], forward: true)?.name, "d")
        XCTAssertEqual(order.typed(from: page.fields[4], forward: true)?.name, "f", "on another page")
        XCTAssertNil(order.typed(from: page.fields[6], forward: true))
        XCTAssertEqual(order.typed(from: page.fields[4], forward: false)?.name, "a")
        XCTAssertNil(order.typed(from: page.fields[0], forward: false))
    }

    func testWhatATapDoes() {
        let open = FormInfo(kind: .fields, isFillingAllowed: true, hasScripts: false, message: "")
        let closed = FormInfo(kind: .fields, isFillingAllowed: false, hasScripts: false, message: "The author forbids it.")
        func tap(_ field: FormField?, _ info: FormInfo, signing: Bool = false, on: Bool = false) -> FieldTap { FieldTap(on: field, in: info, isSigning: signing, isOn: on) }
        let text = field("a"), box = field("b", kind: .checkBox), list = field("c", kind: .list)
        XCTAssertEqual(tap(nil, open), .none)
        XCTAssertEqual(tap(text, open), .type(text))
        XCTAssertEqual(tap(box, open), .turn(box, true))
        XCTAssertEqual(tap(box, open, on: true), .turn(box, false))
        XCTAssertEqual(tap(list, open), .choose(list))
        let radio = field("r", kind: .radioButton, traits: .alwaysOneOn), free = field("r", kind: .radioButton)
        XCTAssertEqual(tap(radio, open, on: true), .turn(radio, true), "one always stays on")
        XCTAssertEqual(tap(free, open, on: true), .turn(free, false))
        XCTAssertEqual(tap(field("x", kind: .button, canFill: false, explanation: "Does something."), open), .none)
        XCTAssertEqual(tap(field("x", canFill: false, explanation: "Locked."), open), .explain("Locked."))
        XCTAssertEqual(tap(field("x", canFill: false, explanation: "Locked."), closed), .none, "it is locked in any case")
        XCTAssertEqual(tap(field("x", canFill: false, explanation: closed.message), closed), .explain(closed.message))

        let empty = field("s", kind: .signature, canFill: false), signed = field("s", kind: .signature, traits: .signed, canFill: false)
        XCTAssertEqual(tap(empty, open), .explain(FillWords.signatureField))
        XCTAssertEqual(tap(empty, open, signing: true), .sign(empty))
        XCTAssertEqual(tap(empty, closed, signing: true), .sign(empty))
        XCTAssertEqual(tap(empty, closed), .none, "nothing about forms where nothing can be filled in")
        XCTAssertEqual(tap(signed, open, signing: true), .explain(FillWords.signed))
    }

    // MARK: Waiting

    func testTheNewestValueCounts() {
        let page = form([field("a", value: "old"), field("b")]), a = page.fields[0], b = page.fields[1]
        var waiting = WaitingFields()
        XCTAssertNil(waiting.value(of: a))
        XCTAssertEqual(waiting.text(of: a), "old")
        let first = waiting.add(.text("An"), for: a)
        waiting.set(first, to: .storing)
        let second = waiting.add(.text("Anna"), for: a), other = waiting.add(.text("B"), for: b), third = waiting.add(.text("Anne"), for: a)
        XCTAssertEqual(waiting.items.map(\.id), [first, other, third], "one that waits gives way, one on its way doesn't")
        XCTAssertNil(waiting.item(second))
        XCTAssertEqual(waiting.text(of: a), "Anne")
        XCTAssertEqual(waiting.next?.id, other)
        XCTAssertEqual(waiting.changed(among: page.fields).map(\.name), ["a", "b"])
        waiting.set(first, to: .stored)
        XCTAssertFalse(waiting.isQuiet)
        for id in [other, third] { waiting.set(id, to: .stored) }
        XCTAssertTrue(waiting.isQuiet)
        XCTAssertEqual(waiting.unstored, [])
        XCTAssertEqual(waiting.text(of: a), "Anne", "until the page shows it")
        for id in [first, other, third] { waiting.remove(id) }
        XCTAssertEqual(waiting.text(of: a), "old")
    }

    func testAHeldValueOnlyHoldsUpItsOwnField() {
        let page = form([field("a"), field("b"), field("c", kind: .checkBox, choice: "Yes")])
        var waiting = WaitingFields()
        let a = waiting.add(.text("Ж"), for: page.fields[0]), b = waiting.add(.text("B"), for: page.fields[1])
        waiting.set(a, to: .held)
        XCTAssertEqual(waiting.next?.id, b)
        waiting.set(b, to: .stored)
        XCTAssertTrue(waiting.isQuiet)
        XCTAssertEqual(waiting.held.map(\.id), [a])
        let c = waiting.add(.isOn(true), for: page.fields[2])
        waiting.set(c, to: .held)
        waiting.add(.isOn(false), for: page.fields[2])
        XCTAssertNil(waiting.next, "the steps of a switch stay in order")
        waiting.retry()
        XCTAssertEqual(waiting.next?.id, a)
    }

    func testSwitchesOfAGroup() {
        let page = form([
            field("size", kind: .radioButton, isOn: true, choice: "small"), field("size", kind: .radioButton, choice: "large"), field("size", kind: .radioButton, choice: "large"),
            field("other", kind: .checkBox, isOn: true, choice: "Yes")
        ])
        var waiting = WaitingFields()
        func on() -> [Bool] { page.fields.map(waiting.isOn) }
        XCTAssertEqual(on(), [true, false, false, true])
        waiting.add(.isOn(true), for: page.fields[1])
        XCTAssertEqual(on(), [false, true, true, true], "both places with the same meaning")
        waiting.add(.isOn(false), for: page.fields[1])
        XCTAssertEqual(on(), [false, false, false, true])
        waiting.add(.isOn(false), for: page.fields[3])
        waiting.add(.isOn(true), for: page.fields[3])
        XCTAssertEqual(waiting.items.count, 4)
        XCTAssertEqual(on(), [false, false, false, true])
    }

    func testChosenOptions() {
        let list = field("a", kind: .list, traits: .multiSelect, options: ["x", "y", "z"], selected: [1])
        var waiting = WaitingFields()
        XCTAssertEqual(waiting.options(of: list), [1])
        waiting.add(.options([0, 2]), for: list)
        XCTAssertEqual(waiting.options(of: list), [0, 2])
        XCTAssertEqual(waiting.text(of: list), "x\nz")
        let own = field("b", kind: .dropDown, number: 1, traits: .customText, options: ["x"], selected: [0])
        waiting.add(.text("mine"), for: own)
        XCTAssertEqual(waiting.options(of: own), [])
        XCTAssertEqual(waiting.text(of: own), "mine")
    }

    // MARK: Keeping

    func testLettersReachTheDiskInOrder() async throws {
        let drafts = FormDraftStore(copy: try copy()), writer = FormDraftWriter(store: drafts), page = form([field("a"), field("b")])
        for end in 1...30 { writer.type(.text(String(repeating: "x", count: end)), in: page.fields[0], match: nil) }
        await writer.wait()
        XCTAssertEqual(try drafts.list().map(\.value), [.text(String(repeating: "x", count: 30))])
        XCTAssertEqual(try drafts.list().map(\.isTyping), [true])
        let first = writer.keep(.text("done"), in: page.fields[0], match: "font"), second = writer.keep(.text("B"), in: page.fields[1], match: nil)
        writer.type(.text("BB"), in: page.fields[1], match: nil)
        let (a, b) = (try await first.value, try await second.value)
        writer.flush()
        XCTAssertEqual(a.value, .text("done"))
        XCTAssertEqual(a.match, "font")
        XCTAssertEqual(b.value, .text("B"))
        XCTAssertEqual(try drafts.list().map(\.value), [.text("done"), .text("BB")])
        writer.remove(a)
        await writer.wait()
        XCTAssertEqual(try drafts.list().count, 1)
    }

    func testAFailureToKeepIsTold() async throws {
        struct Full: Error {}
        var drafts = FormDraftStore(copy: try copy())
        drafts.checkpoint = { throw Full() }
        let writer = FormDraftWriter(store: drafts), page = form([field("a")]), told = expectation(description: "told")
        writer.onResult = { if $0 != nil { told.fulfill() } }
        writer.type(.text("a"), in: page.fields[0], match: nil)
        await fulfillment(of: [told], timeout: 5)
        do {
            _ = try await writer.keep(.text("a"), in: page.fields[0], match: nil).value
            XCTFail("Nothing was thrown")
        } catch { XCTAssertTrue(error is Full) }
    }

    /// Whoever closes a document has to be before whoever opens it, also if both happen in the same moment.
    @MainActor
    func testAPlaceInTheRowIsTakenAtOnce() async throws {
        let gate = WriteGate(), id = UUID()
        var order: [String] = []
        gate.start(id) {
            try await Task.sleep(for: .milliseconds(20))
            order.append("closing")
        }
        await gate.wait(for: id)
        order.append("opening")
        XCTAssertEqual(order, ["closing", "opening"])
    }

    // MARK: Words

    func testSentences() {
        XCTAssertEqual(FillWords.missing(["Ж", "Ж"]), "“Ж” isn't in the font of this field.")
        XCTAssertEqual(FillWords.missing(["Ж", "Ш"]), "“Ж” and “Ш” aren't in the font of this field.")
        XCTAssertEqual(FillWords.missing(["a", "b", "c", "d", "e"]), "“a”, “b”, “c”, “d” and others aren't in the font of this field.")
        XCTAssertEqual(FillWords.label(of: field("a"), name: "First name"), "First name, text field")
        XCTAssertEqual(FillWords.label(of: field("a"), name: "Text field 3"), "Text field 3")
        XCTAssertEqual(FillWords.label(of: field("", kind: .checkBox), name: nil), "Check box")
    }

    func testALostValueIsNamed() throws {
        let drafts = FormDraftStore(copy: try copy()), page = form([field("person.FirstName", value: ""), field("c", kind: .dropDown, options: ["x", "y"])])
        XCTAssertEqual(FillWords.lost(try drafts.keep(.text("Anna"), for: page.fields[0])), "The field for “Anna” (First name) isn't there any more.")
        XCTAssertEqual(FillWords.text(of: try drafts.keep(.options([1]), for: page.fields[1])), "y")
        XCTAssertTrue(drafts.hasLeftoverForTests)
    }

    // MARK: The history

    func testManyFieldsAreOneEntry() {
        func item(_ label: String, page: Int) -> VersionHistory.Item {
            let version = DocumentVersion(id: UUID(), createdAt: Date(), label: label, size: 1, page: page, change: "x", order: nil)
            return VersionHistory.Item(version: version, title: label, change: "x")
        }
        func fill(_ page: Int) -> VersionHistory.Item { item(DocumentVersion.fillingLabel(pages: [page]), page: page) }
        let run = [fill(2), fill(0), fill(0)], edit = item(DocumentVersion.lineEditLabel(page: 0), page: 0), two = [fill(0), fill(0)]
        let original = VersionHistory.Item(version: nil, title: VersionHistory.originalTitle, change: nil)
        XCTAssertEqual(VersionHistory.rows(run + [edit] + two + [original]), [.filling(run), .item(edit), .item(two[0]), .item(two[1]), .item(original)])
        XCTAssertEqual(VersionHistory.title(of: run), "Before filling in pages 1, 3")
        XCTAssertEqual(VersionHistory.title(of: [fill(1)]), "Before filling in page 2")
        XCTAssertEqual(VersionHistory.rows([]), [])
    }

    // MARK: Signing

    func testASignatureFitsItsField() {
        let page = CGSize(width: 612, height: 792), area = CGRect(x: 100, y: 200, width: 200, height: 40)
        let wide = SignaturePlacing.frame(of: CGSize(width: 1000, height: 100), as: .signature, in: area, turn: 0, pageSize: page)
        XCTAssertEqual(wide.size.width, 196, accuracy: 1e-6)
        XCTAssertEqual(wide.center.x, area.midX, accuracy: 1e-6)
        XCTAssertEqual(wide.center.y, area.midY, accuracy: 1e-6)
        let high = SignaturePlacing.frame(of: CGSize(width: 100, height: 100), as: .signature, in: area, turn: 0, pageSize: page)
        XCTAssertEqual(high.size.height, 36, accuracy: 1e-6)
        let turned = SignaturePlacing.frame(of: CGSize(width: 300, height: 100), as: .signature, in: CGRect(x: 10, y: 10, width: 40, height: 200), turn: 90, pageSize: page)
        XCTAssertEqual(turned.size.height, 36, accuracy: 1e-6)
        XCTAssertTrue(CGRect(x: 10, y: 10, width: 40, height: 200).insetBy(dx: -0.01, dy: -0.01).contains(turned.bounds))
        let date = SignaturePlacing.frame(of: CGSize(width: 800, height: 100), as: .date, in: area, turn: 0, pageSize: page)
        XCTAssertLessThan(date.size.height, 13)
    }
}

private extension FormDraftStore {
    var hasLeftoverForTests: Bool { ((try? list()) ?? []).isEmpty == false }
}
