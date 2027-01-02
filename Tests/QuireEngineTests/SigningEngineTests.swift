import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

/// From the finger to the file, with the real engine.
final class SigningEngineTests: EngineTestCase {
    private func stroke(_ x: Double, _ y: Double, count: Int = 80) -> [InkPoint] {
        (0..<count).map { number in
            let step = Double(number), height: Double = 25 * sin(step / 5) * exp(-step / 90)
            return InkPoint(x: x + step * 2, y: y - height, time: step / 120, force: nil)
        }
    }

    private func drawing() -> InkDrawing {
        var drawing = InkDrawing(nib: PadSpace.nib)
        for points in [stroke(-120, -10), stroke(-30, 4, count: 40), [InkPoint(x: 20, y: -40, time: 0, force: nil)]] {
            for end in stride(from: 1, to: points.count, by: 7) { drawing.follow(Array(points[..<end])) }
            drawing.follow(points)
            drawing.finish()
        }
        return drawing
    }

    private func points(_ steps: [MarkShape.Step]) -> [CGPoint] {
        steps.flatMap { step -> [CGPoint] in
            switch step {
            case .move(let end), .line(let end): return [end]
            case .curve(let first, let second, let end): return [first, second, end]
            case .close: return []
            }
        }
    }

    /// The last picture on the pad and the stored shape are the same outline, apart from where they begin.
    func testNothingJumpsAtTheEnd() throws {
        let drawing = drawing(), stored = try InkMaker.drawn(drawing.strokes, nib: drawing.nib)
        XCTAssertEqual(try drawing.shape(), stored.shape)
        let shown = points(drawing.done), kept = points(MarkShape(stored.shape).steps)
        XCTAssertEqual(shown.count, kept.count)
        XCTAssertGreaterThan(shown.count, 50)
        for (first, second) in zip(shown, kept) {
            XCTAssertLessThan(MarkGeometry.distance(first, CGPoint(x: second.x + stored.origin.x, y: second.y + stored.origin.y)), 1e-3)
        }
    }

    func testAFinishedStrokeStaysAsItWasUnderTheFinger() {
        var drawing = InkDrawing(nib: 3)
        drawing.follow(stroke(0, 0))
        let live = drawing.live
        drawing.finish()
        XCTAssertEqual(drawing.done, live)
        XCTAssertEqual(drawing.live, [])
        drawing.follow(stroke(0, 50))
        XCTAssertEqual(drawing.done, live, "a new stroke changes nothing about the old one")
        drawing.drop()
        XCTAssertEqual(drawing.strokes.count, 1)
        drawing.clear()
        XCTAssertTrue(drawing.isEmpty)
        XCTAssertTrue(drawing.box.isNull)
    }

