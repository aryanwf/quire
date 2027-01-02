import XCTest
@testable import QuireCore

final class HistoryTests: TemporaryFolderTestCase {
    private var store: VersionStore!
    private var clock: TimeInterval = 1_000

    override func setUpWithError() throws {
        try super.setUpWithError()
        try write("%PDF- original", to: "A.pdf")
        let library = WorkingCopyStore(root: folder.appendingPathComponent("library"))
        store = VersionStore(copy: try library.importDocument(at: folder.appendingPathComponent("A.pdf")))
    }

    private func now() -> Date {
        clock += 1
        return Date(timeIntervalSince1970: clock)
    }

    private func state(_ store: VersionStore? = nil) throws -> String {
        String(decoding: try Data(contentsOf: (store ?? self.store).copy.working), as: UTF8.self).replacingOccurrences(of: "%PDF- ", with: "")
    }

    private func newFile(_ text: String) throws -> URL {
        try write("%PDF- " + text, to: "new.pdf")
        return folder.appendingPathComponent("new.pdf")
    }

    private func edit(_ text: String, page: Int = 0, in store: VersionStore? = nil) throws {
        try (store ?? self.store).commit(
            fileAt: newFile(text), label: DocumentVersion.lineEditLabel(page: page), page: page, change: "to \(text)", now: now()
        )
    }

    /// Everything undo leads to from here, then back again with redo.
    private func walk(_ store: VersionStore) throws -> (back: [String], forth: [String]) {
        var back: [String] = [], forth: [String] = []
        while try store.undo(now: now()) { back.append(try state(store)) }
        while try store.redo(now: now()) { forth.append(try state(store)) }
        return (back, forth)
    }

    private func text(_ url: URL?) -> String? {
        url.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?.replacingOccurrences(of: "%PDF- ", with: "")
    }

    private func version(_ text: String) throws -> DocumentVersion {
        try XCTUnwrap(store.list().first { self.text(store.file(of: $0)) == text })
    }

    // MARK: Undo and redo

    func testUndoAndRedoLeadThroughEveryState() throws {
        XCTAssertEqual(store.steps(), HistorySteps())
        XCTAssertFalse(try store.undo())
        for text in ["one", "two", "three"] { try edit(text) }
        XCTAssertEqual(store.steps(), HistorySteps(canUndo: true, canRedo: false))
        for _ in 0..<3 {
            let (back, forth) = try walk(store)
            XCTAssertEqual(back, ["two", "one", "original"])
            XCTAssertEqual(forth, ["one", "two", "three"])
        }
        XCTAssertEqual(store.list().count, 4, "no state is stored twice")
        XCTAssertEqual(try version("one").change, "to two", "a change done again keeps its description")
        XCTAssertFalse(try store.redo())
    }

    func testANewChangeClearsRedoButKeepsTheState() throws {
        try edit("one")
        try edit("two")
        try store.undo(now: now())
        XCTAssertEqual(store.steps(), HistorySteps(canUndo: true, canRedo: true))
        try edit("other", page: 4)
        XCTAssertEqual(store.steps(), HistorySteps(canUndo: true, canRedo: false))
        XCTAssertEqual(store.list().count, 3)
        XCTAssertEqual(try version("one").page, 4, "what came after this state is now something else")
        XCTAssertEqual(try version("one").change, "to other")
        XCTAssertEqual(store.list().first, try version("one"))
        XCTAssertNoThrow(try version("two"), "still in the history")
        XCTAssertEqual(try walk(store).back, ["one", "original"])
    }

    func testRestoringIsAStepLikeAnyOther() throws {
        try edit("one")
        try edit("two")
        try store.restore(version("original"), now: now())
        XCTAssertEqual(try state(), "original")
        try edit("three")
        XCTAssertEqual(try walk(store).back, ["original", "two", "one", "original"])
        XCTAssertEqual(try walk(store).forth, ["one", "two", "original", "three"])
        XCTAssertEqual(store.list().filter { $0.change == "to one" }.count, 1)
        XCTAssertEqual(store.list().filter { $0.change == "to three" }.count, 1)

        try store.restoreOriginal(now: now())
        XCTAssertEqual(try state(), "original")
        XCTAssertEqual(try walk(store).back.first, "three")
        try store.restoreOriginal(now: now())
        XCTAssertEqual(try walk(store).back.count, 5, "restoring what is already there is no step")
    }

    func testASharedStateCountsOnce() throws {
        try edit("one")
        try store.restore(version("original"), now: now())
        try edit("two")
        XCTAssertEqual(store.list().count, 3)
        XCTAssertEqual(store.storageUsed(), Int64("%PDF- original".utf8.count + "%PDF- one".utf8.count))
        let first = try XCTUnwrap(store.list().last)
        try store.remove(first)
        XCTAssertEqual(try text(store.file(of: version("original"))), "original")
        XCTAssertEqual(store.storageUsed(), Int64("%PDF- original".utf8.count + "%PDF- one".utf8.count))
    }

