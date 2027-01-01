import Foundation

/// Finds words in a page's text, ignoring case, accents, and where the lines break.
struct PageTextSearch: Sendable {
    struct Excerpt: Equatable, Sendable {
        var before: String
        var match: String
        var after: String
    }

    private let query: [UInt16]

    init?(_ text: String) {
        let folded = Self.fold(text)
        var units = folded.units
        while units.last == Self.space { units.removeLast() }
        while units.first == Self.space { units.removeFirst() }
        guard !units.isEmpty else { return nil }
        query = units
    }

    /// Ranges in UTF-16 units, as Apple's text interfaces count them.
    func matches(in text: String) -> [NSRange] {
        let page = Self.fold(text)
        var result: [NSRange] = []
        var index = 0
        while index + query.count <= page.units.count {
            if page.units[index] == query[0], page.units[index..<(index + query.count)].elementsEqual(query) {
                let start = page.starts[index]
                let end = page.ends[index + query.count - 1]
                result.append(NSRange(location: start, length: end - start))
                index += query.count
            } else {
                index += 1
            }
        }
        return result
    }

    /// The match with the words around it, on one line.
    static func excerpt(from text: String, around range: NSRange, reach: Int = 60) -> Excerpt {
        let source = text as NSString
        let start = max(0, range.location - reach)
        let end = min(source.length, NSMaxRange(range) + reach)
        func part(_ from: Int, _ to: Int) -> String {
            // An empty range would be widened to a whole character.
            guard to > from else { return "" }
            return oneLine(source.substring(with: source.rangeOfComposedCharacterSequences(for: NSRange(location: from, length: to - from))))
        }
        var before = part(start, range.location)
        var after = part(NSMaxRange(range), end)
        // Cut words are dropped.
        if start > 0 { before = before.firstIndex(of: " ").map { String(before[before.index(after: $0)...]) } ?? "" }
        if end < source.length { after = after.lastIndex(of: " ").map { String(after[..<$0]) } ?? "" }
        return Excerpt(before: before, match: oneLine(source.substring(with: range)), after: after)
    }

    private static func oneLine(_ text: String) -> String {
        var result = ""
        for character in text {
            if character.isWhitespace {
                if result.last != " " { result.append(" ") }
            } else {
                result.append(character)
            }
        }
        return result
    }

    private static let space: UInt16 = 32

    private struct Folded {
        var units: [UInt16] = []
        var starts: [Int] = []
        var ends: [Int] = []
    }

    /// Lower case without accents, every run of white space as one space, and where each unit came from.
    private static func fold(_ text: String) -> Folded {
        var result = Folded()
        var offset = 0
        func add(_ unit: UInt16, length: Int) {
            if unit == space, result.units.last == space {
                result.ends[result.ends.count - 1] = offset + length
                return
            }
            result.units.append(unit)
            result.starts.append(offset)
            result.ends.append(offset + length)
        }
        for scalar in text.unicodeScalars {
            let length = scalar.value > 0xFFFF ? 2 : 1
            switch scalar.value {
            case 65...90: add(UInt16(scalar.value) + 32, length: length)
            case 33...126: add(UInt16(scalar.value), length: length)
            default:
                if scalar.properties.isWhitespace || scalar.value < 32 {
                    add(space, length: length)
                } else if scalar.properties.generalCategory == .nonspacingMark {
                    if !result.ends.isEmpty { result.ends[result.ends.count - 1] = offset + length }
                } else {
                    // Ligatures such as "ffi" count as their letters.
                    let isLigature = (0xFB00...0xFB06).contains(scalar.value)
                    let letters = isLigature ? String(scalar).decomposedStringWithCompatibilityMapping : String(scalar)
                    for unit in letters.foldedForSearch.utf16 { add(unit, length: length) }
                }
            }
            offset += length
        }
        return result
    }
}
