import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The font of a field as far as its name tells: enough to find the same one or a close one on the iPhone.
struct FieldFace: Hashable, Sendable {
    enum Kind: Sendable { case sans, serif, mono }

    /// Without the letters that mark a subset.
    let name: String
    let kind: Kind
    let isBold: Bool
    let isItalic: Bool

    init(_ pdfName: String) {
        let parts = pdfName.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        let isSubset = parts.count == 2 && parts[0].count == 6 && parts[0].allSatisfy { $0.isASCII && $0.isUppercase }
        name = isSubset ? String(parts[1]) : pdfName
        let plain = name.lowercased()
        func has(_ words: [String]) -> Bool { words.contains { plain.contains($0) } }
        kind = has(["courier", "mono", "consol", "typewriter", "menlo"]) ? .mono
            : has(["times", "roman", "georgia", "garamond", "minion", "palatino", "cambria", "serif"]) && !plain.contains("sans") ? .serif : .sans
        isBold = has(["bold", "black", "heavy"])
        isItalic = has(["italic", "oblique"])
    }

    /// The iPhone's fonts that come closest, best first. The field's own name goes before these.
    var systemNames: [String] {
        let style = isBold ? isItalic ? 3 : 2 : isItalic ? 1 : 0
        let helvetica = ["Helvetica", "Helvetica-Oblique", "Helvetica-Bold", "Helvetica-BoldOblique"][style]
        switch kind {
        case .sans:
            let arial = ["ArialMT", "Arial-ItalicMT", "Arial-BoldMT", "Arial-BoldItalicMT"][style]
            return name.lowercased().contains("arial") ? [arial, helvetica] : [helvetica, arial]
        case .serif: return [["TimesNewRomanPSMT", "TimesNewRomanPS-ItalicMT", "TimesNewRomanPS-BoldMT", "TimesNewRomanPS-BoldItalicMT"][style], "Georgia"]
        case .mono:
            return [
                ["Courier", "Courier-Oblique", "Courier-Bold", "Courier-BoldOblique"][style],
                ["CourierNewPSMT", "CourierNewPS-ItalicMT", "CourierNewPS-BoldMT", "CourierNewPS-BoldItalicMT"][style]
            ]
        }
    }

    /// The font's box above and below the baseline, in em. The engine centres text by it, so the letters stay where they are
    /// when its picture takes their place.
    var box: (up: Double, down: Double) {
        switch kind {
        case .sans: return (isBold ? 0.983 : 0.949, 0.207)
        case .serif: return (isBold ? 0.936 : 0.899, 0.217)
        case .mono: return (0.8595, 0.1955)
        }
    }
}

/// Where the text of a field stands, for typing in it. The same rules as in core/src/forms_look.cpp, in the page's points.
struct FieldLayout: Equatable, Sendable {
    /// Of the field with its text upright.
    let box: CGSize
    let border: Double
    let size: Double
    /// From the top of the field to the (first) baseline.
    let baseline: Double
    /// From one line to the next.
    let line: Double

    /// Left and right of the text. Cells have none.
    let margin: Double

    private static let usual = 12.0, least = 4.0

    /// `width` is that of a letter in em. `own` is the font's box, if the font is known better than by its name.
    init(_ field: FormField, text: String, own: (up: Double, down: Double)? = nil, width: (Character) -> Double) {
        let isSideways = field.rotation % 180 != 0
        box = isSideways ? CGSize(width: field.area.height, height: field.area.width) : field.area.size
        border = field.padding / 2
        let font = own ?? FieldFace(field.fontName).box, high = font.up + font.down, height = Double(box.height)
        let isMultiline = field.traits.contains(.multiline), isComb = field.traits.contains(.comb)
        var size = field.fontSize > 0 ? field.fontSize : Self.usual
        if field.traits.contains(.autoSize), field.kind != .list {
            size = Self.fitting(field, text, box: box, border: border, font: font, width: width)
        }
        self.size = size
        line = high * size
        margin = isComb ? 0 : 2 * border
        if isMultiline {
            baseline = min(2 * border + line, max(height - border - font.down * size, font.up * size))
        } else if 0.72 * size > height - 2 * border {
            baseline = height - border - font.down * size
        } else {
            baseline = height / 2 + (font.up - font.down) / 2 * size
        }
    }

