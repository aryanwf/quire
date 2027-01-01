import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

final class PageArrangementTests: XCTestCase {
    private func numbers(_ arrangement: PageArrangement) -> [Int] {
        arrangement.items.map { if case .page(_, let number) = $0.origin { return number } else { return -1 } }
    }

    func testMoving() {
        var pages = PageArrangement(pageCount: 6)
        XCTAssertTrue(pages.isUnchanged)
        pages.move([4], before: 1)
        XCTAssertEqual(numbers(pages), [0, 4, 1, 2, 3, 5])
        pages.move([4], before: 6)
        XCTAssertEqual(numbers(pages), [0, 1, 2, 3, 5, 4])
        pages.move([0, 2, 5], before: 4)
        XCTAssertEqual(numbers(pages), [1, 3, 0, 2, 5, 4], "in their own order, before what was fifth")
        pages.move([1], before: 1)
        XCTAssertEqual(numbers(pages), [1, 3, 0, 2, 5, 4], "to where it is")
        pages.move([4], before: -3)
        XCTAssertEqual(numbers(pages), [4, 1, 3, 0, 2, 5])
    }

    func testThereIsAlwaysAPage() {
        var pages = PageArrangement(pageCount: 3)
        XCTAssertFalse(pages.delete([0, 1, 2]))
        XCTAssertTrue(pages.isUnchanged)
        XCTAssertTrue(pages.delete([0, 2]))
        XCTAssertEqual(numbers(pages), [1])
        XCTAssertFalse(pages.delete([1]))
    }

    func testDuplicatesAndInsertedPages() {
        var pages = PageArrangement(pageCount: 4)
        pages.turn([2])
        let copies = pages.duplicate([0, 2])
        XCTAssertEqual(numbers(pages), [0, 1, 2, 0, 2, 3])
        XCTAssertEqual(pages.items.filter { copies.contains($0.id) }.map(\.turn), [0, 90])
        XCTAssertEqual(Set(pages.items.map(\.id)).count, 6)
        let blank = pages.insertBlank(size: CGSize(width: 100, height: 200), at: 0)
        let added = pages.insertDocument(pages: [0, 1], at: 99)
        XCTAssertEqual(numbers(pages), [-1, 0, 1, 2, 0, 2, 3, 0, 1])
        XCTAssertEqual(pages.insertedSources, 1)
        XCTAssertTrue(blank.isDisjoint(with: added))
        XCTAssertEqual(pages.items.last?.origin, .page(source: 1, number: 1))
    }

    func testTurningIsUndoneByTurning() {
        var pages = PageArrangement(pageCount: 2)
        for _ in 0..<4 { pages.turn([1]) }
        XCTAssertTrue(pages.isUnchanged)
        pages.turn([1], by: -90)
        XCTAssertEqual(pages.items[1].turn, 270)
    }

    func testCroppingWhatIsShown() {
        var pages = PageArrangement(pageCount: 1)
        pages.crop([0], to: CGRect(x: 0.5, y: 0, width: 0.5, height: 1))
        XCTAssertEqual(pages.items[0].visibleArea, CGRect(x: 0.5, y: 0, width: 0.5, height: 1))
        // Turned to the right, the top of the screen is the left edge of the page.
        pages.turn([0])
        XCTAssertEqual(pages.items[0].displayedSize(of: CGSize(width: 200, height: 100)), CGSize(width: 100, height: 100))
        pages.crop([0], to: CGRect(x: 0, y: 0, width: 1, height: 0.5))
        XCTAssertEqual(pages.items[0].visibleArea, CGRect(x: 0.5, y: 0, width: 0.25, height: 1))
        pages.crop([0], to: CGRect(x: 0, y: 0, width: 0.5, height: 1))
        XCTAssertEqual(pages.items[0].visibleArea, CGRect(x: 0.5, y: 0.5, width: 0.25, height: 0.5))
        pages.showWhole([0])
        XCTAssertEqual(pages.items[0].crop, .whole)
        let area = CGRect(x: 0.125, y: 0.25, width: 0.5, height: 0.25)
        for turn in [90, 180, 270] {
            XCTAssertEqual(PageArrangement.turned(PageArrangement.turned(area, by: turn), by: -turn), area)
        }
    }

