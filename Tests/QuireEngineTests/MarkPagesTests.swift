import XCTest
#if canImport(zlib)
import zlib
#elseif canImport(CZlib)
import CZlib
#endif
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

/// Marks belong to their page, whatever the page tools do with it.
final class MarkPagesTests: EngineTestCase {
    private let size = CGSize(width: 612, height: 792)

    private func openFile(_ url: URL) async throws -> QuireDocument { try await QuireEngine(fonts: appFonts()).openDocument(url) }

    private func box(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> [CGPoint] { CGRect(x: x, y: y, width: width, height: height).corners }

    private func stroke(_ id: String, at y: Double = 300) -> Mark {
        Mark(id: id, kind: .ink, strokes: [Stroke(points: (0..<12).map { CGPoint(x: 100 + Double($0) * 6, y: y + 8 * sin(Double($0))) })], color: 0x203040, width: 2)
    }

    /// One of every kind, named after its page.
    private func marks(_ name: String) -> [Mark] {
        let shape = MarkShape(steps: [.move(.zero), .line(CGPoint(x: 10, y: 0)), .line(CGPoint(x: 0, y: 10)), .close], size: CGSize(width: 10, height: 10))
        return [
            Mark(id: "highlight", kind: .highlight, points: box(70, 45, 60, 20), color: 0xFFE14D, multiplies: true),
            Mark(id: "underline", kind: .underline, points: box(70, 45, 60, 20), color: 0x2266CC),
            stroke("ink"),
            Mark(id: "arrow", kind: .arrow, points: [CGPoint(x: 50, y: 440), CGPoint(x: 250, y: 460)], color: 0x00AA00, width: 2),
            Mark(id: "rectangle", kind: .rectangle, points: [CGPoint(x: 300, y: 100), CGPoint(x: 400, y: 180)], color: 0xAA00AA, width: 3),
            Mark(id: "note", kind: .note, points: [CGPoint(x: 350, y: 220)], color: 0xFFAA00, text: "Note of \(name)"),
            Mark(id: "stamp", kind: .stamp, points: [CGPoint(x: 100, y: 200), CGPoint(x: 180, y: 220), CGPoint(x: 170, y: 260), CGPoint(x: 90, y: 240)], color: 0x123456, shape: shape)
        ]
    }

    /// commented.pdf with marks of the same names on all three pages.
    private func marked() async throws -> URL {
        let document = try await open("commented.pdf"), file = folder.appendingPathComponent("marked-\(UUID().uuidString).pdf")
        _ = try await document.apply((0..<3).flatMap { page in marks("page \(page + 1)").map { .add($0, page: page) } })
        try await document.save(to: file)
        return file
    }

    private func write(_ file: URL, _ change: (inout PageArrangement) -> Void, and others: [URL] = []) async throws -> URL {
        var pages = PageArrangement(pageCount: 3)
        change(&pages)
        let output = folder.appendingPathComponent("pages-\(UUID().uuidString).pdf")
        _ = try await PageWriter.write(pages.items, from: [file] + others, to: output)
        return output
    }

    /// The marks of a page are those of `marked`, each where `place` takes it.
    private func assertMarks(
        of name: String, hasTheirs: Bool = false, onPage page: Int, in document: QuireDocument, at place: (CGPoint) -> CGPoint = { $0 }, line: UInt = #line
    ) async throws {
        let found = try await document.marks(onPage: page), own = found.filter { $0.mark.author == nil }
        XCTAssertEqual(found.count - own.count, hasTheirs ? 2 : 0, "the comment and its answer", line: line)
        XCTAssertEqual(own.count, 7, line: line)
        for (old, new) in zip(marks(name), own) {
            XCTAssertEqual(new.mark.kind, old.kind, line: line)
            XCTAssertEqual(new.mark.text, old.text, line: line)
            XCTAssertEqual(new.mark.color, old.color, line: line)
            switch old.kind {
            case .note, .rectangle:
                // Their corners have new names when the page is turned.
                let from = CGRect(around: old.bounds.corners.map(place)), to = old.kind == .note ? new.bounds : new.mark.bounds
                XCTAssertEqual(from.midX, to.midX, accuracy: 1, "\(old.id)", line: line)
                XCTAssertEqual(from.midY, to.midY, accuracy: 1, "\(old.id)", line: line)
            default:
                let all = old.points + old.strokes.flatMap(\.points), now = new.mark.points + new.mark.strokes.flatMap(\.points)
                XCTAssertEqual(all.count, now.count, line: line)
                for (first, second) in zip(all, now) { XCTAssertLessThan(MarkGeometry.distance(place(first), second), 0.1, "\(old.id)", line: line) }
            }
        }
        if hasTheirs, let theirs = found.first(where: { $0.mark.author == "Kim" }) {
            XCTAssertEqual(theirs.replyCount, 1, line: line)
            let middle = place(CGPoint(x: 150, y: 262))
            XCTAssertLessThan(MarkGeometry.distance(CGPoint(x: theirs.bounds.midX, y: theirs.bounds.midY), middle), 2, line: line)
        }
        // A tap finds them, and they can be changed.
        for id in ["ink", "arrow"] {
            let old = try XCTUnwrap(own.first { $0.mark.kind.rawValue == id })
            let point = id == "ink" ? old.mark.strokes[0].points[5] : old.mark.points[0]
            XCTAssertEqual(MarkFinder.mark(at: point, in: found, reach: 8)?.id, old.id, line: line)
            var new = old.mark.mapped { CGPoint(x: $0.x + 5, y: $0.y + 5) }
            new.color = 0xFF0000
            _ = try await document.apply([try XCTUnwrap(.change(old.mark, to: new, page: page))])
            let changed = try await document.marks(onPage: page).first { $0.id == old.id }?.mark
            XCTAssertEqual(changed?.color, 0xFF0000, line: line)
            _ = try await document.undo()
        }
    }

    // MARK: Each tool

    func testMarksMoveWithTheirPage() async throws {
        let document = try await openFile(write(marked()) { $0.move([1], before: 0) })
        try await assertMarks(of: "page 2", hasTheirs: true, onPage: 0, in: document)
        try await assertMarks(of: "page 1", onPage: 1, in: document)
        try await assertMarks(of: "page 3", onPage: 2, in: document)
    }

    func testMarksAreTurnedWithTheirPage() async throws {
        let file = try await marked(), width = size.width, height = size.height
        for (turn, place) in [
            (90, { CGPoint(x: height - $0.y, y: $0.x) }), (180, { CGPoint(x: width - $0.x, y: height - $0.y) }), (270, { CGPoint(x: $0.y, y: width - $0.x) })
        ] as [(Int, (CGPoint) -> CGPoint)] {
            let document = try await openFile(write(file) { $0.turn([1], by: turn) })
            try await assertMarks(of: "page 2", hasTheirs: true, onPage: 1, in: document, at: place)
            try await assertMarks(of: "page 1", onPage: 0, in: document)
        }
    }

    func testMarksStayAtTheirPlaceWhenThePageIsCropped() async throws {
        let file = try await marked(), crop = CGRect(x: 0.05, y: 0.04, width: 0.9, height: 0.9)
        let document = try await openFile(write(file) { $0.crop([1], to: crop) }), (left, top) = (size.width * 0.05, size.height * 0.04)
        try await assertMarks(of: "page 2", hasTheirs: true, onPage: 1, in: document) { CGPoint(x: $0.x - left, y: $0.y - top) }
        let height = size.height * 0.9
        let both = try await openFile(write(file) { $0.crop([1], to: crop); $0.turn([1]) })
        try await assertMarks(of: "page 2", hasTheirs: true, onPage: 1, in: both) { CGPoint(x: height - ($0.y - top), y: $0.x - left) }
    }

    func testADuplicateHasMarksOfItsOwn() async throws {
        let document = try await openFile(write(marked()) { $0.duplicate([1]) })
        try await assertMarks(of: "page 2", hasTheirs: true, onPage: 1, in: document)
        try await assertMarks(of: "page 2", hasTheirs: true, onPage: 2, in: document)
        // Each of them in turn: changed, written on, removed. The other page keeps its marks.
        for (page, other) in [(1, 2), (2, 1)] {
            let all = try await document.marks(onPage: page), rest = try await document.marks(onPage: other)
            let note = try XCTUnwrap(all.first { $0.mark.kind == .note && $0.mark.author == nil }), ink = try XCTUnwrap(all.first { $0.mark.kind == .ink })
            let theirs = try XCTUnwrap(all.first { $0.mark.author == "Kim" })
            var new = note.mark.mapped { CGPoint(x: $0.x + 20, y: $0.y) }
            new.text = "Changed"
            XCTAssertTrue(theirs.abilities.contains([.move, .delete]), "\(theirs.abilities)")
            let receipt = try await document.apply([
                try XCTUnwrap(.change(note.mark, to: new, page: page)), .addStroke(Stroke(points: [CGPoint(x: 300, y: 300), CGPoint(x: 320, y: 310)]), to: ink.id, page: page),
                .remove(theirs.mark, page: page)
            ])
            XCTAssertEqual(receipt.repliesRemoved, 1)
            let untouched = try await document.marks(onPage: other), changed = try await document.marks(onPage: page)
            XCTAssertEqual(untouched, rest)
            XCTAssertEqual(changed.first { $0.mark.kind == .note }?.mark.text, "Changed")
            XCTAssertEqual(changed.first { $0.mark.kind == .ink }?.mark.strokes.count, 2)
            XCTAssertEqual(changed.count, all.count - 2)
            _ = try await document.undo()
        }
    }

    func testMarksGoWithTheirPage() async throws {
        let file = try await marked(), left = try await write(file) { $0.delete([1]) }
        let document = try await openFile(left)
        try await assertMarks(of: "page 1", onPage: 0, in: document)
        try await assertMarks(of: "page 3", onPage: 1, in: document)
        try assertText(["Note of page 2", "A secret remark", "A secret answer"], isIn: file, true)
        try assertText(["Note of page 2", "A secret remark", "A secret answer"], isIn: left, false)
        try assertText(["Note of page 1", "Note of page 3"], isIn: left, true)
    }

    func testAnExtractedPageHasItsOwnMarksOnly() async throws {
        let file = try await marked(), pages = PageArrangement(pageCount: 3)
        for (page, others) in [(1, ["Note of page 1", "Note of page 3"]), (0, ["Note of page 2", "Note of page 3", "A secret remark", "A secret answer"])] {
            let (output, _) = try await PageSaver.extract([pages.items[page]], from: [file])
            defer { try? FileManager.default.removeItem(at: output) }
            let document = try await openFile(output)
            try await assertMarks(of: "page \(page + 1)", hasTheirs: page == 1, onPage: 0, in: document)
            try assertText(["Note of page \(page + 1)"], isIn: output, true)
            try assertText(others, isIn: output, false)
        }
    }

    func testMarksComeAlongFromAnotherDocument() async throws {
        let file = try await marked(), other = try await marked()
        let document = try await openFile(write(file, { $0.insertDocument(pages: [0, 1, 2], at: 1) }, and: [other]))
        XCTAssertEqual(document.pageSizes.count, 6)
        for (page, name) in [(0, 1), (1, 1), (2, 2), (3, 3), (4, 2), (5, 3)] {
            try await assertMarks(of: "page \(name)", hasTheirs: name == 2, onPage: page, in: document)
        }
        // The documents used the same names. A change still finds the right page.
        let before = try await document.marks(onPage: 4)
        let note = try await document.marks(onPage: 2).first { $0.mark.kind == .note && $0.mark.author == nil }
        _ = try await document.apply([.remove(try XCTUnwrap(note).mark, page: 2)])
        let after = try await document.marks(onPage: 4)
        XCTAssertEqual(after, before)
    }

    /// Looks into packed streams as well, and for both ways to write text.
    private func assertText(_ texts: [String], isIn url: URL, _ isExpected: Bool, line: UInt = #line) throws {
        let data = try Data(contentsOf: url)
        var parts = [data], from = data.startIndex
        while let start = data.range(of: Data("stream".utf8), in: from..<data.endIndex) {
            var first = start.upperBound
            while first < data.endIndex, data[first] == 13 || data[first] == 10 { first += 1 }
            let end = data.range(of: Data("endstream".utf8), in: first..<data.endIndex)?.lowerBound ?? data.endIndex
            if let unpacked = Self.unpacked(data[first..<end]) { parts.append(unpacked) }
            from = min(end + 9, data.endIndex)
        }
        XCTAssertGreaterThan(parts.count, 1, line: line)
        for text in texts {
            let isThere = parts.contains { part in
                part.range(of: Data(text.utf8)) != nil || part.range(of: text.data(using: .utf16BigEndian)!) != nil
                    || part.range(of: Data(text.utf16.map { String(format: "%04x", $0) }.joined().utf8)) != nil
            }
            XCTAssertEqual(isThere, isExpected, text, line: line)
        }
    }

    private static func unpacked(_ data: Data) -> Data? {
        var length = uLongf(max(data.count * 40, 100_000)), output = [UInt8](repeating: 0, count: Int(length))
        let status = [UInt8](data).withUnsafeBufferPointer { uncompress(&output, &length, $0.baseAddress!, uLong($0.count)) }
        return status == Z_OK ? Data(output[..<Int(length)]) : nil
    }

    // MARK: The order of undo

    /// What a page is known by: its first line, and its marks with the number of strokes.
    private struct Page: Equatable, CustomStringConvertible {
        var title: String
        var marks: [String: Int] = [:]
        var description: String { title + " " + marks.keys.sorted().map { "\($0)\(marks[$0]!)" }.joined(separator: ",") }
    }

    private struct Session {
        let document: QuireDocument, marks: MarkSaver, edits: EditSaver
    }

    private func session(_ copy: WorkingCopy) async throws -> Session {
        let document = try await openFile(copy.working)
        return Session(document: document, marks: try XCTUnwrap(MarkSaver(document: document, copy: copy)), edits: EditSaver(editor: document, copy: copy))
    }

    private func seen(_ copy: WorkingCopy) async throws -> [Page] {
        let document = try await openFile(copy.working)
        var pages: [Page] = []
        for index in document.pageSizes.indices {
            var page = Page(title: try await document.page(index).lines.first?.text ?? "")
            for mark in try await document.marks(onPage: index) where mark.mark.author == nil {
                page.marks[mark.id] = mark.mark.kind == .ink ? mark.mark.strokes.count : 0
            }
            pages.append(page)
        }
        return pages
    }

    private func draft(_ changes: [MarkChange], undone: Int = 0, _ copy: WorkingCopy, _ document: QuireDocument) throws -> MarkDraft {
        var draft = try MarkDraftStore(copy: copy).begin()
        for change in changes { XCTAssertTrue(draft.add(change, pageSize: document.pageSizes[change.page])) }
        for _ in 0..<undone { _ = draft.undo() }
        try MarkDraftStore(copy: copy).save(&draft)
        return draft
    }

    private func storeAll(_ draft: MarkDraft, _ session: Session, _ copy: WorkingCopy, line: UInt = #line) async throws {
        let left = try await session.marks.storeAll(draft) { try MarkDraftStore(copy: copy).save(&$0) }
        XCTAssertEqual(left.entries, [], line: line)
        XCTAssertFalse(MarkDraftStore(copy: copy).exists, line: line)
    }

    private func change(_ copy: WorkingCopy, count: Int, _ body: (inout PageArrangement) -> Void) async throws {
        var pages = PageArrangement(pageCount: count)
        body(&pages)
        let (file, _) = try await PageSaver.prepare(pages, of: copy, inserted: [])
        defer { try? FileManager.default.removeItem(at: file) }
        try PageSaver.commit(file, pages, of: copy, avoiding: [])
    }

    /// In the open document if that is possible, otherwise as the app does it: closed, and opened again.
    private func step(_ copy: WorkingCopy, isUndo: Bool, in session: Session) async throws {
        do { _ = try await isUndo ? session.edits.undo() : session.edits.redo() } catch EngineError.needsReopening {
            let isDone = try await isUndo ? EditSaver.undo(closed: copy) : EditSaver.redo(closed: copy)
            XCTAssertTrue(isDone)
        }
    }

    private func stored() throws -> WorkingCopy {
        try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: fixture("commented.pdf"))
    }

