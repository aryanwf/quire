import XCTest
@testable import QuireCore

final class MarkTests: XCTestCase {
    private func ink(_ id: String = "a", _ strokes: [[CGPoint]] = [[CGPoint(x: 1, y: 2), CGPoint(x: 3.25, y: 4)]], width: Double = 2) -> Mark {
        Mark(id: id, kind: .ink, strokes: strokes.map { Stroke(points: $0) }, color: 0x1A2B3C, width: width)
    }

    private func again<T: Codable>(_ value: T) throws -> T { try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value)) }

    // MARK: Storing

    func testEverythingComesBackFromTheDisk() throws {
        var mark = ink()
        mark.strokes.append(Stroke(points: [CGPoint(x: 0.1, y: 0.2)], forces: [0.5]))
        mark.opacity = 0.35
        mark.multiplies = true
        mark.text = "“Ask” \n Maren 👩‍👩‍👧"
        mark.author = "Ö"
        mark.modified = Date(timeIntervalSince1970: 1_800_000_000)
        let stamp = Mark(
            id: "s", kind: .stamp, points: CGRect(x: 1, y: 2, width: 3, height: 4).corners,
            shape: MarkShape(steps: [.move(.zero), .line(CGPoint(x: 1, y: 0)), .curve(.zero, CGPoint(x: 0.5, y: 2), CGPoint(x: 1, y: 1)), .close], size: CGSize(width: 9, height: 8)),
            picture: MarkPicture(data: Data([1, 2, 3]), width: 1, height: 1)
        )
        for change in [
            MarkChange.add(mark, page: 3), .add(stamp, page: 0), .addStroke(mark.strokes[1], to: "a", page: 1), .remove(mark, page: 2),
            try XCTUnwrap(.change(ink(), to: mark, page: 4, words: "x"))
        ] { XCTAssertEqual(try again(change), change) }
    }

    func testStrokesAreSmallOnTheDiskAndLeaveRoomForMore() throws {
        let text = String(decoding: try JSONEncoder().encode(Stroke(points: [CGPoint(x: 10.25, y: 3), CGPoint(x: 4, y: 5.01)])), as: UTF8.self)
        XCTAssertEqual(text, "{\"points\":[10.25,3,4,5.01]}")
        let later = "{\"points\":[1,2,3,4],\"forces\":[0.5,1],\"tilt\":[1,2]}"
        XCTAssertEqual(try JSONDecoder().decode(Stroke.self, from: Data(later.utf8)), Stroke(points: [CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4)], forces: [0.5, 1]))
        let unknown = try JSONDecoder().decode(Mark.self, from: Data("{\"id\":\"q\",\"kind\":\"hologram\",\"glow\":1}".utf8))
        XCTAssertEqual(unknown, Mark(id: "q", kind: .other))
    }

    func testPicturesAreKeptOnceInFilesOfTheirOwn() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pictures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mark = Mark(id: "s", kind: .stamp, picture: MarkPicture(data: Data(repeating: 7, count: 100_000), width: 10, height: 10))
        let data = try MarkPictures(folder: folder).encoder.encode([mark, mark])
        XCTAssertLessThan(data.count, 1_000)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
        XCTAssertEqual(try MarkPictures(folder: folder).decoder.decode([Mark].self, from: data), [mark, mark])
        XCTAssertThrowsError(try JSONDecoder().decode([Mark].self, from: data))
        let trap = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"file\":\"", with: "\"file\":\"..\\/")
        XCTAssertThrowsError(try MarkPictures(folder: folder).decoder.decode([Mark].self, from: Data(trap.utf8)), "a name can't lead out of the folder")
    }

    // MARK: Changes

    func testChangesAndTheirInverses() throws {
        let note = Mark(id: "n", kind: .note, points: [CGPoint(x: 5, y: 5)], text: "Ask")
        var moved = note
        moved.points = [CGPoint(x: 9, y: 9)]
        moved.text = nil
        let start = [ink(), note]
        for change in [
            MarkChange.add(ink("b"), page: 0), .addStroke(Stroke(points: [.zero]), to: "a", page: 0), try XCTUnwrap(.change(note, to: moved, page: 0)), .remove(note, page: 0),
            MarkChange(page: 0, actions: [.remove("n"), .change("a", MarkEdit(color: 1)), .change("a", MarkEdit(width: 9))], summary: MarkSummary(kind: .ink, verb: .erased))
        ] {
            var marks = start
            let inverse = try XCTUnwrap(change.inverse(before: marks))
            XCTAssertTrue(change.apply(to: &marks))
            XCTAssertNotEqual(marks, start)
            XCTAssertTrue(inverse.apply(to: &marks))
            XCTAssertEqual(marks, start)
        }
        var marks = start
        for change in [MarkChange.add(note, page: 0), .remove(ink("x"), page: 0), .addStroke(Stroke(points: []), to: "n", page: 0)] {
            XCTAssertFalse(change.apply(to: &marks))
            XCTAssertNil(change.inverse(before: marks))
        }
        XCTAssertFalse(MarkChange(page: 0, actions: [.remove("a"), .remove("x")], summary: MarkSummary(kind: .ink, verb: .erased)).apply(to: &marks))
        XCTAssertEqual(marks, start, "all of it or nothing")
        XCTAssertNil(MarkChange.change(note, to: note, page: 0))
        let read = Mark(id: "s", kind: .stamp, points: CGRect(x: 0, y: 0, width: 1, height: 1).corners)
        XCTAssertNil(MarkChange.remove(read, page: 0).inverse(before: [read]), "nobody knows what it looked like")
    }

    func testChangesInWords() throws {
        let highlight = Mark(id: "h", kind: .highlight, points: CGRect(x: 0, y: 0, width: 9, height: 9).corners, color: 1)
        let added = MarkChange.add(highlight, page: 1, words: "autumn\nmeeting"), stroke = MarkChange.add(ink(), page: 1)
        let note = Mark(id: "n", kind: .note, points: [.zero], text: "Ask Maren")
        var other = highlight
        other.color = 2
        var moved = note
        moved.points = [CGPoint(x: 4, y: 4)]
        var long = note
        long.text = String(repeating: "word ", count: 50)
        func say(_ changes: MarkChange?...) -> String? { MarkChange.describe(changes.compactMap { $0 }) }
        XCTAssertEqual(say(added), "Highlight “autumn meeting”")
        XCTAssertEqual(say(.add(note, page: 0)), "Note “Ask Maren”")
        XCTAssertEqual(say(.remove(note, page: 0)), "Note “Ask Maren” removed")
        XCTAssertEqual(say(.change(note, to: moved, page: 0)), "Note “Ask Maren” moved")
        XCTAssertEqual(say(.change(highlight, to: other, page: 0)), "Highlight in another colour")
        XCTAssertLessThan(try XCTUnwrap(say(.change(note, to: long, page: 0))).count, 70)
        XCTAssertEqual(say(stroke), "Pen stroke")
        XCTAssertEqual(say(stroke, .addStroke(Stroke(points: []), to: "a", page: 1), stroke), "3 pen strokes")
        XCTAssertEqual(say(added, stroke, stroke), "2 pen strokes, 1 highlight")
        XCTAssertEqual(say(added, stroke, stroke, .add(note, page: 0), .remove(ink(), page: 0)), "2 pen strokes, 1 highlight and 2 more changes")
        XCTAssertNil(say())
        XCTAssertEqual(MarkChange.label([added, stroke]), "Before marking page 2")
        XCTAssertEqual(MarkChange.label([added, .add(note, page: 0)]), "Before marking pages 1–2")
        XCTAssertEqual(MarkChange.label((0..<5).map { .add(note, page: $0) }), "Before marking 5 pages")
    }

    func testImpossibleNumbers() {
        for bad in [Double.nan, .infinity, 1e9] {
            XCTAssertTrue(MarkChange.add(ink("a", [[CGPoint(x: bad, y: 0)]]), page: 0).hasImpossibleNumbers)
            XCTAssertTrue(MarkChange.addStroke(Stroke(points: [CGPoint(x: 0, y: bad)]), to: "a", page: 0).hasImpossibleNumbers)
        }
        XCTAssertTrue(MarkChange.add(ink(width: .nan), page: 0).hasImpossibleNumbers)
        XCTAssertFalse(MarkChange.add(ink(), page: 0).hasImpossibleNumbers)
    }

    // MARK: One operation for many changes

    private func plan(_ changes: [MarkChange], stored: [Mark] = []) -> MarkPlan { MarkPlan(changes) { _ in stored } }

    func testAWordIsOneOperation() {
        let more = Stroke(points: [.zero])
        var whole = ink()
        whole.strokes += [more, more]
        whole.color = 7
        let result = plan([.add(ink(), page: 0), .addStroke(more, to: "a", page: 0), .addStroke(more, to: "a", page: 0), .change(ink(), to: { var new = ink(); new.color = 7; return new }(), page: 0)!])
        XCTAssertEqual(result.operations.map(\.kind), [.add(whole)])
        XCTAssertEqual(result.operations.first?.changes, [0, 1, 2, 3])
        XCTAssertEqual(plan([.add(ink(), page: 0), .remove(ink(), page: 0)]).operations, [], "it never gets into the file")
        XCTAssertEqual(plan([.addStroke(more, to: "a", page: 0), .addStroke(more, to: "a", page: 0)], stored: [ink()]).operations.map(\.kind), [.change("a", MarkEdit(strokes: ink().strokes + [more, more]))])
        XCTAssertEqual(plan([.remove(ink(), page: 0), .add(ink(), page: 0)]).operations.count, 2)
        XCTAssertEqual(plan([.add(ink(), page: 0), .add(ink(), page: 1)]).operations.count, 2, "an id counts for its page")
    }

    func testWhatHasToDoWithAnImpossibleChange() {
        let more = Stroke(points: [.zero])
        let replaced = MarkChange(page: 0, actions: [.remove("b"), .add(ink("c"))], summary: MarkSummary(kind: .ink, verb: .made))
        let result = plan([.add(ink("z"), page: 0), .addStroke(more, to: "b", page: 0), replaced, .addStroke(more, to: "c", page: 0), .addStroke(more, to: "z", page: 0)])
        XCTAssertEqual(result.impossible, [1, 2, 3])
        XCTAssertEqual(result.operations, [])
    }

    /// The short way and the long way lead to the same marks.
    func testPlansKeepTheMeaning() {
        var random = SeededRandom(seed: 5)
        for _ in 0..<500 {
            let start = [ink("s0"), ink("s1")]
            var marks = start, changes: [MarkChange] = []
            for step in 0..<Int.random(in: 1...25, using: &random) {
                let old = marks.randomElement(using: &random)
                let change: MarkChange
                switch (Int.random(in: 0..<5, using: &random), old) {
                case (1, let old?), (2, let old?): change = .addStroke(Stroke(points: [CGPoint(x: step, y: 0)]), to: old.id, page: 0)
                case (3, let old?):
                    var new = old
                    new.color = UInt32(step)
                    if new.strokes.count > 1, Bool.random(using: &random) { new.strokes.removeLast() }
                    guard let found = MarkChange.change(old, to: new, page: 0) else { continue }
                    change = found
                case (4, let old?): change = .remove(old, page: 0)
                default: change = .add(ink("m\(step)"), page: 0)
                }
                guard change.apply(to: &marks) else { continue }
                changes.append(change)
            }
            var short = start
            for operation in plan(changes, stored: start).operations {
                let action: MarkAction
                switch operation.kind {
                case .add(let mark): action = .add(mark)
                case .change(let id, let edit): action = .change(id, edit)
                case .remove(let id): action = .remove(id)
                }
                XCTAssertTrue(MarkChange(page: 0, actions: [action], summary: changes[0].summary).apply(to: &short))
            }
            XCTAssertEqual(short, marks)
        }
    }

    // MARK: Finding

    private func find(_ x: Double, _ y: Double, in marks: [Mark], reach: Double = 10) -> String? {
        MarkFinder.mark(at: CGPoint(x: x, y: y), in: marks.map { PageMark(mark: $0) }, reach: reach)?.id
    }

    func testFindsWhatAFingerMeans() {
        let highlight = Mark(id: "h", kind: .highlight, points: CGRect(x: 0, y: 0, width: 100, height: 20).corners + CGRect(x: 0, y: 40, width: 50, height: 20).corners)
        let line = Mark(id: "l", kind: .line, points: [CGPoint(x: 0, y: 100), CGPoint(x: 100, y: 100)], width: 0.5)
        let box = Mark(id: "b", kind: .rectangle, points: [CGPoint(x: 200, y: 0), CGPoint(x: 400, y: 200)])
        let inside = ink("i", [[CGPoint(x: 290, y: 100), CGPoint(x: 310, y: 100)]])
        let ring = Mark(id: "r", kind: .ellipse, points: [CGPoint(x: 200, y: 300), CGPoint(x: 400, y: 400)])
        let note = Mark(id: "n", kind: .note, points: [CGPoint(x: 500, y: 0)])
        let all = [highlight, line, box, inside, ring, note]
        XCTAssertEqual(find(50, 10, in: all), "h")
        XCTAssertEqual(find(25, 50, in: all), "h")
        XCTAssertNil(find(80, 52, in: all, reach: 5), "beside the second line")
        XCTAssertEqual(find(50, 108, in: all), "l", "a thin line can be reached")
        XCTAssertNil(find(50, 112, in: all))
        XCTAssertEqual(find(205, 50, in: all), "b")
        XCTAssertEqual(find(300, 107, in: all), "i", "what is in a box goes before the box")
        XCTAssertEqual(find(250, 50, in: all), "b", "and the box when there is nothing else")
        XCTAssertEqual(find(300, 350, in: all), "r")
        XCTAssertNil(find(203, 303, in: all, reach: 5), "the corner around an ellipse is empty")
        XCTAssertEqual(find(510, 10, in: all), "n")
        XCTAssertNil(find(0, 0, in: []))
    }

    func testTheTopmostWinsUnlessAThinLineIsMeant() {
        let quad = CGRect(x: 0, y: 0, width: 100, height: 30).corners
        let below = Mark(id: "1", kind: .highlight, points: quad), above = Mark(id: "2", kind: .highlight, points: quad)
        let line = Mark(id: "l", kind: .line, points: [CGPoint(x: 0, y: 15), CGPoint(x: 100, y: 15)], width: 1)
        XCTAssertEqual(find(50, 5, in: [below, above]), "2")
        XCTAssertEqual(find(50, 18, in: [below, line]), "l")
        XCTAssertEqual(find(50, 28, in: [below, line]), "1", "further away the highlight is meant")
        XCTAssertEqual(find(50, 18, in: [line, above]), "2")
        let dot = ink("d", [[CGPoint(x: 300, y: 300)]])
        XCTAssertEqual(find(305, 305, in: [dot]), "d")
    }
}

/// The same numbers every time.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
