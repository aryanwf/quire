import XCTest
@testable import QuireCore

final class PlacementTests: XCTestCase {
    private let rules = Placement.Rules(pageSize: CGSize(width: 600, height: 800))
    private var free: Placement.Rules { Placement.Rules(pageSize: CGSize(width: 1e6, height: 1e6), smallest: 1) }

    private func assertSame(_ first: CGPoint, _ second: CGPoint, accuracy: Double = 1e-6, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(MarkGeometry.distance(first, second), accuracy, "\(first) \(second)", file: file, line: line)
    }

    func testCornersGoInAndOut() throws {
        for angle in [0, 0.3, .pi / 2, 2, .pi, -1.2] {
            let place = Placement(CGRect(x: 100, y: 200, width: 80, height: 30), angle: angle)
            let again = try XCTUnwrap(Placement(corners: place.corners))
            for (first, second) in zip(place.corners, again.corners) { assertSame(first, second) }
            assertSame(place.center, CGPoint(x: 140, y: 215))
        }
        let corners = CGRect(x: 0, y: 0, width: 4, height: 4).corners
        XCTAssertNil(Placement(corners: corners.reversed()), "turned over")
        XCTAssertNil(Placement(corners: [.zero, .zero, .zero, .zero]))
        XCTAssertNil(Placement(corners: [corners[0], corners[1], CGPoint(x: 9, y: 9), corners[3]]))
        XCTAssertNil(Placement(corners: Array(corners.prefix(3))))
    }

    func testAHandleFollowsTheFingerAndTheOtherSideStays() {
        for angle in [0, 0.5, 2.5] {
            let place = Placement(CGRect(x: 300, y: 300, width: 100, height: 50), angle: angle)
            for handle in Placement.Handle.allCases {
                let way = CGSize(width: 7, height: -5), new = place.resized(handle, by: way, rules: free)
                let other = (1 - handle.place.across, 1 - handle.place.down)
                assertSame(place.point(other.0, other.1), new.point(other.0, other.1))
                if Placement.Handle.corners.contains(handle) {
                    let old = place.position(of: handle)
                    assertSame(new.position(of: handle), CGPoint(x: old.x + 7, y: old.y - 5))
                }
                XCTAssertEqual(new.angle, angle)
            }
        }
    }

    func testProportionsStay() {
        var rules = free
        rules.keepsProportions = true
        let place = Placement(CGRect(x: 300, y: 300, width: 100, height: 50), angle: 0.4)
        for handle in Placement.Handle.allCases {
            let new = place.resized(handle, by: CGSize(width: 23, height: 31), rules: rules)
            XCTAssertEqual(new.size.width / new.size.height, 2, accuracy: 1e-6)
        }
        let doubled = Placement(CGRect(x: 0, y: 0, width: 100, height: 50)).resized(.bottomRight, by: CGSize(width: 100, height: 50), rules: rules)
        XCTAssertEqual(doubled.size.width, 200, accuracy: 1e-6)
    }

    func testNothingGetsTooSmallOrTurnsOver() {
        let place = Placement(CGRect(x: 300, y: 300, width: 100, height: 50))
        for handle in Placement.Handle.allCases {
            for keeps in [true, false] {
                var rules = rules
                rules.keepsProportions = keeps
                for way in [CGSize(width: 500, height: 500), CGSize(width: -500, height: -500)] {
                    let new = place.resized(handle, by: way, rules: rules)
                    XCTAssertGreaterThanOrEqual(new.size.width, 12 - 1e-6)
                    XCTAssertGreaterThanOrEqual(new.size.height, 12 - 1e-6)
                }
            }
        }
        let tiny = Placement(CGRect(x: 300, y: 300, width: 5, height: 50)).resized(.right, by: CGSize(width: -50, height: 0), rules: rules)
        XCTAssertEqual(tiny.size.width, 5, "one that was small already stays as it is")
        let flat = Placement(CGRect(x: 300, y: 300, width: 0, height: 50)).resized(.right, by: CGSize(width: 20, height: 0), rules: rules)
        XCTAssertEqual(flat.size.width, 20)
    }

