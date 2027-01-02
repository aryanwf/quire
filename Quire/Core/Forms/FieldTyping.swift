import Foundation

/// What a field takes from the keyboard and from the clipboard.
enum FieldTyping {
    /// What to put in place of `range` when `new` is typed or pasted: on one line if the field has only one, and no more than it
    /// holds. `isCut` if something was left out.
    static func insertion(of new: String, in range: NSRange, of old: String, field: FormField) -> (text: String, isCut: Bool) {
        var text = new
        if !field.traits.contains(.multiline), text.contains(where: \.isNewline) {
            // A copied line often ends with a break.
            text = String(text.trimmingCharacters(in: .newlines).map { $0.isNewline ? " " : $0 })
        }
        guard let most = field.maxLength, let place = Range(range, in: old) else { return (text, false) }
        func fits(_ part: Substring) -> Bool { FieldText.count(old.replacingCharacters(in: place, with: part)) <= most }
        // Deleting always works, also in a text that was too long from the start.
        guard !text.isEmpty, !fits(text[...]) else { return (text, false) }
        var end = text.startIndex
        while end < text.endIndex {
            let next = text.index(after: end)
            guard fits(text[..<next]) else { break }
            end = next
        }
        return (String(text[..<end]), true)
    }

    /// The same once letters were put together, as in Japanese: until then more of them can stand there than the field holds. The
    /// ones before the caret are the new ones, so they give way. `caret` is in UTF-16, as the system counts.
    static func limited(_ text: String, most: Int?, caret: Int) -> (text: String, caret: Int) {
        guard let most, FieldText.count(text) > most else { return (text, caret) }
        let place = String.Index(utf16Offset: min(max(caret, 0), text.utf16.count), in: text)
        var before = text[..<place], after = text[place...]
        while FieldText.count(String(before + after)) > most {
            if !before.isEmpty { before.removeLast() } else { after.removeLast() }
        }
        return (String(before + after), before.utf16.count)
    }

    /// How the keyboard helps. Names of fields are guesses, so every kind can still type everything.
    struct Keyboard: Equatable, Sendable {
        enum Kind: Sendable { case text, numbers, email }
        enum Capitals: Sendable { case none, words, sentences }

        var kind = Kind.text
        var capitals = Capitals.words
        /// Only for sentences. It would "correct" names, streets and codes.
        var corrects = false
    }

    static func keyboard(for field: FormField, name: String) -> Keyboard {
        if field.traits.contains(.multiline), field.maxLength == nil { return Keyboard(capitals: .sentences, corrects: true) }
        let words = Set(name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        func has(_ some: Set<String>) -> Bool { !words.isDisjoint(with: some) }
        if has(["email", "mail", "courriel"]) { return Keyboard(kind: .email, capitals: .none) }
        if has(["phone", "telephone", "tel", "fax", "mobile", "zip", "ssn", "ein", "amount", "total", "date", "year", "telefon", "plz", "datum", "betrag", "téléphone", "montant"]) {
            return Keyboard(kind: .numbers, capitals: .none)
        }
        if field.traits.contains(.comb) || has(["iban", "bic", "code", "number", "nummer", "numéro", "no"]) { return Keyboard(capitals: .none) }
        return Keyboard()
    }
}

extension FieldOrder {
    /// The way of Previous and Next above the keyboard. Check boxes and radio buttons are left out: a touch ticks them, and nothing
    /// could be typed there, so the keyboard would leave or do nothing.
    func typed(from field: FormField, forward: Bool) -> FormField? {
        var place = field
        while let found = forward ? next(after: place) : previous(before: place) {
            if !found.kind.isSwitch { return found }
            place = found
        }
        return nil
    }
}

/// What a tap on a field does.
enum FieldTap: Equatable, Sendable {
    case type(FormField)
    case choose(FormField)
    /// Turns a check box or radio button on or off.
    case turn(FormField, Bool)
    /// An empty signature field gets the signature that Sign places.
    case sign(FormField)
    case explain(String)
    /// There is nothing to fill in here, so the tap means the page.
    case none

    /// `isOn` is what the page shows now, also if that isn't stored yet.
    init(on field: FormField?, in info: FormInfo, isSigning: Bool, isOn: Bool) {
        guard let field, field.kind != .button else { self = .none; return }
        if field.kind == .signature {
            if field.traits.contains(.signed) {
                self = isSigning || info.isFillingAllowed ? .explain(FillWords.signed) : .none
            } else {
                self = isSigning ? .sign(field) : info.isFillingAllowed ? .explain(FillWords.signatureField) : .none
            }
            return
        }
        guard field.canFill else {
            // A form that nobody can fill in is like any other page, unless its author is the reason.
            self = !field.explanation.isEmpty && (info.isFillingAllowed || field.explanation == info.message) ? .explain(field.explanation) : .none
            return
        }
        switch field.kind {
        case .checkBox: self = .turn(field, !isOn)
        // One of them always stays on.
        case .radioButton: self = isOn && field.traits.contains(.alwaysOneOn) ? .turn(field, true) : .turn(field, !isOn)
        case .dropDown, .list: self = .choose(field)
        default: self = .type(field)
        }
    }
}