    func testTheSameFileIsNoStep() throws {
        try edit("one")
        try edit("one")
        XCTAssertEqual(try walk(store).back, ["original"])
    }

    func testUndoNeverLeadsBackToALockedFile() throws {
        try edit("locked")
        try store.commit(fileAt: newFile("unlocked"), label: "Before unlocking", isUndoable: false, now: now())
        XCTAssertEqual(store.steps(), HistorySteps())
        XCTAssertFalse(try store.undo())
        XCTAssertEqual(store.list().count, 2)
        try edit("edited")
        XCTAssertEqual(try walk(store).back, ["unlocked"])
    }

    func testComparesWithTheStateBeforeTheLineEdits() throws {
        XCTAssertNil(store.stateBeforeLineEdits())
        try edit("one")
        try edit("two")
        XCTAssertEqual(text(store.stateBeforeLineEdits()), "original")
        try store.commit(fileAt: newFile("fewer pages"), label: "Before removing page 2", now: now())
        XCTAssertNil(store.stateBeforeLineEdits())
        try edit("three")
        try edit("four")
        XCTAssertEqual(text(store.stateBeforeLineEdits()), "fewer pages")
        try store.undo(now: now())
        try store.undo(now: now())
        XCTAssertNil(store.stateBeforeLineEdits())
    }

    // MARK: Limits

    func testPruningShortensUndo() throws {
        store.limits = VersionLimits(count: 3, bytes: 1_000)
        for index in 0..<6 { try edit("\(index)") }
        XCTAssertEqual(store.list().count, 3)
        XCTAssertEqual(try walk(store).back, ["4", "3"], "undoing keeps the last state as well")
        XCTAssertEqual(try state(), "5")
        XCTAssertEqual(store.list().count, 3)
    }

    func testALongFormDoesntPushOutWhatWasBefore() throws {
        try edit("one")
        for index in 0..<60 {
            try store.commit(fileAt: newFile("field \(index)"), label: DocumentVersion.fillingLabel(pages: [0]), page: 0, now: now())
        }
        let back = try walk(store).back
        XCTAssertEqual(back.count, 61)
        XCTAssertEqual(back.suffix(2), ["one", "original"])
    }

    func testStepsEndWhereAVersionIsMissing() throws {
        for text in ["one", "two", "three"] { try edit(text) }
        try store.remove(version("one"))
        XCTAssertEqual(try walk(store).back, ["two"])
    }

    // MARK: Interruptions

    /// Copies the document at every point where the app could end, and opens each copy as the next launch would.
    private func atEveryStop(
        of change: (VersionStore) throws -> Void, file: StaticString = #filePath, line: UInt = #line, check: (VersionStore, Bool) throws -> Void
    ) throws {
        let source = store.copy.folder, root = folder.appendingPathComponent("stops-\(UUID().uuidString)")
        let before = try state(), counter = Counter()
        var observed = try XCTUnwrap(store)
        observed.checkpoint = {
            let target = root.appendingPathComponent("\(counter.next())")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try! FileManager.default.copyItem(at: source, to: target)
        }
        try change(observed)
        let after = try state()
        XCTAssertGreaterThan(counter.value, 5, file: file, line: line)
        var outcomes: Set<Bool> = []
        for stop in 1...counter.value {
            let copy = WorkingCopy(id: store.copy.id, folder: root.appendingPathComponent("\(stop)"), fileName: store.copy.fileName)
            let text = try state(VersionStore(copy: copy))
            XCTAssertTrue([before, after].contains(text), "stop \(stop)", file: file, line: line)
            outcomes.insert(text == after)
            try check(VersionStore(copy: copy, limits: store.limits), text == after)
        }
        XCTAssertEqual(outcomes, [true, false], file: file, line: line)
    }

    private final class Counter: @unchecked Sendable {
        private(set) var value = 0
        func next() -> Int {
            value += 1
            return value
        }
    }

    func testStoppingDuringAnEdit() throws {
        try edit("one")
        try edit("two")
        try atEveryStop(of: { try edit("three", in: $0) }) { store, isDone in
            XCTAssertEqual(store.steps(), HistorySteps(canUndo: true, canRedo: false))
            XCTAssertEqual(text(store.stateBeforeLineEdits()), "original")
            XCTAssertEqual(try walk(store).back, isDone ? ["two", "one", "original"] : ["one", "original"])
            // The library goes on working.
            try edit("four", in: store)
            XCTAssertEqual(try walk(store).back, (isDone ? ["three"] : []) + ["two", "one", "original"])
            XCTAssertEqual(store.list().count, isDone ? 5 : 4)
        }
    }

