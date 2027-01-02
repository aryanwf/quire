import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A line of text that is printed on the page.
struct PrintedLine: Equatable, Sendable {
    let text: String
    /// In points from the top left of the page as displayed.
    let area: CGRect
    /// Degrees, clockwise as seen on the page.
    var angle = 0.0
}

/// What to call the fields of a page, for VoiceOver and in the history. Many forms have no names for people, only
/// "topmostSubform[0].Page1[0].f1_1[0]", but a sighted reader sees what is printed next to the box. So that is looked for.
///
/// It can be wrong, where a form is laid out in an unusual way.
enum FieldNames {
    static let longest = 100

    /// By `FormField.id`. Every field gets a name.
    static func names(for page: PageForm, lines: [PrintedLine]) -> [Int: String] {
        var names: [Int: String] = [:]
        for rotation in Set(page.fields.map(\.rotation)) {
            var finder = Finder(fields: page.fields.filter { $0.rotation == rotation }, lines: lines, rotation: rotation)
            names.merge(finder.names()) { first, _ in first }
        }
        // What the author says, unless that is as technical as the name.
        for field in page.fields {
            guard let label = authorLabel(of: field) else { continue }
            let twins = page.fields.filter { $0.number == field.number && $0.authorLabel == field.authorLabel }
            guard field.kind.isSwitch, twins.count > 1 else {
                names[field.id] = label
                continue
            }
            let own = names[field.id] ?? readable(field.choice)
            names[field.id] = shortened([shortened(label, to: 70), own].compactMap { $0 }.joined(separator: ": "))
        }
        var counts: [FormField.Kind: Int] = [:]
        for field in page.fields {
            counts[field.kind, default: 0] += 1
            if names[field.id] == nil {
                names[field.id] = technicalName(of: field) ?? "\(FieldWords.type(of: field)) \(counts[field.kind] ?? 0)"
            }
        }
        return names
    }

    /// Without looking at the page.
    static func name(of field: FormField) -> String? { authorLabel(of: field) ?? technicalName(of: field) }

    private static func technicalName(of field: FormField) -> String? {
        let own = readable(field.name.split(separator: ".").last.map(String.init) ?? "")
        guard field.kind == .radioButton, let choice = readable(field.choice) else { return own }
        return own.map { "\($0): \(choice)" } ?? choice
    }

    static func authorLabel(of field: FormField) -> String? {
        let label = oneLine(field.authorLabel), last = field.name.split(separator: ".").last.map(String.init) ?? ""
        guard label.contains(where: \.isLetter), label != field.name, label != last, plain(label) != plain(last) || readable(last) == label else { return nil }
        // One word with the marks of a program's name.
        if !label.contains(" "), label.contains(where: { "_[]{}".contains($0) || $0.isNumber }) || label.contains(".") && label.last != "." { return nil }
        return shortened(label.trimmingCharacters(in: CharacterSet(charactersIn: " :")))
    }

    private static func plain(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }

    private static let empty: Set<String> = [
        "text", "field", "textfield", "check", "box", "checkbox", "button", "radio", "radiobutton", "group", "undefined", "untitled", "fill", "form",
        "page", "subform", "topmost", "topmostsubform", "combo", "combobox", "dropdown", "list", "listbox", "signature", "numericfield", "datefield", "date", "choice",
        "cb", "rb", "tf", "txt", "chk", "ft", "sf", "dt", "lst", "nb", "tb", "ff", "imm", "row", "cell", "table", "item", "line", "no", "on", "off"
    ]

    /// "FirstName_2[0]" becomes "First name 2". nil if it says nothing to people.
    static func readable(_ name: String) -> String? {
        var text = name
        if let index = text.firstIndex(where: { "[(".contains($0) }), text[index...].dropFirst().first?.isNumber == true { text = String(text[..<index]) }
        var words: [String] = [], word = ""
        func close() {
            if !word.isEmpty { words.append(word) }
            word = ""
        }
        var previous: Character?
        for character in text {
            guard character.isLetter || character.isNumber || "'’&/".contains(character) else {
                close()
                previous = nil
                continue
            }
            if let previous, previous.isLowercase && character.isUppercase || previous.isNumber != character.isNumber { close() }
            word.append(character)
            previous = character
        }
        close()
        while words.count > 1, let first = words.first, first.count <= 3, empty.contains(first.lowercased()) { words.removeFirst() }
        let telling = words.filter { word in
            word.count >= 3 && !empty.contains(word.lowercased()) && word.lowercased().contains { "aeiouyäöüéèêàáíóúåæø".contains($0) || !$0.isASCII }
        }
        guard !telling.isEmpty else { return nil }
        let joined = words.enumerated().map { index, word in
            index > 0 && word.dropFirst().allSatisfy(\.isLowercase) ? word.lowercased() : word
        }.joined(separator: " ")
        return shortened(joined.prefix(1).uppercased() + joined.dropFirst())
    }

