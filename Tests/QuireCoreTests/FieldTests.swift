import XCTest
@testable import QuireCore

/// A made-up field. Its place in the form comes from `form(_:)`.
func field(
    _ name: String, page: Int = 0, kind: FormField.Kind = .text, at area: CGRect = CGRect(x: 100, y: 100, width: 100, height: 20), number: Int? = nil,
    traits: FormField.Traits = [], label: String = "", value: String = "", isOn: Bool = false, choice: String = "", options: [String] = [], selected: [Int] = [],
    maxLength: Int? = nil, canFill: Bool = true, explanation: String = "", id: Int = 0, pageSize: CGSize = CGSize(width: 600, height: 800), rotation: Int = 0
) -> FormField {
    FormField(
        id: id, document: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!, revision: 1, number: number ?? id, page: page, pageSize: pageSize, kind: kind,
        traits: traits, name: name, authorLabel: label, area: area, rotation: rotation, value: value, isOn: isOn, choice: choice, options: options, selected: selected,
        maxLength: maxLength, alignment: .left, fontName: "Helvetica", fontSize: 12, color: 0xFF, padding: 2, canFill: canFill, explanation: explanation
    )
}

/// Numbers the fields as the engine would: fields of one name belong together.
func form(_ fields: [FormField]) -> DocumentForm {
    var numbers: [String: Int] = [:]
    let numbered = fields.enumerated().map { index, old -> FormField in
        let number = numbers[old.name] ?? numbers.count
        numbers[old.name] = number
        return field(
            old.name, page: old.page, kind: old.kind, at: old.area, number: number, traits: old.traits, label: old.authorLabel, value: old.value, isOn: old.isOn,
            choice: old.choice, options: old.options, selected: old.selected, maxLength: old.maxLength, canFill: old.canFill, explanation: old.explanation, id: index,
            pageSize: old.pageSize, rotation: old.rotation
        )
    }
    return DocumentForm(info: FormInfo(kind: .fields, isFillingAllowed: true, hasScripts: false, message: ""), fields: numbered)
}

final class FieldTests: TemporaryFolderTestCase {
    private func box(_ x: Double, _ y: Double, _ width: Double = 10, _ height: Double = 10) -> CGRect { CGRect(x: x, y: y, width: width, height: height) }

    // MARK: Values

    func testLettersAreCountedLikeTheEngineDoes() {
        XCTAssertEqual(FieldText.clean("a\r\nb\rc\u{2028}d\te\u{A0}f"), "a\nb\nc\nd e f")
        XCTAssertEqual(FieldText.count("e\u{301}\r\n👩‍👧"), 5, "é, a line break, and three for the family")
        XCTAssertTrue(FieldText.hasUnknownLetter("a\0b"))
        XCTAssertTrue(FieldText.hasUnknownLetter(String(decoding: [0x61, 0xD83D] as [UInt16], as: UTF16.self)))
        XCTAssertFalse(FieldText.hasUnknownLetter("👩‍👧 ok"))
    }

    func testWhatIsInTheFieldAlready() {
        XCTAssertTrue(FieldValue.text("one\r\ntwo").isValue(of: field("a", value: "one\ntwo")))
        XCTAssertFalse(FieldValue.text("one").isValue(of: field("a", value: "One")))
        XCTAssertTrue(FieldValue.options([1, 0]).isValue(of: field("a", kind: .list, selected: [0, 1])))
        XCTAssertFalse(FieldValue.options([]).isValue(of: field("a", kind: .dropDown, value: "My own")), "custom text isn't an option")
        XCTAssertFalse(FieldValue.isOn(false).suits(field("a")))
        XCTAssertFalse(FieldValue.text("a").suits(field("a", kind: .dropDown)))
        XCTAssertTrue(FieldValue.text("a").suits(field("a", kind: .dropDown, traits: .customText)))
        XCTAssertFalse(FieldValue.options([2]).suits(field("a", kind: .list, options: ["x", "y"])))
    }

    // MARK: Words

    func testStateInWords() {
        XCTAssertEqual(FieldWords.value(of: field("a", traits: [.comb, .required], value: "123", maxLength: 9)), "123, 3 of 9 letters, required")
        XCTAssertEqual(FieldWords.value(of: field("a", value: "123", maxLength: 9), typed: .text("1234")), "1234, 4 of 9 letters")
        XCTAssertEqual(FieldWords.value(of: field("a")), "empty")
        XCTAssertEqual(FieldWords.value(of: field("a", value: "x", canFill: false)), "x, read only")
        XCTAssertEqual(FieldWords.value(of: field("a", traits: .password, value: "secret", maxLength: 8)), "hidden")
        XCTAssertEqual(FieldWords.value(of: field("a", kind: .checkBox, isOn: true)), "checked")
        XCTAssertEqual(FieldWords.value(of: field("a", kind: .radioButton), typed: .isOn(true)), "selected")
        XCTAssertEqual(FieldWords.value(of: field("a", kind: .list, value: "x", options: ["x", "y", "z"], selected: [0, 2])), "x, z")
        XCTAssertEqual(FieldWords.type(of: field("a", kind: .dropDown)), "Drop-down list")
        XCTAssertEqual(FieldWords.hint(for: field("a", canFill: false, explanation: "Locked.")), "Locked.")
    }

