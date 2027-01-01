import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Editing one line at a time. Plan first: a plan changes nothing and says what would happen. Then apply it.
///
/// Every call can throw `CancellationError` (only before anything has changed) or `EngineError`.
protocol LineEditor: TextEditor {
    func state() async throws -> EditingState
    /// The lines of a page, with the reason for every line that can't be edited.
    func page(_ index: Int) async throws -> EditablePage
    /// `point` is in points from the top left of the page as displayed.
    func line(at point: CGPoint, onPage index: Int) async throws -> EditableLine?
    func plan(_ line: EditableLine, text: String, options: EditOptions) async throws -> EditPlan
    /// Makes the edit, reads the result back and checks it. On any error the document is exactly as it was.
    /// Afterwards, lines and plans from before are out of date.
    func apply(_ plan: EditPlan, accepting consent: EditConsent) async throws -> EditReceipt

    /// The page without the letters of a line, to draw on while the line is typed.
    func backdrop(for line: EditableLine, part: PagePart) async throws -> LineBackdrop
    /// The letters of a plan on the backdrop of its line. Quick, but not checked: `picture(of:part:)` has to follow.
    func sketch(_ plan: EditPlan, on backdrop: LineBackdrop) async throws -> CGImage
    /// Makes the edit on a copy and checks it there. The plan that comes back can't be applied if the check failed.
    /// Applying it then takes no second check.
    func check(_ plan: EditPlan) async throws -> EditPlan
    /// The page as it will be. Only after a successful `check`.
    func picture(of plan: EditPlan, part: PagePart) async throws -> CGImage
    func undo() async throws -> EditingState
    func redo() async throws -> EditingState
    /// Takes another state of the same document from a file, as one change that `undo` takes back. Throws
    /// `EngineError.needsReopening` if the open document can't become that state.
    func replace(with url: URL) async throws -> EditingState
}

struct EditingState: Equatable, Sendable {
    /// Grows with every edit, undo and redo. Redraw pages when it changes.
    let revision: Int
    let canUndo: Bool
    let canRedo: Bool
    /// An edit would invalidate the document's digital signature.
    let isSigned: Bool
    /// false when the file's author forbids changes. The owner password lifts that, see `PDFUnlocker`.
    let isEditingAllowed: Bool
    /// Something worth telling about the last step, as a sentence.
    var note: String?
}

struct EditablePage: Sendable {
    enum Kind: Sendable {
        case text, empty
        /// Images only, perhaps with a hidden text layer.
        case scan
        /// Shapes only. Any words were turned into outlines.
        case artwork
    }

    let index: Int
    let kind: Kind
    let lines: [EditableLine]
}

/// Positions are in points from the top left of the page as displayed.
struct EditableLine: Identifiable, Equatable, Sendable {
    struct Refusal: Equatable, Sendable {
        let reason: LineRefusalReason
        /// One plain sentence.
        let explanation: String
    }

    /// The position in `EditablePage.lines`. Valid until the next change.
    let id: Int
    let document: UUID
    let page: Int
    let revision: Int
    let text: String
    let bounds: CGRect
    /// Along the text: start and end of the bottom edge, end and start of the top edge.
    let corners: [CGPoint]
    let baselineStart: CGPoint
    /// Degrees, clockwise as seen on the page.
    let angle: Double
    /// Of the first letter.
    let fontName: String
    let fontSize: Double
    /// 0xRRGGBBAA
    let color: UInt32
    /// More than 1 when the font, size or colour changes within the line.
    let styleCount: Int
    /// nil when the line can be edited.
    let refusal: Refusal?

    var isEditable: Bool { refusal == nil }
}

enum LineRefusalReason: Sendable {
    case type3Font, invisibleText, complexScript, verticalText, fontNotEmbedded, fontUnreadable, unknownLetters
    case unsupportedEncoding, readersDisagree, drawnTwice, clippingText, alternateText, unsupportedContent
    case noPermission, hiddenLayer, notVisible, other
}

/// The steps of the font ladder.
enum FontStep: Int, Comparable, Sendable {
    /// An unchanged letter.
    case kept
    /// From the font already in the file.
    case original
    /// From the full version of the same font.
    case completed
    /// From a different font, chosen by the user.
    case matched
    /// Nothing can draw it.
    case refused

    static func < (first: FontStep, second: FontStep) -> Bool { first.rawValue < second.rawValue }
}

enum LineAnchor: String, Codable, Sendable {
    /// Judged from the lines around it, left if unclear. Offer the choice, because one line alone says little.
    case automatic
    case left, center, right
}

