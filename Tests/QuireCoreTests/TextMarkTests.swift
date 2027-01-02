import XCTest
@testable import QuireCore

final class TextMarkTests: XCTestCase {
    private let size = CGSize(width: 600, height: 800)
    private let yellow = TextMarks.Style(color: 0xFFEE00), green = TextMarks.Style(color: 0x00FF00)

    /// Areas in points.
    private func selection(_ areas: [CGRect], text: String = "autumn meeting") -> PageSelection {
        PageSelection(page: 2, text: text, areas: areas.map { CGRect(x: $0.minX / 600, y: $0.minY / 800, width: $0.width / 600, height: $0.height / 800) }, canCopy: true)
    }

    private func line(_ y: Double, _ from: Double, _ to: Double, height: Double = 12) -> CGRect { CGRect(x: from, y: y, width: to - from, height: height) }

    private func boxes(_ marks: [Mark]) -> [CGRect] {
        marks.flatMap(\.quads).map { CGRect(around: $0) }.map { CGRect(x: $0.minX.rounded(), y: $0.minY.rounded(), width: $0.width.rounded(), height: $0.height.rounded()) }
            .sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
    }

    private func mark(_ areas: [CGRect], _ style: TextMarks.Style, in marks: inout [Mark], file: StaticString = #filePath, line: UInt = #line) throws -> Bool {
        let offer = try XCTUnwrap(TextMarks.offer(style, for: selection(areas), pageSize: size, marks: marks.map { PageMark(mark: $0) }), file: file, line: line)
        XCTAssertEqual(offer.change.page, 2)
        XCTAssertEqual(offer.isRemoval, TextMarks.isMarked(style, selection(areas), pageSize: size, marks: marks.map { PageMark(mark: $0) }), file: file, line: line)
        XCTAssertTrue(offer.change.apply(to: &marks), file: file, line: line)
        // Nothing may be twice as dark.
        let all = self.boxes(marks)
        for (index, first) in all.enumerated() { for second in all.dropFirst(index + 1) { XCTAssertLessThan(first.intersection(second).area, 2, file: file, line: line) } }
        return offer.isRemoval
    }

    func testLinesAreEvenAndInOnePiece() {
        let corners = TextMarks.corners(of: selection([line(100, 50, 100), line(99, 104, 200, height: 15), line(113, 50, 300), line(126, 50, 80)]), pageSize: size)
        let boxes = stride(from: 0, to: corners.count, by: 4).map { CGRect(around: corners[$0..<$0 + 4]) }
        XCTAssertEqual(boxes.count, 3, "words on one line are joined")
        XCTAssertEqual(boxes[0].minX, 50, accuracy: 0.01)
        XCTAssertEqual(boxes[0].maxX, 200, accuracy: 0.01)
        for box in boxes { XCTAssertEqual(box.height, 12, accuracy: 1.5) }
        for (upper, lower) in zip(boxes, boxes.dropFirst()) { XCTAssertLessThanOrEqual(upper.maxY, lower.minY + 0.001) }
        XCTAssertEqual(corners[0].y, corners[1].y, accuracy: 0.001)
        XCTAssertLessThan(corners[0].y, corners[3].y, "the top comes first")
    }

    func testColumnsStayApart() {
        XCTAssertEqual(TextMarks.corners(of: selection([line(100, 50, 250), line(100, 300, 500)]), pageSize: size).count, 8)
        XCTAssertEqual(TextMarks.corners(of: selection([]), pageSize: size), [])
        XCTAssertNil(TextMarks.offer(yellow, for: selection([]), pageSize: size, marks: []))
    }

    func testTurnedText() {
        // The text runs down the page, so its top is on the right.
        let corners = TextMarks.corners(of: selection([CGRect(x: 100, y: 50, width: 12, height: 200)]), pageSize: size, turn: 90)
        let expected = [CGPoint(x: 112, y: 50), CGPoint(x: 112, y: 250), CGPoint(x: 100, y: 250), CGPoint(x: 100, y: 50)]
        for (corner, place) in zip(corners, expected) { XCTAssertLessThan(MarkGeometry.distance(corner, place), 0.001) }
    }

