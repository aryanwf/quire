import XCTest
@testable import QuireCore

/// Marks in the history. The engine is played by a few lines: a change adds "+id" to the file.
final class MarkHistoryTests: TemporaryFolderTestCase {
    private var store: VersionStore!
    private var clock: TimeInterval = 1_000
    private var count = 0

    override func setUpWithError() throws {
        try super.setUpWithError()
        try write("%PDF- original", to: "A.pdf")
        store = VersionStore(copy: try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: folder.appendingPathComponent("A.pdf")))
    }

    private func now() -> Date {
        clock += 1
        return Date(timeIntervalSince1970: clock)
    }

    private func text(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self).replacingOccurrences(of: "%PDF- ", with: "") }
    private func state(_ store: VersionStore? = nil) throws -> String { try text((store ?? self.store).copy.working) }

    private func file(_ text: String) throws -> URL {
        let name = "new-\(UUID().uuidString).pdf"
        try write("%PDF- " + text, to: name)
        return folder.appendingPathComponent(name)
    }

    private func stroke(_ id: String, page: Int = 0) -> MarkChange {
        .add(Mark(id: id, kind: .ink, strokes: [Stroke(points: [CGPoint(x: 1, y: 2)])]), page: page)
    }

    private func made(_ base: String, _ changes: [MarkChange]) -> String { base + changes.map { "+" + $0.actions[0].id }.joined() }

    private func edit(_ text: String, in store: VersionStore? = nil) throws {
        try (store ?? self.store).commit(fileAt: file(text), label: DocumentVersion.lineEditLabel(page: 0), page: 0, change: "to \(text)", now: now())
    }

    private func mark(_ ids: String..., undone: [String] = [], page: Int = 0, in store: VersionStore? = nil) throws {
        let store = store ?? self.store!, changes = ids.map { stroke($0, page: page) }
        try store.commitMarks(fileAt: changes.isEmpty ? nil : file(made(state(store), changes)), made: changes, undone: undone.map { stroke($0, page: page) }, now: now())
    }

    @discardableResult
    private func undo(_ store: VersionStore? = nil) throws -> Bool {
        let store = store ?? self.store!
        guard let target = try store.undoTarget() else { return try store.undo(now: now()) }
        return try store.undo(to: target.changes.isEmpty ? nil : file(made(text(target.file), target.changes)), now: now())
    }

    @discardableResult
    private func redo(_ store: VersionStore? = nil) throws -> Bool {
        let store = store ?? self.store!
        guard let target = try store.redoTarget() else { return try store.redo(now: now()) }
        return try store.redo(to: target.changes.isEmpty ? nil : file(made(text(target.file), target.changes)), now: now())
    }

    private func walk(_ store: VersionStore? = nil) throws -> (back: [String], forth: [String]) {
        var back: [String] = [], forth: [String] = []
        while try undo(store) { back.append(try state(store)) }
        while try redo(store) { forth.append(try state(store)) }
        return (back, forth)
    }

    private func journal() throws -> String {
        String(decoding: try Data(contentsOf: store.copy.folder.appendingPathComponent("Versions/History.json")), as: UTF8.self)
    }

    private func names(_ suffix: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: store.copy.folder.appendingPathComponent("Versions").path).filter { $0.hasSuffix(suffix) }
    }

    // MARK: Steps

    func testEveryStrokeIsAStepButNotAFile() throws {
        try mark("a", "b", "c")
        XCTAssertEqual(store.list().count, 1)
        for _ in 0..<3 {
            let (back, forth) = try walk()
            XCTAssertEqual(back, ["original+a+b", "original+a", "original"])
            XCTAssertEqual(forth, ["original+a", "original+a+b", "original+a+b+c"])
        }
        XCTAssertEqual(store.list().count, 1, "going back and forth stores nothing more")
    }

    func testStrokesAmongEditsAndPages() throws {
        try edit("one")
        try mark("a", "b")
        try edit("two")
        try store.commit(fileAt: file("pages"), label: "Before changing the pages", order: [1, 0], now: now())
        try mark("c")
        let back = ["pages", "two", "one+a+b", "one+a", "one", "original"]
        XCTAssertEqual(store.pageOrder(), [1, 0])
        for _ in 0..<2 {
            let result = try walk()
            XCTAssertEqual(result.back, back)
            XCTAssertEqual(result.forth, back.dropLast().reversed() + ["pages+c"])
        }
        XCTAssertEqual(store.pageOrder(), [1, 0])
        try undo()
        XCTAssertEqual(store.pageOrder(), [1, 0])
        try undo()
        XCTAssertNil(store.pageOrder())
    }

    func testUndoneStrokesCanBeRedone() throws {
        try mark("a", undone: ["b", "c"])
        XCTAssertEqual(try state(), "original+a")
        XCTAssertEqual(store.steps(), HistorySteps(canUndo: true, canRedo: true))
        XCTAssertEqual(store.list().first?.change, "Pen stroke")
        XCTAssertEqual(try walk().forth, ["original+a", "original+a+b", "original+a+b+c"])
        try undo()
        try mark("d")
        XCTAssertEqual(store.steps(), HistorySteps(canUndo: true, canRedo: false))
        XCTAssertEqual(try walk().back, ["original+a+b", "original+a", "original"])
    }

    func testOnlyUndoneStrokes() throws {
        try edit("one")
        try mark(undone: ["a", "b"])
        XCTAssertEqual(try state(), "one")
        XCTAssertEqual(store.steps(), HistorySteps(canUndo: true, canRedo: true))
        let (back, forth) = try walk()
        XCTAssertEqual(back, ["original"])
        XCTAssertEqual(forth, ["one", "one+a", "one+a+b"])
        XCTAssertThrowsError(try store.commitMarks(fileAt: nil, made: [], now: now()))
        XCTAssertThrowsError(try store.commitMarks(fileAt: nil, made: [stroke("x")], now: now()))
    }

    func testAStepWithStrokesNeedsTheirFile() throws {
        try mark("a", "b")
        XCTAssertThrowsError(try store.undo(now: now()))
        XCTAssertEqual(try state(), "original+a+b")
        XCTAssertEqual(try walk().back.count, 2)
    }

    func testSkippingAStateThatCantBeHad() throws {
        try edit("one")
        try mark("a", "b", "c")
        XCTAssertEqual(try store.undoTarget(skipping: 2)?.changes, [])
        XCTAssertNil(try store.undoTarget(skipping: 4))
        XCTAssertTrue(try store.undo(skipping: 2, now: now()))
        XCTAssertEqual(try state(), "one")
        let (back, forth) = try walk()
        XCTAssertEqual(back, ["original"])
        XCTAssertEqual(forth, ["one", "one+a+b+c"])
    }

    // MARK: One version for a while of writing

    func testStrokesThatFollowShareAVersion() throws {
        try edit("one")
        var expected = ["one", "original"]
        for index in 0..<50 {
            try mark("\(index)")
            expected.insert(try state(), at: 0)
        }
        XCTAssertEqual(store.list().count, 2, "a page of notes doesn't push the history out")
        XCTAssertEqual(store.list().first?.change, "50 pen strokes")
        XCTAssertEqual(try walk().back, Array(expected.dropFirst()))
    }

    func testAVersionDoesntGrowForever() throws {
        store.limits.changes = 5
        for index in 0..<12 { try mark("\(index)") }
        XCTAssertEqual(store.list().count, 3)
        XCTAssertEqual(try walk().back.count, 12)
        store.limits.changeTime = 10
        clock += 100
        try mark("x")
        XCTAssertEqual(store.list().count, 4)
        store.limits.changeBytes = 50
        try mark("y")
        XCTAssertEqual(store.list().count, 5)
        XCTAssertEqual(try walk().back.count, 14)
    }

    func testAnotherStrokeAfterUndoReplacesTheOldOnes() throws {
        try mark("a", "b", "c")
        try undo()
        try undo()
        try mark("d", "e")
        XCTAssertEqual(store.list().count, 1)
        XCTAssertEqual(store.list().first?.change, "3 pen strokes")
        XCTAssertEqual(try walk().back, ["original+a+d", "original+a", "original"])
    }

    // MARK: The list

    func testABatchIsOneLineInTheHistory() throws {
        try edit("one")
        try mark("a", "b", page: 1)
        try mark("c", page: 2)
        XCTAssertEqual(VersionHistory(of: store).items.map(\.title), ["Before marking pages 2–3", "Before editing page 1", VersionHistory.originalTitle])
        XCTAssertEqual(VersionHistory(of: store).items.first?.change, "3 pen strokes")
        XCTAssertEqual(store.list().first?.page, 1)
        try edit("two")
        XCTAssertEqual(VersionHistory(of: store).items.map(\.title).prefix(2), ["Before editing page 1", "Before marking pages 2–3"])
    }

    func testRestoringAroundStrokes() throws {
        try edit("one")
        try mark("a", "b")
        try undo()
        try store.restore(XCTUnwrap(store.list().last), now: now())
        XCTAssertEqual(try state(), "original")
        try mark("c")
        XCTAssertEqual(try walk().back, ["original", "one+a", "one", "original"])
        try store.restoreOriginal(now: now())
        try undo()
        XCTAssertEqual(try state(), "original+c")
    }

    func testComparesWithTheStateBeforeTheLineEdits() throws {
        try mark("a")
        XCTAssertNil(store.stateBeforeLineEdits(), "only marks")
        try edit("one")
        try mark("b", "c")
        XCTAssertEqual(try store.stateBeforeLineEdits().map(text), "original+a")
        try edit("two")
        XCTAssertEqual(try store.stateBeforeLineEdits().map(text), "original+a", "marks don't change the pages")
        try store.commit(fileAt: file("pages"), label: "Before changing the pages", order: [1, 0], now: now())
        try mark("d")
        XCTAssertNil(store.stateBeforeLineEdits())
    }

    func testListsThatNoStepNeedsGo() throws {
        try mark("a", "b")
        XCTAssertEqual(try names(".marks.json").count, 1)
        try undo()
        try undo()
        try edit("one")
        XCTAssertEqual(try names(".marks.json"), [])
        XCTAssertEqual(try walk().back, ["original"])
    }

    func testPicturesAreKeptWithTheirVersion() throws {
        let picture = MarkPicture(data: Data(repeating: 3, count: 5_000), width: 5, height: 5)
        let stamp = MarkChange.add(Mark(id: "s", kind: .stamp, points: CGRect(x: 0, y: 0, width: 5, height: 5).corners, picture: picture), page: 0)
        try store.commitMarks(fileAt: file("original+s"), made: [stamp, stroke("a")], now: now())
        XCTAssertEqual(try names(".picture").count, 1)
        XCTAssertGreaterThan(store.storageUsed(), 5_000)
        XCTAssertEqual(try store.undoTarget()?.changes, [stamp])
        try store.remove(store.list()[0])
        XCTAssertEqual(try names("").filter { $0 != "History.json" }, [])
    }

    func testPruningTakesTheStrokesAlong() throws {
        store.limits = VersionLimits(count: 2, bytes: 1_000_000)
        try mark("a", "b")
        try edit("one")
        try mark("c", "d")
        XCTAssertEqual(try walk().back, ["one+c", "one", "original+a+b"], "the oldest version is gone with its strokes")
        XCTAssertEqual(try names(".marks.json").count, 1)
        XCTAssertEqual(store.list().count, 2)
    }

    func testADamagedListIsReported() throws {
        try mark("a", "b")
        let list = store.copy.folder.appendingPathComponent("Versions/" + (try names(".marks.json"))[0])
        try Data("{".utf8).write(to: list)
        XCTAssertThrowsError(try store.undoTarget())
        XCTAssertEqual(try store.undoTarget(skipping: 1)?.changes, [])
        try mark("c")
        XCTAssertEqual(try state(), "original+a+b+c")
    }

    // MARK: Older journals

    func testReadsAndWritesJournalsAsBefore() throws {
        try edit("one")
        try edit("two")
        try store.undo(now: now())
        let text = try journal()
        XCTAssertFalse(text.contains("made"))
        let steps = try XCTUnwrap((JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["steps"] as? [String: Any])
        XCTAssertEqual((steps["undo"] as? [String])?.count, 1)
        XCTAssertEqual((steps["redo"] as? [String])?.count, 1)
        XCTAssertNotNil(steps["present"] as? String)
        XCTAssertEqual(try walk().back, ["original"])
    }

    func testWithoutAJournalTheStateBeforeTheStrokesIsKnown() throws {
        try mark("a", "b")
        try FileManager.default.removeItem(at: store.copy.folder.appendingPathComponent("Versions/History.json"))
        XCTAssertEqual(try walk().back, ["original"])
    }

    func testADuplicateStartsWithoutSteps() throws {
        let library = LibraryStore(root: folder.appendingPathComponent("library"))
        try store.commit(fileAt: file("pages"), label: "Before changing the pages", order: [1, 0], now: now())
        try mark("a", "b")
        var record = DocumentRecord(id: store.copy.id, title: "A", addedAt: now())
        record.order = store.pageOrder()
        let copy = VersionStore(copy: try library.copy(of: library.duplicate(record)))
        XCTAssertEqual(try state(copy), "pages+a+b")
        XCTAssertEqual(copy.steps(), HistorySteps())
        XCTAssertEqual(copy.pageOrder(), [1, 0])
        try mark("c", in: copy)
        XCTAssertEqual(try walk(copy).back, ["pages+a+b"])
        XCTAssertEqual(try walk().back.count, 3)
    }

    // MARK: Interruptions

    private final class Counter: @unchecked Sendable {
        private(set) var value = 0
        func next() -> Int {
            value += 1
            return value
        }
    }

    private struct Full: Error {}

    /// A copy of the document at every point where the app could end, each opened as the next launch would.
    private func atEveryStop(of change: (VersionStore) throws -> Void, line: UInt = #line, check: (VersionStore, Bool, Int) throws -> Void) throws {
        let source = store.copy.folder, root = folder.appendingPathComponent("stops-\(UUID().uuidString)"), counter = Counter(), before = try journal(), old = try state()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var observed = try XCTUnwrap(store)
        observed.checkpoint = { try! FileManager.default.copyItem(at: source, to: root.appendingPathComponent("\(counter.next())")) }
        try change(observed)
        let after = try state()
        XCTAssertNotEqual(try journal(), before, line: line)
        var outcomes: Set<Bool> = []
        for stop in 1...counter.value {
            let copy = VersionStore(copy: WorkingCopy(id: store.copy.id, folder: root.appendingPathComponent("\(stop)"), fileName: store.copy.fileName), limits: store.limits)
            let text = try state(copy)
            XCTAssertTrue([old, after].contains(text), "stop \(stop)", line: line)
            if old != after { outcomes.insert(text == after) }
            try check(copy, text == after, stop)
        }
        if old != after { XCTAssertEqual(outcomes, [true, false], line: line) }
    }

    func testStoppingWhileStoringStrokes() throws {
        try edit("one")
        try atEveryStop(of: { try self.mark("a", "b", undone: ["c"], in: $0) }) { store, isDone, stop in
            XCTAssertEqual(store.steps(), HistorySteps(canUndo: true, canRedo: isDone), "stop \(stop)")
            let (back, forth) = try walk(store)
            XCTAssertEqual(back, isDone ? ["one+a", "one", "original"] : ["original"], "stop \(stop)")
            XCTAssertEqual(forth, isDone ? ["one", "one+a", "one+a+b", "one+a+b+c"] : ["one"], "stop \(stop)")
            // Life goes on.
            try mark("x", in: store)
            try edit("end", in: store)
            XCTAssertEqual(try walk(store).back.first, isDone ? "one+a+b+c+x" : "one+x", "stop \(stop)")
        }
    }

    func testStoppingWhileAVersionGrows() throws {
        try mark("a", "b", "c")
        try undo()
        try atEveryStop(of: { try self.mark("d", in: $0) }) { store, isDone, stop in
            let (back, forth) = try walk(store)
            XCTAssertEqual(back, isDone ? ["original+a+b", "original+a", "original"] : ["original+a", "original"], "stop \(stop)")
            XCTAssertEqual(forth.last, isDone ? "original+a+b+d" : "original+a+b+c", "the old strokes stay until the new one counts, stop \(stop)")
            XCTAssertEqual(store.list().first?.change, "3 pen strokes")
            try mark("e", in: store)
            XCTAssertEqual(try state(store), (isDone ? "original+a+b+d" : "original+a+b+c") + "+e")
            XCTAssertEqual(try walk(store).back.count, 4, "stop \(stop)")
        }
    }

    func testStoppingDuringUndoAndRedoOfStrokes() throws {
        try edit("one")
        try mark("a", "b")
        for isUndo in [true, true, true, false, false, false] {
            let all = ["original", "one", "one+a", "one+a+b"]
            try atEveryStop(of: { _ = isUndo ? try self.undo($0) : try self.redo($0) }) { store, _, stop in
                let place = try XCTUnwrap(all.firstIndex(of: state(store)))
                let (back, forth) = try walk(store)
                XCTAssertEqual(back, all[..<place].reversed(), "stop \(stop)")
                XCTAssertEqual(forth, Array(all.dropFirst()), "stop \(stop)")
            }
        }
    }

    func testStoppingDuringAnEditAfterStrokes() throws {
        try mark("a", "b")
        try undo()
        try atEveryStop(of: { try self.edit("two", in: $0) }) { store, isDone, stop in
            XCTAssertEqual(try walk(store).back, isDone ? ["original+a", "original"] : ["original"], "stop \(stop)")
            XCTAssertEqual(try state(store), isDone ? "two" : "original+a+b", "stop \(stop)")
        }
    }

    func testStoppingWhilePruningStrokes() throws {
        store.limits = VersionLimits(count: 2, bytes: 1_000_000)
        try mark("a", "b")
        try edit("one")
        try atEveryStop(of: { try self.mark("c", in: $0) }) { store, _, stop in
            let all = ["original", "original+a", "original+a+b", "one", "one+c"], place = try XCTUnwrap(all.firstIndex(of: state(store)))
            let back = try walk(store).back
            XCTAssertEqual(back, Array(all[..<place].reversed().prefix(back.count)), "no state is skipped, stop \(stop)")
            XCTAssertFalse(back.isEmpty)
        }
    }

    func testAFailureAtAnyPointChangesNothing() throws {
        try edit("one")
        try mark("a", "b", "c")
        try undo()
        let healthy = try snapshot("library"), everything = try walk()
        try undo()
        let changes: [(VersionStore) throws -> Void] = [
            { try self.mark("d", in: $0) }, { try self.undo($0) }, { try self.redo($0) }, { try self.edit("two", in: $0) }, { try self.mark(undone: ["q"], in: $0) }
        ]
        func reset() throws {
            try FileManager.default.removeItem(at: folder.appendingPathComponent("library"))
            for (name, data) in healthy where !data.isEmpty { try writeData(data, to: "library/" + name) }
        }
        for (index, change) in changes.enumerated() {
            var limit = 1, failures = 0
            while true {
                try reset()
                let counter = Counter(), failing = limit, present = try state()
                var broken = try XCTUnwrap(store)
                broken.checkpoint = { if counter.next() == failing { throw Full() } }
                do { try change(broken) } catch {
                    failures += 1
                    XCTAssertTrue(error is Full)
                    XCTAssertEqual(try state(), present)
                    XCTAssertEqual(store.list().count, 2, "change \(index), step \(limit)")
                    let (back, forth) = try walk()
                    XCTAssertEqual(back, everything.back, "change \(index), step \(limit)")
                    XCTAssertEqual(forth, everything.forth, "change \(index), step \(limit)")
                }
                if counter.value < limit { break }
                limit += 1
            }
            XCTAssertGreaterThan(failures, 1, "change \(index)")
        }
    }

    // MARK: Anything in any order

    /// What the history should be, in memory.
    private struct Model {
        var undo: [String] = [], redo: [String] = [], present = "original"

        mutating func change(_ states: [String], undone: [String] = []) {
            undo += ([present] + states).dropLast()
            present = states.last ?? present
            redo = undone.reversed()
        }

        mutating func back() -> Bool {
            guard let last = undo.popLast() else { return false }
            redo.append(present)
            present = last
            return true
        }

        mutating func forth() -> Bool {
            guard let last = redo.popLast() else { return false }
            undo.append(present)
            present = last
            return true
        }
    }

    func testAnythingInAnyOrder() throws {
        var interrupted = 0, failed = 0, pruned = 0
        for seed in 0..<12 {
            var random = SeededRandom(seed: UInt64(seed)), model = Model()
            try write("%PDF- original", to: "B.pdf")
            store = VersionStore(copy: try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: folder.appendingPathComponent("B.pdf")))
            let isTight = seed % 4 == 0
            store.limits = VersionLimits(count: isTight ? 4 : 1_000)
            store.limits.changes = Int.random(in: 2...12, using: &random)
            let all = try XCTUnwrap(store)
            for _ in 0..<40 {
                let ids = (0..<Int.random(in: 0...4, using: &random)).map { _ in count += 1; return "\(count)" }
                let undone = (0..<Int.random(in: 0...2, using: &random)).map { _ in count += 1; return "\(count)" }
                var next = model
                let change: (VersionStore) throws -> Void
                switch Int.random(in: 0..<10, using: &random) {
                case 0..<4 where !(ids + undone).isEmpty:
                    let states = (ids + undone).indices.map { made(model.present, (ids + undone)[...$0].map { stroke($0) }) }
                    next.change(Array(states.prefix(ids.count)), undone: Array(states.suffix(undone.count)))
                    change = { store in
                        try store.commitMarks(
                            fileAt: ids.isEmpty ? nil : self.file(states[ids.count - 1]), made: ids.map { self.stroke($0) }, undone: undone.map { self.stroke($0) }, now: self.now()
                        )
                    }
                case 4:
                    count += 1
                    let text = "edit\(count)"
                    next.change([text])
                    change = { try self.edit(text, in: $0) }
                case 5:
                    guard let version = store.list().randomElement(using: &random) else { continue }
                    let text = try self.text(store.file(of: version))
                    if text != model.present { next.change([text]) }
                    change = { try $0.restore(version, now: self.now()) }
                case 6, 7:
                    _ = next.forth()
                    change = { try self.redo($0) }
                default:
                    _ = next.back()
                    change = { try self.undo($0) }
                }
                let stop = Int.random(in: 1...18, using: &random)
                switch Int.random(in: 0..<4, using: &random) {
                case 0:
                    // The app ends at some step of the disk. What is there then is what the next launch finds.
                    let counter = Counter(), source = store.copy.folder, left = folder.appendingPathComponent("left")
                    try? FileManager.default.removeItem(at: left)
                    var observed = all
                    observed.limits = store.limits
                    observed.checkpoint = { if counter.next() == stop { try! FileManager.default.copyItem(at: source, to: left) } }
                    try change(observed)
                    if counter.value >= stop {
                        interrupted += 1
                        try FileManager.default.removeItem(at: source)
                        try FileManager.default.moveItem(at: left, to: source)
                        let text = try state()
                        XCTAssertTrue([model.present, next.present].contains(text))
                        // Steps without another file, such as only undone strokes, show in what can be redone.
                        let nextRedo = try redoText(), isDone = text != model.present || (next.present == model.present && nextRedo == next.redo.last)
                        if isDone { model = next }
                    } else {
                        model = next
                    }
                case 1:
                    let counter = Counter()
                    var broken = all
                    broken.limits = store.limits
                    broken.checkpoint = { if counter.next() == stop % 6 + 1 { throw Full() } }
                    do {
                        try change(broken)
                        model = next
                    } catch {
                        failed += 1
                        XCTAssertTrue(error is Full, "\(error)")
                    }
                default:
                    try change(store)
                    model = next
                }
                XCTAssertEqual(try state(), model.present, "seed \(seed)")
                if isTight {
                    // States can be gone at the far ends, but none in between.
                    var (undo, redo) = (model.undo, model.redo)
                    while store.steps().canUndo == false, !undo.isEmpty { undo.removeFirst() }
                    while store.steps().canRedo == false, !redo.isEmpty { redo.removeFirst() }
                    (model.undo, model.redo) = (undo, redo)
                    XCTAssertLessThanOrEqual(store.list().count, 5, "one more if the app ended before the oldest was removed")
                    if let target = try store.undoTarget() { XCTAssertEqual(made(try text(target.file), target.changes), undo.last) }
                    if try redoText() != nil { XCTAssertEqual(try redoText(), redo.last) }
                } else {
                    XCTAssertEqual(store.steps(), HistorySteps(canUndo: !model.undo.isEmpty, canRedo: !model.redo.isEmpty), "seed \(seed)")
                }
            }
            let (back, _) = try walk()
            XCTAssertEqual(back, Array(model.undo.reversed().prefix(back.count)), "seed \(seed)")
            if back.count < model.undo.count { pruned += 1 }
            if !isTight { XCTAssertEqual(back.count, model.undo.count, "seed \(seed)") }
        }
        XCTAssertGreaterThan(interrupted, 50)
        XCTAssertGreaterThan(failed, 30)
        XCTAssertGreaterThan(pruned, 0)
    }

    private func redoText() throws -> String? { try store.redoTarget().map { made(try text($0.file), $0.changes) } }
}