struct EditOptions: Equatable, Sendable {
    var anchor: LineAnchor = .automatic
    /// The font the user picked for letters that can't be had in the original one.
    var match: FontFace?
    /// For the whole line: the size its first letter gets, in points as seen, and the colour, 0xRRGGBB. nil keeps them.
    var size: Double?
    var color: UInt32?
    /// While typing. Quicker, but text that runs over other content may still turn out to be impossible in `check`.
    var isDraft = false
}

struct EditConsequences: OptionSet, Sendable {
    let rawValue: UInt32

    static let runsOverContent = EditConsequences(rawValue: 1 << 0)
    static let leavesPage = EditConsequences(rawValue: 1 << 1)
    static let widerThanColumn = EditConsequences(rawValue: 1 << 2)
    static let breaksSignature = EditConsequences(rawValue: 1 << 3)
    /// The font isn't in the file, so each viewer supplies its own.
    static let fontNotInFile = EditConsequences(rawValue: 1 << 4)
    static let fontRestricted = EditConsequences(rawValue: 1 << 5)
    /// An underline or strike-through won't change its length.
    static let decorationStays = EditConsequences(rawValue: 1 << 6)
    static let fontChanged = EditConsequences(rawValue: 1 << 7)
    static let accessibilityText = EditConsequences(rawValue: 1 << 8)
    /// Only the file itself says which letter a new shape is.
    static let unconfirmedLetter = EditConsequences(rawValue: 1 << 9)
}

/// What the user has to accept before an edit is made.
struct EditConsent: OptionSet, Sendable {
    let rawValue: UInt32

    static let runOverContent = EditConsent(rawValue: 1 << 0)
    static let breakSignature = EditConsent(rawValue: 1 << 1)
}

struct PlannedLetter: Equatable, Sendable {
    /// One letter, or the letters of a ligature.
    let text: String
    let step: FontStep
    let fontName: String
    /// Why it was refused, or where its font came from. Can be empty.
    let explanation: String
    /// Refused, and no other font would change that.
    var isUnsupported = false
}

/// A font that could draw the missing letters, compared with the one in the file.
struct FontCandidate: Identifiable, Equatable, Sendable {
    let face: FontFace
    /// 0 is identical.
    let score: Double
    let shape: Double, width: Double, weight: Double, slant: Double, xHeight: Double
    let coversAllLetters: Bool
    /// false when the font's licence bits forbid embedding it.
    let isAllowed: Bool
    let explanation: String

    var id: String { face.id }
}

/// Where a letter stands on the page, in points from the top left as displayed.
struct LetterPlace: Equatable, Sendable {
    /// On the baseline.
    let start: CGPoint, end: CGPoint
    /// From the baseline to 1 em above it.
    let up: CGPoint
}

struct EditPlan: Sendable {
    let line: EditableLine
    let text: String
    var canApply: Bool
    /// One plain sentence.
    var message: String
    let letters: [PlannedLetter]
    /// One for each letter. Empty when the line can't be laid out.
    let places: [LetterPlace]
    let consequences: EditConsequences
    /// Pass these to `apply` once the user has accepted them.
    let requiredConsent: EditConsent
    let anchor: LineAnchor
    let oldBounds: CGRect
    let newBounds: CGRect
    let widthChange: Double
    /// Best first. Filled when letters are missing.
    let candidates: [FontCandidate]

    let handle: PlanHandle

    /// The lowest step of the ladder that any letter needs.
    var step: FontStep { letters.map(\.step).max() ?? .kept }
    /// The font of the letters on that step.
    var fontName: String { letters.first { $0.step == step }?.fontName ?? line.fontName }
    var refusedLetters: [PlannedLetter] { letters.filter { $0.step == .refused } }
}

struct EditReceipt: Sendable {
    let message: String
    let lettersChecked: Int
    let pagesCompared: Int
    let state: EditingState
}

enum EngineError: Error, Equatable, LocalizedError {
    /// The edit can't be made without damage. Nothing changed.
    case refused(String)
    case needsConsent(EditConsent, String)
    /// The result failed its check, so the edit was undone.
    case failedCheck(String)
    /// The document changed since the line or plan was made.
    case outOfDate
    case notAllowed
    /// The other state has different pages, or can't be edited. Nothing changed.
    case needsReopening
    case cannotSave(String)
    case unusableFont(String)
    case internalError(String)

    var errorDescription: String? {
        switch self {
        case .refused(let message), .needsConsent(_, let message), .failedCheck(let message),
             .cannotSave(let message), .unusableFont(let message): return message
        case .outOfDate: return "The page has changed. Tap the line again."
        case .notAllowed: return "The author of this file doesn't allow changes."
        case .needsReopening: return "The document has to be opened again to show that version."
        case .internalError(let detail): return "Something went wrong, and nothing was changed. (\(detail))"
        }
    }
}
