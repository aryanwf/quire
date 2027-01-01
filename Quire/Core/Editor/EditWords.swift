import Foundation

/// The label above the keyboard: which font draws the line, and how it came to have every letter.
struct FontLabel: Equatable, Sendable {
    enum Action: Equatable, Sendable { case none, chooseMatch, importFont, takeAway }

    let font: String
    let source: String
    var action = Action.none

    var isProblem: Bool { action != .none }
    /// For VoiceOver, and for where there is one line.
    var text: String { "\(font) – \(source)" }

    init(font: String, source: String, action: Action = .none) {
        self.font = font
        self.source = source
        self.action = action
    }

    /// `caret` is the letter the caret stands behind: in a line with several fonts, its font is named.
    init(plan: EditPlan, caret: PlannedLetter?) {
        let original = Self.readable(caret?.step == .kept || caret?.step == .original ? caret?.fontName ?? plan.line.fontName : plan.line.fontName)
        switch plan.step {
        case .kept, .original:
            self.init(font: original, source: plan.consequences.contains(.fontNotInFile) ? "Not in the file" : "Original")
        case .completed:
            self.init(font: original, source: "Completed from your fonts")
        case .matched:
            self.init(font: original, source: "\(Self.quoted(plan.letters.filter { $0.step == .matched })) from \(plan.fontName)")
        case .refused where plan.refusedLetters.contains(where: \.isUnsupported):
            self.init(font: Self.quoted(plan.refusedLetters.filter(\.isUnsupported)), source: "Can't be added yet", action: .takeAway)
        case .refused:
            let missing = Self.quoted(plan.refusedLetters), few = Set(plan.refusedLetters.map(\.text)).count == 1
            let canMatch = plan.candidates.contains { $0.isAllowed }
            self.init(font: "\(missing) \(few ? "isn't" : "aren't") in this font", source: canMatch ? "Choose a match" : "Import a font", action: canMatch ? .chooseMatch : .importFont)
        }
    }

    /// “Q”, or “Q”, “Z” and 3 more.
    static func quoted(_ letters: [PlannedLetter]) -> String {
        var seen = Set<String>()
        let texts = letters.map(\.text).filter { seen.insert($0).inserted }
        let shown = texts.prefix(texts.count > 3 ? 2 : 3).map { "“\($0)”" }
        if texts.count > 3 { return shown.joined(separator: ", ") + " and \(texts.count - 2) more" }
        return shown.count > 1 ? shown.dropLast().joined(separator: ", ") + " and " + shown[shown.count - 1] : shown.first ?? ""
    }

    /// "GaramondPremrPro-Bold" becomes "Garamond Premr Pro Bold". Names that are codes stay as they are.
    static func readable(_ name: String) -> String {
        var name = name.replacingOccurrences(of: ",", with: "-")
        for ending in ["PSMT", "MT", "PS"] { name = name.replacingOccurrences(of: ending + "-", with: "-") }
        for ending in ["PSMT", "MT", "PS", "-Regular", "-Roman"] where name.hasSuffix(ending) && name.count > ending.count + 2 { name.removeLast(ending.count) }
        var words = "", previous: Character?
        for (index, character) in name.enumerated() {
            let next = name.index(name.startIndex, offsetBy: index + 1, limitedBy: name.endIndex).flatMap { $0 < name.endIndex ? name[$0] : nil }
            if character == "-" || character == "_" || character == " " {
                if !words.isEmpty, words.last != " " { words.append(" ") }
            } else {
                if let previous, character.isUppercase, previous.isLowercase || (previous.isUppercase && next?.isLowercase == true && previous != " "),
                   words.last != " " { words.append(" ") }
                words.append(character)
            }
            previous = character
        }
        words = words.trimmingCharacters(in: .whitespaces)
        return words.isEmpty ? "This font" : words
    }
}

/// What an edit brings with it, said before it happens.
struct EditNote: Equatable, Identifiable, Sendable {
    let text: String
    /// The user has to agree to it.
    let needsConsent: Bool

    var id: String { text }

    static func notes(for plan: EditPlan) -> [EditNote] {
        guard plan.canApply else { return [] }
        let sentences: [(EditConsequences, EditConsent, String)] = [
            (.runsOverContent, .runOverContent, "The text runs over something else."),
            (.breaksSignature, .breakSignature, "This breaks the digital signature."),
            (.widerThanColumn, [], "Wider than the lines around it."),
            (.decorationStays, [], "The underline keeps its length."),
            (.fontNotInFile, [], "Other apps may show another font, because it isn't in the file."),
            (.unconfirmedLetter, [], "Check the new letters. Only the file says what they are.")
        ]
        return sentences.filter { plan.consequences.contains($0.0) }
            .map { EditNote(text: $0.2, needsConsent: !$0.1.isEmpty && !plan.requiredConsent.isDisjoint(with: $0.1)) }
    }
}

/// Why nothing on a page, or in a document, can be changed.
enum EditRefusal {
    static func sentence(for kind: EditablePage.Kind) -> String {
        switch kind {
        case .scan: return "This page is a picture, so its words can't be changed yet."
        case .artwork: return "The words here are drawn as shapes, so they can't be changed."
        case .empty: return "This page is empty."
        case .text: return "There is no text here."
        }
    }
}