    /// Whatever the finger does, there is a line below it in every frame.
    func testTheLineNeverVanishesWhileItIsDrawn() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<40 {
            var drawing = InkDrawing(nib: 3), at = CGPoint.zero, way = Double.random(in: 0...6, using: &random), points: [InkPoint] = []
            for step in 0..<60 {
                points.append(InkPoint(x: at.x, y: at.y, time: Double(step) / 120, force: nil))
                drawing.follow(points)
                XCTAssertFalse(drawing.live.isEmpty, "\(points)")
                way += Double.random(in: -1.2...1.2, using: &random)
                let length = Double.random(in: 0...1, using: &random) < 0.2 ? 0 : Double.random(in: 0...25, using: &random)
                at = CGPoint(x: at.x + length * cos(way), y: at.y + length * sin(way))
            }
            drawing.finish()
            XCTAssertNoThrow(try drawing.shape())
        }
    }

    func testADotIsNoSignature() {
        var drawing = InkDrawing(nib: 3)
        XCTAssertFalse(drawing.isSignature)
        XCTAssertThrowsError(try drawing.shape())
        drawing.follow([InkPoint(x: 5, y: 5, time: 0, force: nil)])
        drawing.finish()
        XCTAssertFalse(drawing.isSignature)
        drawing.follow(stroke(0, 0))
        drawing.finish()
        XCTAssertTrue(drawing.isSignature)
    }

    func testTheDateIsWrittenInTheAppsOwnType() async throws {
        let font = try font("InstrumentSans-Regular"), date = Date(timeIntervalSince1970: 1_798_848_000), zone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        for (locale, text) in [("en_US", "1/2/27"), ("de_DE", "02.01.27")] {
            let made = try await InkMaker.shape(firstOf: SigningDate.candidates(for: date, locale: Locale(identifier: locale), timeZone: zone), font: font)
            XCTAssertEqual(made.text, text)
            XCTAssertGreaterThan(made.shape.width / made.shape.height, 2.5)
        }
        for locale in ["ar_EG", "fa_IR", "hi_IN@numbers=deva", "he_IL", "ja_JP", "th_TH", "ko_KR", "my_MM"] {
            let made = try await InkMaker.shape(firstOf: SigningDate.candidates(for: date, locale: Locale(identifier: locale), timeZone: zone), font: font)
            XCTAssertTrue(made.text.allSatisfy(\.isASCII), "\(locale) \(made.text)")
        }
        do {
            _ = try await InkMaker.shape(firstOf: ["愛"], font: font)
            XCTFail("Nothing was thrown")
        } catch { XCTAssertEqual(error as? InkError, .missingLetter("愛")) }
    }

    func testBothHandwritingFontsWriteNamesAndNameWhatTheyLack() async throws {
        for name in ["Whisper-Regular", "Allison-Regular"] {
            let font = try font(name)
            for text in ["Maren Lindqvist", "J. R. Ångström", "Željka Čović", "Łukasz"] {
                let shape = try await InkMaker.shape(text: text, font: font)
                XCTAssertGreaterThan(shape.width, shape.height, text)
            }
            do {
                _ = try await InkMaker.shape(text: "Мария", font: font)
                XCTFail("Nothing was thrown")
            } catch { XCTAssertEqual(error as? InkError, .missingLetter("М")) }
        }
    }

    /// Placed, turned and read back from the file, also on a page that is itself turned and cropped.
    func testASignatureIsInTheFileAsItWasPlacedAndTurned() async throws {
        let shape = try drawing().shape()
        for name in ["letter.pdf", "rotated.pdf"] {
            let document = try await open(name), page = document.pageSizes[0], rules = Placement.Rules(pageSize: page, keepsProportions: true)
            let before = try await document.renderPage(0, pixelWidth: 600).inkedPixels
            let upright = SignaturePlacing.frame(
                of: CGSize(width: shape.width, height: shape.height), as: .signature, at: CGPoint(x: page.width * 0.6, y: page.height * 0.7), pageSize: page, seenWidth: page.width
            )
            let mark = SignaturePlacing.mark(shape, text: "Signature", color: MarkColors.inks[3], at: upright, date: Date(timeIntervalSince1970: 1_800_000_000))
            _ = try await document.apply([.add(mark, page: 0)])
            var last = upright
            for degrees in [25.0, 90, -140] {
                let turned = Turning.set(last, to: degrees * .pi / 180, rules: rules), now = mark.placed(from: upright, to: last)
                _ = try await document.apply([try XCTUnwrap(.change(now, to: now.placed(from: last, to: turned), page: 0))])
                last = turned
                let file = folder.appendingPathComponent("signed-\(name)-\(Int(degrees)).pdf")
                try await document.save(to: file)
                let again = try await QuireEngine(fonts: appFonts()).openDocument(file), marks = try await again.marks(onPage: 0)
                XCTAssertEqual(marks.map(\.mark.text), ["Signature"])
                let read = try XCTUnwrap(marks.first?.frame)
                for (first, second) in zip(read.corners, turned.corners) { XCTAssertLessThan(MarkGeometry.distance(first, second), 0.05, "\(name) \(degrees)") }
                let after = try await again.renderPage(0, pixelWidth: 600).inkedPixels
                XCTAssertGreaterThan(after, before + 50, "\(name) \(degrees): it can be seen")
            }
        }
    }

    private func font(_ name: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Quire/Resources/Fonts/\(name).ttf"))
    }
}
