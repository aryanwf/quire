import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

final class PageTests: EngineTestCase {
    private func openFile(_ url: URL) async throws -> QuireDocument { try await QuireEngine(fonts: appFonts()).openDocument(url) }

    private func firstLines(_ url: URL) async throws -> [String] {
        let document = try await openFile(url)
        var lines: [String] = []
        for page in document.pageSizes.indices { lines.append(try await document.page(page).lines.first?.text ?? "") }
        return lines
    }

    func testRearranging() async throws {
        let file = try fixture("hundred-pages.pdf"), letter = try fixture("letter.pdf"), output = folder.appendingPathComponent("out.pdf")
        let before = try Data(contentsOf: file)
        var pages = PageArrangement(pageCount: 100)
        pages.delete(Set(5..<100))
        pages.move([4], before: 0)
        pages.turn([0])
        pages.crop([2], to: CGRect(x: 0, y: 0, width: 1, height: 0.5))
        pages.insertBlank(size: CGSize(width: 300, height: 400), at: 2)
        pages.insertDocument(pages: [0], at: 6)
        let receipt = try await PageWriter.write(pages.items, from: [file, letter], to: output)
        XCTAssertEqual(receipt.pagesChecked, 7)
        XCTAssertEqual(receipt.warnings, .cropped)
        XCTAssertTrue(receipt.message.contains("doesn't remove"))
        let lines = try await firstLines(output), sizes = try await openFile(output).pageSizes
        XCTAssertEqual(lines, ["Page 5", "Page 1", "", "Page 2", "Page 3", "Page 4", "Statement"])
        XCTAssertEqual(sizes[1], CGSize(width: 792, height: 612))
        XCTAssertEqual(sizes[2], CGSize(width: 300, height: 400))
        XCTAssertEqual(sizes[4], CGSize(width: 612, height: 396))
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testTurningChangesTheShape() async throws {
        let file = try fixture("letter.pdf"), output = folder.appendingPathComponent("out.pdf")
        var pages = PageArrangement(pageCount: 1)
        pages.turn([0])
        _ = try await PageWriter.write(pages.items, from: [file], to: output)
        let size = try await openFile(output).pageSizes[0]
        XCTAssertEqual(size, CGSize(width: 792, height: 612))
    }

    func testStoringKeepsTheStateBefore() async throws {
        let copy = try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: fixture("hundred-pages.pdf"))
        let original = try Data(contentsOf: copy.original)
        var pages = PageArrangement(pageCount: 100)
        pages.move([99], before: 0)
        let (file, receipt) = try await PageSaver.prepare(pages, of: copy, inserted: [])
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(receipt.pagesChecked, 100)
        XCTAssertEqual(try Data(contentsOf: copy.working), original, "nothing is stored yet")
        let store = VersionStore(copy: copy), order = pages.order(after: store.pageOrder(), avoiding: [])
        try store.commit(fileAt: file, label: PageSaver.label, order: order)
        var lines = try await firstLines(copy.working)
        XCTAssertEqual(lines.prefix(2), ["Page 100", "Page 1"])
        XCTAssertEqual(try Data(contentsOf: copy.original), original)
        XCTAssertEqual(store.pageOrder(), order)

        // The open document can't just show the other state: what belongs to pages has to move, too.
        let document = try await openFile(copy.working), saver = EditSaver(editor: document, copy: copy)
        await assertThrows(.needsReopening) { try await saver.undo() }
        XCTAssertTrue(try store.undo())
        lines = try await firstLines(copy.working)
        XCTAssertEqual(lines.prefix(2), ["Page 1", "Page 2"])
        XCTAssertEqual(try Data(contentsOf: copy.working), original)
        XCTAssertNil(store.pageOrder())
        XCTAssertTrue(try store.redo())
        XCTAssertEqual(store.pageOrder(), order)
        try store.restoreOriginal()
        XCTAssertNil(store.pageOrder())
        XCTAssertTrue(try store.undo())
        XCTAssertEqual(store.pageOrder(), order)
    }

