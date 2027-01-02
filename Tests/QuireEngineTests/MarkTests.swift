import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

/// Marks made, read and shown by the real engine.
final class MarkEngineTests: EngineTestCase {
    private func box(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> [CGPoint] {
        [CGPoint(x: x, y: y), CGPoint(x: x + width, y: y), CGPoint(x: x + width, y: y + height), CGPoint(x: x, y: y + height)]
    }

    private func samples() -> [Mark] {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let curve = Stroke(points: (0..<20).map { CGPoint(x: 100 + Double($0) * 5, y: 300 + 20 * sin(Double($0) / 3)) })
        let shape = MarkShape(steps: [.move(.zero), .line(CGPoint(x: 10, y: 0)), .curve(CGPoint(x: 10, y: 5), CGPoint(x: 5, y: 10), CGPoint(x: 0, y: 10)), .close], size: CGSize(width: 10, height: 10))
        let pixels = Data((0..<16 * 16).flatMap { _ in [200, 30, 30, 255] as [UInt8] })
        return [
            Mark(id: "highlight", kind: .highlight, points: box(72, 135, 110, 18) + box(72, 175, 60, 18), color: 0xFFE14D, multiplies: true, author: "Ö", modified: date),
            Mark(id: "underline", kind: .underline, points: box(72, 215, 110, 18), color: 0x2266CC, text: "a comment", modified: date),
            Mark(id: "strikeout", kind: .strikeout, points: box(72, 175, 110, 18), color: 0xCC2222),
            Mark(id: "ink", kind: .ink, strokes: [curve, Stroke(points: [CGPoint(x: 90, y: 300)])], color: 0x102030, opacity: 0.5, width: 2.5, modified: date),
            Mark(id: "line", kind: .line, points: [CGPoint(x: 50, y: 400), CGPoint(x: 250, y: 420)], width: 1),
            Mark(id: "arrow", kind: .arrow, points: [CGPoint(x: 50, y: 440), CGPoint(x: 250, y: 460)], color: 0x00AA00, width: 2),
            Mark(id: "rectangle", kind: .rectangle, points: [CGPoint(x: 300, y: 300), CGPoint(x: 400, y: 380)], color: 0xAA00AA, width: 3),
            Mark(id: "ellipse", kind: .ellipse, points: [CGPoint(x: 300, y: 400), CGPoint(x: 400, y: 450)], width: 1.5),
            Mark(id: "note", kind: .note, points: [CGPoint(x: 350, y: 200)], color: 0xFFAA00, text: "Ask Maren\n“today”"),
            Mark(id: "stamp", kind: .stamp, points: [CGPoint(x: 100, y: 500), CGPoint(x: 180, y: 520), CGPoint(x: 170, y: 560), CGPoint(x: 90, y: 540)], color: 0x123456, shape: shape),
            Mark(id: "picture", kind: .stamp, points: box(300, 480, 60, 60), picture: MarkPicture(data: pixels, width: 16, height: 16))
        ]
    }

    func testEveryKindComesBackFromTheFile() async throws {
        for name in ["letter.pdf", "rotated.pdf"] {
            let document = try await open(name), samples = samples()
            let receipt = try await document.apply(samples.map { .add($0, page: 0) })
            XCTAssertGreaterThan(receipt.marksChecked, 0)
            XCTAssertEqual(receipt.signature, .unsigned)
            XCTAssertTrue(receipt.state.canUndo)
            let file = folder.appendingPathComponent("marked.pdf")
            try? FileManager.default.removeItem(at: file)
            try await document.save(to: file)
            let found = try await QuireEngine(fonts: appFonts()).openDocument(file).marks(onPage: 0)
            XCTAssertEqual(found.map(\.id), samples.map(\.id), "the last one is the topmost")
            for (mark, page) in zip(samples, found) {
                let read = page.mark
                XCTAssertEqual(read.kind, mark.kind)
                XCTAssertEqual(read.text, mark.text, mark.id)
                XCTAssertEqual(read.author, mark.author)
                XCTAssertEqual(read.modified, mark.modified)
                if mark.picture == nil { XCTAssertEqual(read.color, mark.color, mark.id) }
                XCTAssertEqual(read.opacity, mark.opacity, accuracy: 0.01)
                if mark.kind.isLine { XCTAssertEqual(read.width, mark.width, accuracy: 0.01) }
                XCTAssertEqual(read.strokes.map(\.points.count), mark.strokes.map(\.points.count))
                XCTAssertEqual(read.points.count, mark.points.count, mark.id)
                for (first, second) in zip(read.points + read.strokes.flatMap(\.points), mark.points + mark.strokes.flatMap(\.points)) {
                    XCTAssertLessThan(MarkGeometry.distance(first, second), 0.05, "\(name) \(mark.id)")
                }
                XCTAssertTrue(page.abilities.contains([.move, .delete]) || mark.kind.isOnText, "\(mark.id) \(page.abilities)")
                XCTAssertTrue(page.abilities.contains(.delete))
                XCTAssertGreaterThan(page.bounds.width, 0)
            }
            XCTAssertEqual(MarkFinder.mark(at: CGPoint(x: 150, y: 411), in: found, reach: 10)?.id, "line")
        }
    }

    func testStrokesGoToAMarkInTheFile() async throws {
        let document = try await open("letter.pdf"), first = samples()[3]
        _ = try await document.apply([.add(first, page: 0)])
        let more = Stroke(points: [CGPoint(x: 200, y: 300), CGPoint(x: 220, y: 310)])
        _ = try await document.apply([.addStroke(more, to: "ink", page: 0), .addStroke(more, to: "ink", page: 0)])
        let marks = try await document.marks(onPage: 0)
        XCTAssertEqual(marks.count, 1)
        XCTAssertEqual(marks[0].mark.strokes.count, 4)
        XCTAssertEqual(marks[0].mark.width, 2.5, accuracy: 0.01)
        XCTAssertEqual(marks[0].mark.opacity, 0.5, accuracy: 0.01)
    }

    func testChangesOfEveryField() async throws {
        let document = try await open("letter.pdf"), old = samples()
        _ = try await document.apply(old.map { .add($0, page: 0) })
        var changes: [MarkChange] = [], new: [String: Mark] = [:]
        for id in ["ink", "rectangle", "note", "arrow"] {
            let mark = old.first { $0.id == id }!
            var other = mark.mapped { CGPoint(x: $0.x + 10, y: $0.y + 5) }
            other.color = 0x00FFFF
            other.text = "Later"
            if mark.kind.isLine { other.width = 4 }
            new[id] = other
            changes.append(try XCTUnwrap(.change(mark, to: other, page: 0)))
        }
        changes.append(.remove(old[0], page: 0))
        // Only the opacity: the colour stays.
        changes.append(MarkChange(page: 0, actions: [.change("line", MarkEdit(opacity: 0.25)), .change("ellipse", MarkEdit(color: 0x0000FF))], summary: MarkSummary(kind: .line, verb: .restyled)))
        _ = try await document.apply(changes)
        let found = Dictionary(uniqueKeysWithValues: try await document.marks(onPage: 0).map { ($0.id, $0.mark) })
        XCTAssertNil(found["highlight"])
        for (id, mark) in new {
            let read = try XCTUnwrap(found[id])
            XCTAssertEqual(read.color, 0x00FFFF, id)
            XCTAssertEqual(read.text, "Later", id)
            XCTAssertLessThan(MarkGeometry.distance(try XCTUnwrap((read.points + read.strokes.flatMap(\.points)).first), try XCTUnwrap((mark.points + mark.strokes.flatMap(\.points)).first)), 0.05)
        }
        XCTAssertEqual(try XCTUnwrap(found["line"]).opacity, 0.25, accuracy: 0.01)
        XCTAssertEqual(found["ellipse"]?.color, 0x0000FF)
        XCTAssertEqual(found["ellipse"]?.opacity, 1)
    }

    func testARefusalSaysWhichChange() async throws {
        let document = try await open("letter.pdf"), mark = samples()[3]
        let before = try await document.state()
        func refusal(_ changes: [MarkChange]) async -> MarkRefusal? {
            do {
                _ = try await document.apply(changes)
                return nil
            } catch { return error as? MarkRefusal }
        }
        let lost = MarkChange(page: 0, actions: [.change("nowhere", MarkEdit(color: 1))], summary: MarkSummary(kind: .ink, verb: .recolored))
        var result = await refusal([.add(mark, page: 0), lost])
        XCTAssertEqual(result?.changes, [1])
        XCTAssertFalse(result?.localizedDescription.isEmpty ?? true)
        result = await refusal([.add(mark, page: 0), .addStroke(mark.strokes[0], to: "nowhere", page: 0)])
        XCTAssertEqual(result?.changes, [1])
        result = await refusal([.add(mark, page: 7)])
        XCTAssertEqual(result?.changes, [0])
        result = await refusal([.add(mark, page: 0), .add(Mark(id: "bad", kind: .highlight, points: [.zero]), page: 0), .addStroke(mark.strokes[0], to: "ink", page: 0)])
        XCTAssertEqual(result?.changes, [1])
        let after = try await document.state()
        XCTAssertEqual(after, before)
    }

    func testWhatMayBeDone() async throws {
        func permissions(_ name: String) async throws -> MarkPermissions { try await open(name).markPermissions() }
        let letter = try await permissions("letter.pdf"), comments = try await permissions("comments-only.pdf"), restricted = try await permissions("restricted.pdf")
        XCTAssertEqual(letter, MarkPermissions(canMark: true, signature: .unsigned, message: ""))
        XCTAssertTrue(comments.canMark)
        XCTAssertFalse(restricted.canMark)
        XCTAssertFalse(restricted.message.isEmpty)
        let signed = try await permissions("signed.pdf"), certified = try await permissions("certified.pdf")
        XCTAssertEqual(signed.signature, .keeps)
        XCTAssertEqual(certified.signature, .breaks)
        XCTAssertFalse(certified.message.isEmpty)
        let document = try await open("certified.pdf")
        do {
            _ = try await document.apply([.add(samples()[3], page: 0)])
            XCTFail("It has to ask")
        } catch EngineError.needsConsent(let consent, let message) {
            XCTAssertEqual(consent, .breakSignature)
            XCTAssertFalse(message.isEmpty)
        }
        let receipt = try await document.apply([.add(samples()[3], page: 0)], accepting: .breakSignature)
        XCTAssertEqual(receipt.signature, .breaks)
        await assertThrows(.notAllowed) { try await self.open("restricted.pdf").apply([.add(self.samples()[3], page: 0)]) }
    }

    func testMarksCanBeHiddenAndShownAlone() async throws {
        let document = try await open("letter.pdf"), box = samples()[6]
        let empty = try await document.renderPage(0, pixelWidth: 612).pixels
        _ = try await document.apply([.add(box, page: 0)])
        let marked = try await document.renderPage(0, pixelWidth: 612).pixels
        XCTAssertNotEqual(marked, empty)
        try await document.hide(["rectangle"], onPage: 0)
        let hidden = try await document.renderPage(0, pixelWidth: 612).pixels
        XCTAssertEqual(hidden, empty)
        try await document.hide([], onPage: 0)
        let shown = try await document.renderPage(0, pixelWidth: 612).pixels
        XCTAssertEqual(shown, marked)
        let picture = try await document.picture(ofMark: "rectangle", onPage: 0, width: 103, height: 83).pixels
        XCTAssertEqual(picture[(41 * 103 + 51) * 4 + 3], 0, "nothing inside")
        XCTAssertEqual(picture[(41 * 103 + 1) * 4 + 3], 255, "and the line at the edge")
    }

    /// What the finger sees is what the file shows.
    func testAPathIsThereAtOnce() async throws {
        for mark in samples() where mark.picture == nil {
            let path = mark.path
            if mark.kind == .note { continue }
            XCTAssertNotNil(path, mark.id)
            guard let first = path?.steps.first, case .move = first else { return XCTFail(mark.id) }
            XCTAssertEqual(path?.width == 0, mark.kind == .highlight || mark.kind == .stamp, mark.id)
        }
        XCTAssertNil(Mark(id: "x", kind: .other).path)
        let long = Mark(id: "l", kind: .ink, strokes: [Stroke(points: (0..<2_000).map { CGPoint(x: Double($0) / 5, y: 100 + 30 * sin(Double($0) / 20)) })])
        let start = Date()
        for _ in 0..<20 { XCTAssertNotNil(long.path) }
        print("The path of 2000 points takes \(Date().timeIntervalSince(start) / 20 * 1000) ms")
    }

    /// Curves through fewer points have to stay where they were.
    func testThinningCantBeSeenInTheDrawnLine() {
        func points(_ mark: Mark) -> [CGPoint] {
            var all: [CGPoint] = [], at = CGPoint.zero
            for step in mark.path?.steps ?? [] {
                switch step {
                case .move(let end), .line(let end):
                    all.append(end)
                    at = end
                case .curve(let first, let second, let end):
                    for index in 1...8 {
                        let t = Double(index) / 8, u = 1 - t, from = at
                        func mix(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Double { u * u * u * a + 3 * u * u * t * b + 3 * u * t * t * c + t * t * t * d }
                        all.append(CGPoint(x: mix(from.x, first.x, second.x, end.x), y: mix(from.y, first.y, second.y, end.y)))
                    }
                    at = end
                case .close: break
                }
            }
            return all
        }
        // Like a finger: 120 points a second with a little noise, and a sharp corner.
        var worst = 0.0, kept = 0, all = 0
        for seed in 0..<12 {
            let size = 8.0 + Double(seed) * 4
            var full = (0..<200).map { step -> CGPoint in
                let t = Double(step) / 20
                return CGPoint(x: 60 + t * size * 1.3 + size * 0.5 * sin(t * 2.3), y: 200 + size * sin(t * 1.9 + Double(seed)) + 0.05 * sin(Double(step * 7)))
            }
            full += (1..<60).map { CGPoint(x: full[199].x + Double($0), y: full[199].y) }
            let stroke = Stroke(points: full), thin = StrokeThinning.thinned(stroke, width: 1.5)
            let before = points(Mark(id: "a", kind: .ink, strokes: [stroke])), after = points(Mark(id: "a", kind: .ink, strokes: [thin]))
            for point in before { worst = max(worst, MarkGeometry.distance(point, toLine: after)) }
            for point in after { worst = max(worst, MarkGeometry.distance(point, toLine: before)) }
            kept += thin.points.count
            all += full.count
        }
        print("Thinning keeps \(kept) of \(all) points and moves the line by \(worst) points at most")
        XCTAssertLessThan(worst, 0.12)
    }
}