    static func oneLine(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// Cut between words.
    static func shortened(_ text: String, to length: Int = longest) -> String {
        guard text.count > length else { return text }
        let start = text.prefix(length)
        let end = start.lastIndex(of: " ").flatMap { start.distance(from: start.startIndex, to: $0) > length / 2 ? $0 : nil } ?? start.endIndex
        return start[..<end].trimmingCharacters(in: CharacterSet(charactersIn: " ,;:-–")) + "…"
    }
}

// MARK: - The printed text

/// Works as if the text of the fields stood upright.
private struct Finder {
    /// A line or a part of it, without leader dots.
    private struct Piece {
        let text: String
        let area: CGRect
        /// Dots lead from it to the next thing on its right.
        let leads: Bool
        /// Only a number such as "16a", which stands for a line that is described elsewhere.
        let isTag: Bool
        /// It says something by itself.
        let isTelling: Bool
        /// It ended with a colon or a full stop.
        let isClosed: Bool
        /// A bullet or a number stands before it.
        let isItem: Bool
    }

    private struct Box {
        let field: FormField
        let area: CGRect
    }

    private let boxes: [Box]
    private let pieces: [Piece]
    /// Places of pieces that name a check box, so they aren't the title of anything else.
    private var claimed: [CGRect] = []
    /// The last question that was answered with Yes or No.
    private var asked: (text: String, box: CGRect)?

    init(fields: [FormField], lines: [PrintedLine], rotation: Int) {
        let turn = { Self.upright($0, rotation: rotation) }
        boxes = fields.map { Box(field: $0, area: turn($0.area)) }
        let areas = boxes.map(\.area)
        pieces = lines.filter { line in
            let off = (line.angle - Double(rotation)).truncatingRemainder(dividingBy: 360)
            return min(abs(off), 360 - abs(off)) < 3
        }.flatMap { Self.pieces(of: $0.text, area: turn($0.area), around: areas) }
    }

    /// Turns the page so that text with this turn stands upright. Where its corner ends up doesn't matter.
    private static func upright(_ area: CGRect, rotation: Int) -> CGRect {
        switch rotation {
        case 90: return CGRect(x: area.minY, y: -area.maxX, width: area.height, height: area.width)
        case 180: return CGRect(x: -area.maxX, y: -area.maxY, width: area.width, height: area.height)
        case 270: return CGRect(x: -area.maxY, y: area.minX, width: area.height, height: area.width)
        default: return area
        }
    }

    // MARK: Cutting lines

    /// A line that runs past boxes is cut at them, and after leader dots. Where its letters stand is estimated from usual widths.
    private static func pieces(of text: String, area: CGRect, around boxes: [CGRect]) -> [Piece] {
        // Letters the file doesn't name are mostly spaces of a special kind.
        let letters = text.map { $0 == "\u{FFFD}" || $0.unicodeScalars.allSatisfy { $0.value < 32 || (0xE000...0xF8FF).contains($0.value) } ? " " : $0 }
        guard !letters.isEmpty, area.width > 0 else { return [] }
        var cuts = Set<Int>()
        for start in letters.indices.dropFirst() where !isFilling(letters[start]) && isFilling(letters[start - 1]) {
            let dots = letters[..<start].reversed().prefix(while: isFilling).filter { !$0.isWhitespace }
            if dots.count >= 3 || dots.contains("…") { cuts.insert(start) }
        }
        var ends: [Double] = [], sum = 0.0
        for letter in letters {
            sum += width(of: letter)
            ends.append(sum)
        }
        func x(after index: Int) -> Double { index < 0 ? area.minX : area.minX + ends[index] / sum * area.width }
        let gaps = letters.indices.filter { $0 > 0 && letters[$0].isWhitespace && !letters[$0 - 1].isWhitespace }
        for box in boxes where box.minX > area.minX + 2 && box.maxX < area.maxX - 2 && min(box.maxY, area.maxY) - max(box.minY, area.minY) > 0.6 * area.height {
            // Between two words, as near to both edges of the box as possible.
            for edge in [box.minX, box.maxX] {
                guard let gap = gaps.min(by: { abs(x(after: $0) - edge) < abs(x(after: $1) - edge) }), abs(x(after: gap) - edge) < 3 * area.height else { continue }
                cuts.insert(gap + 1)
            }
        }
        // Dots to write on can begin before the box and go on into it.
        for box in boxes where box.minX > area.minX + 2 && box.minX < area.maxX - 8 && min(box.maxY, area.maxY) - max(box.minY, area.minY) > 0.6 * min(area.height, box.height) {
            guard let gap = gaps.min(by: { abs(x(after: $0) - box.minX) < abs(x(after: $1) - box.minX) }), abs(x(after: gap) - box.minX) < 2 * area.height,
                  letters[(gap + 1)...].allSatisfy({ isFilling($0) || $0 == "/" }) else { continue }
            cuts.insert(gap + 1)
        }
        var found: [Piece] = [], start = 0
        for end in cuts.sorted() + [letters.count] where end > start {
            let first = letters[start..<end].firstIndex { !$0.isWhitespace } ?? start, left = x(after: first - 1)
            if let piece = piece(String(letters[start..<end]), CGRect(x: left, y: area.minY, width: max(x(after: end - 1) - left, 1), height: area.height)) { found.append(piece) }
            start = end
        }
        return found
    }

    private static func isFilling(_ letter: Character) -> Bool { letter.isWhitespace || filling.contains(letter) }