    func testMarksPagesAndLinesAreUndoneInTurn() async throws {
        let copy = try stored(), more = Stroke(points: [CGPoint(x: 300, y: 320), CGPoint(x: 330, y: 330)])
        var states = [try await seen(copy)]
        func add(_ change: (inout [Page]) -> Void) {
            var next = states[states.count - 1]
            change(&next)
            states.append(next)
        }
        var opened = try await session(copy)
        try await storeAll(draft([.add(stroke("a"), page: 0), .addStroke(more, to: "a", page: 0), .add(stroke("b"), page: 2)], copy, opened.document), opened, copy)
        add { $0[0].marks["a"] = 1 }
        add { $0[0].marks["a"] = 2 }
        add { $0[2].marks["b"] = 1 }
        // Page 3 comes first, page 1 is there twice, page 2 is gone.
        try await change(copy, count: 3) { $0.move([2], before: 0); $0.duplicate([0]); $0.delete([1]) }
        add { $0 = [$0[2], $0[0], $0[0]] }
        opened = try await session(copy)
        // The same numbers mean other pages now.
        try await storeAll(draft([
            .addStroke(more, to: "b", page: 0), .add(stroke("c", at: 400), page: 0), .addStroke(Stroke(points: more.points.map { CGPoint(x: $0.x, y: $0.y + 50) }), to: "a", page: 2),
            .remove(stroke("a"), page: 1)
        ], undone: 1, copy, opened.document), opened, copy)
        add { $0[0].marks["b"] = 2 }
        add { $0[0].marks["c"] = 1 }
        add { $0[2].marks["a"] = 3 }
        _ = try await opened.edits.apply(opened.document.plan(line("Page 3", in: opened.document), text: "Page 33"))
        add { $0[0].title = "Page 33" }

        for _ in 0..<2 {
            var found = try await seen(copy)
            XCTAssertEqual(found, states.last)
            for state in states.dropLast().reversed() {
                // A new session each time, as after opening the app again.
                try await step(copy, isUndo: true, in: session(copy))
                found = try await seen(copy)
                XCTAssertEqual(found, state)
            }
            XCTAssertEqual(VersionStore(copy: copy).steps(), HistorySteps(canUndo: false, canRedo: true))
            for state in states.dropFirst() {
                try await step(copy, isUndo: false, in: session(copy))
                found = try await seen(copy)
                XCTAssertEqual(found, state)
            }
            XCTAssertEqual(VersionStore(copy: copy).steps(), HistorySteps(canUndo: true, canRedo: false))
        }
    }

