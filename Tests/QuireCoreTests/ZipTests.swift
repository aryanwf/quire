import XCTest
@testable import QuireCore

final class ZipTests: TemporaryFolderTestCase {
    private typealias Entry = ZipBuilder.Entry
    private let binary = Entry(path: "Payload/App.app/App", contents: Data("binary".utf8), mode: 0o100755)

    private func extract(_ entries: [ZipBuilder.Entry]) throws -> URL {
        try extract(ZipBuilder.archive(entries))
    }

    private func extract(_ data: Data) throws -> URL {
        try writeData(data, to: "app.ipa")
        return try IPAExtractor.extractApp(from: folder.appendingPathComponent("app.ipa"), to: folder.appendingPathComponent("out"), log: log)
    }

    private func assertRefused(_ entries: [ZipBuilder.Entry], file: StaticString = #filePath, line: UInt = #line) {
        assertUpdateError(try extract(entries), { if case .unzip = $0 { return true } else { return false } }, file: file, line: line)
    }

    func testExtractsAnApp() throws {
        var random = SystemRandomNumberGenerator()
        let noise = Data((0..<3_000_000).map { _ in UInt8.random(in: 0...255, using: &random) })
        let zeros = Data(count: 5_000_000)
        let app = try extract([
            Entry(path: "Payload/", contents: Data(), mode: 0o040755, deflated: false),
            Entry(path: "Payload/App.app/", contents: Data(), mode: 0o040755, deflated: false),
            binary,
            Entry(path: "Payload/App.app/noise", contents: noise),
            Entry(path: "Payload/App.app/zeros", contents: zeros),
            Entry(path: "Payload/App.app/stored", contents: Data("stored".utf8), deflated: false),
            Entry(path: "Payload/App.app/empty", contents: Data()),
            Entry(path: "Payload/App.app/F.framework/F", contents: Data("Versions/F".utf8), mode: 0o120777),
            Entry(path: "iTunesMetadata.plist", contents: Data("ignored".utf8))
        ])
        XCTAssertEqual(app.lastPathComponent, "App.app")
        XCTAssertEqual(try Data(contentsOf: app.appendingPathComponent("noise")), noise)
        XCTAssertEqual(try Data(contentsOf: app.appendingPathComponent("zeros")), zeros)
        XCTAssertEqual(try Data(contentsOf: app.appendingPathComponent("empty")), Data())
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: app.appendingPathComponent("F.framework/F").path), "Versions/F")
        XCTAssertFalse(exists("out/iTunesMetadata.plist"))
        let mode = { (name: String) in
            try FileManager.default.attributesOfItem(atPath: app.appendingPathComponent(name).path)[.posixPermissions] as? NSNumber
        }
        XCTAssertEqual(try mode("App"), 0o755)
        XCTAssertEqual(try mode("stored"), 0o644)
    }

    func testRefusesPathsThatLeaveTheFolder() {
        for path in ["../evil", "/evil", "Payload/App.app/../../evil", "Payload\\..\\evil", "Payload/App.app/..", "Payload/App.app/a\0b"] {
            assertRefused([binary, Entry(path: path, contents: Data("x".utf8))])
        }
        XCTAssertFalse(exists("evil"))
        XCTAssertFalse(exists("out"), "nothing may be written before the whole archive was checked")
    }

    func testRefusesLinksThatLeaveTheApp() {
        for target in ["/etc", "..", "../../..", "a/../../..", "../Other.app", ""] {
            assertRefused([binary, Entry(path: "Payload/App.app/link", contents: Data(target.utf8), mode: 0o120777)])
        }
    }

    func testRefusesWritingThroughALink() {
        let link = Entry(path: "Payload/App.app/link", contents: Data("Folder".utf8), mode: 0o120777)
        let below = Entry(path: "Payload/App.app/link/file", contents: Data("x".utf8))
        assertRefused([binary, link, below])
        assertRefused([binary, below, link])
    }

    func testRefusesAnythingButOneApp() {
        assertRefused([Entry(path: "readme", contents: Data("x".utf8))])
        assertRefused([binary, Entry(path: "Payload/Second.app/Second", contents: Data("x".utf8))])
    }

    func testRefusesDamagedArchives() throws {
        var wrongChecksum = binary
        wrongChecksum.crc = 1
        assertRefused([wrongChecksum])
        var encrypted = binary
        encrypted.flags = 1
        assertRefused([encrypted])

        let good = ZipBuilder.archive([binary])
        for length in [0, 10, good.count / 2, good.count - 1] {
            XCTAssertThrowsError(try extract(good.prefix(length)))
        }
        // Any single damaged byte must give an error or the same app, never a crash.
        for index in good.indices {
            var damaged = good
            damaged[index] ^= 0xFF
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("out"))
            if let app = try? extract(damaged), let data = try? Data(contentsOf: app.appendingPathComponent("App")) {
                XCTAssertEqual(data, binary.contents, "byte \(index)")
            }
        }
    }
}
