import Foundation

/// What is said while a form is filled in.
enum FillWords {
    static let tooLong = "A part doesn't show; all of it is stored."
    static let signatureQuestion = "Filling this in makes the digital signature invalid."
    static let signatureField = "This field is for a digital signature. Sign can put a drawn one here."
    static let signed = "This field holds a digital signature."
    static let first = "First the fields of this form have to be stored."
    static let incomplete = "Some fields aren't stored yet, so they are missing in this file."

    /// Names the letters that a font lacks: “Ж” isn't in the font of this field.
    static func missing(_ letters: [String]) -> String {
        var seen: Set<String> = []
        let names = letters.filter { seen.insert($0).inserted }.map { "“\($0)”" }
        guard names.count > 1 else { return "\(names.first ?? "A letter") isn't in the font of this field." }
        let shown = names.prefix(4)
        let list = names.count > 4 ? shown.joined(separator: ", ") + " and others" : shown.dropLast().joined(separator: ", ") + " and " + (shown.last ?? "")
        return "\(list) aren't in the font of this field."
    }

    /// In front of a sentence about a field that isn't the one in sight.
    static func about(_ name: String, _ sentence: String) -> String { "\(FieldNames.shortened(name, to: 40)): \(sentence)" }

    /// A value whose field is gone.
    static func lost(_ draft: FieldDraft) -> String {
        let name = draft.name.isEmpty ? "" : " (\(FieldNames.shortened(FieldNames.readable(draft.name.split(separator: ".").last.map(String.init) ?? "") ?? draft.name, to: 40)))"
        return "The field for \(TextChange.quote(text(of: draft)))\(name) isn't there any more."
    }

    /// For the clipboard.
    static func text(of draft: FieldDraft) -> String {
        switch draft.value {
        case .text(let text): return text
        case .isOn(let isOn): return isOn ? "checked" : "not checked"
        case .options: return (draft.chosen ?? []).joined(separator: ", ")
        }
    }

    /// For VoiceOver, which has no word of its own for most fields of a page.
    static func label(of field: FormField, name: String?) -> String {
        let type = FieldWords.type(of: field)
        guard let name = name ?? FieldNames.name(of: field) else { return type }
        return name.lowercased().hasPrefix(type.lowercased()) ? name : "\(name), \(type.lowercased())"
    }

    static func waiting(_ title: String) -> String { "Some fields of “\(title)” aren't stored yet, so they are missing here. Open it to see why." }
}
