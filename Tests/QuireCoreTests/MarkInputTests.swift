import XCTest
@testable import QuireCore

final class MarkInputTests: XCTestCase {
    func testNearlyLevelLinesBecomeLevel() {
        let start = CGPoint(x: 100, y: 100)
        for (end, wanted) in [
            (CGPoint(x: 200, y: 104), CGPoint(x: 200, y: 100)), (CGPoint(x: 0, y: 95), CGPoint(x: 0, y: 100)),
            (CGPoint(x: 103, y: 220), CGPoint(x: 100, y: 220)), (CGPoint(x: 98, y: 20), CGPoint(x: 100, y: 20)),
            (CGPoint(x: 198, y: 202), CGPoint(x: 200, y: 200)), (CGPoint(x: 6, y: 196), CGPoint(x: 5, y: 195))
        ] {
            let found = LineSnap.end(from: start, to: end)
            XCTAssertTrue(found.isSnapped, "\(end)")
            XCTAssertLessThan(MarkGeometry.distance(found.point, wanted), 1, "\(end)")
        }
        XCTAssertEqual(LineSnap.end(from: start, to: CGPoint(x: 200, y: 104)).point.y, 100)
        XCTAssertFalse(LineSnap.end(from: start, to: CGPoint(x: 200, y: 120)).isSnapped)
        XCTAssertFalse(LineSnap.end(from: start, to: start).isSnapped)
    }

    func testAStripeBecomesStraightOnlyIfItWasMeantToBe() {
        let level = (0...20).map { CGPoint(x: 50 + Double($0) * 10, y: 300 + sin(Double($0)) * 2) }
        let straight = MarkerStripe.straightened(level)
        XCTAssertEqual(straight.count, 2)
        XCTAssertEqual(straight.first?.y, straight.last?.y)
        XCTAssertEqual(straight.last?.x, 250)
        let slanted = (0...20).map { CGPoint(x: 50 + Double($0) * 10, y: 300 + Double($0)) }
        XCTAssertEqual(MarkerStripe.straightened(slanted), [slanted[0], slanted[20]])
        let bent = (0...20).map { CGPoint(x: 50 + Double($0) * 10, y: 300 + sin(Double($0) / 20 * .pi) * 40) }
        XCTAssertEqual(MarkerStripe.straightened(bent), bent)
        let upright = (0...20).map { CGPoint(x: 50, y: 300 + Double($0) * 10) }
        XCTAssertEqual(MarkerStripe.straightened(upright), upright)
    }

    func testColoursHaveNames() {
        for color in MarkColors.inks { XCTAssertNotEqual(MarkColors.name(color), "") }
        XCTAssertEqual(Set(MarkColors.inks.map(MarkColors.name)).count, MarkColors.inks.count)
        XCTAssertEqual(Set(MarkColors.markers.map(MarkColors.name)).count, MarkColors.markers.count)
        XCTAssertEqual(MarkColors.name(0xFFFF00), "yellow")
        XCTAssertEqual(MarkColors.name(0xFF0000), "red")
        XCTAssertEqual(MarkColors.name(0x000000), "black")
        XCTAssertEqual(MarkColors.noteLines(on: 0xFFFFFF), 0x525252)
    }

    func testWhatVoiceOverSays() {
        let quad = CGRect(x: 0, y: 0, width: 50, height: 10).corners
        var mark = Mark(id: "a", kind: .highlight, points: quad, color: 0xFFE48A)
        XCTAssertEqual(PageMark(mark: mark).spoken(words: "autumn\nmeeting"), "Highlight, yellow: autumn meeting")
        mark.text = "Ask"
        XCTAssertEqual(PageMark(mark: mark).spoken(words: "autumn"), "Highlight, yellow: autumn. Comment: Ask")
        let note = Mark(id: "b", kind: .note, points: [.zero], text: "Ask about the lease", author: "Maren")
        XCTAssertEqual(PageMark(mark: note, replyCount: 2).spoken(), "Note by Maren: Ask about the lease, 2 answers")
        XCTAssertEqual(PageMark(mark: Mark(id: "c", kind: .arrow)).spoken(), "Arrow")
    }

    func testAMarkOfAnotherProgramMovesWithItsBounds() throws {
        let other = PageMark(mark: Mark(id: "a", kind: .other), bounds: CGRect(x: 10, y: 20, width: 100, height: 40))
        let frame = try XCTUnwrap(other.frame), rules = Placement.Rules(pageSize: CGSize(width: 600, height: 800))
        let moved = other.changed(to: other.placed(from: frame, to: frame.moved(by: CGSize(width: 5, height: 7), rules: rules)))
        XCTAssertEqual(moved.bounds, CGRect(x: 15, y: 27, width: 100, height: 40))
        let note = PageMark(mark: Mark(id: "b", kind: .note, points: [CGPoint(x: 5, y: 5)]), bounds: CGRect(x: 5, y: 5, width: 30, height: 30))
        var away = note.mark
        away.points = [CGPoint(x: 10, y: 6)]
        XCTAssertEqual(note.changed(to: away).bounds, CGRect(x: 10, y: 6, width: 30, height: 30))
    }

    func testNewMarksCanDoWhatStoredOnesCan() {
        XCTAssertFalse(PageMark(new: Mark(id: "a", kind: .stamp)).abilities.contains(.recolor))
        XCTAssertFalse(PageMark(new: Mark(id: "a", kind: .highlight)).abilities.contains(.move))
        XCTAssertFalse(PageMark(new: Mark(id: "a", kind: .note)).abilities.contains(.resize))
        XCTAssertEqual(PageMark(new: Mark(id: "a", kind: .ink)).abilities, .all)
    }
}