    func testChangesInWords() {
        func words(_ field: FormField, _ value: FieldValue, _ name: String? = "First name") -> String { FieldWords.describe(FieldChange(field: field, value: value), name: name) }
        XCTAssertEqual(words(field("a"), .text("Anna")), "“First name”: “Anna”")
        XCTAssertEqual(words(field("a", value: "Anna"), .text(" ")), "“First name” emptied")
        XCTAssertEqual(words(field("a"), .text(String(repeating: "long ", count: 20))), "“First name” filled in")
        XCTAssertEqual(words(field("a"), .text("one\ntwo")), "“First name” filled in")
        XCTAssertEqual(words(field("a", traits: .password), .text("secret")), "“First name” filled in")
        XCTAssertEqual(words(field("a", kind: .checkBox), .isOn(false), "I agree"), "“I agree” unchecked")
        XCTAssertEqual(words(field("a", kind: .dropDown, options: ["France", "Spain"]), .options([1]), "Country"), "“Country”: “Spain”")
        XCTAssertEqual(words(field("f1_1[0]"), .text("x"), nil), "A text field: “x”")
        let changes = [FieldChange(field: field("home_city"), value: .text("Rome")), FieldChange(field: field("b"), value: .text("x"))]
        XCTAssertEqual(FieldWords.describe(changes, names: [:]), "“Home city”: “Rome” and 1 more")
    }

    func testTheLabelOfAVersion() {
        XCTAssertEqual(DocumentVersion.fillingLabel(pages: [2]), "Before filling in page 3")
        XCTAssertEqual(DocumentVersion.fillingLabel(pages: [0, 2, 3]), "Before filling in pages 1, 3–4")
        let version = DocumentVersion(id: UUID(), createdAt: Date(), label: DocumentVersion.fillingLabel(pages: [2]), size: 1)
        XCTAssertTrue(version.isBeforeFilling)
        XCTAssertFalse(version.isBeforeLineEdit)
    }

    // MARK: The way through the form

    func testPreviousAndNext() throws {
        let form = form([
            field("a"), field("fixed", canFill: false), field("size", kind: .radioButton, choice: "s"), field("size", kind: .radioButton, isOn: true, choice: "m"),
            field("box", kind: .checkBox), field("size", kind: .radioButton, choice: "l"), field("last", page: 3)
        ])
        let order = FieldOrder(form)
        XCTAssertEqual(order.stops.map(\.id), [0, 3, 4, 6], "a group is one stop: the button that is on")
        func next(_ id: Int) -> Int? { order.next(after: form.fields[id])?.id }
        func previous(_ id: Int) -> Int? { order.previous(before: form.fields[id])?.id }
        XCTAssertEqual([0, 1, 2, 3, 4, 5, 6].map(next), [3, 3, 4, 4, 6, 4, nil])
        XCTAssertEqual([0, 1, 2, 3, 4, 5, 6].map(previous), [nil, 0, 0, 0, 3, 0, 4])
        XCTAssertEqual(order.first(fromPage: 1)?.id, 6)
        XCTAssertNil(order.first(fromPage: 4))
        XCTAssertNil(FieldOrder(QuireCoreTests.form([])).first(fromPage: 0))
    }

    func testAFingerFindsTheNearestField() {
        let fields = form([
            field("a", kind: .checkBox, at: box(100, 100)), field("b", kind: .checkBox, at: box(116, 100)), field("wide", at: box(100, 130, 200, 14)),
            field("fixed", at: box(300, 100), canFill: false), field("under", at: box(400, 400, 100, 100)), field("over", at: box(420, 420, 20, 20)),
            field("top", at: box(420, 420, 20, 20))
        ]).fields
        func hit(_ x: Double, _ y: Double, scale: Double = 1) -> String? { FieldOrder.field(at: CGPoint(x: x, y: y), in: fields, scale: scale)?.name }
        XCTAssertEqual(hit(105, 105), "a")
        XCTAssertEqual(hit(112, 105), "a", "between two boxes, the nearer one")
        XCTAssertEqual(hit(114, 105), "b")
        XCTAssertEqual(hit(84, 105), "a")
        XCTAssertNil(hit(82, 105), "44 points wide, and no more")
        XCTAssertNil(hit(90, 105, scale: 4), "zoomed in, a finger covers less of the page")
        XCTAssertEqual(hit(200, 125), "wide")
        XCTAssertNil(hit(90, 145), "it is wide enough already")
        XCTAssertEqual(hit(305, 105), "fixed", "to say why it can't be filled in")
        XCTAssertNil(hit(315, 105))
        XCTAssertEqual(hit(410, 410), "under")
        XCTAssertEqual(hit(430, 430), "top")
    }