    private static func width(of letter: Character) -> Double {
        if "iljtfrI.,:;'|!() ".contains(letter) { return 0.3 }
        if letter.isUppercase { return 0.68 }
        return "mw—".contains(letter) ? 0.8 : 0.53
    }

    private static let filling: Set<Character> = [".", "…", "·", "_", "․", "‥"]

    private static func piece(_ text: String, _ area: CGRect) -> Piece? {
        let letters = Array(text)
        // Leader dots at the end, with or without spaces.
        var end = letters.count, dots = 0
        while end > 0, letters[end - 1].isWhitespace || filling.contains(letters[end - 1]) || "▶►▸→".contains(letters[end - 1]) {
            if filling.contains(letters[end - 1]) { dots += letters[end - 1] == "…" ? 3 : 1 }
            end -= 1
        }
        let isClosed = end > 0 && ":.".contains(letters[end - 1]) || dots == 1
        let leads = dots >= 2 || letters[end...].contains { "▶►▸→".contains($0) }
        // One dot ends a sentence or an abbreviation.
        if dots == 1, end < letters.count, letters[end] == "." { end += 1 }
        var words = FieldNames.oneLine(String(letters[..<end]))
        let first = words.split(separator: " ").first.map(String.init) ?? ""
        let startsItem = "•●■□▪◦▶►".contains(words.first ?? " ") || (first.count <= 4 && first.contains { $0.isNumber || ").".contains($0) } && first != words)
            || first.count == 1 && first != words && !"aAIàyYoOeE".contains(first)
        while let first = words.first, "•●■□▪◦▶►_.,;/–—{}|❏☐❑".contains(first) || first.isWhitespace { words.removeFirst() }
        while let last = words.last, ":_$€£".contains(last) || last.isWhitespace { words.removeLast() }
        guard words.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        let core = words.filter { $0.isLetter || $0.isNumber }
        let isTag = core.count <= 4 && core.first?.isNumber == true && core.filter(\.isLetter).count <= 1 || core.count == 1
        let isMark = words.hasPrefix("(") && words.hasSuffix(")") && core.count <= 2
        return Piece(text: words, area: area, leads: leads, isTag: isTag || isMark, isTelling: !isTag && !isMark && words.split(separator: " ").contains { word in word.filter(\.isLetter).count >= 2 && !word.contains(where: \.isNumber) }, isClosed: isClosed, isItem: startsItem)
    }

    // MARK: Names

    mutating func names() -> [Int: String] {
        var names: [Int: String] = [:]
        let switches = boxes.filter { $0.field.kind.isSwitch }
        for row in rows(of: switches) { nameRow(row, &names) }
        let areBelow = boxesWithTextBelow()
        for group in groups() {
            let area = group.dropFirst().reduce(group[0].area) { $0.union($1.area) }
            guard let name = nameOfText(group[0], area: area, members: Set(group.map(\.field.id)), isBelow: areBelow.contains(group[0].field.id), known: names) else { continue }
            for (index, box) in group.enumerated() {
                names[box.field.id] = group.count == 1 ? name : "\(FieldNames.shortened(name, to: 80)), part \(index + 1) of \(group.count)"
            }
        }
        return names
    }

    private func isOnRow(_ first: CGRect, _ second: CGRect) -> Bool {
        min(first.maxY, second.maxY) - max(first.minY, second.minY) >= 0.5 * min(first.height, second.height)
    }

    /// Whether another box stands between two places on a row.
    private func isBlocked(from left: Double, to right: Double, on row: CGRect, except: Set<Int>) -> Bool {
        boxes.contains { !except.contains($0.field.id) && $0.area.midX > left && $0.area.midX < right && isOnRow($0.area, row) }
    }

    // MARK: Check boxes and radio buttons

    private func rows(of boxes: [Box]) -> [[Box]] {
        var rows: [[Box]] = []
        for box in boxes.sorted(by: { $0.area.midY < $1.area.midY }) {
            if let last = rows.indices.last, let other = rows[last].first, abs(other.area.midY - box.area.midY) < max(3, box.area.height / 3) {
                rows[last].append(box)
            } else {
                rows.append([box])
            }
        }
        return rows.map { $0.sorted { $0.area.minX < $1.area.minX } }
    }

    private static let far = 60.0

    /// Text beside a box: on its right or its left side, with the distance.
    private func beside(_ box: Box, onRight: Bool) -> (piece: Piece, distance: Double)? {
        let area = box.area
        return pieces.compactMap { piece -> (Piece, Double)? in
            guard !piece.isTag || onRight, piece.area.minY < area.midY + 1, piece.area.maxY > area.midY - 1 else { return nil }
            let distance = onRight ? piece.area.minX - area.maxX : area.minX - piece.area.maxX
            guard distance > -0.4 * area.width - 2, distance < Self.far || (!onRight && piece.leads && distance < 300) else { return nil }
            guard !isBlocked(from: onRight ? area.midX : piece.area.midX, to: onRight ? piece.area.midX : area.midX, on: area, except: [box.field.id]) else { return nil }
            return (piece, max(distance, 0))
        }.min { $0.1 < $1.1 }.map { ($0.0, $0.0.leads && !onRight ? 0 : $0.1) }
    }

