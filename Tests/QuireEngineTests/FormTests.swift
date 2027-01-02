import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

final class FormTests: EngineTestCase {
    private func stored(_ name: String) throws -> WorkingCopy {
        try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: fixture(name))
    }

    private func openFile(_ url: URL, fonts: FontLibrary? = nil) async throws -> QuireDocument { try await QuireEngine(fonts: fonts ?? appFonts()).openDocument(url) }

    private func field(_ name: String, in document: QuireDocument, choice: String? = nil, page: Int? = nil) async throws -> FormField {
        let fields = try await document.form().fields
        return try XCTUnwrap(fields.first { $0.name == name && (choice == nil || $0.choice == choice) && (page == nil || $0.page == page) }, "\(name) isn't among \(fields.map(\.name))")
    }

    private func plan(_ name: String, _ value: FieldValue, in document: QuireDocument, match: FontFace? = nil) async throws -> FillPlan {
        try await document.plan([FieldChange(field: field(name, in: document), value: value)], match: match)
    }

    private func value(_ name: String, of copy: WorkingCopy) async throws -> String { try await field(name, in: openFile(copy.working)).value }

    private func saver(_ document: QuireDocument, _ copy: WorkingCopy) throws -> FormSaver { try XCTUnwrap(FormSaver(document: document, copy: copy)) }

    private func rearrange(_ copy: WorkingCopy, inserted: [URL] = [], _ change: (inout PageArrangement) -> Void) async throws -> PagesReceipt {
        var pages = PageArrangement(pageCount: try await openFile(copy.working).pageSizes.count)
        change(&pages)
        let (file, receipt) = try await PageSaver.prepare(pages, of: copy, inserted: inserted)
        defer { try? FileManager.default.removeItem(at: file) }
        try PageSaver.commit(file, pages, of: copy, avoiding: [])
        return receipt
    }

    // MARK: Reading

    func testReadsEveryKindOfField() async throws {
        let document = try await open("form.pdf"), form = try await document.form()
        XCTAssertEqual(form.info, FormInfo(kind: .fields, isFillingAllowed: true, hasScripts: false, message: ""))
        XCTAssertEqual(form.fields.map(\.name), [
            "person.first", "person.city", "f1_3[0]", "c1_1[0]", "size", "size", "country", "languages", "notes", "locked", "secret", "reference"
        ])
        XCTAssertEqual(form.fields.map(\.kind), [.text, .text, .text, .checkBox, .radioButton, .radioButton, .dropDown, .list, .text, .text, .text, .text])
        XCTAssertEqual(form.fields.map(\.id), Array(0..<12))
        let first = form.fields[0], code = form.fields[2], country = form.fields[6]
        XCTAssertEqual(first.area, CGRect(x: 150, y: 82, width: 200, height: 20))
        XCTAssertEqual(first.pageSize, CGSize(width: 612, height: 792))
        XCTAssertEqual(first.fontName, "Helvetica")
        XCTAssertEqual(first.fontSize, 12)
        XCTAssertEqual(first.traits, .required)
        XCTAssertNil(first.maxLength)
        XCTAssertEqual(code.traits, .comb)
        XCTAssertEqual(code.maxLength, 9)
        XCTAssertEqual(form.fields[4].number, form.fields[5].number)
        XCTAssertEqual(form.fields[4...5].map(\.isOn), [true, false])
        XCTAssertEqual(form.fields[4...5].map(\.choice), ["small", "large"])
        XCTAssertEqual(country.options, ["Germany", "France", "Spain"])
        XCTAssertEqual(country.selected, [1])
        XCTAssertEqual(country.value, "France")
        XCTAssertFalse(form.fields[9].canFill)
        XCTAssertEqual(form.fields[9].explanation, "The author of this form has locked this field.")
        let second = try await document.form(onPage: 1), none = try await document.form(onPage: 7)
        XCTAssertEqual(second.fields.map(\.name), ["reference"])
        XCTAssertEqual(none.fields, [])
        let again = try await document.form()
        XCTAssertEqual(again, form)
    }

    func testNamesComeFromThePage() async throws {
        let document = try await open("form.pdf"), names = try await document.fieldNames(onPage: 0), second = try await document.fieldNames(onPage: 1)
        XCTAssertEqual((0..<11).map { names[$0] }, [
            "First name", "City", "Member code", "I agree", "Small", "Large", "Country", "Languages", "Notes", "Locked", "Secret"
        ])
        XCTAssertEqual(second, [11: "Reference number"])
    }

    func testFilesWithoutAForm() async throws {
        let document = try await open("letter.pdf"), form = try await document.form(), names = try await document.fieldNames(onPage: 0)
        XCTAssertEqual(form.info.kind, .none)
        XCTAssertFalse(form.info.isFillingAllowed)
        XCTAssertEqual(form.info.message, "There is no form in this file.")
        XCTAssertEqual(names, [:])
        let reading = try await QuireEngine(fonts: appFonts()).openToRead(fixture("form.pdf"))
        XCTAssertNil(reading.formFiller)
    }

    // MARK: Planning

    func testLettersComeFromTheFullFontOrAMatch() async throws {
        let complete = try await open("form.pdf", fonts: appFonts("InstrumentSans"))
        var plan = try await plan("person.city", .text("Quxo"), in: complete)
        XCTAssertTrue(plan.canApply, plan.message)
        XCTAssertEqual(plan.step, .completed)
        XCTAssertTrue(plan.consequences.contains(.fontChanged))

        let fonts = try appFonts("InstrumentSerif"), document = try await open("form.pdf", fonts: fonts)
        plan = try await self.plan("person.city", .text("Quxo"), in: document)
        XCTAssertFalse(plan.canApply)
        XCTAssertFalse(plan.refusedLetters.isEmpty)
        let candidate = try XCTUnwrap(plan.candidates.first { $0.coversAllLetters && $0.isAllowed })
        let found = await document.font(withID: candidate.face.id), missing = await document.font(withID: "bundled:Nothing")
        XCTAssertEqual(found, candidate.face)
        XCTAssertNil(missing)
        plan = try await self.plan("person.city", .text("Quxo"), in: document, match: found)
        XCTAssertTrue(plan.canApply, plan.message)
        XCTAssertEqual(plan.step, .matched)
        _ = try await document.apply(plan)
        let after = try await field("person.city", in: document).value
        XCTAssertEqual(after, "Quxo")
    }

    func testImpossibleValuesAreRefused() async throws {
        let document = try await open("form.pdf")
        func assertRefused(_ name: String, _ value: FieldValue, _ text: String, line: UInt = #line) async throws {
            do {
                let plan = try await plan(name, value, in: document)
                XCTAssertFalse(plan.canApply, line: line)
                XCTAssertTrue(plan.message.contains(text), plan.message, line: line)
            } catch {
                guard case EngineError.refused(let message) = error else { return XCTFail("\(error)", line: line) }
                XCTAssertTrue(message.contains(text), message, line: line)
            }
        }
        try await assertRefused("person.first", .text("An\0na"), "unknown letter")
        try await assertRefused("person.first", .text(String(decoding: [0x41, 0xD83D] as [UInt16], as: UTF16.self)), "unknown letter")
        try await assertRefused("person.first", .text("one\r\ntwo"), "single line")
        try await assertRefused("person.first", .isOn(true), "can't hold")
        try await assertRefused("country", .options([3]), "can't hold")
        try await assertRefused("country", .options([0, 1]), "only one choice")
        try await assertRefused("f1_3[0]", .text("1234567890"), "at most 9")
        try await assertRefused("locked", .text("x"), "locked this field")
        try await assertRefused("secret", .text("x"), "password")
        let first = try await field("person.first", in: document)
        do {
            let twice = try await document.plan([FieldChange(field: first, value: .text("a")), FieldChange(field: first, value: .text("b"))])
            XCTAssertFalse(twice.canApply)
        }
        let other = try await open("form.pdf")
        await assertThrows(.outOfDate) { try await other.plan([FieldChange(field: first, value: .text("a"))]) }
    }

    func testFieldsAndPlansGoOutOfDate() async throws {
        let document = try await open("form.pdf"), old = try await field("person.first", in: document)
        let late = try await plan("person.first", .text("late"), in: document)
        _ = try await document.apply(plan("person.first", .text("Anna"), in: document))
        await assertThrows(.outOfDate) { try await document.apply(late) }
        await assertThrows(.outOfDate) { try await document.plan([FieldChange(field: old, value: .text("x"))]) }
        let current = try await document.form().current(old)
        XCTAssertEqual(current?.value, "Anna")
        // Undo in the engine is another state, too.
        _ = try await document.undo()
        let undone = try await field("person.first", in: document).value
        XCTAssertEqual(undone, "")
    }

    // MARK: Storing

    func testEveryKindOfValueIsStored() async throws {
        let copy = try stored("form.pdf"), document = try await openFile(copy.working), saver = try saver(document, copy)
        let names = try await document.fieldNames(onPage: 0)
        let values: [(String, FieldValue)] = [
            ("person.first", .text("Anna")), ("f1_3[0]", .text("123")), ("c1_1[0]", .isOn(true)), ("country", .options([2])), ("languages", .options([0, 2])),
            ("notes", .text("one\r\ntwo"))
        ]
        for (name, value) in values { _ = try await saver.apply(plan(name, value, in: document), names: names) }
        let large = try await document.plan([FieldChange(field: field("size", in: document, choice: "large"), value: .isOn(true))])
        let receipt = try await saver.apply(large, names: names)
        XCTAssertTrue(receipt.state.canUndo)
        let form = try await openFile(copy.working).form()
        func found(_ name: String) -> FormField? { form.fields.first { $0.name == name } }
        XCTAssertEqual(found("person.first")?.value, "Anna")
        XCTAssertEqual(found("f1_3[0]")?.value, "123")
        XCTAssertEqual(found("c1_1[0]")?.isOn, true)
        XCTAssertEqual(found("country")?.value, "Spain")
        XCTAssertEqual(found("languages")?.selected, [0, 2])
        XCTAssertEqual(found("notes")?.value, "one\ntwo")
        XCTAssertEqual(form.fields.filter { $0.name == "size" }.map(\.isOn), [false, true])
        let versions = VersionStore(copy: copy).list()
        XCTAssertTrue(versions.allSatisfy { $0.isBeforeFilling && $0.label == "Before filling in page 1" && $0.page == 0 })
        XCTAssertEqual(versions.reversed().map(\.change), [
            "“First name”: “Anna”", "“Member code”: “123”", "“I agree” checked", "“Country”: “Spain”", "“Languages”: “English, German”", "“Notes” filled in", "“Large” selected"
        ])
        XCTAssertEqual(try Data(contentsOf: copy.original), try Data(contentsOf: fixture("form.pdf")))
    }

    func testTheSameValueIsNoStep() async throws {
        let copy = try stored("form.pdf"), document = try await openFile(copy.working), saver = try saver(document, copy)
        _ = try await saver.apply(plan("person.first", .text("Anna"), in: document))
        _ = try await saver.apply(plan("person.first", .text("Anna"), in: document))
        XCTAssertEqual(VersionStore(copy: copy).list().count, 1)
    }

    func testAValueThatCantBeStoredIsTakenBack() async throws {
        let copy = try stored("form.pdf"), document = try await openFile(copy.working), saver = try saver(document, copy), drafts = FormDraftStore(copy: copy)
        let draft = try drafts.keep(.text("Anna"), for: try await field("person.first", in: document))
        func allow(_ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: copy.folder.path)
        }
        try allow(0o555)
        defer { try? allow(0o755) }
        do {
            _ = try await saver.store(draft)
            XCTFail("The folder is read-only")
        } catch { guard case EngineError.cannotSave = error else { return XCTFail("\(error)") } }
        let shown = try await field("person.first", in: document).value
        XCTAssertEqual(shown, "", "screen and file agree")
        XCTAssertEqual(try Data(contentsOf: copy.working), try Data(contentsOf: copy.original))
        XCTAssertEqual(try drafts.list(), [draft], "the value isn't lost")
        try allow(0o755)
        guard case .stored = try await saver.store(draft) else { return XCTFail("Now it can be stored") }
        XCTAssertFalse(drafts.exists)
    }

    /// Next stores in the background while the next field is typed in already.
    func testDraftsAreStoredOneAfterTheOther() async throws {
        let copy = try stored("form.pdf"), document = try await openFile(copy.working), saver = try saver(document, copy), drafts = FormDraftStore(copy: copy)
        // All of them from the state before the first was stored.
        let first = try drafts.keep(.text("Anna"), for: try await field("person.first", in: document))
        let code = try drafts.keep(.text("42"), for: try await field("f1_3[0]", in: document))
        let long = try drafts.keep(.text("1234567890"), for: try await field("reference", in: document), isTyping: true)
        guard case .stored = try await saver.store(first), case .stored = try await saver.store(code) else { return XCTFail("Both can be stored") }
        XCTAssertEqual(try drafts.list(), [long])
        guard case .stored(let receipt) = try await saver.store(long) else { return XCTFail("So can this") }
        XCTAssertEqual(receipt.lettersChecked, 10)
        let values = try await openFile(copy.working).form().fields.filter { $0.kind == .text }.map(\.value)
        XCTAssertEqual(values, ["Anna", "", "42", "", "fixed", "", "1234567890"])
        XCTAssertEqual(VersionStore(copy: copy).list().map(\.label), ["Before filling in page 2", "Before filling in page 1", "Before filling in page 1"])
    }

    func testAQuestionStoresNothing() async throws {
        let copy = try stored("form.pdf"), document = try await openFile(copy.working, fonts: appFonts("InstrumentSerif")), saver = try saver(document, copy)
        let drafts = FormDraftStore(copy: copy), city = try await field("person.city", in: document)
        guard case .question(let plan) = try await saver.store(drafts.keep(.text("Quxo"), for: city)) else { return XCTFail("Letters are missing") }
        let match = try XCTUnwrap(plan.candidates.first { $0.coversAllLetters && $0.isAllowed }?.face)
        XCTAssertEqual(VersionStore(copy: copy).list(), [])
        guard case .stored = try await saver.store(drafts.keep(.text("Quxo"), for: city, match: match.id)) else { return XCTFail("The font is known now") }
        let now = try await value("person.city", of: copy)
        XCTAssertEqual(now, "Quxo")
    }

    func testFillsAndLinesAreUndoneInTurn() async throws {
        let copy = try stored("form.pdf")
        var document = try await openFile(copy.working)
        func state(_ document: QuireDocument) async throws -> [String] {
            let lines = try await texts(document), form = try await document.form()
            return [form.fields[0].value, form.fields[1].value, lines.first { $0.hasPrefix("Small") || $0.hasPrefix("Large") || $0 == "I agree" || $0 == "I" } ?? ""]
        }
        func edits(_ document: QuireDocument) -> EditSaver { EditSaver(editor: document, copy: copy) }
        var states = [try await state(document)]
        _ = try await saver(document, copy).apply(plan("person.first", .text("Anna"), in: document))
        states.append(try await state(document))
        _ = try await edits(document).apply(document.plan(line("I agree", in: document), text: "I"))
        states.append(try await state(document))
        _ = try await saver(document, copy).apply(plan("person.city", .text("Paris"), in: document))
        states.append(try await state(document))
        XCTAssertEqual(states, [["", "", "I agree"], ["Anna", "", "I agree"], ["Anna", "", "I"], ["Anna", "Paris", "I"]])
        for expected in states.dropLast().reversed() {
            _ = try await edits(document).undo()
            let now = try await state(document)
            XCTAssertEqual(now, expected)
        }
        document = try await openFile(copy.working)
        for (index, expected) in states.enumerated().dropFirst() {
            let redone = try await edits(document).redo(), now = try await state(document)
            XCTAssertEqual(now, expected)
            XCTAssertEqual(redone.canRedo, index < 3)
        }
        let reopened = try await state(openFile(copy.working))
        XCTAssertEqual(reopened, states[3])
    }

    // MARK: Pages

    func testValuesFollowTheirPages() async throws {
        let copy = try stored("form.pdf"), drafts = FormDraftStore(copy: copy), document = try await openFile(copy.working)
        let draft = try drafts.keep(.text("AB-12"), for: try await field("reference", in: document))
        _ = try await rearrange(copy) { $0.move([1], before: 0); $0.turn([1]); $0.insertBlank(size: CGSize(width: 300, height: 400), at: 0) }
        let moved = try await openFile(copy.working), left = try await drafts.resume(in: moved.form())
        XCTAssertEqual(left.found.map(\.field.page), [1])
        XCTAssertEqual(left.found.map(\.field.rotation), [90], "the text turns with the page")
        let names = try await moved.fieldNames(onPage: 1)
        XCTAssertEqual(Array(names.values), ["Reference number"], "and so do the words beside it")

        _ = try await rearrange(copy) { $0.delete([1]) }
        var now = try await openFile(copy.working)
        let gone = try await drafts.resume(in: now.form())
        XCTAssertEqual(gone.waiting, [draft])
        guard case .noField = try await saver(now, copy).store(draft) else { return XCTFail("Its page is gone") }
        XCTAssertTrue(drafts.exists)
        XCTAssertTrue(try VersionStore(copy: copy).undo())
        now = try await openFile(copy.working)
        guard case .stored = try await saver(now, copy).store(draft) else { return XCTFail("The page is back") }
        let value = try await value("reference", of: copy)
        XCTAssertEqual(value, "AB-12")
        XCTAssertEqual(VersionStore(copy: copy).list().first?.label, "Before filling in page 2")
    }

    func testANewPageNeverGetsTheNumberOfAWaitingValue() async throws {
        let copy = try stored("letter.pdf"), drafts = FormDraftStore(copy: copy), other = try fixture("form.pdf")
        _ = try await rearrange(copy, inserted: [other]) { $0.insertDocument(pages: [0], at: 1) }
        let document = try await openFile(copy.working)
        try drafts.keep(.text("Anna"), for: try await field("person.first", in: document))
        XCTAssertEqual(drafts.pageNumbers, [PageOrder.firstAdded])
        // The page is taken back, and its state with it. Another page takes its place.
        let versions = VersionStore(copy: copy)
        XCTAssertTrue(try versions.undo())
        for version in versions.list() where version.order != nil { try versions.remove(version) }
        _ = try await rearrange(copy, inserted: [other]) { $0.insertDocument(pages: [0], at: 1) }
        let left = try await drafts.resume(in: openFile(copy.working).form())
        XCTAssertEqual(left.found.count, 0)
        XCTAssertEqual(left.waiting.count, 1)
    }

    func testDocumentsWithTheSameFieldNames() async throws {
        let copy = try stored("form.pdf"), drafts = FormDraftStore(copy: copy)
        var document = try await openFile(copy.working)
        try drafts.keep(.text("mine"), for: try await field("person.first", in: document))
        let receipt = try await rearrange(copy, inserted: [fixture("form.pdf")]) { $0.insertDocument(pages: [0, 1], at: 0) }
        XCTAssertTrue(receipt.warnings.contains(.fieldsRenamed))
        document = try await openFile(copy.working)
        var left = try await drafts.resume(in: document.form())
        XCTAssertEqual(left.found.map(\.field.page), [2], "not the same field of the other document")
        let renamed = try await document.form(onPage: 0).fields[0]
        XCTAssertNotEqual(renamed.name, "person.first")
        try drafts.keep(.text("theirs"), for: renamed)
        // As if it had had its own name when the value was typed.
        let file = copy.folder.appendingPathComponent("Fields.json")
        try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: renamed.name, with: "person.first").write(to: file, atomically: true, encoding: .utf8)
        left = try await drafts.resume(in: document.form())
        XCTAssertEqual(left.found.map(\.field.page), [2, 0], "by its place")
        for item in left.found { guard case .stored = try await saver(document, copy).store(item.draft) else { return XCTFail("It is there") } }
        let values = try await openFile(copy.working).form().fields.filter { $0.name.hasPrefix("person") && $0.name.hasSuffix("first") }.map(\.value)
        XCTAssertEqual(values, ["theirs", "mine"])
        XCTAssertFalse(drafts.exists)
    }

    // MARK: One history for everything

    private struct State: Equatable {
        var first = "", isAgreed = false, line = "Notes", pages = 2
        var marks: [String: Int] = [:]
    }

    private func seen(_ document: QuireDocument) async throws -> State {
        let form = try await document.form(), lines = try await texts(document)
        var state = State(pages: document.pageSizes.count)
        for field in form.fields where field.name == "person.first" { state.first = field.value }
        for field in form.fields where field.kind == .checkBox { state.isAgreed = field.isOn }
        state.line = lines.first { $0.hasPrefix("Note") } ?? ""
        for mark in try await document.marks(onPage: 0) { state.marks[mark.id] = mark.mark.strokes.count }
        return state
    }

    private func stroke(_ id: String, at y: Double) -> MarkChange {
        .add(Mark(id: id, kind: .ink, strokes: [Stroke(points: (0..<8).map { CGPoint(x: 420 + Double($0) * 6, y: y + 4 * sin(Double($0))) })], color: 0x203040, width: 2), page: 0)
    }

    private func draw(_ changes: [MarkChange], undone: Int = 0, in document: QuireDocument, _ copy: WorkingCopy) throws -> MarkDraft {
        let drafts = MarkDraftStore(copy: copy)
        var draft = try drafts.begin()
        for change in changes { draft.add(change, pageSize: document.pageSizes[change.page]) }
        for _ in 0..<undone { _ = draft.undo() }
        try drafts.save(&draft)
        return draft
    }

    private func storeAll(_ draft: MarkDraft, in document: QuireDocument, _ copy: WorkingCopy) async throws {
        let left = try await XCTUnwrap(MarkSaver(document: document, copy: copy)).storeAll(draft) { try MarkDraftStore(copy: copy).save(&$0) }
        XCTAssertTrue(left.isEmpty)
    }

    /// Fields, strokes, lines, pages, undo and redo, with the app ending now and then, compared with a list of what there
    /// should be. At the end all the way back to the original, and forth again.
    func testAnythingInAnyOrder() async throws {
        for seed in 1...3 {
            var random = SeededNumbers(state: UInt64(seed) * 104_729)
            let copy = try stored("form.pdf"), original = try Data(contentsOf: copy.original)
            var document = try await openFile(copy.working), undo: [State] = [], redo: [State] = [], now = try await seen(document), count = 0
            XCTAssertEqual(now, State())
            func change(_ states: [State], undone: [State] = []) {
                undo += ([now] + states).dropLast()
                now = states.last ?? now
                redo = undone.reversed()
            }
            func step(isBack: Bool) async throws {
                let edits = EditSaver(editor: document, copy: copy)
                do { _ = try await isBack ? edits.undo() : edits.redo() } catch EngineError.needsReopening {
                    let isDone = try await isBack ? EditSaver.undo(closed: copy) : EditSaver.redo(closed: copy)
                    XCTAssertTrue(isDone)
                    document = try await openFile(copy.working)
                }
                if isBack, let last = undo.popLast() {
                    redo.append(now)
                    now = last
                } else if !isBack, let last = redo.popLast() {
                    undo.append(now)
                    now = last
                }
            }
            func check(_ what: String) async throws {
                let shown = try await seen(document), stored = try await seen(openFile(copy.working))
                XCTAssertEqual(shown, now, "seed \(seed), \(what)")
                XCTAssertEqual(stored, now, "seed \(seed), \(what), in the file")
                XCTAssertEqual(VersionStore(copy: copy).steps(), HistorySteps(canUndo: !undo.isEmpty, canRedo: !redo.isEmpty), "seed \(seed), \(what)")
            }
            for _ in 0..<24 {
                count += 1
                var state = now
                switch Int.random(in: 0..<10, using: &random) {
                case 0, 1:
                    state.first = "Anna \(count)"
                    let draft = try FormDraftStore(copy: copy).keep(.text(state.first), for: try await field("person.first", in: document))
                    // As after the app ended while it was being stored.
                    if Bool.random(using: &random) { document = try await openFile(copy.working) }
                    guard case .stored = try await saver(document, copy).store(draft) else { return XCTFail("It can be stored") }
                    change([state])
                case 2:
                    state.isAgreed.toggle()
                    _ = try await saver(document, copy).apply(plan("c1_1[0]", .isOn(state.isAgreed), in: document))
                    change([state])
                case 3, 4:
                    var changes: [MarkChange] = [], states: [State] = []
                    for index in 0..<Int.random(in: 1...3, using: &random) {
                        let id = "m\(count)-\(index)"
                        changes.append(stroke(id, at: 100 + Double((count * 3 + index) % 60) * 10))
                        state.marks[id] = 1
                        states.append(state)
                    }
                    let undone = Int.random(in: 0...1, using: &random), draft = try draw(changes, undone: undone, in: document, copy)
                    if undone == 0, Bool.random(using: &random) {
                        _ = await MarkSaver.finish(copy)
                        document = try await openFile(copy.working)
                    } else {
                        try await storeAll(draft, in: document, copy)
                    }
                    change(Array(states.dropLast(undone)), undone: Array(states.suffix(undone)))
                case 5:
                    state.line = now.line == "Notes" ? "Note" : "Notes"
                    _ = try await EditSaver(editor: document, copy: copy).apply(document.plan(line(now.line, in: document), text: state.line))
                    change([state])
                case 6:
                    _ = try await rearrange(copy) { $0.insertBlank(size: CGSize(width: 300, height: 300), at: now.pages) }
                    document = try await openFile(copy.working)
                    state.pages += 1
                    change([state])
                case 7:
                    if !redo.isEmpty { try await step(isBack: false) }
                default:
                    if !undo.isEmpty { try await step(isBack: true) }
                }
                try await check("change \(count)")
            }
            while !undo.isEmpty { try await step(isBack: true) }
            try await check("at the start")
            XCTAssertEqual(try Data(contentsOf: copy.working), original)
            while !redo.isEmpty { try await step(isBack: false) }
            try await check("at the end")
        }
    }

    private struct SeededNumbers: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    /// Marks are to be stored first. If a field gets ahead of them, they aren't lost.
    func testMarksThatWereOvertakenByAField() async throws {
        let copy = try stored("form.pdf"), document = try await openFile(copy.working), marks = MarkDraftStore(copy: copy)
        let draft = try draw([stroke("a", at: 300)], in: document, copy)
        _ = try await saver(document, copy).apply(plan("person.first", .text("Anna"), in: document))
        await assertThrows(.outOfDate) { try await self.storeAll(draft, in: document, copy) }
        let moved = try XCTUnwrap(marks.load(pageSizes: document.pageSizes).draft)
        try await storeAll(moved, in: document, copy)
        let now = try await seen(openFile(copy.working))
        XCTAssertEqual(now, State(first: "Anna", marks: ["a": 1]))
    }

    func testStrokesAfterAFieldAreStillOneVersion() async throws {
        let copy = try stored("form.pdf"), document = try await openFile(copy.working), store = VersionStore(copy: copy)
        try await storeAll(draw([stroke("a", at: 300), stroke("b", at: 320)], in: document, copy), in: document, copy)
        _ = try await saver(document, copy).apply(plan("person.first", .text("Anna"), in: document))
        try await storeAll(draw([stroke("c", at: 340)], in: document, copy), in: document, copy)
        XCTAssertEqual(store.list().map(\.isBeforeMarks), [true, false, true])
        XCTAssertEqual(store.list().map(\.isBeforeFilling), [false, true, false])
        XCTAssertNil(store.stateBeforeLineEdits())
        _ = try await EditSaver(editor: document, copy: copy).apply(document.plan(line("Notes", in: document), text: "Note"))
        _ = try await saver(document, copy).apply(plan("person.first", .text("Ann"), in: document))
        let before = try XCTUnwrap(store.stateBeforeLineEdits()), compared = try await seen(openFile(before))
        XCTAssertEqual(compared, State(first: "Anna", marks: ["a": 1, "b": 1, "c": 1]), "the page before its lines were changed, also after filling in")
    }

    // MARK: Interruptions

    /// Stops at every step of the disk, as if the app had been killed there, and goes on with what is left.
    func testKilledAtEveryStepOfStoring() async throws {
        let copy = try stored("form.pdf"), document = try await openFile(copy.working), root = folder.appendingPathComponent("stops")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var drafts = FormDraftStore(copy: copy), versions = VersionStore(copy: copy)
        let counter = Counter(), take: @Sendable () throws -> Void = { try FileManager.default.copyItem(at: copy.folder, to: root.appendingPathComponent("\(counter.next())")) }
        let draft = try drafts.keep(.text("Anna"), for: try await field("person.first", in: document))
        (drafts.checkpoint, versions.checkpoint) = (take, take)
        // What `FormSaver` does.
        _ = try await document.apply(plan("person.first", .text("Anna"), in: document))
        let file = PageSaver.newDraft()
        defer { try? FileManager.default.removeItem(at: file) }
        try await document.save(to: file)
        try versions.commit(fileAt: file, label: DocumentVersion.fillingLabel(pages: [0]), page: 0)
        try drafts.finish(draft)
        XCTAssertGreaterThan(counter.value, 6)
        for stop in 1...counter.value {
            let left = WorkingCopy(id: copy.id, folder: root.appendingPathComponent("\(stop)"), fileName: copy.fileName), now = try await openFile(left.working)
            for item in try await FormDraftStore(copy: left).resume(in: now.form()).found { _ = try await saver(now, left).store(item.draft) }
            let value = try await value("person.first", of: left), store = VersionStore(copy: left)
            XCTAssertEqual(value, "Anna", "stop \(stop)")
            XCTAssertFalse(FormDraftStore(copy: left).exists, "stop \(stop)")
            XCTAssertTrue(try store.undo())
            XCTAssertEqual(try Data(contentsOf: left.working), try Data(contentsOf: left.original), "stored once, so undone in one step")
        }
    }

    private final class Counter: @unchecked Sendable {
        private(set) var value = 0
        func next() -> Int {
            value += 1
            return value
        }
    }

    // MARK: Protected and signed files

    func testAFileThatAllowsOnlyFillingIn() async throws {
        let copy = try stored("form-fill-only.pdf"), document = try await openFile(copy.working), state = try await document.state(), info = try await document.form().info
        XCTAssertFalse(state.isEditingAllowed)
        XCTAssertTrue(info.isFillingAllowed)
        let receipt = try await saver(document, copy).apply(plan("person.first", .text("Anna"), in: document))
        XCTAssertFalse(receipt.state.isEditingAllowed)
        var now = try await value("person.first", of: copy)
        XCTAssertEqual(now, "Anna")
        _ = try await EditSaver(editor: document, copy: copy).undo()
        now = try await value("person.first", of: copy)
        XCTAssertEqual(now, "")
        _ = try await EditSaver(editor: document, copy: copy).redo()
        now = try await field("person.first", in: document).value
        XCTAssertEqual(now, "Anna")
    }

    func testAFileThatForbidsFillingIn() async throws {
        let document = try await open("form-forbidden.pdf"), info = try await document.form().info
        XCTAssertFalse(info.isFillingAllowed)
        XCTAssertEqual(info.message, "The author of this file doesn't allow filling in the form.")
        await assertThrows(.refused(info.message)) { try await self.plan("person.first", .text("x"), in: document) }
    }

    func testASignatureStaysValidWhereItAllowsFillingIn() async throws {
        let copy = try stored("form-signed.pdf"), document = try await openFile(copy.working), before = try Data(contentsOf: copy.working)
        let plan = try await plan("person.first", .text("Anna"), in: document)
        XCTAssertTrue(plan.consequences.contains(.keepsSignature))
        XCTAssertEqual(plan.requiredConsent, [])
        _ = try await saver(document, copy).apply(plan)
        XCTAssertEqual(try Data(contentsOf: copy.working).prefix(before.count), before, "written behind the signed part")
    }

    func testBreakingASignatureNeedsConsent() async throws {
        let copy = try stored("form-certified.pdf"), document = try await openFile(copy.working), saver = try saver(document, copy), drafts = FormDraftStore(copy: copy)
        let draft = try drafts.keep(.text("Anna"), for: try await field("person.first", in: document))
        guard case .question(let plan) = try await saver.store(draft) else { return XCTFail("It has to ask") }
        XCTAssertEqual(plan.requiredConsent, .breakSignature)
        await assertThrows(.needsConsent(.breakSignature, plan.message)) { try await saver.apply(plan) }
        XCTAssertEqual(try Data(contentsOf: copy.working), try Data(contentsOf: copy.original))
        XCTAssertTrue(drafts.exists)
        _ = try await saver.apply(plan, accepting: .breakSignature, finishing: draft)
        XCTAssertFalse(drafts.exists)
        let now = try await value("person.first", of: copy)
        XCTAssertEqual(now, "Anna")
    }

    // MARK: Notices

    func testScriptsAndTheAdobeCopyAreMentionedOnce() async throws {
        let copy = try stored("form-script.pdf"), document = try await openFile(copy.working), notices = FormNotices(copy: copy), info = try await document.form().info
        XCTAssertEqual(info.kind, .withAdobeCopy)
        XCTAssertTrue(info.hasScripts)
        var receipt = try await saver(document, copy).apply(plan("person.first", .text("12"), in: document))
        XCTAssertEqual(notices.take(receipt.consequences.notices), [FormNotice.scriptsDontRun.sentence, FormNotice.adobeCopyLeftOut.sentence])
        receipt = try await saver(document, copy).apply(plan("person.first", .text("13"), in: document))
        XCTAssertEqual(receipt.consequences.notices, [.scriptsDontRun])
        XCTAssertEqual(notices.take(receipt.consequences.notices), [])

        let pages = try stored("form-script.pdf")
        let moved = try await rearrange(pages) { $0.move([1], before: 0) }
        XCTAssertEqual(moved.notices, [.adobeCopyLeftOut])
        XCTAssertEqual(FormNotices(copy: pages).take(moved.notices).count, 1)
        let turned = try await rearrange(pages) { $0.move([1], before: 0) }
        XCTAssertEqual(turned.notices, [])
    }

    // MARK: Left over when the app ended

    /// Somebody exports a document from the library whose fields were still on their way to the file.
    func testLeftoversAreStoredWithoutOpeningTheDocument() async throws {
        let copy = try stored("form.pdf"), document = try await openFile(copy.working), drafts = FormDraftStore(copy: copy)
        let isChangedBefore = await FormSaver.finish(copy)
        XCTAssertFalse(isChangedBefore)
        try drafts.keep(.text("Anna"), for: try await field("person.first", in: document))
        try drafts.keep(.isOn(true), for: try await field("c1_1[0]", in: document))
        try drafts.keep(.text("no letter \u{5D0}"), for: try await field("reference", in: document))
        try drafts.keep(.text("half a sen"), for: try await field("notes", in: document), isTyping: true)
        XCTAssertTrue(drafts.hasLeftover)
        let isChanged = await FormSaver.finish(copy)
        XCTAssertTrue(isChanged)
        let first = try await value("person.first", of: copy), notes = try await value("notes", of: copy), box = try await field("c1_1[0]", in: openFile(copy.working))
        XCTAssertEqual(first, "Anna")
        XCTAssertEqual(notes, "half a sen")
        XCTAssertTrue(box.isOn)
        XCTAssertEqual(try drafts.list().map(\.name), ["reference"], "what the font lacks waits for an answer")
        XCTAssertTrue(drafts.hasLeftover)
        XCTAssertEqual(VersionStore(copy: copy).list().filter(\.isBeforeFilling).count, 3, "one step each")
    }

    // MARK: While typing

    /// What lies on the page while a field is typed in has to be as large as what the engine draws afterwards.
    func testAutomaticSizesAreTheSameWhileTyping() async throws {
        let file = try fixture("form.pdf"), old = Data("2f48656c76203132".utf8), new = Data("2f48656c76203020".utf8)
        var data = try Data(contentsOf: file)
        while let place = data.range(of: old) { data.replaceSubrange(place, with: new) }
        try data.write(to: file)
        let document = try await openFile(file)
        // Of Helvetica, in thousandths.
        let widths: [Character: Double] = ["M": 833, "a": 556, "r": 333, "e": 556, "n": 556, " ": 278, "1": 556, "2": 556, "\n": 0]
        let texts = [
            ("person.first", "Maren"), ("person.first", String(repeating: "Maren ", count: 12) + "Maren"), ("f1_3[0]", "1212"), ("f1_3[0]", "MMMMMMMMM"),
            ("notes", "Maren"), ("notes", String(repeating: "Maren ", count: 60) + "Maren"), ("notes", "Maren\nMaren\nMaren\nMaren\nMaren")
        ]
        for (name, text) in texts {
            _ = try await document.apply(plan(name, .text(text), in: document))
            let now = try await field(name, in: document), layout = FieldLayout(now, text: text) { (widths[$0] ?? 0) / 1000 }
            XCTAssertTrue(now.traits.contains(.autoSize))
            XCTAssertEqual(layout.size, now.fontSize, accuracy: 0.1, "\(name): \(text.prefix(20))")
        }
    }
}
