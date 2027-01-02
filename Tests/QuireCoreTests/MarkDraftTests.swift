import XCTest
@testable import QuireCore

final class MarkDraftTests: TemporaryFolderTestCase {
    private var copy: WorkingCopy!
    private var drafts: MarkDraftStore { MarkDraftStore(copy: copy) }
    private let size = CGSize(width: 600, height: 800)
    private var sizes: [CGSize] { [size, size, size] }
    private var file: URL { copy.folder.appendingPathComponent("Marks/Changes.jsonl") }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try write("%PDF- original", to: "A.pdf")
        copy = try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: folder.appendingPathComponent("A.pdf"))
    }

    private func stroke(_ id: String, page: Int = 0) -> MarkChange {
        .add(Mark(id: id, kind: .ink, strokes: [Stroke(points: [CGPoint(x: 1, y: 2)])]), page: page)
    }

    private func more(_ id: String, page: Int = 0) -> MarkChange { .addStroke(Stroke(points: [CGPoint(x: 3, y: 4)]), to: id, page: page) }

    private func draft(_ changes: MarkChange...) throws -> MarkDraft {
        var draft = try drafts.begin()
        for change in changes { XCTAssertTrue(draft.add(change, pageSize: size)) }
        try drafts.save(&draft)
        return draft
    }

    private func numbers(_ entries: some Sequence<MarkDraft.Entry>) -> [Int] { entries.map(\.number) }

    private func commit(_ text: String, order: [Int]? = nil) throws {
        try write("%PDF- " + text, to: "new.pdf")
        try VersionStore(copy: copy).commit(fileAt: folder.appendingPathComponent("new.pdf"), label: "Before changing the pages", order: order)
    }

    /// As the draft that is read from the disk would be.
    private func assertSame(_ found: MarkDraft?, _ draft: MarkDraft, _ text: String = "", line: UInt = #line) {
        XCTAssertEqual(found?.id, draft.id, text, line: line)
        XCTAssertEqual(found?.entries, draft.entries, text, line: line)
        XCTAssertEqual(found?.undone, draft.undone, text, line: line)
        XCTAssertEqual(found?.isTried, draft.isTried, text, line: line)
        XCTAssertEqual(found?.sizes, draft.sizes, text, line: line)
    }

    // MARK: Undo and redo

    func testStepsInTheDraft() throws {
        var draft = try draft(stroke("a"), more("a"), stroke("b", page: 1))
        XCTAssertEqual(draft.undo(), .made(stroke("b", page: 1)))
        XCTAssertEqual(draft.undo(), .made(more("a")))
        XCTAssertEqual(draft.marks(onPage: 0, over: []).map(\.strokes.count), [1])
        XCTAssertEqual(draft.marks(onPage: 1, over: []), [])
        XCTAssertEqual(draft.redo(), .made(more("a")))
        XCTAssertEqual(draft.steps(after: HistorySteps()), HistorySteps(canUndo: true, canRedo: true))
        XCTAssertTrue(draft.add(stroke("c"), pageSize: size))
        XCTAssertEqual(draft.redo(), .none, "a new stroke ends redo")
        XCTAssertEqual(draft.steps(after: HistorySteps(canUndo: false, canRedo: true)), HistorySteps(canUndo: true, canRedo: false))
        for _ in 0..<3 { _ = draft.undo() }
        XCTAssertEqual(draft.undo(), .none)
        XCTAssertFalse(draft.add(.addStroke(Stroke(points: [CGPoint(x: Double.nan, y: 0)]), to: "a", page: 0), pageSize: size))
        XCTAssertTrue(draft.canRedo)
    }

    func testShowsChangesOverTheFile() throws {
        let old = Mark(id: "old", kind: .note, points: [.zero])
        let draft = try draft(.remove(old, page: 0), stroke("a"))
        XCTAssertEqual(draft.marks(onPage: 0, over: [old]).map(\.id), ["a"])
        XCTAssertEqual(draft.changed(onPage: 0), ["old", "a"])
        XCTAssertEqual(draft.changed(onPage: 1), [])
    }

    // MARK: On the disk

    func testEverythingIsThereAfterTheAppEnded() throws {
        XCTAssertFalse(drafts.exists)
        XCTAssertEqual(drafts.load(pageSizes: sizes), MarkDraftStore.Found())
        var draft = try draft(stroke("a"), more("a"))
        func check(_ text: String, line: UInt = #line) { assertSame(drafts.load(pageSizes: sizes).draft, draft, text, line: line) }
        check("two strokes")
        _ = draft.undo()
        try drafts.save(&draft)
        check("one taken back")
        draft.add(stroke("b", page: 2), pageSize: size)
        draft.noteTrying()
        try drafts.save(&draft)
        check("another one")
        var found = try XCTUnwrap(drafts.load(pageSizes: sizes).draft)
        found.add(stroke("c"), pageSize: size)
        try drafts.save(&found)
        draft.add(stroke("c"), pageSize: size)
        check("goes on after opening")
        drafts.forget()
        XCTAssertFalse(drafts.exists)
    }

    func testEachStrokeOnlyAddsALine() throws {
        var draft = try draft(stroke("a"))
        let long = Stroke(points: (0..<60).map { CGPoint(x: Double($0) * 1.13, y: 2.5) })
        var before = try Data(contentsOf: file)
        let first = Date()
        for index in 0..<2_000 {
            draft.add(.addStroke(long, to: "a", page: 0), pageSize: size)
            try drafts.save(&draft)
            guard index % 500 == 0 else { continue }
            let now = try Data(contentsOf: file)
            XCTAssertEqual(now.prefix(before.count), before)
            before = now
        }
        print("2000 strokes written in \(Date().timeIntervalSince(first)) s, \(try Data(contentsOf: file).count) bytes")
        let start = Date()
        assertSame(drafts.load(pageSizes: sizes).draft, draft)
        print("and read in \(Date().timeIntervalSince(start)) s")
    }

    /// The app changes one draft on the screen, and a second one in the same way off the main thread, which writes it.
    func testASecondDraftCanDoTheWriting() throws {
        var shown = try drafts.begin(), written = shown
        let steps: [@Sendable (inout MarkDraft) -> Void] = [
            { [size] in $0.add(.add(Mark(id: "a", kind: .note, points: [.zero]), page: 0), pageSize: size) },
            { [size] in $0.add(.add(Mark(id: "b", kind: .note, points: [.zero]), page: 0), pageSize: size) },
            { _ = $0.undo() }, { _ = $0.redo() }, { $0.allowBreakingSignature() }, { $0.giveUp(0) }, { _ = $0.undo() }
        ]
        for step in steps {
            step(&shown)
            step(&written)
            try drafts.save(&written)
            drafts.flush()
            assertSame(drafts.load(pageSizes: sizes).draft, shown)
        }
        XCTAssertEqual(numbers(shown.entries), [1])
    }

    func testATornEndCostsOnlyThat() throws {
        let draft = try draft(stroke("a"), more("a"), stroke("b"))
        let whole = try Data(contentsOf: file), lines = whole.split(separator: 10).count
        XCTAssertEqual(lines, 4)
        for length in stride(from: whole.count, to: 0, by: -7) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try whole.prefix(length).write(to: file)
            let complete = whole.prefix(length).filter { $0 == 10 }.count
            var found = drafts.load(pageSizes: sizes).draft
            guard complete > 1 else {
                // Nothing that was made can be read.
                XCTAssertTrue(found?.isEmpty ?? true, "\(length)")
                try? FileManager.default.removeItem(at: copy.folder.appendingPathComponent("Marks"))
                continue
            }
            XCTAssertEqual(found?.entries, Array(draft.entries.prefix(complete - 1)), "\(length)")
            found?.add(stroke("z"), pageSize: size)
            var next = try XCTUnwrap(found)
            try drafts.save(&next)
            assertSame(drafts.load(pageSizes: sizes).draft, next, "\(length)")
        }
    }

    func testDamageInTheMiddleIsSetAside() throws {
        _ = try draft(stroke("a"), stroke("b"), stroke("c"))
        var lines = String(decoding: try Data(contentsOf: file), as: UTF8.self).components(separatedBy: "\n")
        lines[2] = "{{{"
        try Data(lines.joined(separator: "\n").utf8).write(to: file)
        XCTAssertEqual(drafts.load(pageSizes: sizes).draft?.entries.map(\.change), [stroke("a")])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).count, 2, "the rest isn't thrown away")
    }

    func testPicturesStayOutOfTheLines() throws {
        let stamp = Mark(id: "s", kind: .stamp, picture: MarkPicture(data: Data(repeating: 9, count: 50_000), width: 5, height: 5))
        let draft = try draft(.add(stamp, page: 0))
        XCTAssertLessThan(try Data(contentsOf: file).count, 1_500)
        assertSame(drafts.load(pageSizes: sizes).draft, draft)
    }

    func testAFailedLineIsWrittenWithTheNext() throws {
        var draft = try draft(stroke("a"))
        let marks = file.deletingLastPathComponent(), hidden = copy.folder.appendingPathComponent("Hidden")
        try FileManager.default.moveItem(at: marks, to: hidden)
        try Data().write(to: marks)
        draft.add(stroke("b"), pageSize: size)
        XCTAssertThrowsError(try drafts.save(&draft))
        try FileManager.default.removeItem(at: marks)
        try FileManager.default.moveItem(at: hidden, to: marks)
        // Half a line, as a full disk leaves it.
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"ent".utf8))
        try handle.close()
        draft.add(stroke("c"), pageSize: size)
        try drafts.save(&draft)
        assertSame(drafts.load(pageSizes: sizes).draft, draft)
    }

    // MARK: Storing

    func testWhatIsBeingStoredWaits() throws {
        var draft = try draft(stroke("a"), stroke("b"), stroke("c"))
        _ = draft.undo()
        let batch = try XCTUnwrap(draft.nextBatch())
        XCTAssertEqual(numbers(batch.made), [0, 1])
        XCTAssertEqual(numbers(batch.undone), [2])
        XCTAssertNil(draft.nextBatch(), "one at a time")
        XCTAssertEqual(draft.undo(), .waiting)
        XCTAssertEqual(draft.redo(), .waiting)
        draft.add(stroke("d"), pageSize: size)
        XCTAssertEqual(draft.undo(), .made(stroke("d")))
        _ = draft.redo()
        draft.settle(StoredMarks(stored: [0, 1, 2], refused: [:], digest: "new"))
        XCTAssertEqual(draft.entries.map(\.change), [stroke("d")])
        XCTAssertEqual(draft.base, "new")
        XCTAssertEqual(numbers(try XCTUnwrap(draft.nextBatch()).made), [3], "numbers aren't given twice")
    }

    func testUndoneStrokesAloneWait() throws {
        var draft = try draft(stroke("a"))
        _ = draft.undo()
        XCTAssertNil(draft.nextBatch())
        let batch = try XCTUnwrap(draft.nextBatch(includingUndone: true))
        XCTAssertEqual(numbers(batch.undone), [0])
        draft.cancel(batch)
        XCTAssertEqual(draft.redo(), .made(stroke("a")), "nothing was stored")
    }

    func testALongDraftIsStoredInParts() throws {
        var draft = try drafts.begin()
        for index in 0..<450 { draft.add(stroke("\(index)"), pageSize: size) }
        _ = draft.undo()
        var sizes: [Int] = []
        while let batch = draft.nextBatch() {
            sizes.append(batch.made.count)
            XCTAssertEqual(batch.undone.count, sizes.count == 3 ? 1 : 0, "only after everything before them")
            draft.settle(StoredMarks(stored: Set((batch.made + batch.undone).map(\.number)), refused: [:], digest: "\(sizes.count)"))
        }
        XCTAssertEqual(sizes, [200, 200, 49])
        XCTAssertTrue(draft.isEmpty)
        let huge = Stroke(points: (0..<20_000).map { CGPoint(x: Double($0), y: 0) })
        for id in ["x", "y", "z"] { draft.add(.add(Mark(id: id, kind: .ink, strokes: [huge, huge]), page: 0), pageSize: size) }
        XCTAssertEqual(draft.nextBatch()?.made.count, 1, "one that is too long goes alone")
    }

    func testWhatWasRefusedStaysOnThePage() throws {
        var draft = try draft(stroke("a"), stroke("b"), more("a"))
        let batch = try XCTUnwrap(draft.nextBatch())
        XCTAssertEqual(batch.made.count, 3)
        draft.settle(StoredMarks(stored: [1], refused: [0: "No room.", 2: "No room."], digest: "new"))
        XCTAssertEqual(draft.marks(onPage: 0, over: []).map(\.strokes.count), [2])
        XCTAssertEqual(numbers(draft.refused), [0, 2])
        XCTAssertNil(draft.nextBatch(), "it isn't tried again and again")
        draft.add(stroke("c"), pageSize: size)
        draft.add(more("a"), pageSize: size)
        XCTAssertEqual(numbers(try XCTUnwrap(draft.nextBatch()).made), [3], "what belongs to a refused mark waits with it")
        draft.settle(StoredMarks(stored: [3], refused: [:], digest: "newer"))
        try drafts.save(&draft)
        XCTAssertEqual(numbers(try XCTUnwrap(draft.nextBatch(retrying: true)).made), [0, 2, 4])
        draft.giveUp(0)
        XCTAssertTrue(draft.isEmpty)
    }

    func testWhatIsStoredAlreadyIsntStoredAgain() throws {
        var draft = try draft(stroke("a"), stroke("b"), stroke("c"))
        _ = draft.undo()
        try drafts.save(&draft)
        // The app ends after the document changed and before the draft did.
        try write("%PDF- original+a", to: "new.pdf")
        let stamp = MarkStamp(draft: draft.id, entries: [0])
        try VersionStore(copy: copy).commitMarks(fileAt: folder.appendingPathComponent("new.pdf"), made: [stroke("a")], stamp: stamp)
        let found = try XCTUnwrap(drafts.load(pageSizes: sizes).draft)
        XCTAssertEqual(numbers(found.entries), [1, 2])
        XCTAssertEqual(found.undone, 1)
        XCTAssertEqual(found.base, try PageDraftStore.digest(of: copy.working))
        assertSame(drafts.load(pageSizes: sizes).draft, found, "noted on the disk")

        try write("%PDF- original+a+b", to: "new.pdf")
        try VersionStore(copy: copy).commitMarks(
            fileAt: folder.appendingPathComponent("new.pdf"), made: [stroke("b")], undone: [stroke("c")], stamp: MarkStamp(draft: draft.id, entries: [1, 2])
        )
        XCTAssertEqual(drafts.load(pageSizes: sizes), MarkDraftStore.Found())
        XCTAssertFalse(drafts.exists)
        XCTAssertEqual(VersionStore(copy: copy).storedEntries(of: draft.id), [0, 1, 2])
    }

    // MARK: Another state of the document

    func testMarksFollowTheirPages() throws {
        _ = try draft(stroke("a", page: 0), stroke("b", page: 2))
        try commit("moved", order: [2, 1_000_000, 0])
        let found = drafts.load(pageSizes: sizes)
        XCTAssertNil(found.note)
        XCTAssertEqual(found.draft?.entries.map(\.change.page), [2, 0])
        XCTAssertEqual(drafts.load(pageSizes: sizes).draft?.entries.map(\.change.page), [2, 0], "only once")
    }

    func testMarksWaitForTheirPages() throws {
        let draft = try draft(stroke("a", page: 2))
        try commit("fewer", order: [0, 1])
        var found = drafts.load(pageSizes: [size, size])
        XCTAssertNil(found.draft)
        XCTAssertEqual(found.note, MarkDraftStore.asideNote)
        XCTAssertEqual(drafts.load(pageSizes: [size, size]), MarkDraftStore.Found(), "said once")
        // Meanwhile somebody goes on drawing.
        var other = try drafts.begin()
        other.add(stroke("x"), pageSize: size)
        try drafts.save(&other)
        drafts.forget()
        XCTAssertTrue(try VersionStore(copy: copy).undo())
        found = drafts.load(pageSizes: sizes)
        assertSame(found.draft, draft, "they came back with the page")
    }

    func testATurnedPageIsAnotherPlace() throws {
        _ = try draft(stroke("a"))
        try commit("turned", order: [0, 1, 2])
        let found = drafts.load(pageSizes: [CGSize(width: 800, height: 600), size, size])
        XCTAssertNil(found.draft)
        XCTAssertNotNil(found.note)
    }
}