    private mutating func nameRow(_ row: [Box], _ names: inout [Int: String]) {
        let right = row.map { beside($0, onRight: true) }
        let left = row.map { box -> (piece: Piece, distance: Double)? in
            guard let found = beside(box, onRight: false) else { return nil }
            // "1 ☐ Rollover 2 ☐ QCD": the numbers belong to the boxes, the words before them don't.
            let words = found.piece.text.split(separator: " ")
            return row.count > 1 && words.count > 1 && words.last?.count == 1 && words.last?.first?.isNumber == true ? nil : found
        }
        func sum(_ found: [(piece: Piece, distance: Double)?], isLeft: Bool) -> Double {
            found.reduce(0) { $0 + ($1.map { isLeft && row.count > 1 && $0.piece.leads ? 12 : min($0.distance, 30) } ?? 30) }
        }
        let usesLeft = sum(left, isLeft: true) + 6 * Double(row.count) < sum(right, isLeft: false)
        for (index, box) in row.enumerated() {
            // "… check here"
            let isAsked = left[index].map { found in ["here", "box"].contains { found.piece.text.lowercased().hasSuffix($0) } } ?? false
                || left[index]?.piece.leads == true && right[index]?.piece.text.lowercased().hasPrefix("check here") == true
            let found = usesLeft || isAsked ? left[index] ?? right[index] : right[index] ?? left[index]
            let header = header(above: box)
            guard let found, found.distance < 25 || header == nil else {
                if let name = title(row: rowTitle(of: box.area), header) { names[box.field.id] = name }
                continue
            }
            let piece = found.piece, isLeft = piece.area.midX < box.area.midX
            var words = piece.text.split(separator: " ").map(String.init)
            // The number of the next box.
            if !isLeft, words.count > 1, index + 1 < row.count, row[index + 1].area.minX - piece.area.maxX < 12, words.last?.count == 1 { words.removeLast() }
            let answer = words.first.flatMap { piece.text.count < 14 && Self.isAnswer($0) ? $0 : nil }
            claimed.append(piece.area)
            var name = answer ?? (words.count < piece.text.split(separator: " ").count ? words.joined(separator: " ") : isLeft ? whole(piece) : downwards(from: piece, beside: box))
            if answer != nil, let question = question(before: box) ?? question(answeredAbove: box) {
                asked = (question, box.area)
                name = "\(FieldNames.shortened(question, to: 90 - name.count)): \(name)"
            }
            names[box.field.id] = FieldNames.shortened(name)
        }
    }

    private static let answers: Set<String> = ["yes", "no", "oui", "non", "ja", "nein", "sí", "si", "true", "false"]

    private static func isAnswer(_ text: String) -> Bool { answers.contains(text.lowercased().filter(\.isLetter)) }

    /// "No" often stands in the line below "Yes".
    private func question(answeredAbove box: Box) -> String? {
        guard let asked, abs(asked.box.minX - box.area.minX) < 8, box.area.minY - asked.box.maxY < 2.5 * box.area.height else { return nil }
        return asked.text
    }

    private func question(before box: Box) -> String? {
        func isQuestion(_ piece: Piece) -> Bool { piece.isTelling && piece.text.count > 5 && !Self.isAnswer(piece.text) }
        let row = pieces.filter {
            isQuestion($0) && !claimed.contains($0.area) && isOnRow($0.area, box.area) && $0.area.midX < box.area.minX && ($0.leads || box.area.minX - $0.area.maxX < 500)
        }
        if let piece = row.max(by: { $0.area.maxX < $1.area.maxX }) { return whole(piece) }
        let above = pieces.filter { isQuestion($0) && $0.area.maxY <= box.area.minY + 3 && box.area.minY - $0.area.maxY < 14 && $0.area.minX < box.area.maxX + 20 && $0.area.maxX > box.area.minX - 150 }
        return above.max { $0.area.maxY < $1.area.maxY }.map(whole)
    }

    /// The text goes on in the next line, unless that belongs to another box.
    private mutating func downwards(from piece: Piece, beside box: Box) -> String {
        var text = piece.text, last = piece
        while text.count < FieldNames.longest, text.last != ".", let next = next(to: last, isBelow: true) {
            let isOther = boxes.contains { $0.field.id != box.field.id && $0.area.maxX < next.area.minX + 3 && next.area.minX - $0.area.maxX < Self.far && $0.area.minY < next.area.midY && $0.area.maxY > next.area.midY }
            guard !isOther, next.text.first?.isNumber != true else { break }
            claimed.append(next.area)
            text += " " + next.text
            last = next
        }
        return text
    }

    /// The line may be one of several.
    private func whole(_ piece: Piece) -> String {
        var text = piece.text, first = piece, last = piece, lines = 1
        while lines < 8, let before = next(to: first, isBelow: false), !first.isItem, !isNumbered(first), !before.leads,
              first.text.first?.isLowercase == true || Self.isAside(first.text) || Self.isOpen(before) || (Self.isParagraph(before, first) && !claimed.contains(before.area)), !ownsBox(before, besides: piece) {
            text = before.text + " " + text
            lines += 1
            // That was the line with the number.
            if before.area.minX < first.area.minX - 8 { break }
            first = before
        }
        while lines < 8, let after = next(to: last, isBelow: true), !after.isItem, !last.leads,
              after.text.first?.isLowercase == true || Self.isAside(after.text) || Self.isOpen(last), !ownsBox(after, besides: piece) {
            text += " " + after.text
            last = after
            lines += 1
        }
        return text
    }

