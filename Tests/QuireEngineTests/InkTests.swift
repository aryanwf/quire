import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

final class InkTests: XCTestCase {
    func testStrokesBecomeAShape() async throws {
        let wave = (0...60).map { InkPoint(x: 100 + Double($0) * 3, y: 200 + 30 * sin(Double($0) / 6), time: Double($0) / 60, force: nil) }
        let shape = try await InkMaker.shape(strokes: [wave, [], [InkPoint(x: 300, y: 250, time: 0, force: 0.5)]], nib: 4)
        // The box of the points, and room for the width of the line.
        XCTAssertEqual(shape.width, 200, accuracy: 10)
        XCTAssertEqual(shape.height, 80, accuracy: 10)
        XCTAssertGreaterThan(moves(shape), 1)
        XCTAssertEqual(try SignatureShape(encoded: shape.encoded()), shape)
    }

    func testTextBecomesAShape() async throws {
        let font = try font()
        let short = try await InkMaker.shape(text: "Ada", font: font), long = try await InkMaker.shape(text: "Ada Lovelace", font: font)
        XCTAssertGreaterThan(long.width / long.height, 2 * short.width / short.height)
        XCTAssertGreaterThanOrEqual(moves(short), 5, "Three letters, and a hole in each of them")
    }

    func testTextThatCannotBeWrittenWhole() async throws {
        let font = try font()
        await assertFails(.missingLetter("愛")) { try await InkMaker.shape(text: "Ada 愛", font: font) }
        await assertFails(.missingLetter("")) { try await InkMaker.shape(text: "Ada\0 Lovelace", font: font) }
        await assertFails(.nothingTyped) { try await InkMaker.shape(text: "", font: font) }
        await assertFails(.nothingTyped) { try await InkMaker.shape(text: "  ", font: font) }
        await assertFails(.internalError) { try await InkMaker.shape(text: "Ada", font: Data("no font".utf8)) }
        await assertFails(.internalError) { try await InkMaker.shape(text: "Ada", font: Data()) }
    }

    func testPhotoBecomesAShape() async throws {
        // Rows with unused bytes at their end, as in a picture from the camera.
        let width = 600, height = 300, stride = 640
        var rows = Data(repeating: 225, count: stride * height)
        for step in 0...4000 {
            let along = Double(step) / 4000, x = 100 + Int(400 * along), y = 150 + Int(60 * sin(along * 12))
            for down in -4...4 { for right in -4...4 where down * down + right * right <= 16 { rows[(y + down) * stride + x + right] = 30 } }
        }
        let photo = rows
        let shape = try await InkMaker.shape(photo: photo, width: width, height: height, bytesPerRow: stride)
        XCTAssertEqual(shape.width / shape.height, 409.0 / 129, accuracy: 0.25)
    }

    func testPhotoWithoutInkOrWithWrongSizes() async throws {
        let paper = Data(repeating: 225, count: 300 * 200)
        await assertFails(.nothingOnPhoto) { try await InkMaker.shape(photo: paper, width: 300, height: 200, bytesPerRow: 300) }
        for (width, height, stride) in [(300, 201, 300), (300, 200, 299), (0, 200, 300), (300, 0, 300), (-1, -1, -1), (Int.max, 2, Int.max)] {
            await assertFails(.internalError) { try await InkMaker.shape(photo: paper, width: width, height: height, bytesPerRow: stride) }
        }
    }

    func testNothingDrawn() async throws {
        await assertFails(.nothingDrawn) { try await InkMaker.shape(strokes: [], nib: 3) }
        await assertFails(.nothingDrawn) { try await InkMaker.shape(strokes: [[], []], nib: 3) }
        await assertFails(.internalError) { try await InkMaker.shape(strokes: [[InkPoint(x: .nan, y: 0, time: 0, force: nil)]], nib: 3) }
    }

    private func moves(_ shape: SignatureShape) -> Int {
        shape.steps.filter { if case .move = $0 { return true } else { return false } }.count
    }

    private func font() throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Quire/Resources/Fonts/InstrumentSerif-Regular.ttf"))
    }

    private func assertFails(_ expected: InkError, _ work: () async throws -> SignatureShape, line: UInt = #line) async {
        do {
            _ = try await work()
            XCTFail("Nothing was thrown", line: line)
        } catch {
            XCTAssertEqual(error as? InkError, expected, line: line)
        }
    }
}
