import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// One place on a page where a form can be filled in. A field of the form can have several, which show the same value; a
/// group of radio buttons has one for every choice.
struct FormField: Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case text, checkBox, radioButton, dropDown, list
        /// For a digital signature, which can't be made here.
        case signature
        /// Does something in other programs. Has no value.
        case button

        var isSwitch: Bool { self == .checkBox || self == .radioButton }
        var isChoice: Bool { self == .dropDown || self == .list }
    }

    struct Traits: OptionSet, Sendable {
        let rawValue: UInt32

        static let readOnly = Traits(rawValue: 1 << 0)
        static let required = Traits(rawValue: 1 << 1)
        static let multiline = Traits(rawValue: 1 << 2)
        /// `maxLength` cells of equal width.
        static let comb = Traits(rawValue: 1 << 3)
        static let password = Traits(rawValue: 1 << 4)
        /// The value has styles of its own, which a new value replaces.
        static let richText = Traits(rawValue: 1 << 5)
        /// A drop-down that also takes text that isn't among its options.
        static let customText = Traits(rawValue: 1 << 6)
        static let multiSelect = Traits(rawValue: 1 << 7)
        /// A script would set it. Scripts don't run here.
        static let calculated = Traits(rawValue: 1 << 8)
        /// A script would format or check what is typed.
        static let formatted = Traits(rawValue: 1 << 9)
        /// Filling it in breaks a digital signature.
        static let locked = Traits(rawValue: 1 << 10)
        /// A signature field that holds a signature.
        static let signed = Traits(rawValue: 1 << 11)
        /// A group of radio buttons in which one always stays on.
        static let alwaysOneOn = Traits(rawValue: 1 << 12)
        /// The size follows from the text and the box.
        static let autoSize = Traits(rawValue: 1 << 13)
    }

    enum Alignment: Sendable { case left, center, right }

    /// The place in `DocumentForm.fields`. Filling in and editing lines leave these as they are; other pages don't.
    let id: Int
    let document: UUID
    let revision: Int
    /// The same for all places of one field.
    let number: Int
    let page: Int
    /// As displayed.
    let pageSize: CGSize
    let kind: Kind
    let traits: Traits
    /// For example "address.street".
    let name: String
    /// What the author calls it for people. Often empty, or as technical as the name: see `FieldNames`.
    let authorLabel: String
    /// In points from the top left of the page as displayed.
    let area: CGRect
    /// The clockwise turn of its text on the page as displayed: 0, 90, 180 or 270.
    let rotation: Int
    /// With \n for a line break. For a choice, the (first) selected option.
    let value: String
    /// This check box or radio button.
    let isOn: Bool
    /// What this check box or radio button stands for. Can be a technical name.
    let choice: String
    /// Of a drop-down or list.
    let options: [String]
    let selected: [Int]
    /// Letters as `FieldText.count` counts them, or nil.
    let maxLength: Int?
    let alignment: Alignment
    let fontName: String
    /// The size it is shown with now, also if that is automatic.
    let fontSize: Double
    /// 0xRRGGBBAA
    let color: UInt32
    /// From the box to the text.
    let padding: Double
    let canFill: Bool
    /// Why it can't be filled in, as a sentence, or empty.
    let explanation: String

    /// As fractions of the page.
    var place: CGRect {
        guard pageSize.width > 0, pageSize.height > 0 else { return .zero }
        return CGRect(
            x: area.minX / pageSize.width, y: area.minY / pageSize.height, width: area.width / pageSize.width, height: area.height / pageSize.height
        )
    }
}

/// What a field is to be filled in with.
enum FieldValue: Codable, Equatable, Sendable {
    /// For text fields, and for drop-downs that take custom text.
    case text(String)
    /// For check boxes and radio buttons.
    case isOn(Bool)
    /// For drop-downs and lists: places in `FormField.options`.
    case options([Int])

    /// Whether the field has this value already.
    func isValue(of field: FormField) -> Bool {
        switch self {
        case .text(let text): return !field.kind.isSwitch && FieldText.clean(text) == FieldText.clean(field.value)
        case .isOn(let isOn): return field.kind.isSwitch && field.isOn == isOn
        // Custom text isn't among the options, so nothing is selected then.
        case .options(let options): return field.kind.isChoice && Set(options) == Set(field.selected) && (!options.isEmpty || field.value.isEmpty)
        }
    }

    /// Whether a field of this kind takes such a value.
    func suits(_ field: FormField) -> Bool {
        switch self {
        case .text: return field.kind == .text || (field.kind == .dropDown && field.traits.contains(.customText))
        case .isOn: return field.kind.isSwitch
        case .options(let options): return field.kind.isChoice && options.allSatisfy(field.options.indices.contains)
        }
    }
}

struct FieldChange: Equatable, Sendable {
    let field: FormField
    let value: FieldValue
}

enum FieldText {
    /// The text as the file will hold it: composed letters, \n for every line break, plain spaces.
    static func clean(_ text: String) -> String {
        var clean = String.UnicodeScalarView(), previous: Unicode.Scalar?
        for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar {
            case "\n" where previous == "\r": break
            case "\r", "\u{2028}", "\u{2029}": clean.append("\n")
            case "\t", "\u{A0}": clean.append(" ")
            default: clean.append(scalar)
            }
            previous = scalar
        }
        return String(clean)
    }

    /// Letters as the limit of a field counts them: an emoji can be several, and a line break is one.
    static func count(_ text: String) -> Int { clean(text).unicodeScalars.count }

    /// NUL would end the text for the engine, and half a surrogate pair has become a replacement character.
    static func hasUnknownLetter(_ text: String) -> Bool { text.unicodeScalars.contains { $0 == "\0" || $0 == "\u{FFFD}" } }
}

struct FormInfo: Equatable, Sendable {
    enum Kind: Sendable {
        case none
        case fields
        /// With a second copy of the form for Adobe's programs (XFA), which is left out when something is filled in.
        case withAdobeCopy
        /// Only Adobe's programs can show it, so nothing can be filled in.
        case onlyAdobe
    }

    let kind: Kind
    /// The author allows it, and at least one field takes a value. Can be true for files whose text can't be edited.
    let isFillingAllowed: Bool
    /// Some values are calculated, formatted or checked by scripts, which don't run here.
    let hasScripts: Bool
    /// Why nothing can be filled in, as a sentence, or empty.
    let message: String
}

/// All fields, page by page, in the order in which the Tab key goes through them.
struct DocumentForm: Equatable, Sendable {
    let info: FormInfo
    let fields: [FormField]
    private let pages: [Int: Range<Int>]

    init(info: FormInfo, fields: [FormField]) {
        self.info = info
        self.fields = fields
        var pages: [Int: Range<Int>] = [:], start = 0
        for index in fields.indices where index + 1 == fields.count || fields[index + 1].page != fields[index].page {
            pages[fields[index].page] = start..<(index + 1)
            start = index + 1
        }
        self.pages = pages
    }

    func page(_ index: Int) -> PageForm { PageForm(page: index, info: info, fields: Array(fields[pages[index] ?? 0..<0])) }

    /// The same place in the form as it is now, after filling in or editing a line.
    func current(_ field: FormField) -> FormField? {
        guard fields.indices.contains(field.id) else { return nil }
        let found = fields[field.id]
        return found.page == field.page && found.name == field.name && found.kind == field.kind && found.area == field.area ? found : nil
    }
}

struct PageForm: Equatable, Sendable {
    let page: Int
    let info: FormInfo
    let fields: [FormField]
}