    func testStoppingDuringTheFirstEdit() throws {
        try atEveryStop(of: { try edit("one", in: $0) }) { store, isDone in
            XCTAssertEqual(store.steps(), HistorySteps(canUndo: isDone, canRedo: false))
            XCTAssertEqual(try walk(store).back, isDone ? ["original"] : [])
        }
    }

    func testStoppingDuringUndoAndRedo() throws {
        for text in ["one", "two", "three"] { try edit(text) }
        try atEveryStop(of: { try $0.undo(now: now()) }) { store, isDone in
            XCTAssertEqual(store.steps(), HistorySteps(canUndo: true, canRedo: isDone))
            let (back, forth) = try walk(store)
            XCTAssertEqual(back, isDone ? ["one", "original"] : ["two", "one", "original"])
            XCTAssertEqual(forth, ["one", "two", "three"])
        }
        try store.undo(now: now())
        try atEveryStop(of: { try $0.redo(now: now()) }) { store, isDone in
            XCTAssertEqual(try state(store), isDone ? "two" : "one")
            let (back, forth) = try walk(store)
            XCTAssertEqual(back, isDone ? ["one", "original"] : ["original"])
            XCTAssertEqual(forth, ["one", "two", "three"])
        }
    }

    func testStoppingDuringAnEditAfterUndo() throws {
        for text in ["one", "two"] { try edit(text) }
        try store.undo(now: now())
        try atEveryStop(of: { try edit("other", page: 7, in: $0) }) { store, isDone in
            XCTAssertEqual(store.steps(), HistorySteps(canUndo: true, canRedo: !isDone))
            let one = try XCTUnwrap(store.list().first { text(store.file(of: $0)) == "one" })
            XCTAssertEqual(one.change, isDone ? "to other" : "to two")
            XCTAssertEqual(one.page, isDone ? 7 : 0)
            if isDone {
                try edit("more", in: store)
                XCTAssertEqual(try walk(store).back, ["other", "one", "original"])
                XCTAssertEqual(store.list().first { $0.id == one.id }?.change, "to other")
            } else {
                XCTAssertEqual(try walk(store).forth, ["one", "two"])
            }
        }
    }

    func testStoppingDuringARestore() throws {
        try edit("one")
        try edit("two")
        let first = try version("original")
        try atEveryStop(of: { try $0.restore(first, now: now()) }) { store, isDone in
            XCTAssertEqual(try walk(store).back, isDone ? ["two", "one", "original"] : ["one", "original"])
        }
        try edit("three")
        try atEveryStop(of: { try $0.restoreOriginal(now: now()) }) { store, isDone in
            XCTAssertEqual(try walk(store).back, (isDone ? ["three"] : []) + ["original", "two", "one", "original"])
        }
    }

    func testStoppingWhileUnlocking() throws {
        try edit("locked")
        try atEveryStop(of: { try $0.commit(fileAt: newFile("free"), label: "Before unlocking", isUndoable: false, now: now()) }) { store, isDone in
            XCTAssertEqual(store.steps().canUndo, !isDone)
        }
    }

    func testStoppingWhilePruning() throws {
        store.limits = VersionLimits(count: 2, bytes: 1_000)
        for text in ["one", "two", "three"] { try edit(text) }
        try atEveryStop(of: { try edit("four", in: $0) }) { store, isDone in
            let back = try walk(store).back
            XCTAssertEqual(back.first, isDone ? "three" : "two")
            XCTAssertEqual(back, Array(["three", "two", "one"].drop { $0 != back.first }.prefix(back.count)), "no state is skipped")
        }
    }

    func testAFailureAtAnyPointChangesNothing() throws {
        for text in ["one", "two", "three"] { try edit(text) }
        try store.undo(now: now())
        let healthy = try snapshot("library")
        struct Full: Error {}
        let changes: [(VersionStore) throws -> Void] = [
            { try self.edit("four", in: $0) }, { try $0.undo(now: self.now()) }, { try $0.redo(now: self.now()) },
            { try $0.restoreOriginal(now: self.now()) }
        ]
        for (index, change) in changes.enumerated() {
            var failing = 1, failures = 0
            while true {
                let counter = Counter(), limit = failing
                var broken = try XCTUnwrap(store)
                broken.checkpoint = { if counter.next() == limit { throw Full() } }
                let present = try state()
                do {
                    try change(broken)
                } catch {
                    failures += 1
                    XCTAssertTrue(error is Full)
                    XCTAssertEqual(try state(), present)
                    XCTAssertEqual(store.list().count, 4, "change \(index), step \(failing)")
                    XCTAssertEqual(store.steps(), HistorySteps(canUndo: true, canRedo: true))
                }
                let isOver = counter.value < limit
                // Back to the start for the next round.
                try FileManager.default.removeItem(at: folder.appendingPathComponent("library"))
                for (name, data) in healthy.sorted(by: { $0.key < $1.key }) where !data.isEmpty { try writeData(data, to: "library/" + name) }
                if isOver { break }
                failing += 1
            }
            XCTAssertGreaterThan(failures, 1, "change \(index)")
        }
    }

