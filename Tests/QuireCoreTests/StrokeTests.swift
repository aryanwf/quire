import XCTest
@testable import QuireCore

final class StrokeTests: XCTestCase {
    private let page = CGSize(width: 595, height: 842)

    private func stroke(_ rect: CGRect) -> Stroke { Stroke(points: [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY)]) }

    /// Strokes as (area, start, end). Returns how many each mark got.
    private func group(_ strokes: [(CGRect, Double, Double)], style: (Int) -> PenStyle = { _ in PenStyle() }, page: (Int) -> Int = { _ in 0 }) -> [Int] {
        var marks: [Mark] = [], last: StrokeGrouping?
        for (index, (area, start, end)) in strokes.enumerated() {
            let (change, group) = StrokeGrouping.change(
                adding: stroke(area), from: start, to: end, style: style(index), page: page(index), pageSize: self.page, after: last, marks: marks
            )
            XCTAssertTrue(change.apply(to: &marks))
            last = group
        }
        return marks.map(\.strokes.count)
    }

    private func letter(_ x: Double, _ y: Double = 100, width: Double = 8, height: Double = 14) -> CGRect { CGRect(x: x, y: y, width: width, height: height) }

    func testTheLettersOfAWordAreOneMark() {
        XCTAssertEqual(group([(letter(100), 0, 0.3), (letter(111), 0.5, 0.8), (letter(122), 1, 1.4), (letter(126, 94, width: 1, height: 1), 1.6, 1.6)]), [4])
        XCTAssertEqual(group([(letter(100), 0, 0.3), (letter(122), 0.6, 0.9)]), [1, 1], "the next word is further away")
        XCTAssertEqual(group([(letter(100), 0, 0.3), (letter(100, 130), 0.6, 0.9)]), [1, 1], "the next line, too")
        XCTAssertEqual(group([(letter(100), 0, 0.3), (letter(111), 1.6, 1.9)]), [1, 1], "a pause ends a word")
        XCTAssertEqual(group([(letter(100), 0, 2), (letter(111), 3.1, 4)]), [2], "the pause counts, not the writing")
        // Large letters stand further apart.
        XCTAssertEqual(group([(letter(100, width: 40, height: 60), 0, 0.3), (letter(165, width: 40, height: 60), 0.6, 0.9)]), [2])
        XCTAssertEqual(group([(letter(100, width: 1, height: 1), 0, 0), (letter(105, width: 1, height: 1), 0.3, 0.3), (letter(110, width: 1, height: 1), 0.6, 0.6)]), [3], "three dots")
    }

    func testAnotherPenOrPageStartsAMark() {
        let two = [(letter(100), 0.0, 0.3), (letter(111), 0.5, 0.8)]
        XCTAssertEqual(group(two, style: { PenStyle(color: UInt32($0)) }), [1, 1])
        XCTAssertEqual(group(two, style: { PenStyle(width: 1 + Double($0)) }), [1, 1])
        XCTAssertEqual(group(two, page: { $0 }), [1, 1])
        XCTAssertEqual(group((0..<100).map { (letter(100), Double($0), Double($0) + 0.5) }), [80, 20], "a mark doesn't grow forever")
    }

    func testAMarkThatIsGoneGetsNoStroke() {
        let first = StrokeGrouping.change(adding: stroke(letter(100)), from: 0, to: 1, style: PenStyle(), page: 0, pageSize: page, after: nil, marks: [])
        let second = StrokeGrouping.change(adding: stroke(letter(111)), from: 1.2, to: 2, style: PenStyle(), page: 0, pageSize: page, after: first.group, marks: [])
        guard case .add = second.change.actions[0] else { return XCTFail("It was undone") }
    }

    // MARK: Thinning

    private func curve(_ count: Int) -> Stroke {
        Stroke(points: (0..<count).map { step in
            let t = Double(step) / Double(count - 1) * 4 * .pi
            return CGPoint(x: 100 + 10 * t + 6 * sin(2 * t), y: 200 + 15 * sin(t))
        })
    }

    func testThinningCantBeSeen() {
        let full = curve(600), thin = StrokeThinning.thinned(full, width: 1.5)
        XCTAssertLessThan(thin.points.count, 120)
        for point in full.points {
            XCTAssertLessThan(MarkGeometry.distance(point, toLine: thin.points), StrokeThinning.tolerance + 0.01)
        }
        XCTAssertEqual(StrokeThinning.thinned(thin, width: 1.5), thin, "the second time changes nothing")
    }

    func testThinningKeepsWhatMatters() {
        let line = StrokeThinning.thinned(Stroke(points: (0...100).map { CGPoint(x: Double($0), y: 0) }), width: 1)
        XCTAssertEqual(line.points.first, .zero)
        XCTAssertEqual(line.points.last, CGPoint(x: 100, y: 0))
        XCTAssertLessThan(line.points.count, 20)
        for (first, second) in zip(line.points, line.points.dropFirst()) { XCTAssertLessThanOrEqual(second.x - first.x, StrokeThinning.longestGap) }
        let loop = [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 10, y: 10), CGPoint(x: 0, y: 0)]
        XCTAssertEqual(StrokeThinning.thinned(Stroke(points: loop), width: 1).points.count, 5 - 1, "it ends where it began")
        XCTAssertEqual(StrokeThinning.thinned(Stroke(points: [CGPoint(x: 1, y: 1), CGPoint(x: 1, y: 1), CGPoint(x: 1, y: 1)]), width: 1).points, [CGPoint(x: 1, y: 1)], "a dot")
        XCTAssertEqual(StrokeThinning.thinned(Stroke(points: [CGPoint(x: Double.nan, y: 1), CGPoint(x: 1, y: 1)]), width: 1).points, [CGPoint(x: 1, y: 1)])
        XCTAssertEqual(StrokeThinning.thinned(Stroke(points: []), width: 1).points, [])
        let pressed = Stroke(points: (0...10).map { CGPoint(x: Double($0), y: 0) }, forces: (0...10).map { $0 == 5 ? 1 : 0.2 })
        let thin = StrokeThinning.thinned(pressed, width: 3)
        XCTAssertTrue(thin.points.contains(CGPoint(x: 5, y: 0)), "pressing is part of the stroke")
        XCTAssertEqual(thin.forces?.count, thin.points.count)
    }

    func testThinningALongStrokeIsQuick() {
        let start = Date()
        _ = StrokeThinning.thinned(curve(20_000), width: 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    // MARK: The eraser

    private let marks = [
        Mark(id: "a", kind: .ink, strokes: [
            Stroke(points: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)]), Stroke(points: [CGPoint(x: 0, y: 50), CGPoint(x: 100, y: 50)])
        ], width: 4),
        Mark(id: "b", kind: .ink, strokes: [Stroke(points: [CGPoint(x: 50, y: 20)])], width: 2),
        Mark(id: "h", kind: .highlight, points: CGRect(x: 0, y: 0, width: 100, height: 50).corners)
    ]

    private func erase(_ from: CGPoint, _ to: CGPoint, radius: Double = 5) -> StrokeEraser {
        var eraser = StrokeEraser()
        eraser.move(from: from, to: to, radius: radius, over: marks)
        return eraser
    }

    func testTheEraserTouchesWhatItLooksLike() {
        XCTAssertEqual(erase(CGPoint(x: 50, y: 6.9), CGPoint(x: 50, y: 6.9)).touched, ["a": [0]], "half the line's width counts")
        XCTAssertEqual(erase(CGPoint(x: 50, y: 7.1), CGPoint(x: 50, y: 7.1)).touched, [:])
        XCTAssertEqual(erase(CGPoint(x: 55.9, y: 20), CGPoint(x: 55.9, y: 20)).touched, ["b": [0]])
        XCTAssertEqual(erase(CGPoint(x: 80, y: -30), CGPoint(x: 80, y: 90)).touched, ["a": [0, 1]], "a quick move crosses lines between two points")
        XCTAssertEqual(erase(CGPoint(x: 108, y: -6), CGPoint(x: 120, y: -20)).touched, [:], "the corner of the box isn't the line")
    }

    func testOneWipeIsOneChange() throws {
        var eraser = erase(CGPoint(x: 50, y: -10), CGPoint(x: 50, y: 30))
        XCTAssertEqual(eraser.touched, ["a": [0], "b": [0]])
        XCTAssertFalse(eraser.move(from: CGPoint(x: 50, y: 0), to: CGPoint(x: 51, y: 0), radius: 5, over: marks))
        let change = try XCTUnwrap(eraser.change(of: marks, page: 3))
        XCTAssertEqual(MarkChange.describe([change]), "2 pen strokes erased")
        var left = marks
        XCTAssertTrue(change.apply(to: &left))
        XCTAssertEqual(left.map(\.id), ["a", "h"], "a mark without strokes is gone")
        XCTAssertEqual(left[0].strokes, [marks[0].strokes[1]])
        XCTAssertNil(eraser.remaining(of: marks[1]))
        XCTAssertNil(StrokeEraser().change(of: marks, page: 0))
    }
}