    // MARK: Names

    private func names(_ fields: [FormField], _ lines: [(String, CGRect)], angle: Double = 0) -> [String?] {
        let page = form(fields).page(0), found = FieldNames.names(for: page, lines: lines.map { PrintedLine(text: $0.0, area: $0.1, angle: angle) })
        return page.fields.map { found[$0.id] }
    }

    func testReadableNames() {
        XCTAssertEqual(FieldNames.readable("FirstName_2[0]"), "First name 2")
        XCTAssertEqual(FieldNames.readable("txt_NatureOpération"), "Nature opération")
        XCTAssertEqual(FieldNames.readable("Apartment number"), "Apartment number")
        for name in ["f1_1[0]", "topmostSubform[0]", "Text21", "undefined_2", "Check Box4", "c1_1", "", "imm2"] { XCTAssertNil(FieldNames.readable(name), name) }
    }

    func testTheAuthorsLabelComesFirst() {
        let line = [("Printed words", box(20, 100, 70, 12))]
        XCTAssertEqual(names([field("f1", label: " Your  name: ")], line), ["Your name"])
        XCTAssertEqual(names([field("form.f1_1[0]", label: "f1_1[0]")], line), ["Printed words"], "it only repeats the name")
        XCTAssertEqual(names([field("x", label: "txt_Name")], line), ["Printed words"])
        // One label for a whole group doesn't tell its buttons apart.
        let group = [field("g", kind: .radioButton, at: box(100, 100), label: "Married?", choice: "1"), field("g", kind: .radioButton, at: box(200, 100), label: "Married?", choice: "2")]
        XCTAssertEqual(names(group, [("Yes", box(114, 99, 20, 12)), ("No", box(214, 99, 20, 12))]), ["Married?: Yes", "Married?: No"])
    }

    func testWordsBesideCheckBoxes() {
        let boxes = [field("a", kind: .checkBox, at: box(100, 100)), field("b", kind: .checkBox, at: box(200, 100))]
        XCTAssertEqual(names(boxes, [("Single", box(114, 99, 30, 12)), ("Married", box(214, 99, 30, 12))]), ["Single", "Married"])
        XCTAssertEqual(names(boxes, [("Single", box(66, 99, 30, 12)), ("Married", box(160, 99, 36, 12))]), ["Single", "Married"], "here they stand on the left")
        XCTAssertEqual(
            names(boxes, [("Are you married?", box(10, 99, 80, 12)), ("Yes", box(114, 99, 20, 12)), ("No", box(214, 99, 20, 12))]),
            ["Are you married?: Yes", "Are you married?: No"]
        )
        XCTAssertEqual(
            names([boxes[0]], [("Individual or", box(114, 99, 60, 10)), ("sole proprietor", box(114, 110, 60, 10)), ("Something else", box(114, 180, 60, 10))]),
            ["Individual or sole proprietor"]
        )
    }

    func testWordsBesideTextFields() {
        XCTAssertEqual(names([field("a")], [("Name:", box(40, 103, 50, 12)), ("Something", box(40, 300, 50, 12))]), ["Name"])
        XCTAssertEqual(names([field("a")], [("Your name", box(101, 88, 50, 11))]), ["Your name"])
        XCTAssertEqual(names([field("a", at: box(100, 100, 200, 60))], [("Remarks", box(103, 102, 50, 11))]), ["Remarks"], "in the box")
        XCTAssertEqual(
            names([field("a", at: box(400, 100, 100, 14))], [("Wages, salaries . . . . . . . .", box(60, 101, 300, 12)), ("8", box(385, 101, 6, 12))]), ["8 Wages, salaries"],
            "without the dots, but with the number of the line"
        )
        let cells = [0.0, 50, 90].enumerated().map { field("c\($0)", at: box(100 + $1, 100, 36, 14), traits: .comb, maxLength: 3) }
        XCTAssertEqual(names(cells, [("Social security number", box(100, 86, 90, 11)), ("–", box(140, 102, 5, 10))]), (1...3).map { "Social security number, part \($0) of 3" })
    }

