import XCTest
@testable import QuireCore

/// What happens around marks: the question about a signature, taps on Undo, taking hold of things, and marks left behind.
final class MarkFlowTests: TemporaryFolderTestCase {
    private func stroke(_ id: String) -> MarkChange { .add(Mark(id: id, kind: .ink, strokes: [Stroke(points: [CGPoint(x: 1, y: 2)])]), page: 0) }

    private func draft(_ ids: String...) -> MarkDraft {
        var draft = MarkDraft(base: "a", order: nil)
        for id in ids { draft.add(stroke(id), pageSize: CGSize(width: 600, height: 800)) }
        return draft
    }

    // MARK: The signature

    func testAsksAboutEverythingThatCantBeStored() {
        var draft = draft("a", "b")
        func now(_ before: MarkQuestion? = nil, isAllowed: Bool = false) -> MarkQuestion? { .now(for: draft, before: before, breaks: true, isAllowed: isAllowed) }
        XCTAssertEqual(now(), MarkQuestion(entries: [0, 1]))
        XCTAssertNil(now(isAllowed: true))
        _ = draft.undo()
        XCTAssertEqual(now(MarkQuestion(entries: [0, 1])), MarkQuestion(entries: [0]), "what was taken back needs no answer")
        _ = draft.undo()
        XCTAssertNil(now(MarkQuestion(entries: [0])))
        _ = draft.redo()
        XCTAssertEqual(now(), MarkQuestion(entries: [0]), "it comes back with Redo")
        XCTAssertEqual(MarkQuestion.now(for: nil, early: 1, before: nil, breaks: true, isAllowed: false), MarkQuestion())
        XCTAssertNil(MarkQuestion.now(for: nil, before: nil, breaks: true, isAllowed: false))
    }

    func testAQuestionFromStoringKeepsToItsMarks() {
        var draft = draft("a", "b", "c")
        func now(_ before: MarkQuestion?) -> MarkQuestion? { .now(for: draft, before: before, breaks: false, isAllowed: false) }
        XCTAssertNil(now(nil))
        XCTAssertEqual(now(MarkQuestion(entries: [1, 2])), MarkQuestion(entries: [1, 2]))
        draft.settle(StoredMarks(stored: [2], refused: [0: "No."], digest: "b"))
        XCTAssertEqual(now(MarkQuestion(entries: [0, 1, 2])), MarkQuestion(entries: [1]), "neither what is stored nor what was refused")
        draft.giveUp(1)
        XCTAssertEqual(draft.entries.map(\.number), [0])
        XCTAssertNil(now(MarkQuestion(entries: [1])))
        XCTAssertEqual(draft.refusals(of: "a", onPage: 0), [0])
        XCTAssertEqual(draft.refusals(of: "a", onPage: 1), [])
        XCTAssertEqual(draft.refusals(of: "b", onPage: 0), [])
    }

    // MARK: Undo

    @MainActor
    func testNoTapIsLostWhileAStepRuns() async {
        let queue = StepQueue()
        var done: [Bool] = []
        func run(_ isBack: Bool) async -> Bool {
            try? await Task.sleep(nanoseconds: 20_000_000)
            done.append(isBack)
            return true
        }
        queue.add([true], run: run)
        queue.add([true], run: run)
        try? await Task.sleep(nanoseconds: 5_000_000)
        queue.add([false], run: run)
        while queue.isRunning { await Task.yield() }
        XCTAssertEqual(done, [true, true, false])
    }

    @MainActor
    func testAFailedStepEndsTheRestAndAnotherQueueCanTakeOver() async {
        let queue = StepQueue()
        var count = 0
        queue.add([true, true, true]) { _ in
            count += 1
            return false
        }
        while queue.isRunning { await Task.yield() }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(queue.waiting, [])
        var taken: [Bool] = []
        queue.add([true, false, true]) { _ in
            taken = queue.take()
            return true
        }
        while queue.isRunning { await Task.yield() }
        XCTAssertEqual(taken, [false, true])
    }

    // MARK: Taking hold

