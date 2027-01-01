import XCTest
@testable import QuireCore

final class LibraryTests: TemporaryFolderTestCase {
    private var library: LibraryStore { LibraryStore(root: folder.appendingPathComponent("library")) }

    private func file(_ name: String, _ contents: String = "%PDF-1.7 text") throws -> URL {
        try write(contents, to: "picked/" + name)
        return folder.appendingPathComponent("picked/" + name)
    }

    func testRecordsSurviveARelaunch() throws {
        var record = try library.importDocument(at: file("Annual_Report.PDF"))
        XCTAssertEqual(record.title, "Annual Report")
        XCTAssertEqual(record.status, .new)
        record.title = "Report"
        record.position = ReadingPosition(page: 12, offset: 0.25)
        record.toggleBookmark(7)
        record.toggleBookmark(3)
        record.toggleBookmark(9)
        record.toggleBookmark(7)
        try library.save(record)
        XCTAssertEqual(library.load(), [record])
        XCTAssertEqual(record.bookmarks, [3, 9])
    }

    func testRebuildsMissingAndDamagedRecords() throws {
        // What version 0.1.0 stored: the two files, and no record.
        let old = try WorkingCopyStore(root: library.root).importDocument(at: file("Old.pdf"))
        let damaged = try library.importDocument(at: file("Damaged.pdf", "%PDF-1.7 other"))
        try write("{\"title\":", to: "library/\(damaged.id.uuidString)/Record.json")
        let records = library.load()
        XCTAssertEqual(Set(records.map(\.title)), ["Old", "Damaged"])
        XCTAssertEqual(Set(records.map(\.id)), [old.id, damaged.id])
        XCTAssertEqual(Set(library.load().map(\.title)), ["Old", "Damaged"])
    }

    func testReadsRecordsFromOtherVersionsOfTheApp() throws {
        let record = try library.importDocument(at: file("A.pdf"))
        try write("{\"id\":\"\(record.id.uuidString)\",\"title\":\"Kept\",\"addedAt\":5,\"status\":\"invented\",\"more\":1}", to: "library/\(record.id.uuidString)/Record.json")
        XCTAssertEqual(library.load().map(\.title), ["Kept"])
        XCTAssertEqual(library.load().map(\.status), [.new])
    }

    func testKeepsFilesThatAreNotPDFs() throws {
        let source = try file("broken.pdf", "garbage")
        let record = try library.importDocument(at: source)
        XCTAssertEqual(record.status, .unreadable)
        XCTAssertEqual(record.problem, "This file isn't a PDF.")
        XCTAssertEqual(try Data(contentsOf: library.copy(of: record).original), Data("garbage".utf8))
    }

    func testChosenFilesHaveToBePDFs() throws {
        XCTAssertThrowsError(try library.importChosenCopy(at: file("letter.docx", "PK"))) { XCTAssertEqual($0 as? DocumentError, .notAPDF) }
        try write("%PDF-1.7 text", to: "picked/Folder/inside.pdf")
        XCTAssertThrowsError(try library.importChosenCopy(at: folder.appendingPathComponent("picked/Folder")))
        try write("%PDF-1.7 text", to: "picked/Folder.pdf/inside.pdf")
        XCTAssertThrowsError(try library.importChosenCopy(at: folder.appendingPathComponent("picked/Folder.pdf")))
        XCTAssertEqual(library.load(), [])
        XCTAssertEqual(try library.importChosenCopy(at: file("no ending")).title, "no ending")
        XCTAssertEqual(try library.importChosenCopy(at: file("broken.pdf", "garbage")).status, .unreadable)
    }

    func testTheSameFileIsNotStoredTwice() throws {
        let first = try library.importDocument(at: file("A.pdf"))
        XCTAssertEqual(try library.importDocument(at: file("Renamed.pdf"), existing: [first]), first)
        let other = try library.importDocument(at: file("B.pdf", "%PDF-1.7 TEXT"), existing: [first])
        XCTAssertNotEqual(other.id, first.id)

        var deleted = first
        deleted.deletedAt = Date()
        let back = try library.importDocument(at: file("A.pdf"), existing: [deleted])
        XCTAssertEqual(back.id, first.id)
        XCTAssertNil(back.deletedAt)

        var edited = first
        edited.editedAt = Date()
        XCTAssertNotEqual(try library.importDocument(at: file("A.pdf"), existing: [edited]).id, first.id)
    }

