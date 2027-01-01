import XCTest
@testable import QuireCore

final class PageGeometryTests: XCTestCase {
    func testAPointFindsItsWayBack() {
        let crop = CGRect(x: 36, y: 50, width: 500, height: 700), place = CGPoint(x: 136, y: 250)
        for rotation in [0, 90, 180, 270, -90, 450] {
            let shown = PageGeometry.displayed(CGRect(origin: place, size: .zero), cropBox: crop, rotation: rotation)
            let isSideways = rotation % 180 != 0
            let point = CGPoint(x: shown.minX / (isSideways ? 700 : 500), y: shown.minY / (isSideways ? 500 : 700))
            let own = PageGeometry.own(point, cropBox: crop, rotation: rotation)
            XCTAssertEqual(own.x, place.x, accuracy: 0.001, "\(rotation)")
            XCTAssertEqual(own.y, place.y, accuracy: 0.001, "\(rotation)")
        }
    }
}

final class PageLayoutTests: XCTestCase {
    private let sizes = [CGSize(width: 100, height: 200), CGSize(width: 400, height: 100), CGSize(width: 0, height: 9), CGSize(width: 1, height: 100_000)]

    func testMixedAndBrokenSizes() {
        let layout = PageLayout(pageSizes: sizes, width: 400, gap: 10)
        XCTAssertEqual(layout.frame(of: 0), CGRect(x: 0, y: 0, width: 400, height: 800))
        XCTAssertEqual(layout.frame(of: 1), CGRect(x: 0, y: 810, width: 400, height: 100))
        XCTAssertEqual(layout.frame(of: 2).height, 566)
        XCTAssertEqual(layout.frame(of: 3).height, 20_000)
        XCTAssertEqual(layout.height, layout.frame(of: 3).maxY)
    }

    func testVisiblePages() {
        let layout = PageLayout(pageSizes: sizes, width: 400, gap: 10)
        XCTAssertEqual(layout.pages(from: 0, to: 700), 0..<1)
        XCTAssertEqual(layout.pages(from: 790, to: 815), 0..<2)
        XCTAssertEqual(layout.pages(from: -500, to: -1), 0..<0)
        XCTAssertEqual(layout.pages(from: -500, to: 5), 0..<1)
        XCTAssertEqual(layout.pages(from: 99_999, to: 100_000), 0..<0)
        XCTAssertEqual(PageLayout(pageSizes: [], width: 400, gap: 10).pages(from: 0, to: 10), 0..<0)
    }

    func testPositionsSurviveAnotherWidth() {
        let pages = Array(repeating: CGSize(width: 612, height: 792), count: 1_000)
        let portrait = PageLayout(pageSizes: pages, width: 402, gap: 8)
        let landscape = PageLayout(pageSizes: pages, width: 874, gap: 8)
        for page in [0, 1, 499, 999] {
            let position = ReadingPosition(page: page, offset: 0.4)
            let found = landscape.position(at: landscape.y(of: portrait.position(at: portrait.y(of: position))))
            XCTAssertEqual(found.page, page)
            XCTAssertEqual(found.offset, 0.4, accuracy: 0.001)
        }
        XCTAssertEqual(portrait.y(of: ReadingPosition(page: 5_000, offset: .nan)), portrait.frame(of: 999).minY)
    }

    func testPicturesStayWithinTheirMemory() {
        let letter = CGSize(width: 612, height: 792)
        XCTAssertEqual(PageLayout.pixelWidth(for: letter, width: 402, scale: 3, maxPixels: 16_000_000), 1206)
        for size in [letter, CGSize(width: 14_400, height: 14_400), CGSize(width: 10, height: 14_400), CGSize(width: 14_400, height: 10)] {
            let width = CGFloat(PageLayout.pixelWidth(for: size, width: 402, scale: 24, maxPixels: 16_000_000))
            XCTAssertLessThanOrEqual(width * width * PageLayout.aspect(size), 16_000_000)
        }
    }