    func testOnlyWhatCanBeMovedTakesTheTouch() {
        let frame = CGRect(x: 100, y: 100, width: 200, height: 100).corners, middle = CGPoint(x: 200, y: 150)
        XCTAssertEqual(PlacementGrip.at(middle, corners: frame, canMove: true, canResize: true), .whole)
        XCTAssertNil(PlacementGrip.at(middle, corners: frame, canMove: false, canResize: false), "a highlight leaves it to the page")
        XCTAssertNil(PlacementGrip.at(frame[0], corners: frame, canMove: false, canResize: false))
        XCTAssertEqual(PlacementGrip.frame(around: frame), frame)
        let tiny = [CGPoint(x: 100, y: 100), CGPoint(x: 140, y: 100), CGPoint(x: 140, y: 108), CGPoint(x: 100, y: 108)], around = PlacementGrip.frame(around: tiny)
        XCTAssertEqual(around, [CGPoint(x: 100, y: 90), CGPoint(x: 140, y: 90), CGPoint(x: 140, y: 118), CGPoint(x: 100, y: 118)], "handles beside a small thing")
        for (index, corner) in around.enumerated() {
            // As far outwards as with a large one.
            let out = CGPoint(x: corner.x + (index % 3 == 0 ? -18 : 18), y: corner.y + (index < 2 ? -18 : 18))
            for touch in [corner, out] {
                XCTAssertEqual(PlacementGrip.at(touch, corners: tiny, canMove: true, canResize: true), .corner(Placement.Handle.corners[index]))
            }
        }
        XCTAssertEqual(PlacementGrip.at(CGPoint(x: 120, y: 94), corners: tiny, canMove: true, canResize: true), .whole, "between the object and its frame")
        let turned = PlacementGrip.frame(around: [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 40), CGPoint(x: -8, y: 40), CGPoint(x: -8, y: 0)])
        XCTAssertEqual(turned, [CGPoint(x: 10, y: 0), CGPoint(x: 10, y: 40), CGPoint(x: -18, y: 40), CGPoint(x: -18, y: 0)])
        XCTAssertEqual(PlacementGrip.at(CGPoint(x: 305, y: 205), corners: frame, canMove: true, canResize: true), .corner(.bottomRight))
        XCTAssertEqual(PlacementGrip.at(CGPoint(x: 105, y: 105), corners: frame, canMove: true, canResize: false), .whole)
        XCTAssertNil(PlacementGrip.at(CGPoint(x: 400, y: 150), corners: frame, canMove: true, canResize: true))
        let small = CGRect(x: 100, y: 100, width: 20, height: 20).corners
        XCTAssertEqual(PlacementGrip.at(CGPoint(x: 110, y: 110), corners: small, canMove: true, canResize: true), .whole, "small things can still be moved")
        XCTAssertNil(PlacementGrip.at(middle, corners: [], canMove: true, canResize: true))
    }

    func testALineIsHeldByItsEndsAndItsMiddle() {
        let line = [CGPoint(x: 100, y: 100), CGPoint(x: 300, y: 100)]
        XCTAssertEqual(PlacementGrip.at(CGPoint(x: 295, y: 110), corners: line, canMove: true, canResize: true), .end(.end))
        XCTAssertEqual(PlacementGrip.at(CGPoint(x: 200, y: 110), corners: line, canMove: true, canResize: true), .whole)
        XCTAssertNil(PlacementGrip.at(CGPoint(x: 200, y: 110), corners: line, canMove: false, canResize: false))
        XCTAssertNil(PlacementGrip.at(CGPoint(x: 200, y: 140), corners: line, canMove: true, canResize: true))
    }

    // MARK: What is offered

    func testStampsGetNoNote() {
        let corners = CGRect(x: 0, y: 0, width: 50, height: 20).corners
        XCTAssertFalse(PageMark(mark: Mark(id: "a", kind: .stamp, points: corners, text: "Approved")).takesNote)
        XCTAssertFalse(PageMark(mark: Mark(id: "a", kind: .other, text: "Words"), subtype: "FreeText").takesNote)
        XCTAssertTrue(PageMark(mark: Mark(id: "a", kind: .highlight, points: corners)).takesNote)
        XCTAssertFalse(PageMark(mark: Mark(id: "a", kind: .highlight, points: corners), abilities: []).takesNote)
        XCTAssertTrue(PageMark(mark: Mark(id: "a", kind: .note, points: [.zero], text: "Read me"), abilities: []).takesNote)
    }

    // MARK: Left behind

    func testMarksThatAreMissingInTheFileAreKnown() throws {
        try write("%PDF- original", to: "A.pdf")
        let copy = try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: folder.appendingPathComponent("A.pdf"))
        let drafts = MarkDraftStore(copy: copy), size = CGSize(width: 600, height: 800)
        XCTAssertFalse(drafts.hasLeftover)
        var draft = try drafts.begin()
        draft.add(stroke("a"), pageSize: size)
        try drafts.save(&draft)
        XCTAssertTrue(drafts.hasLeftover)
        _ = draft.undo()
        try drafts.save(&draft)
        XCTAssertFalse(drafts.hasLeftover, "what was taken back isn't missed")
        _ = draft.redo()
        try drafts.save(&draft)
        // The page gets another shape, so the draft is put aside.
        try write("%PDF- turned", to: "B.pdf")
        try VersionStore(copy: copy).commit(fileAt: folder.appendingPathComponent("B.pdf"), label: "Before changing the pages")
        XCTAssertNil(drafts.load(pageSizes: [CGSize(width: 800, height: 600)]).draft)
        XCTAssertTrue(drafts.hasLeftover)
    }

    func testWhatIsStoredAlreadyIsntLeftBehind() throws {
        try write("%PDF- original", to: "A.pdf")
        let copy = try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: folder.appendingPathComponent("A.pdf"))
        let drafts = MarkDraftStore(copy: copy)
        var draft = try drafts.begin()
        draft.add(stroke("a"), pageSize: CGSize(width: 600, height: 800))
        try drafts.save(&draft)
        try write("%PDF- with a stroke", to: "B.pdf")
        // The app ends before the draft is brought up to date.
        try VersionStore(copy: copy).commitMarks(fileAt: folder.appendingPathComponent("B.pdf"), made: [stroke("a")], stamp: MarkStamp(draft: draft.id, entries: [0]))
        XCTAssertFalse(drafts.hasLeftover)
    }
}