    // MARK: Libraries from before the journal

    private func forgetJournal(_ replacement: String? = nil) throws {
        let journal = store.copy.folder.appendingPathComponent("Versions/History.json")
        try FileManager.default.removeItem(at: journal)
        if let replacement { try Data(replacement.utf8).write(to: journal) }
    }

    func testWithoutAJournalTheLastEditCanBeUndone() throws {
        for damaged in [nil, "", "{\"steps\":", "[]"] {
            try edit("one")
            try edit("two")
            try forgetJournal(damaged)
            XCTAssertEqual(store.steps(), HistorySteps(canUndo: true, canRedo: false))
            XCTAssertEqual(try text(store.undoTarget()?.file), "one")
            try edit("three")
            XCTAssertEqual(try walk(store).back, ["two", "one"])
            try store.restoreOriginal(now: now())
        }
    }

    func testWithoutAJournalNothingIsGuessed() throws {
        // What the app stored before it had a journal: an undo was one more version.
        try edit("one")
        try store.undo(now: now())
        try forgetJournal()
        XCTAssertEqual(store.steps(), HistorySteps())
        XCTAssertEqual(store.list().count, 2, "everything stays in the history")

        try store.commit(fileAt: newFile("unlocked"), label: "Before unlocking", isUndoable: false, now: now())
        try forgetJournal()
        XCTAssertEqual(store.steps(), HistorySteps())
    }

    func testReadsOldDescriptions() throws {
        let id = UUID(), folder = "library/\(store.copy.id.uuidString)/Versions/"
        try write("%PDF- old", to: folder + id.uuidString + ".pdf")
        try write("{\"id\":\"\(id.uuidString)\",\"createdAt\":5,\"label\":\"Before editing page 3\",\"size\":9}", to: folder + id.uuidString + ".json")
        let version = try XCTUnwrap(store.list().first)
        XCTAssertNil(version.page)
        XCTAssertNil(version.change)
        XCTAssertTrue(version.isBeforeLineEdit)
        XCTAssertTrue(try store.undo())
        XCTAssertEqual(try state(), "old")
    }

    // MARK: The list

    func testTheListLeavesOutThePresentState() throws {
        XCTAssertTrue(VersionHistory(of: store).isUnchanged)
        try edit("one")
        try store.commit(fileAt: newFile("two"), label: "Before removing page 2", now: now())
        var history = VersionHistory(of: store)
        XCTAssertFalse(history.isUnchanged)
        XCTAssertEqual(history.items.map(\.title), ["Before removing page 2", "Before editing page 1", VersionHistory.originalTitle])
        XCTAssertEqual(history.items.map(\.change), [nil, "to one", nil])
        XCTAssertEqual(history.size, store.storageUsed())
        try store.undo(now: now())
        history = VersionHistory(of: store)
        XCTAssertEqual(history.items.map(\.title), ["Before undoing", "Before editing page 1", VersionHistory.originalTitle])
    }

    func testChangesInWords() {
        XCTAssertEqual(TextChange.describe(from: "Invoice total 120", to: "Invoice total 345"), "“Invoice total 120” → “Invoice total 345”")
        XCTAssertEqual(TextChange.describe(from: "  Total\n120 ", to: ""), "“Total 120” removed")
        XCTAssertEqual(TextChange.describe(from: "Total", to: "Total"), "The look of “Total”")
        XCTAssertEqual(TextChange.spoken("“A” → “B”"), "“A” became “B”")
        let sentence = "The tenant pays the landlord a monthly rent of 1,200 euros on the first day of each month."
        XCTAssertEqual(
            TextChange.describe(from: sentence, to: sentence.replacingOccurrences(of: "1,200", with: "1,350")),
            "“…monthly rent of 1,200 euros on the…” → “…monthly rent of 1,350 euros on the…”"
        )
        XCTAssertEqual(TextChange.describe(from: sentence, to: sentence + " Always."), "“…of each month.” → “…of each month. Always.”")
        let long = TextChange.describe(from: String(repeating: "a", count: 500), to: String(repeating: "👩‍👩‍👧", count: 500))
        XCTAssertLessThan(long.count, 2 * TextChange.limit + 10)
        for (old, new) in [("aaaa", "aa"), (String(repeating: "ab ", count: 40), String(repeating: "ab ", count: 41)), ("", "x")] {
            XCTAssertFalse(TextChange.describe(from: old, to: new).isEmpty)
        }
    }
}
