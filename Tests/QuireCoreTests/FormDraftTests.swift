import XCTest
@testable import QuireCore

final class FormDraftTests: TemporaryFolderTestCase {
    private var copy: WorkingCopy!
    private var drafts: FormDraftStore { FormDraftStore(copy: copy) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try write("%PDF- original", to: "A.pdf")
        copy = try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: folder.appendingPathComponent("A.pdf"))
    }

    private func commit(_ text: String, order: [Int]? = nil) throws {
        try write("%PDF- " + text, to: "new.pdf")
        try VersionStore(copy: copy).commit(fileAt: folder.appendingPathComponent("new.pdf"), label: "Before changing the pages", order: order)
    }

    private func place(_ row: Double) -> CGRect { CGRect(x: 100, y: 100 + 40 * row, width: 100, height: 20) }

    private func found(_ form: DocumentForm) throws -> [String] {
        try drafts.resume(in: form).found.map { "\($0.field.page).\($0.field.name)=\($0.value)" }
    }

    // MARK: Keeping

    func testSeveralValuesWait() throws {
        let page = form([field("a", at: place(0)), field("b", at: place(1))])
        XCTAssertFalse(drafts.exists)
        XCTAssertEqual(try drafts.resume(in: page), FormDraftStore.Left())
        try drafts.keep(.text("A"), for: page.fields[0], isTyping: true)
        let first = try drafts.keep(.text("Anna"), for: page.fields[0], match: "bundled:Inter")
        let second = try drafts.keep(.text("B"), for: page.fields[1], isTyping: true)
        let left = try drafts.resume(in: page)
        XCTAssertEqual(left.found.map(\.draft), [first, second])
        XCTAssertEqual(left.found.map(\.draft.match), ["bundled:Inter", nil])
        XCTAssertEqual(left.found.map(\.draft.isTyping), [false, true])
        try drafts.finish(first)
        XCTAssertEqual(try drafts.list(), [second])
        try drafts.finish(second)
        XCTAssertFalse(drafts.exists)
    }

    func testStoringAnOldValueLeavesTheNewOne() throws {
        let page = form([field("a")])
        let old = try drafts.keep(.text("An"), for: page.fields[0])
        let new = try drafts.keep(.text("Anna"), for: page.fields[0], isTyping: true)
        try drafts.finish(old)
        XCTAssertEqual(try drafts.list(), [new], "typed while the other one was being stored")
        try drafts.remove(old)
        XCTAssertEqual(try drafts.list(), [], "given up by its id")
    }

    func testAValueThatIsInTheFileIsDone() throws {
        let empty = form([field("a", at: place(0)), field("b", at: place(1))])
        try drafts.keep(.text("one\r\ntwo"), for: empty.fields[0])
        try drafts.keep(.text("x"), for: empty.fields[1])
        XCTAssertEqual(try found(form([field("a", at: place(0), value: "one\ntwo"), field("b", at: place(1))])), ["0.b=text(\"x\")"])
        XCTAssertEqual(try drafts.list().map(\.name), ["b"])
    }

    func testSwitchesKeepTheirSteps() throws {
        func state(_ on: Int?) -> DocumentForm {
            form((0..<3).map { field("size", kind: .radioButton, at: place(Double($0)), isOn: $0 == on, choice: "\($0)") })
        }
        let page = state(0)
        let first = try drafts.keep(.isOn(true), for: page.fields[1])
        let second = try drafts.keep(.isOn(false), for: page.fields[1])
        XCTAssertEqual(try drafts.resume(in: page).found.map(\.value), [.isOn(true), .isOn(false)], "off isn't done: it was on in between")
        XCTAssertEqual(try drafts.resume(in: state(1)).found.map(\.draft), [second], "the first step was stored")
        XCTAssertNotEqual(first.id, second.id)
        let third = try drafts.keep(.isOn(true), for: page.fields[2])
        try drafts.finish(third)
        XCTAssertEqual(try drafts.list(), [], "what came before is over as well")
    }

    func testAnUnreadableFileIsKept() throws {
        let file = copy.folder.appendingPathComponent("Fields.json")
        try Data("[{\"from\":\"the future\"}]".utf8).write(to: file)
        try drafts.keep(.text("x"), for: field("a"))
        XCTAssertEqual(try drafts.list().count, 1)
        let names = try FileManager.default.contentsOfDirectory(atPath: copy.folder.path).filter { $0.hasPrefix("Fields-") }
        XCTAssertEqual(names.count, 1)
        XCTAssertEqual(try String(contentsOf: copy.folder.appendingPathComponent(names[0]), encoding: .utf8), "[{\"from\":\"the future\"}]")
    }

    func testWritingFromManyThreads() throws {
        let fields = form((0..<40).map { field("f\($0)", at: place(Double($0))) }).fields, store = drafts
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            guard let draft = try? store.keep(.text("\(index)"), for: fields[index]) else { return }
            if index % 2 == 0 { try? store.finish(draft) }
        }
        XCTAssertEqual(Set(try drafts.list().map(\.name)), Set((0..<40).filter { $0 % 2 == 1 }.map { "f\($0)" }))
    }

    // MARK: Finding the field again

    func testAValueFollowsItsPage() throws {
        try drafts.keep(.text("x"), for: field("a", page: 2))
        try commit("moved", order: [PageOrder.firstAdded, 2, 0])
        XCTAssertEqual(try found(form([field("a", page: 0), field("a 2", page: 1), field("a", page: 1), field("b", page: 2)])), ["1.a=text(\"x\")"])
        try commit("deleted", order: [PageOrder.firstAdded, 0])
        let left = try drafts.resume(in: form([field("a", page: 0), field("a", page: 1)]))
        XCTAssertEqual(left.found, [])
        XCTAssertEqual(left.waiting.map(\.name), ["a"], "it must not go to the other pages")
        XCTAssertEqual(drafts.pageNumbers, [2])
        XCTAssertTrue(try VersionStore(copy: copy).undo())
        XCTAssertEqual(try found(form([field("a", page: 1)])), ["1.a=text(\"x\")"])
    }

    func testARenamedFieldIsFoundByItsPlace() throws {
        try drafts.keep(.text("x"), for: field("name", at: place(0)))
        XCTAssertEqual(try found(form([field("name 2", at: place(0)), field("other", at: place(1))])), ["0.name 2=text(\"x\")"])
        // The same place on a page of another size.
        let half = CGRect(x: 50, y: 50, width: 50, height: 10)
        XCTAssertEqual(try found(form([field("name 2", at: half, pageSize: CGSize(width: 300, height: 400))])), ["0.name 2=text(\"x\")"])
        for (doubtful, why) in [
            ([field("name 2", at: place(0)), field("name 3", at: place(0))], "two at the same place"),
            ([field("name 2", kind: .list, at: place(0))], "another type"),
            ([field("name 2", at: place(0).offsetBy(dx: 0, dy: 3))], "another place"),
            ([], "no field at all")
        ] {
            let left = try drafts.resume(in: form(doubtful))
            XCTAssertEqual(left.found, [], why)
            XCTAssertEqual(left.lost.map(\.value), [.text("x")], why)
        }
        XCTAssertEqual(try found(form([field("name", at: place(5))])), ["0.name=text(\"x\")"], "the name is enough, as on a page that was turned")
        try drafts.remove(try drafts.list()[0])
        XCTAssertFalse(drafts.exists)
    }

    func testTheRightButtonOfAGroup() throws {
        func group(_ name: String, _ choices: [String], from row: Double = 0) -> [FormField] {
            choices.enumerated().map { field(name, kind: .radioButton, at: place(row + Double($0)), choice: $1) }
        }
        try drafts.keep(.isOn(true), for: group("size", ["s", "m", "l"])[1])
        XCTAssertEqual(try drafts.resume(in: form(group("size", ["s", "m", "l"], from: 4))).found.map(\.field.id), [1], "by what it stands for")
        XCTAssertEqual(try drafts.resume(in: form(group("size", ["m", "m", "m"]))).found.map(\.field.id), [1], "by its place")
        XCTAssertEqual(try drafts.resume(in: form(group("size", ["m", "m", "m"], from: 4))).lost.count, 1)
        XCTAssertEqual(try drafts.resume(in: form(group("size 2", ["s", "m", "l"]))).found.map(\.field.id), [1])
    }

    func testOptionsAreFoundByTheirText() throws {
        func list(_ options: [String], _ selected: [Int] = []) -> DocumentForm { form([field("l", kind: .list, options: options, selected: selected)]) }
        try drafts.keep(.options([1]), for: list(["x", "y"]).fields[0])
        XCTAssertEqual(try drafts.resume(in: list(["x", "y"])).found.map(\.value), [.options([1])])
        XCTAssertEqual(try drafts.resume(in: list(["y", "x"])).found.map(\.value), [.options([0])])
        XCTAssertEqual(try drafts.resume(in: list(["x", "z"])).lost.count, 1)
        XCTAssertEqual(try drafts.resume(in: list(["z", "y", "y"])).found.map(\.value), [.options([1])], "the same entry as before")
        XCTAssertEqual(try drafts.resume(in: list(["y", "y", "z"])).found.map(\.value), [.options([1])])
        XCTAssertEqual(try drafts.resume(in: list(["y", "z", "y"])).lost.count, 1, "one of two with the same text")
        XCTAssertEqual(try drafts.resume(in: list(["y", "x"], [0])), FormDraftStore.Left(), "done")
        XCTAssertFalse(drafts.exists)
    }

    // MARK: Interruptions

    private final class Stops: @unchecked Sendable {
        private let source: URL, root: URL
        private(set) var count = 0

        init(source: URL, root: URL) {
            (self.source, self.root) = (source, root)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func folder(_ stop: Int) -> URL { root.appendingPathComponent("\(stop)") }
        func take() {
            try! FileManager.default.copyItem(at: source, to: folder(count))
            count += 1
        }
    }

    /// The file is its value here. Wherever the app ends after a letter was typed, the value is in the file or in the draft.
    func testNothingIsLostWhereverItStops() throws {
        let stops = Stops(source: copy.folder, root: folder.appendingPathComponent("stops"))
        var store = drafts, versions = VersionStore(copy: copy)
        func state(_ copy: WorkingCopy) throws -> DocumentForm {
            let text = String(decoding: try Data(contentsOf: copy.working), as: UTF8.self)
            return form([field("a", value: text == "%PDF- original" ? "" : String(text.dropFirst(6)))])
        }
        let page = try state(copy)
        try store.keep(.text("Ann"), for: page.fields[0], isTyping: true)
        store.checkpoint = { stops.take() }
        versions.checkpoint = { stops.take() }
        let draft = try store.keep(.text("Anna"), for: page.fields[0])
        let typed = stops.count
        try write("%PDF- Anna", to: "new.pdf")
        try versions.commit(fileAt: folder.appendingPathComponent("new.pdf"), label: DocumentVersion.fillingLabel(pages: [0]))
        try store.finish(draft)
        XCTAssertGreaterThan(stops.count, 8)
        var outcomes: Set<Bool> = []
        for stop in 0..<stops.count {
            let left = WorkingCopy(id: copy.id, folder: stops.folder(stop), fileName: copy.fileName), now = try state(left)
            let found = try FormDraftStore(copy: left).resume(in: now).found.map(\.value)
            let isStored = now.fields[0].value == "Anna"
            outcomes.insert(isStored)
            XCTAssertEqual(found, isStored ? [] : [.text(stop < typed - 1 ? "Ann" : "Anna")], "stop \(stop)")
            XCTAssertEqual(FormDraftStore(copy: left).exists, !isStored, "stop \(stop)")
            XCTAssertEqual(VersionStore(copy: left).steps().canUndo, isStored)
        }
        XCTAssertEqual(outcomes, [true, false])
    }

    func testAFailureToWriteKeepsWhatWasThere() throws {
        struct Full: Error {}
        let page = form([field("a")])
        let draft = try drafts.keep(.text("old"), for: page.fields[0])
        var broken = drafts
        broken.checkpoint = { throw Full() }
        XCTAssertThrowsError(try broken.keep(.text("new"), for: page.fields[0]))
        XCTAssertThrowsError(try broken.finish(draft))
        XCTAssertEqual(try drafts.list(), [draft])
    }
}