    func testUnstoredMarksGoFirst() async throws {
        let copy = try stored(), opened = try await session(copy), start = try await seen(copy)
        try await change(copy, count: 3) { $0.move([2], before: 0) }
        let moved = try await seen(copy)
        // The app ended with a mark that wasn't stored. Undo of the pages has to wait behind it.
        let other = try await session(copy)
        _ = try draft([.add(stroke("a"), page: 0), .add(stroke("b", at: 400), page: 0)], undone: 1, copy, other.document)
        var isDone = try await EditSaver.undo(closed: copy), found = try await seen(copy)
        XCTAssertTrue(isDone)
        XCTAssertEqual(found, moved, "the mark was the last step")
        isDone = try await EditSaver.undo(closed: copy)
        XCTAssertTrue(isDone)
        found = try await seen(copy)
        XCTAssertEqual(found, start)
        for marks in [[], ["a"], ["a", "b"]] {
            isDone = try await EditSaver.redo(closed: copy)
            XCTAssertTrue(isDone)
            found = try await seen(copy)
            XCTAssertEqual(found[0].title, "Page 3")
            XCTAssertEqual(found[0].marks.keys.sorted(), marks)
        }
        XCTAssertEqual(opened.document.pageSizes.count, 3)
    }

    /// If the pages were changed all the same, the marks follow them instead of landing on another page.
    func testForgottenMarksFollowTheirPages() async throws {
        let copy = try stored(), opened = try await session(copy)
        _ = try draft([.add(stroke("a"), page: 0), .add(stroke("b"), page: 2)], copy, opened.document)
        try await change(copy, count: 3) { $0.move([2], before: 0) }
        var note = await MarkSaver.finish(copy), found = try await seen(copy)
        XCTAssertNil(note)
        XCTAssertEqual(found, [Page(title: "Page 3", marks: ["b": 1]), Page(title: "Page 1", marks: ["a": 1]), Page(title: "Page 2")])
        let third = try await openFile(copy.working)
        _ = try draft([.add(stroke("c", at: 400), page: 1)], copy, third)
        try await change(copy, count: 3) { $0.delete([1]) }
        note = await MarkSaver.finish(copy)
        XCTAssertEqual(note, MarkDraftStore.asideNote)
        XCTAssertTrue(try VersionStore(copy: copy).undo())
        note = await MarkSaver.finish(copy)
        XCTAssertNil(note)
        found = try await seen(copy)
        XCTAssertEqual(found[1].marks, ["a": 1, "c": 1], "back with the page")
    }