    func testDuplicatesAreIndependent() throws {
        let first = try library.importDocument(at: file("A.pdf"))
        try Data("%PDF-1.7 edited".utf8).write(to: library.copy(of: first).working)
        let second = try library.duplicate(first)
        XCTAssertEqual(second.title, "A copy")
        XCTAssertEqual(try Data(contentsOf: library.copy(of: second).working), Data("%PDF-1.7 edited".utf8))
        XCTAssertEqual(try Data(contentsOf: library.copy(of: second).original), Data("%PDF-1.7 text".utf8))
        try library.erase(first.id)
        XCTAssertEqual(library.load(), [second])
    }

    func testDeletedDocumentsStayForThirtyDays() throws {
        var old = try library.importDocument(at: file("Old.pdf", "%PDF-1"))
        var recent = try library.importDocument(at: file("Recent.pdf", "%PDF-2"))
        let kept = try library.importDocument(at: file("Kept.pdf", "%PDF-3"))
        let now = Date()
        old.deletedAt = now.addingTimeInterval(-31 * 24 * 3600)
        recent.deletedAt = now.addingTimeInterval(-29 * 24 * 3600)
        let records = [old, recent, kept]
        XCTAssertEqual(records.shelf, [kept])
        XCTAssertEqual(records.recentlyDeleted, [recent, old])
        XCTAssertEqual(library.eraseExpired(records, now: now), [recent, kept])
        XCTAssertEqual(Set(library.load().map(\.id)), [recent.id, kept.id])
    }

    func testUnusualNamesStayInTheLibrary() throws {
        for name in ["...And Justice.pdf", ".hidden", String(repeating: "x", count: 253), String(repeating: "é", count: 125) + ".pdf"] {
            let record = try library.importDocument(at: file(name, "%PDF-" + name))
            XCTAssertEqual(try Data(contentsOf: library.copy(of: record).working), Data(("%PDF-" + name).utf8), name)
            XCTAssertTrue(library.load().contains { $0.id == record.id }, name)
        }
    }

    func testClearsWhatACrashLeftBehind() throws {
        let record = try library.importDocument(at: file("A.pdf"))
        try write("half", to: "library/\(record.id.uuidString)/Working/.draft-1")
        try write("half", to: "library/\(record.id.uuidString)/.draft-2")
        try write("half", to: "library/.incoming-1/Original/B.pdf")
        try write("half", to: "library/.removed-1/Original/C.pdf")
        XCTAssertEqual(library.load(), [record])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.root.path), [record.id.uuidString])
        XCTAssertFalse(exists("library/\(record.id.uuidString)/Working/.draft-1"))
        XCTAssertFalse(exists("library/\(record.id.uuidString)/.draft-2"))
    }

    func testStorageCountsSharedFilesOnce() throws {
        var record = try library.importDocument(at: file("A.pdf", "%PDF-1.7 ten"))
        XCTAssertEqual(library.storageUsed(by: record), 12)
        try VersionStore(copy: library.copy(of: record)).create(label: "First")
        record.editedAt = Date()
        XCTAssertEqual(library.storageUsed(by: record), 36)
    }

    func testSearchAndOrder() {
        func record(_ title: String, _ added: TimeInterval, opened: TimeInterval? = nil) -> DocumentRecord {
            var record = DocumentRecord(id: UUID(), title: title, addedAt: Date(timeIntervalSince1970: added))
            record.openedAt = opened.map { Date(timeIntervalSince1970: $0) }
            return record
        }
        let records = [record("Résumé Müller", 1), record("Lease", 2, opened: 9), record("Lease, signed", 5)]
        XCTAssertEqual(records.shelf.map(\.title), ["Lease", "Lease, signed", "Résumé Müller"])
        XCTAssertEqual(records.matching("muller resume").map(\.title), ["Résumé Müller"])
        XCTAssertEqual(records.matching(" LEASE sig").map(\.title), ["Lease, signed"])
        XCTAssertEqual(records.matching("  ").count, 3)
        XCTAssertEqual(records.matching("nothing").count, 0)
    }

    func testExportNames() throws {
        XCTAssertEqual(LibraryStore.exportName("Lease 2026/27: final"), "Lease 2026-27- final.pdf")
        XCTAssertEqual(LibraryStore.exportName("Report.PDF"), "Report.pdf")
        XCTAssertEqual(LibraryStore.exportName(" ../ "), "-.pdf")
        XCTAssertEqual(LibraryStore.exportName("  "), "Untitled.pdf")
        XCTAssertLessThan(LibraryStore.exportName(String(repeating: "é", count: 300)).utf8.count, 256)
        let record = try library.importDocument(at: file("A.pdf"))
        let exported = try library.exportCopy(of: record, named: "Signed lease", in: folder.appendingPathComponent("export"))
        XCTAssertEqual(exported.lastPathComponent, "Signed lease.pdf")
        XCTAssertEqual(try Data(contentsOf: exported), Data("%PDF-1.7 text".utf8))
    }
}

