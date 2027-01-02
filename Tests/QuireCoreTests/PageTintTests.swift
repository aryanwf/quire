import XCTest
@testable import QuireCore

final class PageTintTests: XCTestCase {
    private func parts(_ color: UInt32) -> [Double] { [16, 8, 0].map { Double(color >> UInt32($0) & 0xFF) / 255 } }
    private func apply(_ rows: [[Double]], to pixel: [Double]) -> [Double] {
        rows.map { min(max($0[0] * pixel[0] + $0[1] * pixel[1] + $0[2] * pixel[2] + $0[3], 0), 1) }
    }
    private func night(_ pixel: [Double]) -> [Double] {
        let found = NightColors.apply(red: pixel[0], green: pixel[1], blue: pixel[2])
        return [found.red, found.green, found.blue]
    }

    func testByDayThePageIsMultiplied() {
        for color in MarkColors.markers {
            let marker = parts(color), rows = PageTint.rows(for: color, isNight: false)
            for pixel in [[1.0, 1, 1], [0, 0, 0], [0.5, 0.5, 0.5], [0.9, 0.2, 0.4]] {
                for (found, wanted) in zip(apply(rows, to: pixel), zip(pixel, marker).map(*)) { XCTAssertEqual(found, wanted, accuracy: 1e-12) }
            }
        }
    }

    /// The same as marking by day and then turning the page dark, which is how the stored picture is made.
    func testAtNightGreysAreExact() {
        for color in MarkColors.markers + [0xFFFFFF, 0xFFFF00, 0x00FFFF] {
            let marker = parts(color), rows = PageTint.rows(for: color, isNight: true)
            for step in 0...255 {
                let grey = Double(step) / 255, shown = night([grey, grey, grey])
                for (found, wanted) in zip(apply(rows, to: shown), night(marker.map { $0 * grey })) {
                    XCTAssertEqual(found, wanted, accuracy: 1e-9, "\(String(color, radix: 16)) on \(step)")
                }
            }
        }
    }

    func testWordsStayReadable() {
        for color in MarkColors.markers {
            let day = PageTint.rows(for: color, isNight: false), dark = PageTint.rows(for: color, isNight: true)
            XCTAssertEqual(apply(day, to: [0, 0, 0]), [0, 0, 0], "black letters")
            let letters = night([0, 0, 0]), paper = apply(dark, to: night([1, 1, 1]))
            for (found, wanted) in zip(apply(dark, to: letters), letters) { XCTAssertEqual(found, wanted, accuracy: 1e-9, "light letters") }
            XCTAssertGreaterThan(letters[0] - paper[0], 0.4, "and the paper stays dark")
        }
    }

    /// The factors go into 16 bits with 12 behind the point.
    func testFactorsFitThePicturesArithmetic() {
        for color in MarkColors.markers { for isNight in [false, true] { for row in PageTint.rows(for: color, isNight: isNight) { for factor in row { XCTAssertLessThan(abs(factor), 7.9) } } } }
    }
}