    /// A full line without an end, and the next one close below it.
    private static func isParagraph(_ line: Piece, _ next: Piece) -> Bool {
        !line.isClosed && line.text.count > 25 && line.area.maxX > next.area.maxX - 8 && next.area.minY - line.area.maxY < 0.35 * line.area.height
            && !"?!;)".contains(line.text.last ?? " ")
    }

    /// Whether the number of an item stands before a line.
    private func isNumbered(_ piece: Piece) -> Bool {
        pieces.contains { $0.isTag && $0.area.maxX < piece.area.minX + 2 && piece.area.minX - $0.area.maxX < 25 && abs($0.area.midY - piece.area.midY) < 0.35 * piece.area.height }
    }

    /// Whether a line names a text field on its own row.
    private func ownsBox(_ piece: Piece, besides other: Piece) -> Bool {
        boxes.contains { box in
            let gap = box.area.minX - piece.area.maxX
            guard !box.field.kind.isSwitch, gap > -3, gap < 80, isOnRow(piece.area, box.area), !isOnRow(other.area, box.area) else { return false }
            return !pieces.contains { $0.isTelling && $0.area.minX > piece.area.maxX - 1 && $0.area.midX < box.area.minX && isOnRow($0.area, box.area) }
        }
    }

    /// "(if any)", but not "(5) Check if".
    private static func isAside(_ text: String) -> Bool {
        text.first == "(" && (text.firstIndex(of: ")").map { text.distance(from: text.startIndex, to: $0) > 3 } ?? true)
    }

    private static let links: Set<String> = [
        "to", "of", "or", "and", "the", "for", "in", "a", "on", "with", "by", "from", "your", "if", "de", "du", "des", "et", "ou", "la", "le", "les", "à"
    ]

    /// A line that can't be the end of a sentence.
    private static func isOpen(_ piece: Piece) -> Bool {
        guard !piece.isClosed, let last = piece.text.last else { return false }
        // "or" on a line of its own stands between two boxes.
        guard piece.text.contains(" ") || "-,–&".contains(last) else { return false }
        return "-,–&".contains(last) || links.contains(piece.text.split(separator: " ").last.map(String.init) ?? "")
    }

    private func next(to piece: Piece, isBelow: Bool) -> Piece? {
        let height = piece.area.height
        return pieces.filter { other in
            let gap = isBelow ? other.area.minY - piece.area.maxY : piece.area.minY - other.area.maxY
            guard gap > -0.45 * height, gap < 0.6 * height, isBelow ? other.area.midY > piece.area.maxY - 1 : other.area.midY < piece.area.minY + 1,
                  abs(other.area.height - height) < 0.35 * height, !other.isTag else { return false }
            let shift = other.area.minX - piece.area.minX
            // The first line of an item can begin further left, with its number.
            return abs(shift) < 8 || (!isBelow && shift < 0 && shift > -30 && (other.text.first == "(" || other.text.first?.isNumber == true || other.text.dropFirst().first == " "))
        }.min { abs($0.area.midY - piece.area.midY) < abs($1.area.midY - piece.area.midY) }
    }

    // MARK: Text fields and lists

    /// Neighbours that hold one value together: cells for digits, or dollars and cents.
    private func groups() -> [[Box]] {
        var groups: [[Box]] = []
        func isCell(_ box: Box) -> Bool {
            box.field.kind == .text && (box.field.traits.contains(.comb) || (box.field.maxLength ?? 99) <= 4 && box.area.width < 60 || box.area.width < 1.3 * box.area.height)
        }
        let texts = boxes.filter { !$0.field.kind.isSwitch }.sorted { ($0.area.midY, $0.area.minX) < ($1.area.midY, $1.area.minX) }
        var rows: [[Box]] = []
        func areLevel(_ first: Box, _ second: Box) -> Bool {
            abs(first.area.midY - second.area.midY) < max(3, 0.25 * min(first.area.height, second.area.height))
                && abs(first.area.height - second.area.height) < 0.45 * min(first.area.height, second.area.height)
        }
        for box in texts {
            if let index = rows.indices.suffix(3).last(where: { areLevel(rows[$0][0], box) }) { rows[index].append(box) } else { rows.append([box]) }
        }
        for row in rows.map({ $0.sorted { $0.area.minX < $1.area.minX } }) {
            for (index, box) in row.enumerated() {
                guard index > 0, let last = groups.indices.last else {
                    groups.append([box])
                    continue
                }
                let before = row[index - 1], gap = box.area.minX - before.area.maxX
                // A comb for a whole number is complete by itself.
                let areWhole = [before, box].allSatisfy { $0.field.traits.contains(.comb) && ($0.field.maxLength ?? 0) >= 6 }
                let areCells = isCell(before) && isCell(box) && gap < 24 && !areWhole
                let isLast = index + 1 == row.count || row[index + 1].area.minX - box.area.maxX > 8
                let isCents = gap < 8 && box.area.width < 36 && before.area.width > 1.5 * box.area.width && (box.field.maxLength ?? 2) <= 3 && box.field.kind == .text
                    && groups[last].count == 1 && isLast
                let hasOwnText = pieces.contains { piece in
                    let isBetween = piece.area.midX > before.area.maxX - 1 && piece.area.midX < box.area.minX + 1 && isOnRow(piece.area, box.area)
                    let isAbove = piece.area.maxY < box.area.minY + 4 && box.area.minY - piece.area.maxY < 12 && piece.area.minX > box.area.minX - 6 && piece.area.minX < box.area.maxX
                    return (isBetween || isAbove) && (piece.isTelling || piece.isTag && piece.text.count > 1)
                }
                if gap > -3, areCells || isCents, !hasOwnText { groups[last].append(box) } else { groups.append([box]) }
            }
        }
        return groups
    }