    func testAPartStaysOnThePage() {
        for angle in [0, 0.7] {
            let place = Placement(CGRect(x: 300, y: 300, width: 100, height: 50), angle: angle), page = CGRect(x: 0, y: 0, width: 600, height: 800)
            for way in [CGSize(width: 5_000, height: 0), CGSize(width: -5_000, height: 0), CGSize(width: 0, height: 5_000), CGSize(width: -900, height: -900)] {
                let seen = place.moved(by: way, rules: rules).bounds.intersection(page)
                XCTAssertGreaterThan(seen.width, 20, "\(way)")
                XCTAssertGreaterThan(seen.height, 20, "\(way)")
            }
        }
        let place = Placement(CGRect(x: 300, y: 300, width: 100, height: 50))
        XCTAssertEqual(place.moved(by: CGSize(width: 5_000, height: 0), rules: rules).corners[0].x, 576, accuracy: 0.001)
        XCTAssertEqual(place.moved(by: CGSize(width: 5_000, height: 30), rules: rules).corners[0].y, 330, accuracy: 0.001, "along the edge it goes on")
        assertSame(place.moved(by: CGSize(width: 10, height: 20), rules: rules).corners[0], CGPoint(x: 310, y: 320))
        // Most of it is beside the page, and it would shrink away from it.
        let beside = Placement(CGRect(x: -70, y: 100, width: 100, height: 50)).resized(.right, by: CGSize(width: -60, height: 0), rules: rules)
        XCTAssertEqual(beside.bounds.maxX, 24, accuracy: 0.01)
        let huge = Placement(CGRect(x: -2_000, y: -2_000, width: 5_000, height: 5_000))
        XCTAssertEqual(huge.moved(by: CGSize(width: 100, height: 0), rules: rules).corners[0].x, -1_900)
    }

    func testPicksAHandle() {
        let place = Placement(CGRect(x: 100, y: 100, width: 100, height: 50))
        XCTAssertEqual(place.handle(at: CGPoint(x: 203, y: 148), reach: 20), .bottomRight)
        XCTAssertEqual(place.handle(at: CGPoint(x: 150, y: 95), reach: 20), .top)
        XCTAssertNil(place.handle(at: CGPoint(x: 150, y: 95), among: Placement.Handle.corners, reach: 20))
        XCTAssertNil(place.handle(at: CGPoint(x: 150, y: 125), reach: 20))
    }

    func testPointsGoAlong() throws {
        let old = Placement(CGRect(x: 0, y: 0, width: 10, height: 10)), new = Placement(CGRect(x: 100, y: 100, width: 20, height: 40), angle: .pi / 2)
        assertSame(old.map(CGPoint(x: 5, y: 5), to: new), new.center)
        assertSame(old.map(CGPoint(x: 10, y: 0), to: new), new.corners[1])
        let ink = Mark(id: "a", kind: .ink, strokes: [Stroke(points: [CGPoint(x: 10, y: 10), CGPoint(x: 30, y: 20)])], width: 2)
        let frame = try XCTUnwrap(ink.placement)
        let moved = ink.placed(from: frame, to: frame.moved(by: CGSize(width: 5, height: 6), rules: rules))
        assertSame(moved.strokes[0].points[1], CGPoint(x: 35, y: 26))
        XCTAssertEqual(MarkChange.change(ink, to: moved, page: 0)?.summary.verb, .moved)
        let dot = Mark(id: "d", kind: .ink, strokes: [Stroke(points: [CGPoint(x: 10, y: 10)])], width: 2)
        XCTAssertNotNil(dot.placement)
        XCTAssertNil(Mark(id: "h", kind: .highlight, points: old.corners).placement)
    }

    func testLinesHaveTwoEnds() {
        let line = LinePlacement(start: CGPoint(x: 100, y: 100), end: CGPoint(x: 200, y: 100))
        XCTAssertEqual(line.handle(at: CGPoint(x: 195, y: 105), reach: 20), .end)
        XCTAssertNil(line.handle(at: CGPoint(x: 150, y: 100), reach: 20))
        let turned = line.moved(.end, by: CGSize(width: -100, height: 80), rules: rules)
        assertSame(turned.end, CGPoint(x: 100, y: 180))
        assertSame(turned.start, line.start)
        let short = line.moved(.start, by: CGSize(width: 99, height: 0), rules: rules)
        assertSame(short.start, CGPoint(x: 188, y: 100))
        assertSame(line.moved(.end, by: CGSize(width: 9_999, height: 0), rules: rules).end, CGPoint(x: 600, y: 100))
        let moved = line.moved(by: CGSize(width: -9_999, height: 7), rules: rules)
        assertSame(moved.start, CGPoint(x: -50, y: 107))
        XCTAssertEqual(moved.end.x - moved.start.x, 100, accuracy: 1e-6)
    }
}
