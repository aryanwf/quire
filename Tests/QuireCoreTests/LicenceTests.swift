import XCTest
@testable import QuireCore

final class LicenceTests: TemporaryFolderTestCase {
    func testListsFontsAndEverythingLinkedIn() throws {
        let rule = String(repeating: "=", count: 72)
        try write("font terms", to: "OFL-InstrumentSerif.txt")
        try write("unrelated", to: "notes.txt")
        try write("Contents\n  zlib\n\n\(rule)\nzlib\n\(rule)\n\nfirst\n\nsecond\n\n\(rule)\nPart of PDFium: agg\n\(rule)\n\nthird\n\(String(rule.dropLast(4)))\n", to: "ThirdPartyLicences.txt")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let licences = LicenceList.read(files)
        XCTAssertEqual(licences.map(\.name), ["Instrument Serif", "Part of PDFium: agg", "zlib"])
        XCTAssertEqual(licences.last?.text, "first\n\nsecond")
        XCTAssertTrue(licences[1].text.hasPrefix("third"))
    }

    func testNothingIsLeftOutOfAnUnexpectedFile() {
        XCTAssertEqual(LicenceList.split("terms"), [Licence(name: "Third-party software", text: "terms")])
    }
}