    private func overlap(_ piece: Piece, _ area: CGRect) -> Double { min(piece.area.maxX, area.maxX) - max(piece.area.minX, area.minX) }

    private func above(_ area: CGRect, limit: Double) -> (Piece, Double)? {
        pieces.compactMap { piece -> (Piece, Double)? in
            let distance = area.minY - piece.area.maxY
            guard piece.isTelling, !claimed.contains(piece.area), distance > -min(6, 0.5 * area.height), distance < limit, overlap(piece, area) > min(6, 0.5 * area.width) else { return nil }
            guard !boxes.contains(where: { $0.area.midY > piece.area.midY && $0.area.maxY < area.minY + 2 && overlap(piece, $0.area) > 0 && $0.area.minX < area.maxX - 1 && $0.area.maxX > area.minX + 1 })
            else { return nil }
            let shift = min(abs(piece.area.minX - area.minX), abs(piece.area.midX - area.midX))
            return (piece, 1 + abs(distance) * 0.8 + min(shift, 100) * 0.12)
        }.min { $0.1 < $1.1 }
    }

    private func below(_ area: CGRect) -> (Piece, Double)? {
        pieces.compactMap { piece -> (Piece, Double)? in
            let distance = piece.area.minY - area.maxY
            guard piece.isTelling, !claimed.contains(piece.area), distance > -4, distance < 10, overlap(piece, area) > min(6, 0.5 * area.width) else { return nil }
            let shift = min(abs(piece.area.minX - area.minX), abs(piece.area.midX - area.midX))
            return (piece, 15 + max(distance, 0) + min(shift, 100) * 0.15)
        }.min { $0.1 < $1.1 }
    }

    /// Where boxes and words take turns from top to bottom, each word could belong to the box above or below it. The ends of
    /// such a stack tell: if the first box has no words above it, they are all below. So do the distances.
    private func boxesWithTextBelow() -> Set<Int> {
        let texts = boxes.filter { !$0.field.kind.isSwitch }
        var owners: [Int: Int] = [:]
        func root(_ id: Int) -> Int {
            var id = id
            while let next = owners[id], next != id { id = next }
            return id
        }
        var hasAbove: Set<Int> = [], hasBelow: Set<Int> = [], nearer: [Int: Int] = [:]
        for box in texts {
            if above(box.area, limit: 24) != nil || header(above: box).map({ $0.row > 1 }) == true { hasAbove.insert(box.field.id) }
            guard let (piece, _) = below(box.area) else { continue }
            hasBelow.insert(box.field.id)
            for other in texts where other.field.id != box.field.id {
                let isNext = other.area.minY - piece.area.maxY > -5 && other.area.minY - piece.area.maxY < 10 && overlap(piece, other.area) > 0
                let isBeside = abs(other.area.midY - box.area.midY) < 3 && abs(other.area.height - box.area.height) < 2
                if isNext || (isBeside && below(other.area) != nil) { owners[root(other.field.id)] = root(box.field.id) }
                if isNext {
                    // Under the last line, if there are several.
                    let gap = pieces.filter { $0.isTelling && $0.area.midY > box.area.maxY && $0.area.midY < other.area.minY && overlap($0, other.area) > 0 }
                        .map { other.area.minY - $0.area.maxY }.min() ?? 0
                    let difference = gap - (piece.area.minY - box.area.maxY)
                    if abs(difference) > 1.5 { nearer[box.field.id, default: 0] += difference > 0 ? 1 : -1 }
                }
            }
        }
        var votes: [Int: Int] = [:]
        for box in texts {
            let id = box.field.id, above = hasAbove.contains(id), below = hasBelow.contains(id)
            votes[root(id), default: 0] += (nearer[id] ?? 0).signum()
            if above != below, left(of: box.area, members: [id]) == nil { votes[root(id), default: 0] += below ? 1 : -1 }
        }
        return Set(texts.map(\.field.id).filter { hasBelow.contains($0) && votes[root($0), default: 0] > 1 })
    }

