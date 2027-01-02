import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

/// From the draft to the file and back through the history, with the real engine.
final class MarkSavingTests: EngineTestCase {
    private typealias Opened = (document: QuireDocument, marks: MarkSaver, edits: EditSaver, copy: WorkingCopy)

    private func stored(_ name: String = "letter.pdf") throws -> WorkingCopy {
        try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: fixture(name))
    }

    private func open(_ copy: WorkingCopy) async throws -> Opened {
        let document = try await QuireEngine(fonts: appFonts()).openDocument(copy.working)
        return (document, try XCTUnwrap(MarkSaver(document: document, copy: copy)), EditSaver(editor: document, copy: copy), copy)
    }

    private func stroke(_ id: String, page: Int = 0, at y: Double = 300) -> MarkChange {
        let points = (0..<12).map { CGPoint(x: 100 + Double($0) * 6, y: y + 8 * sin(Double($0))) }
        return .add(Mark(id: id, kind: .ink, strokes: [Stroke(points: points)], color: 0x203040, width: 2, modified: Date(timeIntervalSince1970: 1_800_000_000)), page: page)
    }

    private var extra = 0

    private func more(_ id: String, page: Int = 0) -> MarkChange {
        extra += 1
        let x = 200 + Double(extra % 50) * 7
        return .addStroke(Stroke(points: [CGPoint(x: x, y: 320), CGPoint(x: x + 30, y: 330)]), to: id, page: page)
    }

    private var lost: MarkChange { MarkChange(page: 0, actions: [.change("nowhere", MarkEdit(color: 1))], summary: MarkSummary(kind: .ink, verb: .recolored)) }

    private func draft(_ changes: [MarkChange], undone: Int = 0, in opened: Opened) throws -> MarkDraft {
        var draft = try MarkDraftStore(copy: opened.copy).begin()
        for change in changes { XCTAssertTrue(draft.add(change, pageSize: opened.document.pageSizes[change.page])) }
        for _ in 0..<undone { _ = draft.undo() }
        try MarkDraftStore(copy: opened.copy).save(&draft)
        return draft
    }

    @discardableResult
    private func store(_ draft: inout MarkDraft, in opened: Opened, includingUndone: Bool = false) async throws -> StoredMarks? {
        var last: StoredMarks?
        while let batch = draft.nextBatch(includingUndone: includingUndone) {
            do {
                let result = try await opened.marks.store(batch).result
                draft.settle(result)
                last = result
            } catch {
                draft.cancel(batch)
                throw error
            }
        }
        try MarkDraftStore(copy: opened.copy).save(&draft)
        return last
    }

    @discardableResult
    private func make(_ changes: MarkChange..., undone: Int = 0, in opened: Opened) async throws -> StoredMarks? {
        var draft = try draft(changes, undone: undone, in: opened)
        return try await store(&draft, in: opened, includingUndone: true)
    }

    /// "a2 b1": the marks with the number of their strokes. The screen and the file have to say the same.
    private func marks(_ opened: Opened, page: Int = 0, file: StaticString = #filePath, line: UInt = #line) async throws -> String {
        func text(_ document: QuireDocument) async throws -> String {
            try await document.marks(onPage: page).map { "\($0.id)\($0.mark.strokes.count)" }.joined(separator: " ")
        }
        let shown = try await text(opened.document), stored = try await text(QuireEngine(fonts: appFonts()).openDocument(opened.copy.working))
        XCTAssertEqual(shown, stored, file: file, line: line)
        return shown
    }

    private func edit(_ old: String, to new: String, in opened: Opened) async throws {
        _ = try await opened.edits.apply(opened.document.plan(line(old, in: opened.document), text: new))
    }

    private func walk(_ opened: Opened) async throws -> (back: [String], forth: [String]) {
        var back: [String] = [], forth: [String] = []
        while opened.edits.steps().canUndo {
            _ = try await opened.edits.undo()
            back.append(try await marks(opened))
        }
        while opened.edits.steps().canRedo {
            _ = try await opened.edits.redo()
            forth.append(try await marks(opened))
        }
        return (back, forth)
    }

    // MARK: One step for each mark

    func testEveryStrokeCanBeUndoneAfterReopening() async throws {
        let copy = try stored(), first = try await open(copy)
        let result = try await make(stroke("a"), more("a"), stroke("b", at: 400), in: first)
        XCTAssertEqual(result?.stored, [0, 1, 2])
        XCTAssertEqual(result?.digest, try PageDraftStore.digest(of: copy.working))
        XCTAssertFalse(MarkDraftStore(copy: copy).exists)
        let second = try await open(copy)
        for _ in 0..<2 {
            let (back, forth) = try await walk(second)
            XCTAssertEqual(back, ["a2", "a1", ""])
            XCTAssertEqual(forth, ["a1", "a2", "a2 b1"])
        }
        XCTAssertEqual(VersionStore(copy: copy).list().count, 1)
        XCTAssertEqual(VersionStore(copy: copy).list()[0].change, "3 pen strokes")
        for _ in 0..<3 { _ = try await second.edits.undo() }
        XCTAssertEqual(try Data(contentsOf: copy.working), try Data(contentsOf: copy.original))
    }

    func testAStateIsTheSameEveryTime() async throws {
        let copy = try stored(), opened = try await open(copy)
        try await make(stroke("a"), more("a"), in: opened)
        _ = try await opened.edits.undo()
        let once = try Data(contentsOf: copy.working)
        _ = try await opened.edits.undo()
        _ = try await opened.edits.redo()
        XCTAssertEqual(try Data(contentsOf: copy.working), once)
    }

    func testMarksAndLinesAreUndoneInTurn() async throws {
        let copy = try stored(), opened = try await open(copy)
        try await make(stroke("a"), in: opened)
        try await edit("Invoice total 120", to: "Invoice total 345", in: opened)
        try await make(stroke("b", at: 400), more("b"), undone: 1, in: opened)
        try await make(stroke("c", at: 420), in: opened)
        try await edit("Invoice total 345", to: "Invoice total 543", in: opened)
        for _ in 0..<2 {
            let (back, forth) = try await walk(opened)
            XCTAssertEqual(back, ["a1 b1 c1", "a1 b1", "a1", "a1", ""])
            XCTAssertEqual(forth, ["a1", "a1", "a1 b1", "a1 b1 c1", "a1 b1 c1"])
        }
        let text = try await texts(opened.document)
        XCTAssertTrue(text.contains("Invoice total 543"))
        XCTAssertEqual(VersionStore(copy: copy).list().count, 5, "two edits, two pauses in the writing, and the last state")
    }

    func testUndoneStrokesComeBack() async throws {
        let opened = try await open(stored())
        try await make(stroke("a"), stroke("b", at: 400), more("b"), undone: 2, in: opened)
        var found = try await marks(opened)
        XCTAssertEqual(found, "a1")
        XCTAssertEqual(opened.edits.steps(), HistorySteps(canUndo: true, canRedo: true))
        let forth = try await walk(opened).forth
        XCTAssertEqual(forth, ["a1", "a1 b1", "a1 b2"])
        try await make(stroke("z"), undone: 1, in: opened)
        found = try await marks(opened)
        XCTAssertEqual(found, "a1 b2", "only something to redo")
        _ = try await opened.edits.redo()
        found = try await marks(opened)
        XCTAssertEqual(found, "a1 b2 z1")
    }

    func testAMarkThatWasErasedAgainIsStillTwoSteps() async throws {
        let opened = try await open(stored())
        guard case .add(let mark) = stroke("a").actions[0] else { return }
        try await make(stroke("a"), .remove(mark, page: 0), in: opened)
        let (back, forth) = try await walk(opened)
        XCTAssertEqual(back, ["a1", ""])
        XCTAssertEqual(forth, ["a1", ""])
    }

    func testStepsWhileTheDocumentIsClosed() async throws {
        let copy = try stored("hundred-pages.pdf"), opened = try await open(copy)
        try await make(stroke("a"), stroke("b", at: 400), in: opened)
        var pages = PageArrangement(pageCount: 100)
        pages.delete(Set(3..<100))
        pages.move([2], before: 0)
        let (file, _) = try await PageSaver.prepare(pages, of: copy, inserted: [])
        defer { try? FileManager.default.removeItem(at: file) }
        try PageSaver.commit(file, pages, of: copy, avoiding: [])
        let moved = try await open(copy)
        try await make(stroke("c", page: 1), in: moved)
        func marks(_ page: Int) async throws -> [String] { try await QuireEngine(fonts: appFonts()).openDocument(copy.working).marks(onPage: page).map(\.id) }
        var found = try await marks(1)
        XCTAssertEqual(found, ["a", "b", "c"], "marks move with their page")
        _ = try await moved.edits.undo()
        await assertThrows(.needsReopening) { try await moved.edits.undo() }
        for expected in [["a", "b"], ["a"], []] {
            let isDone = try await EditSaver.undo(closed: copy)
            XCTAssertTrue(isDone)
            found = try await marks(0)
            XCTAssertEqual(found, expected)
        }
        var isDone = try await EditSaver.undo(closed: copy)
        XCTAssertFalse(isDone)
        for _ in 0..<4 {
            isDone = try await EditSaver.redo(closed: copy)
            XCTAssertTrue(isDone)
        }
        found = try await marks(1)
        XCTAssertEqual(found, ["a", "b", "c"])
        XCTAssertNotNil(VersionStore(copy: copy).pageOrder())
    }

    // MARK: Restrictions and signatures

    func testUndoWorksWhereOnlyCommentsAreAllowed() async throws {
        let copy = try stored("comments-only.pdf"), opened = try await open(copy)
        let state = try await opened.document.state()
        XCTAssertFalse(state.isEditingAllowed)
        try await make(stroke("a"), more("a"), in: opened)
        let (back, forth) = try await walk(opened)
        XCTAssertEqual(back, ["a1", ""])
        XCTAssertEqual(forth, ["a1", "a2"])
        _ = try await opened.edits.restoreOriginal()
        let found = try await marks(opened)
        XCTAssertEqual(found, "")
    }

    func testARestrictedDocumentKeepsItsDraft() async throws {
        let opened = try await open(stored("restricted.pdf"))
        var draft = try draft([stroke("a")], in: opened)
        await assertThrows(.notAllowed) { try await self.store(&draft, in: opened) }
        XCTAssertEqual(draft.made.count, 1)
        XCTAssertEqual(try Data(contentsOf: opened.copy.working), try Data(contentsOf: opened.copy.original))
    }

    func testASignatureIsKeptWherePossible() async throws {
        let copy = try stored("signed.pdf"), opened = try await open(copy), original = try Data(contentsOf: copy.original)
        let result = try await make(stroke("a"), more("a"), in: opened)
        XCTAssertEqual(result?.breaksSignature, false)
        XCTAssertEqual(try Data(contentsOf: copy.working).prefix(original.count), original, "written behind the signed part")
        for _ in 0..<2 {
            let (back, forth) = try await walk(opened)
            XCTAssertEqual(back, ["a1", ""])
            XCTAssertEqual(forth, ["a1", "a2"])
        }
        let permissions = try await opened.document.markPermissions()
        XCTAssertEqual(permissions.signature, .keeps)
        XCTAssertEqual(try Data(contentsOf: copy.working).prefix(original.count), original)
    }

    func testBreakingASignatureIsAskedOnce() async throws {
        let copy = try stored("certified.pdf"), opened = try await open(copy)
        var draft = try draft([stroke("a"), more("a")], in: opened)
        do {
            try await store(&draft, in: opened)
            XCTFail("It has to ask")
        } catch { guard case EngineError.needsConsent(.breakSignature, _) = error else { return XCTFail("\(error)") } }
        XCTAssertEqual(draft.made.count, 2)
        draft.allowBreakingSignature()
        try MarkDraftStore(copy: copy).save(&draft)
        // The answer is known after the app ended, too.
        let note = await MarkSaver.finish(copy)
        XCTAssertNil(note)
        XCTAssertFalse(MarkDraftStore(copy: copy).exists)
        let again = try await open(copy), (back, forth) = try await walk(again)
        XCTAssertEqual(back, ["a1", ""])
        XCTAssertEqual(forth, ["a1", "a2"])
    }

    // MARK: What can go wrong

    func testTheGoodOnesAreStoredAndTheBadOneStays() async throws {
        let copy = try stored(), opened = try await open(copy)
        let bad = MarkChange.add(Mark(id: "bad", kind: .highlight, points: [.zero], color: 1), page: 0)
        var draft = try draft([stroke("a"), bad, more("a"), lost, stroke("b", at: 400), stroke("c", at: 440)], undone: 1, in: opened)
        let result = try await store(&draft, in: opened)
        XCTAssertEqual(result?.stored, [0, 2, 4, 5])
        XCTAssertEqual(result?.refused.keys.sorted(), [1, 3])
        XCTAssertEqual(draft.entries.map(\.number), [1, 3])
        XCTAssertTrue(draft.entries.allSatisfy { $0.refusal?.isEmpty == false })
        let (back, forth) = try await walk(opened)
        XCTAssertEqual(back, ["a2", "a1", ""])
        XCTAssertEqual(forth, ["a1", "a2", "a2 b1", "a2 b1 c1"])
        // The draft was on the disk all the time, and the bad ones don't keep others from being stored.
        XCTAssertEqual(MarkDraftStore(copy: copy).load(pageSizes: opened.document.pageSizes).draft?.entries.map(\.number), [1, 3])
        draft = try XCTUnwrap(MarkDraftStore(copy: copy).load(pageSizes: opened.document.pageSizes).draft)
        draft.add(stroke("d", at: 460), pageSize: opened.document.pageSizes[0])
        try await store(&draft, in: opened)
        let found = try await marks(opened)
        XCTAssertEqual(found, "a2 b1 c1 d1")
    }

    /// An engine that finds the result wrong whenever certain marks are in it, and can't say which.
    private final class Doubtful: DocumentMarker, @unchecked Sendable {
        let engine: QuireDocument, bad: Set<String>
        private(set) var calls = 0

        init(_ engine: QuireDocument, bad: Set<String>) { (self.engine, self.bad) = (engine, bad) }

        func apply(_ changes: [MarkChange], accepting consent: EditConsent) async throws -> MarkReceipt {
            calls += 1
            if changes.contains(where: { !$0.ids.isDisjoint(with: bad) }) { throw EngineError.failedCheck("The saved file isn't right.") }
            return try await engine.apply(changes, accepting: consent)
        }

        func markPermissions() async throws -> MarkPermissions { try await engine.markPermissions() }
        func marks(onPage index: Int) async throws -> [PageMark] { try await engine.marks(onPage: index) }
        func hide(_ ids: Set<String>, onPage index: Int) async throws {}
        func picture(ofMark id: String, onPage index: Int, width: Int, height: Int) async throws -> CGImage { throw EngineError.outOfDate }
    }

    func testFindsTheBadOneWhenNobodySaysWhich() async throws {
        let copy = try stored(), opened = try await open(copy)
        let doubtful = Doubtful(opened.document, bad: ["m5", "m11"]), saver = MarkSaver(marker: doubtful, editor: opened.document, copy: copy)
        var draft = try draft((0..<16).map { stroke("m\($0)", at: 200 + Double($0) * 30) } + [more("m5"), more("m6")], in: opened)
        let batch = try XCTUnwrap(draft.nextBatch()), result = try await saver.store(batch).result
        XCTAssertEqual(result.refused.keys.sorted(), [5, 11, 16])
        XCTAssertEqual(result.stored.count, 15)
        XCTAssertLessThan(doubtful.calls, 20)
        draft.settle(result)
        XCTAssertEqual(draft.made.map(\.number), [5, 11, 16])
        let back = try await walk(opened).back
        XCTAssertEqual(back.count, 15)
        XCTAssertEqual(back.last, "")
        XCTAssertEqual(VersionStore(copy: copy).list().count, 1)

        let hopeless = MarkSaver(marker: Doubtful(opened.document, bad: Set((0..<60).map { "n\($0)" })), editor: opened.document, copy: copy)
        var other = try self.draft((0..<60).map { stroke("n\($0)", at: 100 + Double($0) * 8) }, in: opened)
        let many = try XCTUnwrap(other.nextBatch())
        let none = try await hopeless.store(many).result
        XCTAssertEqual(none.stored, [], "it gives up at some point")
        XCTAssertEqual(none.refused.count, 60)
        other.settle(none)
        XCTAssertEqual(other.made.count, 60, "and keeps them all")
    }

    func testNothingIsStoredWhenAllIsRefused() async throws {
        let copy = try stored(), opened = try await open(copy)
        var draft = try draft([lost], in: opened)
        let result = try await store(&draft, in: opened)
        XCTAssertEqual(result?.stored, [])
        XCTAssertEqual(draft.refused.count, 1)
        XCTAssertEqual(VersionStore(copy: copy).steps(), HistorySteps())
        XCTAssertEqual(VersionStore(copy: copy).list(), [])
    }

    func testMarksThatCantBeStoredAreTakenBackAndKept() async throws {
        let copy = try stored(), opened = try await open(copy)
        try await make(stroke("a"), in: opened)
        var draft = try draft([stroke("b", at: 400), more("b")], in: opened)
        func allow(_ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: copy.working.deletingLastPathComponent().path)
        }
        try allow(0o555)
        defer { try? allow(0o755) }
        do {
            try await store(&draft, in: opened)
            XCTFail("The folder is read-only")
        } catch { guard case EngineError.cannotSave = error else { return XCTFail("\(error)") } }
        var found = try await marks(opened)
        XCTAssertEqual(found, "a1")
        XCTAssertEqual(draft.made.count, 2)
        do {
            _ = try await opened.edits.undo()
            XCTFail("The folder is read-only")
        } catch { guard case EngineError.cannotSave = error else { return XCTFail("\(error)") } }
        try allow(0o755)
        try await store(&draft, in: opened)
        found = try await marks(opened)
        XCTAssertEqual(found, "a1 b2")
        let back = try await walk(opened).back
        XCTAssertEqual(back, ["a1 b1", "a1", ""])
    }

    func testTheDocumentChangedInBetween() async throws {
        let copy = try stored(), opened = try await open(copy)
        var draft = try draft([stroke("a")], in: opened)
        try await edit("Invoice total 120", to: "Invoice total 345", in: opened)
        await assertThrows(.outOfDate) { try await self.store(&draft, in: opened) }
        XCTAssertEqual(draft.made.count, 1)
        draft = try XCTUnwrap(MarkDraftStore(copy: copy).load(pageSizes: opened.document.pageSizes).draft)
        try await store(&draft, in: opened)
        let found = try await marks(opened), text = try await texts(opened.document)
        XCTAssertEqual(found, "a1")
        XCTAssertTrue(text.contains("Invoice total 345"))
    }

    func testAStateThatCantBeMadeAgainIsPassedOver() async throws {
        let copy = try stored(), opened = try await open(copy)
        try await make(stroke("a"), stroke("b", at: 400), stroke("c", at: 440), in: opened)
        let versions = copy.folder.appendingPathComponent("Versions")
        let list = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: versions.path).first { $0.hasSuffix(".marks.json") })
        // The second mark becomes one that no file can have.
        let good = try Data(contentsOf: versions.appendingPathComponent(list))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: good) as? [String: Any]), changes = try XCTUnwrap(object["changes"] as? [[String: Any]])
        changes[1]["actions"] = [["remove": "nowhere"]]
        object["changes"] = changes
        try JSONSerialization.data(withJSONObject: object).write(to: versions.appendingPathComponent(list))
        let state = try await opened.edits.undo()
        XCTAssertEqual(state.note, "The marks of one step couldn't be made again, so this is the nearest state.")
        var found = try await marks(opened)
        XCTAssertEqual(found, "a1")
        await assertThrowsRefused { try await opened.edits.redo() }
        found = try await marks(opened)
        XCTAssertEqual(found, "a1")
        // Once it can be had again, it is still there.
        try good.write(to: versions.appendingPathComponent(list))
        _ = try await opened.edits.redo()
        found = try await marks(opened)
        XCTAssertEqual(found, "a1 b1 c1")
        try Data("{".utf8).write(to: versions.appendingPathComponent(list))
        _ = try await opened.edits.undo()
        found = try await marks(opened)
        XCTAssertEqual(found, "")
    }

    private func assertThrowsRefused(_ work: () async throws -> EditingState, line: UInt = #line) async {
        do {
            _ = try await work()
            XCTFail("Nothing was thrown", line: line)
        } catch { guard case EngineError.refused = error else { return XCTFail("\(error)", line: line) } }
    }

    // MARK: The app ends

    private final class Stops: @unchecked Sendable {
        let source: URL, root: URL
        private(set) var count = 0

        init(_ source: URL, _ root: URL) {
            (self.source, self.root) = (source, root)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func folder(_ stop: Int) -> URL { root.appendingPathComponent("\(stop)") }
        func take() {
            try! FileManager.default.copyItem(at: source, to: folder(count))
            count += 1
        }
    }

    /// Whatever step of the disk was the last one: after opening again every stroke is there once, as a step of its own.
    func testEndingAtEveryStepOfStoring() async throws {
        let copy = try stored(), opened = try await open(copy)
        try await make(stroke("a"), in: opened)
        let draft = try draft([more("a"), stroke("b", at: 400), stroke("c", at: 440)], undone: 1, in: opened)
        let receipt = try await opened.document.apply(draft.made.map(\.change)), file = folder.appendingPathComponent("made.pdf")
        XCTAssertGreaterThan(receipt.marksChecked, 0)
        try await opened.document.save(to: file)
        let stops = Stops(copy.folder, folder.appendingPathComponent("stops"))
        stops.take()
        var observed = VersionStore(copy: copy)
        observed.checkpoint = { stops.take() }
        try observed.commitMarks(
            fileAt: file, made: draft.made.map(\.change), undone: draft.entries.suffix(1).map(\.change), stamp: MarkStamp(draft: draft.id, entries: draft.entries.map(\.number))
        )
        XCTAssertGreaterThan(stops.count, 6)
        for stop in 0..<stops.count {
            let left = WorkingCopy(id: copy.id, folder: stops.folder(stop), fileName: copy.fileName)
            let note = await MarkSaver.finish(left)
            XCTAssertNil(note)
            XCTAssertFalse(MarkDraftStore(copy: left).exists, "stop \(stop)")
            let again = try await open(left)
            let (back, forth) = try await walk(again)
            XCTAssertEqual(back, ["a2", "a1", ""], "stop \(stop)")
            XCTAssertEqual(forth, ["a1", "a2", "a2 b1", "a2 b1 c1"], "stop \(stop)")
        }
    }

    func testALeftDraftIsTriedOnce() async throws {
        let copy = try stored("certified.pdf"), opened = try await open(copy)
        _ = try draft([stroke("a")], in: opened)
        for _ in 0..<2 {
            _ = await MarkSaver.finish(copy)
            XCTAssertEqual(try Data(contentsOf: copy.working), try Data(contentsOf: copy.original))
            let found = MarkDraftStore(copy: copy).load(pageSizes: opened.document.pageSizes).draft
            XCTAssertEqual(found?.isTried, true, "nobody was asked about the signature")
            XCTAssertEqual(found?.made.count, 1)
        }
    }

    func testFinishingSaysWhatCouldntBeStored() async throws {
        let copy = try stored(), opened = try await open(copy)
        _ = try draft([stroke("a"), lost], in: opened)
        let note = await MarkSaver.finish(copy)
        XCTAssertEqual(note, "One mark couldn't be stored. It is still on its page.")
        let again = try await open(copy), found = try await marks(again)
        XCTAssertEqual(found, "a1")
        XCTAssertEqual(MarkDraftStore(copy: copy).load(pageSizes: opened.document.pageSizes).draft?.entries.count, 1)
        let second = await MarkSaver.finish(copy)
        XCTAssertNil(second)
    }

    /// On a real disk that is too small, at every size.
    func testFullDisk() async throws {
        guard let path = ProcessInfo.processInfo.environment["QUIRE_SMALL_DISK"] else { throw XCTSkip("Only with a small disk") }
        let disk = URL(fileURLWithPath: path), library = disk.appendingPathComponent("marks"), filler = disk.appendingPathComponent("marks-filler")
        let copy = try WorkingCopyStore(root: library).importDocument(at: fixture("hundred-pages.pdf"))
        defer { for url in [library, filler] { try? FileManager.default.removeItem(at: url) } }
        let opened = try await open(copy), size = try Data(contentsOf: copy.original).count
        var draft = try draft([stroke("a"), more("a")], in: opened), failures = 0
        for free in [0, 4_000, size / 2, size + 4_000, size * 2, size * 5] {
            let space = try XCTUnwrap(FileManager.default.attributesOfFileSystem(forPath: path)[.systemFreeSize] as? NSNumber).intValue
            try Data(count: max(space - free, 0)).write(to: filler)
            defer { try? FileManager.default.removeItem(at: filler) }
            do {
                try await store(&draft, in: opened)
                break
            } catch {
                failures += 1
                guard case EngineError.cannotSave = error else { return XCTFail("\(error)") }
                XCTAssertEqual(draft.made.count, 2)
                let found = try await marks(opened)
                XCTAssertEqual(found, "", "with \(free) bytes free")
                XCTAssertEqual(VersionStore(copy: copy).steps(), HistorySteps())
            }
        }
        XCTAssertGreaterThan(failures, 2)
        let back = try await walk(opened).back
        XCTAssertEqual(back, ["a1", ""])
    }

    // MARK: Anything in any order

    /// Strokes, edits of a line, pages, undo, redo and restoring, with the app ending now and then, compared with a list of
    /// what there should be.
    func testAnythingInAnyOrder() async throws {
        struct State: Equatable {
            var marks: [String: Int] = [:]
            var line = "Page 1"
            var pages = 1
        }
        func seen(_ copy: WorkingCopy) async throws -> State {
            let document = try await QuireEngine(fonts: appFonts()).openDocument(copy.working)
            var state = State(line: try await document.page(0).lines[0].text, pages: document.pageSizes.count)
            for mark in try await document.marks(onPage: 0) { state.marks[mark.id] = mark.mark.strokes.count }
            return state
        }
        for seed in 1...4 {
            var random = SeededNumbers(state: UInt64(seed) * 7_919)
            let copy = try stored("hundred-pages.pdf")
            var start = PageArrangement(pageCount: 100)
            start.delete(Set(1..<100))
            let (first, _) = try await PageSaver.prepare(start, of: copy, inserted: [])
            try PageSaver.commit(first, start, of: copy, avoiding: [])
            try FileManager.default.removeItem(at: first)
            var undo = [State](), redo = [State](), now = State(), count = 0, opened = try await open(copy)
            undo.append(State(pages: 100))
            func change(_ states: [State], undone: [State] = []) {
                undo += ([now] + states).dropLast()
                now = states.last ?? now
                redo = undone.reversed()
            }
            for _ in 0..<30 {
                switch Int.random(in: 0..<10, using: &random) {
                case 0..<4:
                    var changes: [MarkChange] = [], states: [State] = [], state = now
                    for _ in 0..<Int.random(in: 1...5, using: &random) {
                        count += 1
                        let old = state.marks.keys.sorted().randomElement(using: &random), dice = Int.random(in: 0..<4, using: &random)
                        if dice == 0, let old {
                            changes.append(MarkChange(page: 0, actions: [.remove(old)], summary: MarkSummary(kind: .ink, verb: .removed)))
                            state.marks[old] = nil
                        } else if dice == 1, let old {
                            changes.append(more(old))
                            state.marks[old]! += 1
                        } else {
                            changes.append(stroke("m\(count)", at: 200 + Double(count % 40) * 10))
                            state.marks["m\(count)"] = 1
                        }
                        states.append(state)
                    }
                    let undone = Int.random(in: 0...min(1, changes.count), using: &random)
                    var draft = try draft(changes, undone: undone, in: opened)
                    change(Array(states.dropLast(undone)), undone: Array(states.suffix(undone)))
                    if undone == changes.count || Bool.random(using: &random) {
                        try await store(&draft, in: opened, includingUndone: true)
                    } else {
                        // The app ends, and the draft is all there is.
                        _ = await MarkSaver.finish(copy)
                        opened = try await open(copy)
                    }
                case 4:
                    let line = now.line == "Page 1" ? "Page 11" : "Page 1"
                    try await edit(now.line, to: line, in: opened)
                    var state = now
                    state.line = line
                    change([state])
                case 5:
                    var pages = PageArrangement(pageCount: now.pages)
                    pages.insertBlank(size: CGSize(width: 300, height: 300), at: now.pages)
                    let (file, _) = try await PageSaver.prepare(pages, of: copy, inserted: [])
                    try PageSaver.commit(file, pages, of: copy, avoiding: [])
                    try FileManager.default.removeItem(at: file)
                    var state = now
                    state.pages += 1
                    change([state])
                    opened = try await open(copy)
                case 6, 7:
                    guard let last = redo.popLast() else { continue }
                    undo.append(now)
                    now = last
                    do { _ = try await opened.edits.redo() } catch EngineError.needsReopening {
                        _ = try await EditSaver.redo(closed: copy)
                        opened = try await open(copy)
                    }
                default:
                    guard let last = undo.popLast() else { continue }
                    redo.append(now)
                    now = last
                    do { _ = try await opened.edits.undo() } catch EngineError.needsReopening {
                        _ = try await EditSaver.undo(closed: copy)
                        opened = try await open(copy)
                    }
                }
                let found = try await seen(copy)
                XCTAssertEqual(found, now, "seed \(seed)")
                XCTAssertEqual(opened.edits.steps(), HistorySteps(canUndo: !undo.isEmpty, canRedo: !redo.isEmpty), "seed \(seed)")
            }
        }
    }

    private struct SeededNumbers: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    // MARK: How long it takes

    func testALongDraft() async throws {
        let copy = try stored("hundred-pages.pdf"), opened = try await open(copy)
        func time(_ name: String, _ work: () async throws -> Void) async throws {
            let start = Date()
            try await work()
            print("\(name): \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        }
        try await time("1 stroke stored") { try await self.make(self.stroke("a"), in: opened) }
        try await time("1 more stroke stored") { try await self.make(self.stroke("b"), in: opened) }
        try await time("undone by making 1 stroke again") { _ = try await opened.edits.undo() }
        try await time("undone to the version") { _ = try await opened.edits.undo() }
        var draft = try draft((0..<450).map { stroke("m\($0)", page: $0 % 3, at: 100 + Double($0)) }, in: opened)
        try await time("450 strokes on 3 pages stored") { try await self.store(&draft, in: opened) }
        XCTAssertTrue(draft.isEmpty)
        XCTAssertEqual(VersionStore(copy: copy).list().count, 3)
        try await time("undone by making 49 strokes again") { _ = try await opened.edits.undo() }
        for _ in 0..<50 { _ = try await opened.edits.undo() }
        try await time("undone by making 198 strokes again") { _ = try await opened.edits.undo() }
        let found = try await opened.document.marks(onPage: 0).count
        XCTAssertEqual(found, 133)
    }
}