    private static func fitting(
        _ field: FormField, _ text: String, box: CGSize, border: Double, font: (up: Double, down: Double), width: (Character) -> Double
    ) -> Double {
        let room = max(0.1, Double(box.width) - 4 * border), height = Double(box.height), high = font.up + font.down
        if field.traits.contains(.multiline) {
            func fits(_ size: Double) -> Bool {
                let lines = Self.lines(text, room: room / size, width: width)
                return (Double(lines) * high + (lines > 1 ? font.down : 0)) * size <= height - (lines > 1 ? 4 : 3) * border + 1e-6
            }
            if fits(usual) { return usual }
            var low = least, most = usual
            while most - low > 1.0 / 16 {
                let middle = (low + most) / 2
                if fits(middle) { low = middle } else { most = middle }
            }
            return low
        }
        var size = (height - 3 * border) / high
        if field.traits.contains(.comb) {
            let widest = text.map(width).max() ?? 0
            if widest > 0 { size = min(size, Double(box.width) / Double(max(field.maxLength ?? 1, 1)) / widest) }
        } else {
            let length = text.reduce(0) { $0 + width($1) }
            if length > 0 { size = min(size, room / length) }
        }
        return min(max(size, least), 300)
    }

    /// How many lines a text takes up, for a width in em.
    static func lines(_ text: String, room: Double, width: (Character) -> Double) -> Int {
        var count = 1, used = 0.0, word = 0.0, isFirst = true
        for letter in text {
            if letter.isNewline {
                count += 1
                (used, word, isFirst) = (0, 0, true)
                continue
            }
            let own = width(letter)
            used += own
            if letter.isWhitespace {
                (word, isFirst) = (0, false)
                continue
            }
            word += own
            guard used > room else { continue }
            if isFirst {
                // One word that is longer than the line.
                guard word > own else { continue }
                (used, word) = (own, own)
            } else {
                (used, isFirst) = (word, true)
            }
            count += 1
        }
        return count
    }

    // MARK: Cells

    /// For a field with cells: the space before the first letter and the one to add after each, so that every letter stands in
    /// the middle of its cell. `widths` are those of the letters as shown, in the same unit as `cell`.
    static func cells(_ widths: [Double], cell: Double, count: Int, alignment: FormField.Alignment) -> (lead: Double, gaps: [Double]) {
        let spare = max(count - widths.count, 0), skipped = alignment == .left ? 0 : alignment == .center ? spare / 2 : spare
        guard let first = widths.first else { return ((Double(min(skipped, max(count - 1, 0))) + 0.5) * cell, []) }
        let gaps = widths.indices.map { $0 + 1 < widths.count ? cell - (widths[$0] + widths[$0 + 1]) / 2 : 0 }
        return ((Double(skipped) + 0.5) * cell - first / 2, gaps)
    }
}

/// How fields are made easy to find, without colouring the page.
enum FieldTint {
    /// How strong the accent is over a field that can be filled in.
    static func strength(isNight: Bool, hasMoreContrast: Bool) -> Double { hasMoreContrast ? 0.22 : isNight ? 0.16 : 0.08 }
    /// And around one that has to be.
    static func edge(hasMoreContrast: Bool) -> Double { hasMoreContrast ? 1 : 0.55 }

    /// The colour that most of a picture has: the paper of a field, whatever stands on it. nil without a picture. Colours are
    /// 0xRRGGBB; those that hardly differ count together.
    static func paper(_ pixels: [UInt32]) -> UInt32? {
        var counts: [UInt32: (count: Int, first: UInt32)] = [:]
        for pixel in pixels { counts[pixel & 0xF8F8F8, default: (0, pixel)].count += 1 }
        return counts.max { ($0.value.count, $0.key) < ($1.value.count, $1.key) }?.value.first
    }
}