    func testAnythingWithPagesInAnyOrder() async throws {
        for seed in 1...4 {
            var random = Numbers(state: UInt64(seed) * 104_729), count = 0
            let copy = try stored()
            var now = try await seen(copy), undo: [[Page]] = [], redo: [[Page]] = [], opened = try await session(copy)
            func change(_ states: [[Page]], undone: [[Page]] = []) {
                undo += ([now] + states).dropLast()
                now = states.last ?? now
                redo = undone.reversed()
            }
            for _ in 0..<30 {
                switch Int.random(in: 0..<10, using: &random) {
                case 0..<4:
                    var changes: [MarkChange] = [], states: [[Page]] = [], state = now
                    for _ in 0..<Int.random(in: 1...4, using: &random) {
                        count += 1
                        let page = now.indices.randomElement(using: &random)!, old = state[page].marks.keys.sorted().randomElement(using: &random)
                        let y = 120 + Double(count % 60) * 10
                        switch (Int.random(in: 0..<4, using: &random), old) {
                        case (0, let old?):
                            changes.append(MarkChange(page: page, actions: [.remove(old)], summary: MarkSummary(kind: .ink, verb: .removed)))
                            state[page].marks[old] = nil
                        case (1, let old?), (2, let old?):
                            changes.append(.addStroke(Stroke(points: [CGPoint(x: 300, y: y), CGPoint(x: 340, y: y + 5)]), to: old, page: page))
                            state[page].marks[old]! += 1
                        default:
                            changes.append(.add(stroke("m\(count)-", at: y), page: page))
                            state[page].marks["m\(count)-"] = 1
                        }
                        states.append(state)
                    }
                    let undone = Int.random(in: 0...1, using: &random), draft = try draft(changes, undone: undone, copy, opened.document)
                    change(Array(states.dropLast(undone)), undone: Array(states.suffix(undone)))
                    if Bool.random(using: &random) || undone == changes.count {
                        try await storeAll(draft, opened, copy)
                    } else {
                        let note = await MarkSaver.finish(copy)
                        XCTAssertNil(note)
                        opened = try await session(copy)
                    }
                case 4:
                    let page = now.indices.randomElement(using: &random)!
                    guard now[page].title.hasPrefix("Page") else { continue }
                    let title = now[page].title.count > 7 ? "Page 1" : now[page].title + "1"
                    _ = try await opened.edits.apply(opened.document.plan(line(now[page].title, in: opened.document, page: page), text: title))
                    var state = now
                    state[page].title = title
                    change([state])
                case 5:
                    let page = now.indices.randomElement(using: &random)!, dice = Int.random(in: 0..<4, using: &random), before = Int.random(in: 0...now.count, using: &random)
                    var items = Array(now.enumerated())
                    if dice == 0, now.count < 2 || now.count > 5 { continue }
                    try await self.change(copy, count: now.count) { pages in
                        switch dice {
                        case 0: pages.delete([page])
                        case 1: pages.duplicate([page])
                        default: pages.move([page], before: before)
                        }
                        // The arrangement itself has its own tests.
                        items = pages.items.compactMap { item in if case .page(_, let number) = item.origin { return (number, now[number]) } else { return nil } }
                    }
                    change([items.map(\.1)])
                    opened = try await session(copy)
                case 6, 7:
                    guard let last = redo.popLast() else { continue }
                    undo.append(now)
                    now = last
                    try await step(copy, isUndo: false, in: opened)
                    opened = try await session(copy)
                default:
                    guard let last = undo.popLast() else { continue }
                    redo.append(now)
                    now = last
                    try await step(copy, isUndo: true, in: opened)
                    opened = try await session(copy)
                }
                let found = try await seen(copy)
                XCTAssertEqual(found, now, "seed \(seed)")
                if found != now { break }
                XCTAssertEqual(opened.edits.steps(), HistorySteps(canUndo: !undo.isEmpty, canRedo: !redo.isEmpty), "seed \(seed)")
            }
        }
    }

    private struct Numbers: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }
}
