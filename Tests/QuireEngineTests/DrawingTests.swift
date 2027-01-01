import XCTest
#if canImport(PDFKit)
import PDFKit
import UIKit
#endif
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

final class DrawingTests: EngineTestCase {
    func testDrawsPages() async throws {
        let document = try await open("letter.pdf")
        let image = try await document.renderPage(0, pixelWidth: 1000)
        XCTAssertEqual(image.width, 1000)
        XCTAssertEqual(image.height, 1294)
        XCTAssertGreaterThan(image.inkedPixels, 1000)
        for index in [-1, 1, 99] {
            do {
                _ = try await document.renderPage(index, pixelWidth: 100)
                XCTFail("There is no page \(index)")
            } catch { XCTAssertTrue(error is DocumentError) }
        }
    }

    func testColours() async throws {
        let document = try await open("obstacle.pdf")
        let pixels = try await document.renderPage(0, pixelWidth: 612).pixels
        let place = ((792 - 645) * 612 + 250) * 4
        XCTAssertEqual(Array(pixels[place..<place + 3]), [153, 153, 230], "pink, blue first")
        #if canImport(CoreGraphics)
        let image = try await document.renderPage(0, pixelWidth: 612)
        var seen = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(
            data: &seen, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.draw(image, in: CGRect(x: -250, y: -645, width: 612, height: 792))
        XCTAssertTrue(seen[0] > 220 && (140...165).contains(seen[1]) && (140...165).contains(seen[2]), "red first here: \(seen)")
        #endif
    }

    func testLimitsTheSizeOfAPage() async throws {
        let document = try await open("letter.pdf")
        let image = try await document.renderPage(0, pixelWidth: 1_000_000)
        XCTAssertLessThanOrEqual(image.width * image.height, DrawingLimits.pagePixels + image.width)
        XCTAssertGreaterThan(image.width, 3000)
        let least = try await document.renderPage(0, pixelWidth: -5)
        XCTAssertEqual(least.width, 1)
    }

    func testPagesOfAbsurdShapes() async throws {
        for name in ["tall", "wide", "thin", "huge"] {
            let document = try await open("size-\(name).pdf")
            XCTAssertEqual(document.pageSizes, [CGSize(width: 612, height: 792)], name)
            _ = try? await document.renderPage(0, pixelWidth: 1206)
            _ = try? await document.renderRegion(CGRect(x: 0, y: 0, width: 10, height: 10), ofPage: 0, pixelWidth: 1206)
            _ = try? await document.page(0)
            _ = try? await document.line(at: CGPoint(x: 1, y: 1), onPage: 0)
        }
        let long = try await open("size-long.pdf")
        let image = try await long.renderPage(0, pixelWidth: 1206)
        XCTAssertLessThanOrEqual(image.height, 16_384)
    }

    func testRegionsFitTogether() async throws {
        let document = try await open("letter.pdf")
        let whole = try await document.renderPage(0, pixelWidth: 1224)
        let left = try await document.renderRegion(CGRect(x: 0, y: 100, width: 300, height: 300), ofPage: 0, pixelWidth: 1224)
        let right = try await document.renderRegion(CGRect(x: 300, y: 100, width: 300, height: 300), ofPage: 0, pixelWidth: 1224)
        let expected = try XCTUnwrap(whole.cropping(to: CGRect(x: 0, y: 100, width: 600, height: 300))).pixels
        let first = left.pixels, second = right.pixels
        var joined: [UInt8] = []
        for row in 0..<300 {
            joined += first[row * 1200..<(row + 1) * 1200]
            joined += second[row * 1200..<(row + 1) * 1200]
        }
        XCTAssertTrue(joined == expected)
        XCTAssertGreaterThan(left.inkedPixels, 100)
    }

    func testRegionsZoomFarAndStayInside() async throws {
        let document = try await open("letter.pdf")
        let deep = try await document.renderRegion(CGRect(x: 7000, y: 14_600, width: 1000, height: 1000), ofPage: 0, pixelWidth: 60_000 * 612 / 792)
        XCTAssertEqual(deep.width, 1000)
        let corner = try await document.renderRegion(CGRect(x: 500, y: 700, width: 1000, height: 1000), ofPage: 0, pixelWidth: 612)
        XCTAssertEqual([corner.width, corner.height], [112, 92])
        for region in [CGRect(x: 5000, y: 0, width: 10, height: 10), CGRect(x: 0, y: 0, width: 0, height: 0), .null, .infinite, CGRect(x: Double.nan, y: 0, width: 9, height: 9)] {
            _ = try? await document.renderRegion(region, ofPage: 0, pixelWidth: 612)
        }
    }

    func testCancelledDrawingStops() async throws {
        let document = try await open("hundred-pages.pdf")
        let tasks = (0..<100).map { index in Task { try await document.renderPage(index, pixelWidth: 2400) } }
        tasks[1...].forEach { $0.cancel() }
        _ = try await tasks[0].value
        var cancelled = 0
        for task in tasks[1...] {
            do { _ = try await task.value } catch is CancellationError { cancelled += 1 }
        }
        XCTAssertGreaterThan(cancelled, 90)
        let usable = try await document.renderPage(99, pixelWidth: 300)
        XCTAssertGreaterThan(usable.inkedPixels, 10)
    }

    func testManyCallersAtOnce() async throws {
        let first = try await open("hundred-pages.pdf"), second = try await open("letter.pdf")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<40 {
                group.addTask { _ = try await first.renderPage(index, pixelWidth: 200) }
                group.addTask { _ = try await second.page(0) }
                group.addTask {
                    let plan = try await second.plan(second.page(0).lines[1], text: "Invoice \(index % 2 == 0 ? 120 : 345)")
                    if index % 10 == 0 { _ = try? await second.apply(plan) }
                }
            }
            while let result = await group.nextResult() {
                if case .failure(let error) = result, error as? EngineError != .outOfDate { throw error }
            }
        }
    }

