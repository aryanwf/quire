import Foundation

/// The type and the state of a field in words, for VoiceOver, and a change of it for the history.
enum FieldWords {
    /// "Text field". Use it where the system doesn't say it.
    static func type(of field: FormField) -> String {
        switch field.kind {
        case .text: return field.traits.contains(.password) ? "Password field" : "Text field"
        case .checkBox: return "Check box"
        case .radioButton: return "Radio button"
        case .dropDown: return "Drop-down list"
        case .list: return "List"
        case .signature: return "Signature field"
        case .button: return "Button"
        }
    }

    /// For `accessibilityValue`: "Anna, 4 of 9 letters, required". `typed` is what stands in the field while it is edited.
    static func value(of field: FormField, typed: FieldValue? = nil) -> String {
        var words: [String] = []
        switch field.kind {
        case .checkBox: words.append(isOn(field, typed) ? "checked" : "not checked")
        case .radioButton: words.append(isOn(field, typed) ? "selected" : "not selected")
        case .text, .dropDown, .list:
            let text = text(of: field, typed)
            words.append(text.isEmpty ? "empty" : field.traits.contains(.password) ? "hidden" : text)
            if field.kind == .text, let most = field.maxLength, !field.traits.contains(.password) { words.append("\(FieldText.count(text)) of \(most) \(most == 1 ? "letter" : "letters")") }
        case .signature: words.append(field.traits.contains(.signed) ? "signed" : "not signed")
        case .button: break
        }
        if field.canFill {
            if field.traits.contains(.required) { words.append("required") }
        } else if field.kind != .button, field.kind != .signature {
            words.append("read only")
        }
        return words.joined(separator: ", ")
    }

    /// For `accessibilityHint`: why it can't be filled in, or what to know about it. Can be empty.
    static func hint(for field: FormField) -> String {
        guard field.canFill else { return field.explanation }
        var words: [String] = []
        if field.traits.contains(.multiline) { words.append("Can have several lines.") }
        if field.traits.contains(.multiSelect) { words.append("Several can be selected.") }
        if field.traits.contains(.locked) { words.append("Filling it in breaks the digital signature.") }
        if field.traits.contains(.calculated) { words.append("Other programs calculate this value.") }
        return words.joined(separator: " ")
    }

    private static func isOn(_ field: FormField, _ typed: FieldValue?) -> Bool {
        if case .isOn(let isOn)? = typed { return isOn }
        return field.isOn
    }

    private static func text(of field: FormField, _ typed: FieldValue?) -> String {
        switch typed {
        case .text(let text)?: return text
        case .options(let options)?: return texts(options, field)
        default: return field.selected.count > 1 ? texts(field.selected, field) : field.value
        }
    }

    private static func texts(_ options: [Int], _ field: FormField) -> String {
        options.filter(field.options.indices.contains).map { field.options[$0] }.joined(separator: ", ")
    }

    // MARK: The history

    /// “First name”: “Anna”. Long values and passwords aren't repeated. `name` is what `FieldNames` found.
    static func describe(_ change: FieldChange, name: String?) -> String {
        let field = change.field
        let found = name ?? FieldNames.name(of: field), title = found.map { "“\(FieldNames.shortened($0, to: 50))”" } ?? "A \(type(of: field).lowercased())"
        if case .isOn(let isOn) = change.value {
            return field.kind == .radioButton ? "\(title) \(isOn ? "selected" : "deselected")" : "\(title) \(isOn ? "checked" : "unchecked")"
        }
        let text = text(of: field, change.value)
        if text.allSatisfy(\.isWhitespace) { return "\(title) emptied" }
        guard !field.traits.contains(.password), text.count <= TextChange.limit, !text.contains(where: \.isNewline) else { return "\(title) filled in" }
        return "\(title): “\(FieldNames.oneLine(text))”"
    }

    static func describe(_ changes: [FieldChange], names: [Int: String]) -> String {
        guard let first = changes.first else { return "" }
        let words = describe(first, name: names[first.field.id])
        return changes.count == 1 ? words : "\(words) and \(changes.count - 1) more"
    }
}
