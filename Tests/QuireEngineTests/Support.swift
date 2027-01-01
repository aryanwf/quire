import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

class EngineTestCase: XCTestCase {
    private(set) var folder: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("engine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// A copy of a file written by make_fixtures.py.
    func fixture(_ name: String) throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        let source = try XCTUnwrap(environment["QUIRE_FIXTURES"], "Set QUIRE_FIXTURES to the folder make_fixtures.py wrote to")
        let copy = folder.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: copy)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: source).appendingPathComponent(name), to: copy)
        return copy
    }

    /// The app's own fonts, by the start of their file names.
    func appFonts(_ prefixes: String...) throws -> FontLibrary {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Quire/Resources/Fonts")
        let fonts = folder.appendingPathComponent("fonts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fonts, withIntermediateDirectories: true)
        for file in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
        where prefixes.contains(where: file.lastPathComponent.hasPrefix) {
            try FileManager.default.copyItem(at: file, to: fonts.appendingPathComponent(file.lastPathComponent))
        }
        let imported = FontFolder(folder.appendingPathComponent("imported"), origin: .imported)
        return FontLibrary(imported: imported, others: [FontFolder(fonts, origin: .bundled)])
    }

    func open(_ name: String, fonts: FontLibrary? = nil) async throws -> QuireDocument {
        try await QuireEngine(fonts: fonts ?? appFonts()).openDocument(fixture(name))
    }

    func line(_ text: String, in document: QuireDocument, page: Int = 0) async throws -> EditableLine {
        let lines = try await document.page(page).lines
        return try XCTUnwrap(lines.first { $0.text == text }, "\(text) isn't among \(lines.map(\.text))")
    }

    func texts(_ document: QuireDocument, page: Int = 0) async throws -> [String] {
        try await document.page(page).lines.map(\.text)
    }

    func assertThrows<T>(
        _ expected: EngineError, _ work: () async throws -> T, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await work()
            XCTFail("Nothing was thrown", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? EngineError, expected, file: file, line: line)
        }
    }
}

extension CGImage {
    /// Red, green, blue and one unused byte per pixel, without padding.
    var pixels: [UInt8] {
        #if canImport(CoreGraphics)
        guard let data = dataProvider?.data as Data? else { return [] }
        let bytes = [UInt8](data)
        return (0..<height).flatMap { bytes[$0 * bytesPerRow..<$0 * bytesPerRow + width * 4] }
        #else
        return bytes
        #endif
    }

    var inkedPixels: Int {
        let pixels = pixels
        return stride(from: 0, to: pixels.count, by: 4).filter { pixels[$0] < 128 }.count
    }
}