final class VersionStoreTests: TemporaryFolderTestCase {
    private var store: VersionStore!
    private let start = Date(timeIntervalSince1970: 1_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        try write("%PDF- original", to: "A.pdf")
        let copy = try WorkingCopyStore(root: folder.appendingPathComponent("library")).importDocument(at: folder.appendingPathComponent("A.pdf"))
        store = VersionStore(copy: copy)
    }

    private func working() throws -> String { String(decoding: try Data(contentsOf: store.copy.working), as: UTF8.self) }

    private func commit(_ text: String, at seconds: TimeInterval) throws {
        try write(text, to: "edited.pdf")
        try store.commit(fileAt: folder.appendingPathComponent("edited.pdf"), label: "Before \(text)", now: start.addingTimeInterval(seconds))
    }

    func testEveryStateCanComeBack() throws {
        try commit("%PDF- one", at: 1)
        try commit("%PDF- two", at: 2)
        XCTAssertEqual(try working(), "%PDF- two")
        let versions = store.list()
        XCTAssertEqual(versions.map(\.label), ["Before %PDF- two", "Before %PDF- one"])

        try store.restore(versions[1], now: start.addingTimeInterval(3))
        XCTAssertEqual(try working(), "%PDF- original")
        XCTAssertEqual(store.list().first?.label, "Before restoring")
        try store.restore(store.list()[0], now: start.addingTimeInterval(4))
        XCTAssertEqual(try working(), "%PDF- two")

        try store.restoreOriginal(now: start.addingTimeInterval(5))
        XCTAssertEqual(try working(), "%PDF- original")
        XCTAssertEqual(try Data(contentsOf: store.copy.original), Data("%PDF- original".utf8))
    }

    func testRefusesAFileThatIsNotAPDF() throws {
        try write("", to: "empty.pdf")
        XCTAssertThrowsError(try store.commit(fileAt: folder.appendingPathComponent("empty.pdf"), label: "Edit"))
        XCTAssertEqual(try working(), "%PDF- original")
        XCTAssertEqual(store.list(), [])
    }

    func testDamagedVersionsAreNotRestored() throws {
        try commit("%PDF- one", at: 1)
        let version = store.list()[0]
        try Data().write(to: store.file(of: version))
        XCTAssertThrowsError(try store.restore(version))
        XCTAssertEqual(try working(), "%PDF- one")
    }

    func testUnchangedFilesMakeNoNewVersion() throws {
        let first = try store.create(label: "First")
        XCTAssertEqual(try store.create(label: "Again"), first)
        XCTAssertEqual(store.list().count, 1)
    }

    func testLimits() throws {
        store.limits = VersionLimits(count: 3, bytes: 1_000)
        for index in 0..<6 { try commit("%PDF- \(index)", at: TimeInterval(index)) }
        XCTAssertEqual(store.list().map(\.label), ["Before %PDF- 5", "Before %PDF- 4", "Before %PDF- 3"])

        // The oldest version is being restored while the store is full.
        let oldest = store.list()[2]
        try store.restore(oldest, now: start.addingTimeInterval(9))
        XCTAssertEqual(try working(), "%PDF- 2")

        store.limits = VersionLimits(count: 10, bytes: 1)
        try commit("%PDF- last", at: 10)
        XCTAssertEqual(store.list().map(\.label), ["Before %PDF- last"], "the newest version always stays")
        let files = try FileManager.default.contentsOfDirectory(atPath: store.copy.folder.appendingPathComponent("Versions").path)
        XCTAssertEqual(files.count, 3, "the version, its description and the journal")
    }

    func testOrderHoldsWhenTheClockGoesBack() throws {
        try commit("%PDF- one", at: 100)
        try commit("%PDF- two", at: 1)
        XCTAssertEqual(store.list().map(\.label), ["Before %PDF- two", "Before %PDF- one"])
    }

    func testIncompleteVersionsAreIgnoredAndCleared() throws {
        try commit("%PDF- one", at: 1)
        let orphan = store.copy.folder.appendingPathComponent("Versions/\(UUID().uuidString).pdf")
        try Data("%PDF-".utf8).write(to: orphan)
        XCTAssertEqual(store.list().count, 1)
        try commit("%PDF- two", at: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(store.list().count, 2)
    }
}
