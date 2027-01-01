import XCTest
@testable import QuireCore

/// All in points of the screen.
final class StrokeCalmingTests: XCTestCase {
    private struct Dice: RandomNumberGenerator {
        var state: UInt64 = 7
        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
    }

    /// Points along straight pieces, as far apart as a finger goes between two reports.
    private func line(_ corners: [CGPoint], step: Double) -> [CGPoint] {
        var points = [corners[0]]
        for (from, to) in zip(corners, corners.dropFirst()) {
            let count = max(Int((MarkGeometry.distance(from, to) / step).rounded()), 1)
            points += (1...count).map { CGPoint(x: from.x + (to.x - from.x) * Double($0) / Double(count), y: from.y + (to.y - from.y) * Double($0) / Double(count)) }
        }
        return points
    }

    /// In steps of a third of a point, and off by up to half of one.
    private func reported(_ points: [CGPoint]) -> [CGPoint] {
        var dice = Dice()
        func step(_ value: Double) -> Double { ((value + Double.random(in: -0.35...0.35, using: &dice)) * 3).rounded() / 3 }
        return points.map { CGPoint(x: step($0.x), y: step($0.y)) }
    }

    private func roughness(_ points: [CGPoint], around line: [CGPoint]) -> Double {
        let inner = points.dropFirst(15).dropLast(15)
        return (inner.reduce(0) { $0 + pow(MarkGeometry.distance($1, toLine: line), 2) } / Double(inner.count)).squareRoot()
    }

    func testASlowDiagonalBecomesCalm() {
        let ends = [CGPoint(x: 10, y: 10), CGPoint(x: 90, y: 57)]
        for step in [0.2, 0.35, 0.5] {
            let noisy = reported(line(ends, step: step)), before = roughness(noisy, around: ends), after = roughness(StrokeCalming.calmed(noisy), around: ends)
            XCTAssertLessThan(after, before * 0.5, "step \(step): \(before) became \(after)")
        }
    }

    func testAQuickLineStaysAsItIs() {
        let noisy = reported(line([CGPoint(x: 0, y: 0), CGPoint(x: 300, y: 120)], step: 6))
        XCTAssertEqual(StrokeCalming.calmed(noisy), noisy)
    }

    func testEndsAndDotsStay() {
        let noisy = reported(line([CGPoint(x: 0, y: 0), CGPoint(x: 30, y: 9)], step: 0.3)), calm = StrokeCalming.calmed(noisy)
        XCTAssertEqual(calm.count, noisy.count)
        XCTAssertEqual(calm.first, noisy.first)
        XCTAssertEqual(calm.last, noisy.last)
        let dot = [CGPoint(x: 5, y: 5)]
        XCTAssertEqual(StrokeCalming.calmed(dot), dot)
        XCTAssertEqual(StrokeCalming.calmed(dot + dot + dot), dot + dot + dot)
        XCTAssertEqual(StrokeCalming.calmed([]), [])
    }

    func testCornersStaySharp() {
        for height in [10.0, 20, 40] {
            let corners = (0...6).map { CGPoint(x: Double($0) * height * 0.6, y: $0 % 2 == 0 ? 0 : height) }
            for step in [0.25, 0.5, 1.0, 2.0] {
                let calm = StrokeCalming.calmed(line(corners, step: step))
                for corner in corners { XCTAssertLessThan(MarkGeometry.distance(corner, toLine: calm), 0.5, "height \(height), step \(step)") }
            }
        }
    }

    func testSmallLettersKeepTheirShape() {
        func arc(_ x: Double, _ y: Double, _ radius: Double, _ from: Double, _ to: Double) -> [CGPoint] {
            stride(from: 0.0, through: 1, by: 0.02).map { part in
                let angle = (from + (to - from) * part) * .pi / 180
                return CGPoint(x: x + cos(angle) * radius, y: y + sin(angle) * radius)
            }
        }
        // An e, an n and a narrow loop, 12 points high.
        let letters = [
            line([CGPoint(x: 0, y: 6), CGPoint(x: 12, y: 6)], step: 0.3) + arc(6, 6, 6, 0, -320),
            line([CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 12), CGPoint(x: 0, y: 4)], step: 0.3) + arc(4, 4, 4, 180, 360) + line([CGPoint(x: 8, y: 4), CGPoint(x: 8, y: 12)], step: 0.3),
            line([CGPoint(x: 0, y: 12), CGPoint(x: 5, y: 2)], step: 0.3) + arc(3, 1.5, 2, 0, -180) + line([CGPoint(x: 1, y: 2), CGPoint(x: 6, y: 12)], step: 0.3)
        ]
        for (index, letter) in letters.enumerated() {
            let calm = StrokeCalming.calmed(letter)
            XCTAssertLessThan(letter.map { MarkGeometry.distance($0, toLine: calm) }.max() ?? 0, 0.5, "letter \(index)")
            XCTAssertLessThan(calm.map { MarkGeometry.distance($0, toLine: letter) }.max() ?? 0, 0.5, "letter \(index)")
        }
    }

    /// Nothing jumps when the finger leaves, and what is settled doesn't move while it goes on.
    func testWhatIsShownIsWhatRemains() {
        let noisy = reported(line([CGPoint(x: 0, y: 0), CGPoint(x: 40, y: 12), CGPoint(x: 10, y: 30), CGPoint(x: 10, y: 30.5)], step: 0.3)) + Array(repeating: CGPoint(x: 10, y: 30), count: 150)
        var live = StrokeCalming()
        for (index, point) in noisy.enumerated() {
            let before = Array(live.points.prefix(live.settled))
            live.add([point])
            XCTAssertEqual(live.points.last, point, "the tip is at the finger")
            XCTAssertEqual(Array(live.points.prefix(before.count)), before)
            XCTAssertLessThanOrEqual(live.points.count - live.settled, 61, "only the end is still open, at \(index)")
        }
        XCTAssertEqual(live.points, StrokeCalming.calmed(noisy))
    }

    func testTheZoomCounts() {
        let noisy = reported(line([CGPoint(x: 10, y: 10), CGPoint(x: 60, y: 30)], step: 0.3)), onPage = noisy.map { CGPoint(x: $0.x / 4, y: $0.y / 4) }
        for (first, second) in zip(StrokeCalming.calmed(noisy), StrokeCalming.calmed(onPage, scale: 4)) {
            XCTAssertLessThan(MarkGeometry.distance(first, CGPoint(x: second.x * 4, y: second.y * 4)), 1e-9)
        }
    }
}