    func testWordsBelow() {
        let fields = [0.0, 30, 60].enumerated().map { field("f\($0)", at: box(100, 100 + $1, 200, 16)) }
        let lines = ["Street", "City", "Country"].enumerated().map { ($1, box(101, 117 + Double($0) * 30, 40, 8)) }
        XCTAssertEqual(names(fields, lines), ["Street", "City", "Country"])
        let above = ["Street", "City", "Country"].enumerated().map { ($1, box(101, 91 + Double($0) * 30, 40, 8)) }
        XCTAssertEqual(names(fields, above), ["Street", "City", "Country"])
    }

    func testTables() {
        let fields = (0..<3).flatMap { row in [0.0, 1].map { field("r\(row)\($0)", at: box(100 + $0 * 102, 100 + Double(row) * 22, 100, 20)) } }
        let lines = [("Column one", box(120, 85, 60, 10)), ("Column two", box(222, 85, 60, 10))]
        XCTAssertEqual(names(fields, lines), (1...3).flatMap { ["Column one, row \($0)", "Column two, row \($0)"] })
    }

    func testSeveralLinesToWriteOn() {
        let fields = [field("a", at: box(100, 100, 300, 17)), field("b", at: box(100, 118, 280, 17)), field("c", at: box(100, 136, 260, 17))]
        XCTAssertEqual(names(fields, [("Explain why", box(101, 88, 60, 11))]), ["Explain why", "Explain why, continued", "Explain why, continued"])
    }

    func testQuestionsOverSeveralLines() {
        let boxes = [field("a", kind: .checkBox, at: box(300, 121)), field("b", kind: .checkBox, at: box(350, 121))]
        let lines = [
            ("Did you have a permanent home in the United", box(20, 100, 240, 10)), ("States during this year? . . . . . .", box(20, 111, 240, 10)),
            ("Yes", box(314, 121, 18, 10)), ("No", box(364, 121, 18, 10))
        ]
        XCTAssertEqual(names(boxes, [lines[0], lines[1]].map { ($0.0, $0.1.offsetBy(dx: 0, dy: 11)) } + lines[2...]), [
            "Did you have a permanent home in the United States during this year?: Yes", "Did you have a permanent home in the United States during this year?: No"
        ])
    }

    func testTurnedPages() {
        // The same as "Name" on the left of a field, on a page that is turned to the right.
        let turned = field("a", at: box(300, 100, 20, 100), rotation: 90)
        XCTAssertEqual(names([turned], [("Name:", box(304, 40, 12, 50))], angle: 90), ["Name"])
        XCTAssertEqual(names([turned], [("Name:", box(304, 40, 12, 50))]), ["Text field 1"], "these words belong to something else")
    }

    func testEveryFieldGetsAName() {
        let fields = [field("f1"), field("home_address", at: box(100, 300)), field("f2", at: box(100, 500)), field("c1", kind: .checkBox, at: box(100, 600))]
        XCTAssertEqual(names(fields, []), ["Text field 1", "Home address", "Text field 3", "Check box 1"])
        let long = names([field("a")], [(String(repeating: "word ", count: 60), box(101, 88, 400, 11))])[0] ?? ""
        XCTAssertLessThanOrEqual(long.count, FieldNames.longest + 1)
        XCTAssertTrue(long.hasSuffix("word…"))
        // Nonsense from a damaged file.
        for area in [CGRect.zero, box(.infinity, 0), box(0, 0, .nan, 5)] { XCTAssertEqual(names([field("a", at: area)], [("", area), ("....", area), ("\u{FFFD}", area)]), ["Text field 1"]) }
    }

    // MARK: Notices

    func testNoticesAreSaidOnce() throws {
        try write("%PDF- original", to: "A.pdf")
        let library = WorkingCopyStore(root: folder.appendingPathComponent("library"))
        let copy = try library.importDocument(at: folder.appendingPathComponent("A.pdf")), notices = FormNotices(copy: copy)
        XCTAssertEqual(notices.take([]), [])
        XCTAssertEqual(
            notices.take([.adobeCopyLeftOut]), ["This form had a second copy for Adobe's programs. It was left out, because it no longer matched the document."]
        )
        XCTAssertEqual(FormNotices(copy: copy).take([.adobeCopyLeftOut, .scriptsDontRun]), [FormNotice.scriptsDontRun.sentence], "also after opening it again")
        XCTAssertEqual(FormNotices(copy: copy).take([.scriptsDontRun, .adobeCopyLeftOut]), [])
        let other = try library.importDocument(at: folder.appendingPathComponent("A.pdf"))
        XCTAssertEqual(FormNotices(copy: other).take(Set(FormNotice.allCases)).count, FormNotice.allCases.count, "every document for itself")
    }
}