    private func nameOfText(_ box: Box, area: CGRect, members: Set<Int>, isBelow: Bool, known: [Int: String]) -> String? {
        var found: [(text: () -> String, cost: Double)] = []
        // In the box itself, at the top or at its left end. "MM" only shows what to write.
        let inside = pieces.filter { $0.isTelling && area.insetBy(dx: -1, dy: -1).contains(CGPoint(x: $0.area.midX, y: $0.area.midY)) && $0.area.minX < area.midX }
        if let piece = inside.min(by: { ($0.area.minY, $0.area.minX) < ($1.area.minY, $1.area.minX) }) {
            let cost = (piece.area.minY - area.minY) * 0.3 + (piece.area.minX - area.minX) * 0.05
            found.append(({ downwardsInside(piece, area) }, cost + (piece.text.count <= 4 ? 8 : 0)))
        }
        let left = left(of: area, members: members)
        let above = above(area, limit: 32)
        // The title of a part of the form, in larger letters, says less than the words above the box.
        let isTitle = above.map { ($0.0.area.height * 1.25) < left?.height ?? 0 } ?? false
        if let left { found.append((left.text, left.cost + (isTitle ? 8 : 0))) }
        if let (piece, cost) = above { found.append(({ whole(piece) }, cost + (isBelow ? 25 : 0))) }
        // A table: what the row and the column are called. In its first column the title of the row is right beside.
        if let header = header(above: box, width: area), header.count > 1 || header.row > 1, !isBelow {
            let isFirst = left != nil && boxes.contains {
                !members.contains($0.field.id) && $0.area.minX > area.maxX - 3 && $0.area.minX < area.maxX + 12 && isOnRow($0.area, area)
                    && abs($0.area.width - area.width) < 0.1 * area.width && abs($0.area.height - area.height) < 2
            }
            if left == nil && (above == nil || header.row == 1 && header.count > 2) || isFirst && header.count > 2 {
                if let name = title(row: rowTitle(of: area), header) { return name }
            }
        }
        if above == nil, let name = nameToGoOn(area, known) { found.append(({ name }, 6)) }
        if let (piece, cost) = below(area) { found.append(({ piece.text }, cost - (isBelow ? 10 : 0))) }
        if let best = found.min(by: { $0.cost < $1.cost }), best.cost < 40 { return FieldNames.shortened(best.text()) }
        return title(row: rowTitle(of: area), header(above: box, width: area))
    }

    /// Several lines to write on, each a field of its own: the next one is called like the one it touches.
    private func nameToGoOn(_ area: CGRect, _ known: [Int: String]) -> String? {
        let before = boxes.filter { box in
            let gap = area.minY - box.area.maxY
            return !box.field.kind.isSwitch && gap > -4 && gap < 4 && box.area.midY < area.minY && area.width > 100
                && min(box.area.maxX, area.maxX) - max(box.area.minX, area.minX) > 20 && box.area.minX > area.minX - 4
        }
        guard before.count == 1, let name = known[before[0].field.id] else { return nil }
        // Where that one is called what stands on its left, so is this.
        if left(of: area, members: []) != nil, left(of: before[0].area, members: [before[0].field.id]).map({ FieldNames.shortened($0.text()) }) == name { return nil }
        return name.hasSuffix(Self.goingOn) ? name : FieldNames.shortened(name, to: 85) + Self.goingOn
    }

    private static let goingOn = ", continued"

    private func title(row: String?, _ header: Header?) -> String? {
        switch (row, header) {
        case (let row?, let header?): return FieldNames.shortened("\(FieldNames.shortened(row, to: 60)), \(FieldNames.shortened(header.text, to: 38))")
        case (let row?, nil): return FieldNames.shortened(row)
        case (nil, let header?): return FieldNames.shortened(header.text, to: 80) + (header.count > 2 || header.row > 1 ? ", row \(header.row)" : "")
        default: return nil
        }
    }

    private func downwardsInside(_ piece: Piece, _ area: CGRect) -> String {
        var text = piece.text, last = piece
        while text.count < FieldNames.longest, text.last != ".", let next = next(to: last, isBelow: true), area.contains(CGPoint(x: next.area.midX, y: next.area.midY)) {
            text += " " + next.text
            last = next
        }
        return text
    }