    func testEditedLinesKeepTheOrderOfThePages() async throws {
        let copy = try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: fixture("hundred-pages.pdf"))
        var pages = PageArrangement(pageCount: 100)
        pages.delete(Set(3..<100))
        pages.move([2], before: 0)
        let (file, _) = try await PageSaver.prepare(pages, of: copy, inserted: [])
        defer { try? FileManager.default.removeItem(at: file) }
        let store = VersionStore(copy: copy)
        try store.commit(fileAt: file, label: PageSaver.label, order: pages.order(after: nil, avoiding: []))
        let document = try await openFile(copy.working), saver = EditSaver(editor: document, copy: copy)
        _ = try await saver.apply(document.plan(line("Page 3", in: document), text: "Page"))
        XCTAssertEqual(store.pageOrder(), [2, 0, 1])
        _ = try await saver.undo()
        XCTAssertEqual(store.pageOrder(), [2, 0, 1])
        let lines = try await firstLines(copy.working)
        XCTAssertEqual(lines, ["Page 3", "Page 1", "Page 2"])
    }

    /// Stops storing at every step of the disk, as if the app had been killed there, and opens what is left.
    func testKilledAtEveryStepOfStoring() async throws {
        let copy = try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: fixture("hundred-pages.pdf"))
        let original = try Data(contentsOf: copy.original), letter = try fixture("letter.pdf"), drafts = PageDraftStore(copy: copy)
        let added = try drafts.newFile()
        try FileManager.default.copyItem(at: letter, to: added)
        var pages = PageArrangement(pageCount: 100)
        pages.delete(Set(3..<100))
        pages.turn([1])
        pages.insertDocument(pages: [0], at: 1)
        try drafts.save(PageDraft(arrangement: pages, added: [added.lastPathComponent], base: PageDraftStore.digest(of: copy.working)))
        let (file, _) = try await PageSaver.prepare(pages, of: copy, inserted: [added])
        defer { try? FileManager.default.removeItem(at: file) }

        // A copy of everything on the disk before and after each step.
        let stops = Stops(source: copy.folder, root: folder.appendingPathComponent("stops"))
        stops.take()
        var observed = VersionStore(copy: copy)
        observed.checkpoint = { stops.take() }
        try observed.commit(fileAt: file, label: PageSaver.label, order: pages.order(after: nil, avoiding: []))
        XCTAssertGreaterThan(stops.count, 6)
        for stop in 0..<stops.count {
            let left = WorkingCopy(id: copy.id, folder: stops.folder(stop), fileName: copy.fileName)
            await PageSaver.finish(left)
            let lines = try await firstLines(left.working)
            XCTAssertEqual(lines, ["Page 1", "Statement", "Page 2", "Page 3"], "stop \(stop)")
            let versions = VersionStore(copy: left)
            XCTAssertEqual(versions.pageOrder(), [0, PageOrder.firstAdded, 1, 2], "stop \(stop)")
            XCTAssertFalse(PageDraftStore(copy: left).exists, "stop \(stop)")
            XCTAssertEqual(try Data(contentsOf: left.original), original)
            XCTAssertTrue(try versions.undo(), "stop \(stop)")
            XCTAssertEqual(try Data(contentsOf: left.working), original, "stored once, so undone in one step")
            XCTAssertFalse(versions.steps().canUndo, "stop \(stop)")
        }
    }

    private final class Stops: @unchecked Sendable {
        private let source: URL, root: URL
        private(set) var count = 0

        init(source: URL, root: URL) {
            self.source = source
            self.root = root
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func folder(_ stop: Int) -> URL { root.appendingPathComponent("\(stop)") }
        func take() {
            try! FileManager.default.copyItem(at: source, to: folder(count))
            count += 1
        }
    }

    func testLeftChangesAreTriedOnceAndOnlyOnTheirDocument() async throws {
        let copy = try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: fixture("hundred-pages.pdf"))
        let drafts = PageDraftStore(copy: copy), original = try Data(contentsOf: copy.original)
        var pages = PageArrangement(pageCount: 100)
        pages.turn([0])
        // Turning twice would be wrong, so a draft is worth nothing once it is stored.
        try drafts.save(PageDraft(arrangement: pages, base: "another document"))
        await PageSaver.finish(copy)
        XCTAssertEqual(try Data(contentsOf: copy.working), original)
        XCTAssertFalse(drafts.exists)

        // It can't be stored: there is no such page.
        var impossible = PageArrangement(pageCount: 200)
        impossible.delete([0])
        try drafts.save(PageDraft(arrangement: impossible, base: PageDraftStore.digest(of: copy.working)))
        await PageSaver.finish(copy)
        XCTAssertEqual(try Data(contentsOf: copy.working), original)
        XCTAssertEqual(drafts.load()?.isTried, true, "it stays on the table")
        XCTAssertEqual(drafts.load()?.arrangement, impossible)
    }

    func testAnUnfinishedLineFollowsItsPage() async throws {
        let copy = try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: fixture("hundred-pages.pdf"))
        let before = try await openFile(copy.working), drafts = LineDraftStore(copy: copy)
        drafts.save(LineDraft(line: try await line("Page 3", in: before, page: 2), text: "Page 33", options: EditOptions()))
        func store(_ change: (inout PageArrangement) -> Void) async throws -> QuireDocument {
            var pages = PageArrangement(pageCount: try await openFile(copy.working).pageSizes.count)
            change(&pages)
            let (file, _) = try await PageSaver.prepare(pages, of: copy, inserted: [])
            defer { try? FileManager.default.removeItem(at: file) }
            try PageSaver.commit(file, pages, of: copy, avoiding: [])
            return try await openFile(copy.working)
        }
        let moved = try await store { $0.delete(Set(5..<100)); $0.move([2], before: 0); $0.insertBlank(size: CGSize(width: 300, height: 400), at: 0) }
        var found = try await drafts.resume(with: moved)
        XCTAssertEqual(found?.line.page, 1)
        XCTAssertEqual(found?.draft.text, "Page 33")
        let deleted = try await store { $0.delete([1]) }
        found = try await drafts.resume(with: deleted)
        XCTAssertNil(found)
        XCTAssertTrue(try VersionStore(copy: copy).undo())
        found = try await drafts.resume(with: openFile(copy.working))
        XCTAssertEqual(found?.line.page, 1, "it came back with its page")
    }

    func testPagesAndLinesAreUndoneInTurn() async throws {
        let copy = try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: fixture("hundred-pages.pdf"))
        let versions = VersionStore(copy: copy)
        func edit(_ old: String, _ new: String) async throws {
            let document = try await openFile(copy.working)
            _ = try await EditSaver(editor: document, copy: copy).apply(document.plan(line(old, in: document), text: new))
        }
        func move(_ page: Int) async throws {
            var pages = PageArrangement(pageCount: try await openFile(copy.working).pageSizes.count)
            pages.delete(Set(4..<pages.items.count))
            pages.move([page], before: 0)
            let (file, _) = try await PageSaver.prepare(pages, of: copy, inserted: [])
            defer { try? FileManager.default.removeItem(at: file) }
            try PageSaver.commit(file, pages, of: copy, avoiding: [])
        }
        var states = [try Data(contentsOf: copy.working)]
        XCTAssertNil(versions.stateBeforeLineEdits())
        try await edit("Page 1", "Page")
        states.append(try Data(contentsOf: copy.working))
        try await move(2)
        states.append(try Data(contentsOf: copy.working))
        XCTAssertNil(versions.stateBeforeLineEdits(), "its pages are others, so there is nothing to compare")
        try await edit("Page 3", "Page")
        XCTAssertEqual(try versions.stateBeforeLineEdits().map { try Data(contentsOf: $0) }, states.last, "the pages as they are now, before the line")
        states.append(try Data(contentsOf: copy.working))
        try await move(3)
        states.append(try Data(contentsOf: copy.working))

        // A new store each time, as after opening again.
        for state in states.dropLast().reversed() {
            XCTAssertTrue(try VersionStore(copy: copy).undo())
            XCTAssertEqual(try Data(contentsOf: copy.working), state)
        }
        XCTAssertFalse(versions.steps().canUndo)
        for state in states.dropFirst() {
            XCTAssertTrue(try VersionStore(copy: copy).redo())
            XCTAssertEqual(try Data(contentsOf: copy.working), state)
        }
        XCTAssertFalse(versions.steps().canRedo)
    }

    /// On a real disk that is too small, at every size.
    func testFullDisk() async throws {
        guard let path = ProcessInfo.processInfo.environment["QUIRE_SMALL_DISK"] else { throw XCTSkip("Only with a small disk") }
        let disk = URL(fileURLWithPath: path), copy = try WorkingCopyStore(root: disk.appendingPathComponent("library")).importDocument(at: fixture("hundred-pages.pdf"))
        defer { try? FileManager.default.removeItem(at: disk.appendingPathComponent("library")) }
        let filler = disk.appendingPathComponent("filler"), original = try Data(contentsOf: copy.original)
        defer { try? FileManager.default.removeItem(at: filler) }
        var pages = PageArrangement(pageCount: 100)
        pages.move([99], before: 0)
        let (file, _) = try await PageSaver.prepare(pages, of: copy, inserted: [])
        defer { try? FileManager.default.removeItem(at: file) }
        let size = original.count
        var failures = 0
        for free in [0, 2_000, size / 2, size + 2_000, size + size / 2, size * 2 + 2_000, size * 4] {
            let space = try XCTUnwrap(FileManager.default.attributesOfFileSystem(forPath: path)[.systemFreeSize] as? NSNumber).intValue
            try Data(count: max(space - free, 0)).write(to: filler)
            defer { try? FileManager.default.removeItem(at: filler) }
            do {
                try PageSaver.commit(file, pages, of: copy, avoiding: [])
                let order = VersionStore(copy: copy).pageOrder()
                XCTAssertEqual(order?.prefix(2), [99, 0])
                break
            } catch {
                failures += 1
                XCTAssertEqual(try Data(contentsOf: copy.working), original, "with \(free) bytes free")
                XCTAssertNil(VersionStore(copy: copy).pageOrder())
                XCTAssertFalse(VersionStore(copy: copy).steps().canUndo)
            }
        }
        XCTAssertGreaterThan(failures, 2)
        XCTAssertNotEqual(try Data(contentsOf: copy.working), original, "with enough space it works")
    }

    func testExtractingLeavesUnusedSourcesOut() async throws {
        let file = try fixture("hundred-pages.pdf"), letter = try fixture("letter.pdf")
        var pages = PageArrangement(pageCount: 100)
        pages.insertDocument(pages: [0], at: 1)
        let (output, receipt) = try await PageSaver.extract([pages.items[1]], from: [file, letter])
        defer { try? FileManager.default.removeItem(at: output) }
        XCTAssertEqual(receipt.pagesChecked, 1)
        let lines = try await firstLines(output)
        XCTAssertEqual(lines, ["Statement"])
        XCTAssertLessThan(try Data(contentsOf: output).count, try Data(contentsOf: letter).count + 2_000)
    }

    func testRefusals() async throws {
        let locked = try fixture("locked.pdf"), restricted = try fixture("restricted.pdf"), letter = try fixture("letter.pdf")
        let output = folder.appendingPathComponent("out.pdf"), one = PageArrangement(pageCount: 1).items
        func failure(_ items: [PageItem], _ sources: [URL]) async -> Error? {
            do { _ = try await PageWriter.write(items, from: sources, to: output); return nil } catch { return error }
        }
        guard case PagesError.needsPassword(0, _)? = await failure(one, [locked]) else { return XCTFail("It is locked") }
        guard case PagesError.notAllowed(0, _)? = await failure(one, [restricted]) else { return XCTFail("It forbids changes") }
        let both = [PageItem(id: 0, origin: .page(source: 0, number: 0)), PageItem(id: 1, origin: .page(source: 1, number: 0))]
        guard case PagesError.needsPassword(1, _)? = await failure(both, [letter, locked]) else { return XCTFail("The second is locked") }
        guard case PagesError.noPages? = await failure([], [letter]) else { return XCTFail("No pages are no document") }
        let broken = folder.appendingPathComponent("broken.pdf")
        try Data("%PDF-1.7 and nothing else".utf8).write(to: broken)
        guard case PagesError.damaged(0, _)? = await failure(one, [broken]) else { return XCTFail("It is damaged") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let allowed = try await PageWriter.permissions(of: letter), forbidden = try await PageWriter.permissions(of: restricted)
        XCTAssertTrue(allowed.canChange && allowed.canCopy && allowed.canCrop && !allowed.isSigned)
        XCTAssertFalse(forbidden.canChange || forbidden.canCopy || forbidden.canCrop)
        try Data("mine".utf8).write(to: output)
        guard case PagesError.failed? = await failure(one, [letter]) else { return XCTFail("It must not replace a file") }
        XCTAssertEqual(try Data(contentsOf: output), Data("mine".utf8))
    }

    func testCancelling() async throws {
        let file = try fixture("hundred-pages.pdf"), output = folder.appendingPathComponent("out.pdf")
        let items = PageArrangement(pageCount: 100).items
        let started = expectation(description: "checking has started")
        started.assertForOverFulfill = false
        let task = Task { try await PageWriter.write(items, from: [file], to: output) { done, _ in if done > 2 { started.fulfill() } } }
        await fulfillment(of: [started], timeout: 30)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("It was cancelled")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix(".quire") || $0 == "out.pdf" })
    }
}
