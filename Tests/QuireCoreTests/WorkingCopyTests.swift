import XCTest
@testable import QuireCore

final class WorkingCopyTests: TemporaryFolderTestCase {
    private var store: WorkingCopyStore { WorkingCopyStore(root: folder.appendingPathComponent("store")) }

    func testEditsNeverReachTheOriginals() throws {
        try write("%PDF-1.7 contract", to: "picked/Contract.pdf")
        let picked = folder.appendingPathComponent("picked/Contract.pdf")
        let copy = try store.importDocument(at: picked)
        XCTAssertEqual(copy.fileName, "Contract.pdf")
        try Data("%PDF-1.7 changed".utf8).write(to: copy.working)
        XCTAssertEqual(try Data(contentsOf: picked), Data("%PDF-1.7 contract".utf8))
        XCTAssertEqual(try Data(contentsOf: copy.original), Data("%PDF-1.7 contract".utf8))
        XCTAssertEqual(store.workingCopy(id: copy.id), copy)
        let mode = try FileManager.default.attributesOfItem(atPath: copy.original.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode, 0o444)
    }

    func testStoresAnythingReadableAndRefusesNothingElse() throws {
        try write("PK not a pdf", to: "fake.pdf")
        let copy = try store.importDocument(at: folder.appendingPathComponent("fake.pdf"))
        XCTAssertEqual(try Data(contentsOf: copy.original), Data("PK not a pdf".utf8))
        XCTAssertThrowsError(try store.importDocument(at: folder.appendingPathComponent("missing.pdf")))
        XCTAssertEqual(store.storedIDs(), [copy.id])
    }

    func testMakesAMissingWorkingCopyAgain() throws {
        try write("%PDF-1.7 contract", to: "Contract.pdf")
        let copy = try store.importDocument(at: folder.appendingPathComponent("Contract.pdf"))
        try FileManager.default.removeItem(at: copy.working.deletingLastPathComponent())
        XCTAssertEqual(store.workingCopy(id: copy.id), copy)
        try Data("%PDF-1.7 changed".utf8).write(to: copy.working)
        XCTAssertEqual(try Data(contentsOf: copy.original), Data("%PDF-1.7 contract".utf8))
    }
}

final class ContrastTests: XCTestCase {
    private func luminance(_ hex: UInt32) -> Double {
        let parts = [16, 8, 0].map { shift -> Double in
            let value = Double((hex >> UInt32(shift)) & 0xFF) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]
    }

    private func contrast(_ first: UInt32, _ second: UInt32) -> Double {
        let values = [luminance(first), luminance(second)].sorted()
        return (values[1] + 0.05) / (values[0] + 0.05)
    }

    func testTextIsReadable() {
        for background in [Palette.paper, Palette.surfaceLight] {
            for text in [Palette.ink, Palette.oxblood, Palette.stoneTextLight] {
                XCTAssertGreaterThanOrEqual(contrast(text, background), 4.5)
            }
        }
        for background in [Palette.ink, Palette.surfaceDark] {
            for text in [Palette.paper, Palette.oxbloodDark, Palette.stoneTextDark] {
                XCTAssertGreaterThanOrEqual(contrast(text, background), 4.5)
            }
        }
        XCTAssertGreaterThanOrEqual(contrast(Palette.oxbloodDark, Palette.ink), 7)
        XCTAssertGreaterThanOrEqual(contrast(Palette.paper, Palette.oxbloodFillDark), 7)
        XCTAssertGreaterThanOrEqual(contrast(Palette.stone, Palette.paper), 3, "large text only")
    }
}