    /// Text on the same line, up to the box. The number of the line often stands in between.
    private func left(of area: CGRect, members: Set<Int>) -> (text: () -> String, cost: Double, height: Double)? {
        // Beside a tall box, its first line counts.
        let level = area.height > 30 ? CGRect(x: area.minX, y: area.minY - 2, width: area.width, height: 24) : area
        let row = pieces.filter { piece in
            isOnRow(piece.area, level) && piece.area.maxX - area.minX < min(8, 0.3 * piece.area.width) && piece.area.midX < area.minX
        }.filter { piece in
            // A check box at the end of a line doesn't end what it says.
            !boxes.contains { !$0.field.kind.isSwitch && !members.contains($0.field.id) && $0.area.midX > piece.area.midX && $0.area.midX < area.minX && isOnRow($0.area, area) }
        }.sorted { $0.area.maxX > $1.area.maxX }
        func areStacked(_ first: Piece, _ second: Piece) -> Bool { min(first.area.maxX, second.area.maxX) > max(first.area.minX, second.area.minX) }
        var tag: Piece?, edge = area.minX, isLed = false
        for piece in row {
            let gap = max(edge - piece.area.maxX, 0)
            if piece.isTag {
                guard tag == nil, gap < 40 else { break }
                tag = piece
                edge = piece.area.minX
                continue
            }
            guard piece.isTelling else { continue }
            // What stands before a check box belongs to that, unless the number of the line follows.
            guard tag != nil || !isBlocked(from: piece.area.midX, to: area.minX, on: area, except: members) else { break }
            // Of lines above each other, the one that is level with the box.
            var piece = row.filter { $0.isTelling && areStacked($0, piece) }.min { abs($0.area.midY - level.midY) < abs($1.area.midY - level.midY) } ?? piece
            // "Tax from ☐ Form 1 ☐ Form 2 . . . 41": the line is called what stands before its check boxes.
            if tag != nil, claimed.contains(piece.area), let first = row.last(where: { $0.isTelling && !claimed.contains($0.area) }),
               boxes.contains(where: { $0.field.kind.isSwitch && $0.area.minX > first.area.maxX - 3 && $0.area.minX < first.area.maxX + 30 && isOnRow($0.area, first.area) }) {
                piece = first
            }
            isLed = piece.leads || tag != nil
            guard isLed ? gap < 400 : gap < 160 else { break }
            let number = tag?.text
            return ({ [piece] in
                let text = whole(piece)
                // "b Qualified dividends" after "10b": the number of the line says more.
                guard let number, text.split(separator: " ").first.map(String.init) != number else { return text }
                let own = text.split(separator: " ", maxSplits: 1).map(String.init)
                let item = own[0].filter { $0.isLetter || $0.isNumber }
                let rest = own.count == 2 && item.count <= 2 && number.filter({ $0.isLetter || $0.isNumber }).hasSuffix(item) ? own[1] : text
                return rest.first?.isNumber == true ? rest : "\(number) \(rest)"
            }, isLed ? min(gap, 60) * 0.01 : (piece.isClosed ? 0.3 : 1.5) + gap * 0.25 + (piece.text.count > 60 || piece.text.first == "(" ? 4 : 0), Double(piece.area.height))
        }
        return nil
    }

    /// What stands beside the first box of the row.
    private func rowTitle(of area: CGRect) -> String? {
        let row = boxes.filter { abs($0.area.midY - area.midY) < 3 && $0.area.minX < area.minX + 1 }.sorted { $0.area.minX < $1.area.minX }
        for box in row {
            let titles = pieces.filter { $0.isTelling && isOnRow($0.area, box.area) && $0.area.maxX < box.area.minX + 3 && $0.area.midX < box.area.minX }
            if let title = titles.max(by: { $0.area.maxX < $1.area.maxX }) {
                if let found = left(of: box.area, members: [box.field.id]) { return found.text() }
                return whole(title)
            }
            // A box at the start of the row, with its words on its right.
            if box.field.kind.isSwitch, let found = beside(box, onRight: true), found.piece.area.maxX < area.minX + 3 { return found.piece.text }
        }
        return nil
    }

    private struct Header {
        let text: String
        /// Which box of the column it is, and how many there are.
        let row: Int, count: Int
    }

    private func header(above box: Box, width area: CGRect? = nil) -> Header? {
        let column = boxes.filter { abs($0.area.minX - box.area.minX) < 4 && abs($0.area.width - box.area.width) < 8 && $0.field.kind == box.field.kind }
            .sorted { $0.area.minY < $1.area.minY }
        guard let place = column.firstIndex(where: { $0.field.id == box.field.id }) else { return nil }
        func areClose(_ upper: Box, _ lower: Box) -> Bool {
            lower.area.minY - upper.area.maxY < 1.3 * max(box.area.height, 10) && !pieces.contains {
                $0.isTelling && $0.area.midY > upper.area.maxY - 2 && $0.area.midY < lower.area.minY + 2 && overlap($0, box.area) > 6
            }
        }
        var first = place, last = place
        while first > 0, areClose(column[first - 1], column[first]) { first -= 1 }
        while last + 1 < column.count, areClose(column[last], column[last + 1]) { last += 1 }
        var top = column[first].area
        if let area { (top.origin.x, top.size.width) = (area.minX, area.width) }
        let found = pieces.filter { piece in
            let isOver = abs(piece.area.midX - top.midX) < 14 || (piece.area.minX > top.minX - 10 && piece.area.midX < top.maxX)
            return piece.isTelling && !claimed.contains(piece.area) && isOver && piece.area.maxY < top.minY + 4 && top.minY - piece.area.maxY < 34 && piece.area.width < 4 * top.width + 40
                && !boxes.contains { $0.area.midY > piece.area.midY && $0.area.maxY < top.minY + 2 && overlap(piece, $0.area) > 0 && $0.area.minX < top.maxX - 1 && $0.area.maxX > top.minX + 1 }
        }
        guard let piece = found.max(by: { $0.area.maxY < $1.area.maxY }) else { return nil }
        return Header(text: headerText(piece), row: place - first + 1, count: last - first + 1)
    }

    /// Headers are often centred, so their lines start at different places.
    private func headerText(_ last: Piece) -> String {
        var lines = [last]
        while lines.count < 4, let first = lines.first, let before = pieces.filter({
            $0.isTelling && abs(first.area.minY - $0.area.maxY) < 0.45 * first.area.height && abs($0.area.midX - first.area.midX) < 12 && abs($0.area.height - first.area.height) < 2
        }).first { lines.insert(before, at: 0) }
        return lines.map(\.text).joined(separator: " ")
    }
}