    func testBookmarksAndThePlaceFollowTheirPages() {
        var pages = PageArrangement(pageCount: 6)
        pages.move([5], before: 0)
        pages.delete([1, 2])
        pages.duplicate([0])
        let order = pages.order(after: nil, avoiding: [])
        XCTAssertEqual(order, [5, 0, 1_000_000, 3, 4])
        var record = DocumentRecord(id: UUID(), title: "Book", addedAt: Date())
        record.pageCount = 6
        record.bookmarks = [0, 2, 4, 5]
        record.position = ReadingPosition(page: 1, offset: 0.5)
        record.pagesMoved(to: order)
        XCTAssertEqual(record.bookmarks, [0, 1, 4])
        XCTAssertEqual(record.position, ReadingPosition(page: 3), "on to the next page that is left")

        // A second change, and the way back with one bookmark more and one less.
        var again = PageArrangement(pageCount: 5)
        again.delete([0, 3, 4])
        again.duplicate([1])
        let second = again.order(after: order, avoiding: order)
        XCTAssertEqual(second, [0, 1_000_001, 1_000_000])
        record.pagesMoved(to: second)
        XCTAssertEqual(record.bookmarks, [0])
        XCTAssertEqual(record.position.page, 2, "or back to the last one before")
        record.bookmarks = [2]
        record.pagesMoved(to: order)
        XCTAssertEqual(record.bookmarks, [0, 2, 4])
        record.pagesMoved(to: nil)
        XCTAssertEqual(record.bookmarks, [2, 4, 5])
        XCTAssertEqual(record.lostBookmarks, [1_000_000], "the page that was added isn't there any more")
    }

    func testDuplicatedDocumentsKnowTheirPages() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Book.pdf"), changed = folder.appendingPathComponent("Changed.pdf")
        try Data("%PDF-1.7 three pages".utf8).write(to: file)
        try Data("%PDF-1.7 two pages".utf8).write(to: changed)
        let library = LibraryStore(root: folder.appendingPathComponent("library"))
        var record = try library.importDocument(at: file)
        let versions = VersionStore(copy: try library.copy(of: record))
        try versions.commit(fileAt: changed, label: "Before changing the pages", order: [2, 0])
        record.bookmarks = [2]
        record.pagesMoved(to: versions.pageOrder())
        XCTAssertEqual(record.bookmarks, [0])

        var copy = try library.duplicate(record)
        let copied = VersionStore(copy: try library.copy(of: copy))
        XCTAssertEqual(copied.pageOrder(), [2, 0])
        XCTAssertEqual(copied.steps(), HistorySteps())
        try copied.restoreOriginal()
        copy.pagesMoved(to: copied.pageOrder())
        XCTAssertEqual(copy.bookmarks, [2])
    }

    func testPartsByPageNumbers() {
        XCTAssertEqual(PagePlan.parts("1-3, 5, 8-", pageCount: 9), [[0, 1, 2], [4], [7, 8]])
        XCTAssertEqual(PagePlan.parts(" -2 ; 4 – 5\n", pageCount: 9), [[0, 1], [3, 4]])
        for text in ["", " , ", "0-2", "3-1", "1-10", "one", "1-2-3", "-", "1.5"] {
            XCTAssertNil(PagePlan.parts(text, pageCount: 9), text)
        }
        XCTAssertEqual(PagePlan.parts(every: 4, pageCount: 9), [[0, 1, 2, 3], [4, 5, 6, 7], [8]])
        XCTAssertEqual(PagePlan.parts(every: 0, pageCount: 9), [])
        XCTAssertEqual(PagePlan.description(of: [0, 1, 2, 4, 6, 7]), "1–3, 5, 7–8")
    }

    func testInterleaving() {
        func sheets(_ fronts: Int, _ backs: Int, _ reversed: Bool) -> [String] {
            PagePlan.interleaved(fronts: fronts, backs: backs, areBacksReversed: reversed).map {
                guard case .page(let source, let number) = $0 else { return "" }
                return (source == 0 ? "f" : "b") + "\(number)"
            }
        }
        XCTAssertEqual(sheets(3, 3, true), ["f0", "b2", "f1", "b1", "f2", "b0"])
        XCTAssertEqual(sheets(3, 2, false), ["f0", "b0", "f1", "b1", "f2"])
        XCTAssertEqual(sheets(1, 3, false), ["f0", "b0", "b1", "b2"])
        XCTAssertEqual(sheets(3, 2, true), ["f0", "b1", "f1", "b0", "f2"])
    }
}