    /// Documents, pages and plans can go in any order, on any thread.
    func testHandlesAreFreedSafely() async throws {
        for _ in 0..<30 {
            var document: QuireDocument? = try await open("letter.pdf")
            let plan = try await document?.plan(document!.page(0).lines[1], text: "Invoice 120")
            let pending = Task { [document] in try await document?.renderPage(0, pixelWidth: 800) }
            document = nil
            XCTAssertNotNil(plan)
            pending.cancel()
        }
    }

    func testSpeed() async throws {
        let file = try fixture("hundred-pages.pdf")
        let fonts = try appFonts()
        var opening: [Double] = [], drawing: [Double] = [], planning: [Double] = [], applying: [Double] = []
        for round in 0..<5 {
            var start = Date()
            let document = try await QuireEngine(fonts: fonts).openDocument(file)
            XCTAssertEqual(document.pageSizes.count, 100)
            _ = try await document.renderPage(0, pixelWidth: 1206)
            opening.append(-start.timeIntervalSinceNow)
            start = Date()
            for page in 1...10 { _ = try await document.renderPage(page, pixelWidth: 1206) }
            drawing.append(-start.timeIntervalSinceNow / 10)
            let line = try await document.page(50 + round).lines[3]
            start = Date()
            let plan = try await document.plan(line, text: line.text + " again")
            planning.append(-start.timeIntervalSinceNow)
            start = Date()
            if plan.canApply {
                _ = try await document.apply(plan, accepting: plan.requiredConsent)
                applying.append(-start.timeIntervalSinceNow)
            }
        }
        #if canImport(PDFKit)
        // What the app used before, on the same page sizes.
        var theirOpening: [Double] = [], theirDrawing: [Double] = []
        for _ in 0..<5 {
            func draw(_ page: PDFPage) {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                _ = UIGraphicsImageRenderer(size: CGSize(width: 1206, height: 1561), format: format).image { context in
                    context.cgContext.translateBy(x: 0, y: 1561)
                    context.cgContext.scaleBy(x: 1206 / 612, y: -1206 / 612)
                    page.draw(with: .cropBox, to: context.cgContext)
                }.cgImage
            }
            var start = Date()
            let document = try XCTUnwrap(PDFDocument(url: file))
            _ = (0..<document.pageCount).map { document.page(at: $0)?.bounds(for: .cropBox) }
            draw(try XCTUnwrap(document.page(at: 0)))
            theirOpening.append(-start.timeIntervalSinceNow)
            start = Date()
            for page in 1...10 { draw(try XCTUnwrap(document.page(at: page))) }
            theirDrawing.append(-start.timeIntervalSinceNow / 10)
        }
        print("MEASURED the same with PDFKit: open and draw the first \(median(theirOpening)); draw a page \(median(theirDrawing))")
        #endif
        func median(_ values: [Double]) -> String {
            values.isEmpty ? "none" : String(format: "%.0f ms", values.sorted()[values.count / 2] * 1000)
        }
        print("MEASURED open 100 pages and draw the first: \(median(opening)); draw a page 1206 pixels wide: \(median(drawing)); "
            + "plan an edit: \(median(planning)); apply and check it: \(median(applying))")
    }
}
