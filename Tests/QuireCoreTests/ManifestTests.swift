import XCTest
@testable import QuireCore

final class ManifestTests: TemporaryFolderTestCase {
    private func decode(_ json: String) throws -> UpdateManifest {
        try JSONDecoder().decode(UpdateManifest.self, from: Data(json.utf8))
    }

    func testMinimalManifest() throws {
        let digest = String(repeating: "AB", count: 32)
        let manifest = try decode(#"{"version":"1.2.0","build":7,"size":123,"sha256":"\#(digest)","unknown":true}"#)
        XCTAssertEqual(manifest.displayVersion, "1.2.0 (7)")
        XCTAssertEqual(manifest.sha256, digest.lowercased())
        XCTAssertTrue(manifest.isValidChecksum)
    }

    func testNumbersMayBeStrings() throws {
        let manifest = try decode(#"{"version":"1.2.0","build":"7","size":"5000000000","sha256":"x"}"#)
        XCTAssertEqual(manifest.build, 7)
        XCTAssertEqual(manifest.size, 5_000_000_000)
    }

    func testMissingOrWrongFieldsAreRejected() {
        for json in [
            "",
            "<html>Not Found</html>",
            #"{"build":7,"size":1,"sha256":"x"}"#,
            #"{"version":"1","size":1,"sha256":"x"}"#,
            #"{"version":"1","build":7,"sha256":"x"}"#,
            #"{"version":"1","build":7,"size":1}"#,
            #"{"version":"1","build":"seven","size":1,"sha256":"x"}"#
        ] {
            XCTAssertThrowsError(try decode(json), json)
        }
    }

    func testChecksumFormat() throws {
        for bad in ["", "abc", String(repeating: "g", count: 64), String(repeating: "a", count: 63), String(repeating: "１", count: 64)] {
            XCTAssertFalse(try decode(#"{"version":"1","build":7,"size":1,"sha256":"\#(bad)"}"#).isValidChecksum, bad)
        }
    }

    func testFileChecksum() throws {
        try write("abc", to: "abc")
        let small = try FileHasher.sizeAndSHA256(of: folder.appendingPathComponent("abc"))
        XCTAssertEqual(small.size, 3)
        XCTAssertEqual(small.sha256, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        // The FIPS 180 test vector of a million "a"s, twice over the chunk boundary.
        try writeData(Data(repeating: 0x61, count: 1_000_000), to: "million")
        XCTAssertEqual(
            try FileHasher.sizeAndSHA256(of: folder.appendingPathComponent("million")).sha256,
            "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        )
        XCTAssertThrowsError(try FileHasher.sizeAndSHA256(of: folder.appendingPathComponent("missing")))
    }
}