    func testRotatedRectangles() {
        let crop = CGRect(x: 10, y: 20, width: 100, height: 200)
        let rect = CGRect(x: 20, y: 40, width: 30, height: 5)
        XCTAssertEqual(PageGeometry.displayed(rect, cropBox: crop, rotation: 0), CGRect(x: 10, y: 175, width: 30, height: 5))
        XCTAssertEqual(PageGeometry.displayed(rect, cropBox: crop, rotation: 90), CGRect(x: 20, y: 10, width: 5, height: 30))
        XCTAssertEqual(PageGeometry.displayed(rect, cropBox: crop, rotation: 180), CGRect(x: 60, y: 20, width: 30, height: 5))
        XCTAssertEqual(PageGeometry.displayed(rect, cropBox: crop, rotation: -90), CGRect(x: 175, y: 60, width: 5, height: 30))
    }
}

final class PageTextSearchTests: XCTestCase {
    private func found(_ query: String, in text: String) -> [String] {
        (PageTextSearch(query)?.matches(in: text) ?? []).map { (text as NSString).substring(with: $0) }
    }

    func testIgnoresCaseAccentsAndLineBreaks() {
        XCTAssertEqual(found("cafe", in: "Café, CAFÉ, cafe\u{301}s"), ["Café", "CAFÉ", "cafe\u{301}"])
        XCTAssertEqual(found("office", in: "o\u{FB03}ce"), ["o\u{FB03}ce"])
        XCTAssertEqual(found(" rental  agreement ", in: "a Rental\n  Agreement."), ["Rental\n  Agreement"])
        XCTAssertEqual(found("aa", in: "aaaa"), ["aa", "aa"])
        XCTAssertEqual(found("x", in: "😀 x"), ["x"])
        XCTAssertEqual(found("missing", in: "text"), [])
        XCTAssertNil(PageTextSearch(" \n"))
    }

    func testExcerptsStartAndEndWithWholeWords() {
        let text = "The tenant shall pay the rent on the first\nday of every month."
        let range = PageTextSearch("rent")!.matches(in: text)[0]
        XCTAssertEqual(PageTextSearch.excerpt(from: text, around: range, reach: 14), .init(before: "pay the ", match: "rent", after: " on the first"))
        XCTAssertEqual(PageTextSearch.excerpt(from: text, around: range, reach: 500), .init(before: "The tenant shall pay the ", match: "rent", after: " on the first day of every month."))
    }

    func testExcerptsAtTheEdgesOfAPage() {
        let range = PageTextSearch("the")!.matches(in: "The tenant")[0]
        XCTAssertEqual(PageTextSearch.excerpt(from: "The tenant", around: range), .init(before: "", match: "The", after: " tenant"))
        let last = PageTextSearch("tenant")!.matches(in: "The tenant")[0]
        XCTAssertEqual(PageTextSearch.excerpt(from: "The tenant", around: last), .init(before: "The ", match: "tenant", after: ""))
    }

    func testFastEnoughForLongDocuments() {
        let page = String(repeating: "The tenant shall pay the rent, café and größe. ", count: 60)
        let search = PageTextSearch("month")!
        let start = Date()
        for _ in 0..<100 { XCTAssertEqual(search.matches(in: page).count, 0) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }
}

final class NightColorTests: XCTestCase {
    private func night(_ red: Double, _ green: Double, _ blue: Double) -> (red: Double, green: Double, blue: Double) {
        NightColors.apply(red: red, green: green, blue: blue)
    }

    func testPaperAndTextSwap() {
        let paper = night(1, 1, 1)
        XCTAssertEqual(paper.red * 255, 0x16, accuracy: 1)
        XCTAssertEqual(paper.blue * 255, 0x0F, accuracy: 1)
        let text = night(0, 0, 0)
        XCTAssertEqual(text.red * 255, 0xDC, accuracy: 1)
    }

    func testColoursKeepTheirHue() {
        let red = night(0.7, 0.1, 0.1)
        XCTAssertGreaterThan(red.red, red.green + 0.3)
        let blue = night(0.1, 0.1, 0.7)
        XCTAssertGreaterThan(blue.blue, blue.red + 0.1)
    }
}
