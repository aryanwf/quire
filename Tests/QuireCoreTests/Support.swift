import Foundation
import XCTest
#if canImport(zlib)
import zlib
#else
import CZlib
#endif
@testable import QuireCore

let bundleID = "com.example.reader"
let testFeed = UpdateFeed(owner: "someone", repo: "app", tag: "latest", ipaAssetName: "App.ipa", isPublic: true)

class TemporaryFolderTestCase: XCTestCase {
    var folder: URL!
    let log = UpdateLog()

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tests-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    func write(_ text: String, to path: String) throws {
        try writeData(Data(text.utf8), to: path)
    }

    func writeData(_ data: Data, to path: String) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func writePlist(_ plist: [String: Any], to path: String) throws {
        try writeData(PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0), to: path)
    }

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(path).path)
    }

    /// Every file below `path` with its contents.
    func snapshot(_ path: String) throws -> [String: Data] {
        let root = folder.appendingPathComponent(path)
        var result: [String: Data] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: root.path) {
            let url = root.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            result[name] = isDirectory.boolValue ? Data() : try Data(contentsOf: url)
        }
        return result
    }

    func assertUpdateError(_ body: @autoclosure () throws -> Any, _ check: (UpdateError) -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            guard let error = error as? UpdateError, check(error) else {
                return XCTFail("Unexpected error: \(error)", file: file, line: line)
            }
        }
    }
}

func manifest(version: String = "2.0.0", build: Int = 20, bundleID id: String? = bundleID) throws -> UpdateManifest {
    var object: [String: Any] = ["version": version, "build": build, "size": 1, "sha256": String(repeating: "a", count: 64)]
    object["bundleID"] = id
    return try JSONDecoder().decode(UpdateManifest.self, from: JSONSerialization.data(withJSONObject: object))
}

/// Writes ZIP files, including malformed ones no normal tool would produce.
struct ZipBuilder {
    struct Entry {
        var path: String
        var contents: Data
        var mode: UInt32 = 0o100644
        var deflated = true
        var crc: UInt32?
        var flags: UInt16 = 0
    }

    static func archive(_ entries: [Entry]) -> Data {
        var body = Data()
        var directory = Data()
        for entry in entries {
            let name = Data(entry.path.utf8)
            let payload = entry.deflated ? deflate(entry.contents) : entry.contents
            let crc = entry.crc ?? entry.contents.withUnsafeBytes { CRC32.update(0, $0) }
            let method: UInt16 = entry.deflated ? 8 : 0
            let offset = UInt32(body.count)
            let shared = le(entry.flags) + le(method) + le(UInt32(0)) + le(crc) + le(UInt32(payload.count)) + le(UInt32(entry.contents.count)) + le(UInt16(name.count)) + le(UInt16(0))
            body += le(UInt32(0x0403_4B50)) + le(UInt16(20)) + shared + name + payload
            directory += le(UInt32(0x0201_4B50)) + le(UInt16(3 << 8 | 20)) + le(UInt16(20)) + shared
            directory += le(UInt16(0)) + le(UInt16(0)) + le(UInt16(0)) + le(entry.mode << 16) + le(offset) + name
        }
        let count = le(UInt16(entries.count))
        return body + directory + le(UInt32(0x0605_4B50)) + le(UInt32(0)) + count + count
            + le(UInt32(directory.count)) + le(UInt32(body.count)) + le(UInt16(0))
    }

    private static func le<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private static func deflate(_ data: Data) -> Data {
        var stream = z_stream()
        deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        defer { deflateEnd(&stream) }
        var input = [UInt8](data)
        var output = [UInt8](repeating: 0, count: data.count + 1024)
        let count = input.withUnsafeMutableBufferPointer { source in
            output.withUnsafeMutableBufferPointer { target in
                stream.next_in = source.baseAddress
                stream.avail_in = uInt(source.count)
                stream.next_out = target.baseAddress
                stream.avail_out = uInt(target.count)
                zlibDeflate(&stream)
                return target.count - Int(stream.avail_out)
            }
        }
        return Data(output[..<count])
    }
}

private func zlibDeflate(_ stream: inout z_stream) {
    _ = deflate(&stream, Z_FINISH)
}