    func testTheSameWordsAgainTakeItAway() throws {
        var marks: [Mark] = []
        let words = [line(100, 50, 200), line(116, 50, 120)]
        XCTAssertFalse(try mark(words, yellow, in: &marks))
        XCTAssertTrue(marks[0].multiplies)
        XCTAssertTrue(try mark(words, yellow, in: &marks))
        XCTAssertEqual(marks, [])
    }

    func testAPartOfAHighlightCanBeTakenAway() throws {
        var marks: [Mark] = []
        _ = try mark([line(100, 50, 200)], yellow, in: &marks)
        XCTAssertTrue(try mark([line(100, 100, 150)], yellow, in: &marks))
        XCTAssertEqual(boxes(marks), [line(100, 50, 100), line(100, 150, 200)])
        XCTAssertEqual(marks.count, 1)
    }

    func testMoreWordsInTheSameColourBecomeOne() throws {
        var marks: [Mark] = []
        _ = try mark([line(100, 50, 200)], yellow, in: &marks)
        XCTAssertFalse(try mark([line(100, 150, 300)], yellow, in: &marks))
        XCTAssertEqual(marks.count, 1)
        XCTAssertEqual(boxes(marks), [line(100, 50, 300)])
    }

    func testAnotherColourTakesThePlace() throws {
        var marks: [Mark] = []
        _ = try mark([line(100, 50, 200), line(116, 50, 200)], yellow, in: &marks)
        XCTAssertFalse(try mark([line(100, 100, 200)], green, in: &marks))
        XCTAssertEqual(marks.map(\.color), [0xFFEE00, 0x00FF00])
        XCTAssertEqual(boxes([marks[0]]), [line(100, 50, 100), line(116, 50, 200)])
        XCTAssertFalse(try mark([line(100, 50, 200), line(116, 50, 200)], green, in: &marks))
        XCTAssertEqual(marks.map(\.color), [0x00FF00])
    }

    func testOtherKindsAndLockedMarksStay() throws {
        var marks: [Mark] = []
        _ = try mark([line(100, 50, 200)], yellow, in: &marks)
        let underline = TextMarks.Style(kind: .underline, color: 0xFFEE00)
        let offer = try XCTUnwrap(TextMarks.offer(underline, for: selection([line(100, 50, 200)]), pageSize: size, marks: marks.map { PageMark(mark: $0) }))
        XCTAssertEqual(offer.change.actions.count, 1)
        let locked = marks.map { PageMark(mark: $0, abilities: []) }
        XCTAssertEqual(TextMarks.offer(green, for: selection([line(100, 50, 200)]), pageSize: size, marks: locked)?.change.actions.count, 1)
        XCTAssertFalse(TextMarks.isMarked(yellow, selection([line(100, 50, 200)]), pageSize: size, marks: locked))
        // A comment isn't lost when its highlight grows.
        marks[0].text = "Really?"
        _ = try mark([line(100, 150, 300)], yellow, in: &marks)
        XCTAssertEqual(marks.map(\.text), ["Really?", nil])
    }

    func testRandomSelectionsNeverOverlap() throws {
        var random = SeededRandom(seed: 9), marks: [Mark] = []
        for _ in 0..<400 {
            let first = Int.random(in: 0..<10, using: &random), count = Int.random(in: 1...4, using: &random)
            let areas = (first..<first + count).map { row -> CGRect in
                let from = Double(Int.random(in: 0..<50, using: &random)) * 10
                return line(100 + Double(row) * 14, from, from + Double(Int.random(in: 1...10, using: &random)) * 10)
            }
            _ = try mark(areas, Bool.random(using: &random) ? yellow : green, in: &marks)
        }
    }
}

private extension CGRect {
    var area: Double { isNull ? 0 : width * height }
}
