import CQuireCore
import Foundation

/// Filling in the fields a document already has. Plan first: a plan changes nothing and says what would happen. Then apply it.
///
/// Every call can throw `CancellationError` (only before anything has changed) or `EngineError`.
protocol FormFiller: AnyObject, Sendable {
    /// Every field of the document. Read once per state, so asking again is quick.
    func form() async throws -> DocumentForm
    func form(onPage index: Int) async throws -> PageForm
    /// What to call the fields of a page, by their ids, see `FieldNames`. They stay the same while fields are filled in, so keep them.
    func fieldNames(onPage index: Int) async throws -> [Int: String]
    /// The values are written together, as one change. `match` is the font picked for letters that the field's font lacks.
    func plan(_ changes: [FieldChange], match: FontFace?) async throws -> FillPlan
    /// Writes the values, reads the result back and checks it. On any error the document is exactly as it was. Afterwards
    /// the fields and plans from before are out of date: see `DocumentForm.current`. Nothing reaches the disk, see `FormSaver`.
    func apply(_ plan: FillPlan, accepting consent: EditConsent) async throws -> FillReceipt
    /// The font that a draft remembers.
    func font(withID id: String) async -> FontFace?
}

extension OpenDocument {
    /// nil if the document can't be changed. Whether its author allows filling it in is another question, see `FormInfo`.
    var formFiller: (any FormFiller)? { textEditor as? any FormFiller }
}

struct FillConsequences: OptionSet, Sendable {
    let rawValue: UInt32

    static let breaksSignature = FillConsequences(rawValue: 1 << 0)
    /// Written behind the signed part, so signatures stay valid. Earlier values stay in the file, too.
    static let keepsSignature = FillConsequences(rawValue: 1 << 1)
    static let dropsAdobeCopy = FillConsequences(rawValue: 1 << 2)
    /// Extra functions in old versions of Adobe Reader end.
    static let dropsReaderRights = FillConsequences(rawValue: 1 << 3)
    static let fontChanged = FillConsequences(rawValue: 1 << 4)
    /// The font isn't in the file, so each viewer supplies its own.
    static let fontNotInFile = FillConsequences(rawValue: 1 << 5)
    /// A part of the text doesn't show in its box. The value is complete.
    static let tooLong = FillConsequences(rawValue: 1 << 6)
    /// A script of the form would react to this change, but doesn't run here.
    static let hasScripts = FillConsequences(rawValue: 1 << 7)

    /// What is worth telling once, after it was stored. See `FormNotices`.
    var notices: Set<FormNotice> {
        var notices: Set<FormNotice> = []
        if contains(.hasScripts) { notices.insert(.scriptsDontRun) }
        if contains(.dropsAdobeCopy) { notices.insert(.adobeCopyLeftOut) }
        return notices
    }
}

extension PagesReceipt {
    /// What is worth telling once per document: pass it to `FormNotices.take`. `message` doesn't mention it.
    var notices: Set<FormNotice> { warnings.contains(.adobeFormLeftOut) ? [.adobeCopyLeftOut] : [] }
}

struct FillPlan: Sendable {
    let changes: [FieldChange]
    let canApply: Bool
    /// One plain sentence.
    let message: String
    /// Of all new values, one after the other. A line break is a letter, too.
    let letters: [PlannedLetter]
    /// Best first. Filled when letters are missing.
    let candidates: [FontCandidate]
    let consequences: FillConsequences
    /// Pass these to `apply` once the user has accepted them.
    let requiredConsent: EditConsent

    let handle: FillHandle

    var step: FontStep { letters.map(\.step).max() ?? .kept }
    var refusedLetters: [PlannedLetter] { letters.filter { $0.step == .refused } }
}

struct FillReceipt: Sendable {
    let message: String
    let lettersChecked: Int
    let pagesCompared: Int
    let consequences: FillConsequences
    let state: EditingState
}

/// Freed on the engine's thread, before their document.
final class FormHandle: @unchecked Sendable {
    let pointer: OpaquePointer
    let document: DocumentHandle
    let form: DocumentForm
    let revision: Int

    init(_ pointer: OpaquePointer, of document: DocumentHandle, form: DocumentForm, revision: Int) {
        self.pointer = pointer
        self.document = document
        self.form = form
        self.revision = revision
    }

    deinit {
        nonisolated(unsafe) let pointer = pointer
        let document = document
        EngineQueue.shared.cleanUp { withExtendedLifetime(document) { qc_form_free(pointer) } }
    }
}

final class FillHandle: @unchecked Sendable {
    let pointer: OpaquePointer
    let document: DocumentHandle

    init(_ pointer: OpaquePointer, of document: DocumentHandle) {
        self.pointer = pointer
        self.document = document
    }

    deinit {
        nonisolated(unsafe) let pointer = pointer
        let document = document
        EngineQueue.shared.cleanUp { withExtendedLifetime(document) { qc_fill_free(pointer) } }
    }
}

extension QuireDocument: FormFiller {
    func form() async throws -> DocumentForm {
        try await EngineQueue.shared.run(.editing) { [self] _ in try readForm().form }
    }

    func form(onPage index: Int) async throws -> PageForm { try await form().page(index) }

    func fieldNames(onPage index: Int) async throws -> [Int: String] {
        let form = try await form(onPage: index)
        guard !form.fields.isEmpty else { return [:] }
        // A page whose text can't be read still has names of its own.
        let lines = (try? await page(index).lines) ?? []
        try Task.checkCancellation()
        return FieldNames.names(for: form, lines: lines.map { PrintedLine(text: $0.text, area: $0.bounds, angle: $0.angle) })
    }

    func plan(_ changes: [FieldChange], match: FontFace? = nil) async throws -> FillPlan {
        try await EngineQueue.shared.run(.editing) { [self] flag in try makePlan(changes, match: match, cancelled: { flag.isCancelled }) }
    }

    func apply(_ plan: FillPlan, accepting consent: EditConsent = []) async throws -> FillReceipt {
        try await EngineQueue.shared.run(.editing) { [self] _ in try perform(plan, accepting: consent) }
    }

    func font(withID id: String) async -> FontFace? {
        let fonts = fonts
        return try? await EngineQueue.shared.run(.editing) { _ in fonts.faces().first { $0.id == id } }
    }

    // MARK: Reading

    private func readForm() throws -> FormHandle {
        let revision = try currentState().revision
        if let openForm, openForm.revision == revision { return openForm }
        openForm = nil
        var pointer: OpaquePointer?
        let status = qc_form_open(document, &pointer)
        if status == QC_ERR_REFUSED { throw EngineError.refused(String(engine: qc_doc_last_error(document))) }
        try check(status)
        guard let pointer else { throw EngineError.internalError("no form") }
        do {
            let handle = FormHandle(pointer, of: handle, form: try read(pointer, revision: revision), revision: revision)
            openForm = handle
            return handle
        } catch {
            qc_form_free(pointer)
            throw error
        }
    }

    private func read(_ pointer: OpaquePointer, revision: Int) throws -> DocumentForm {
        var found = qc_form_info()
        try check(qc_form_get_info(pointer, &found))
        let info = FormInfo(
            kind: .init(found.kind), isFillingAllowed: found.can_fill != 0, hasScripts: found.has_scripts != 0, message: String(engine: found.message)
        )
        // Thousands of fields can share one list of countries. The engine keeps it once, and so does this.
        var lists: [UnsafePointer<CChar>: [String]] = [:]
        let fields = try (0..<found.widget_count).map { index -> FormField in
            var widget = qc_widget_info()
            try check(qc_form_get_widget(pointer, index, &widget))
            var options: [String] = [], selected: [Int] = [], list: UnsafePointer<CChar>?
            for option in 0..<widget.option_count {
                var text: UnsafePointer<CChar>?, isSelected: Int32 = 0
                try check(qc_form_get_option(pointer, index, option, &text, &isSelected))
                if option == 0, let text {
                    list = text
                    options = lists[text] ?? []
                }
                if options.count <= Int(option) { options.append(String(engine: text)) }
                if isSelected != 0 { selected.append(Int(option)) }
            }
            if let list { lists[list] = options }
            let view = widget.view, page = Int(widget.page)
            return FormField(
                id: Int(index), document: id, revision: revision, number: Int(widget.field), page: page,
                pageSize: pageSizes.indices.contains(page) ? pageSizes[page] : .zero, kind: .init(widget.type), traits: .init(rawValue: widget.flags),
                name: String(engine: widget.name), authorLabel: String(engine: widget.label),
                area: CGRect(x: min(view.x0, view.x1), y: min(view.y0, view.y1), width: abs(view.x1 - view.x0), height: abs(view.y1 - view.y0)),
                rotation: Int(widget.rotation), value: String(engine: widget.value), isOn: widget.is_on != 0, choice: String(engine: widget.choice),
                options: options, selected: selected, maxLength: widget.max_length > 0 ? Int(widget.max_length) : nil, alignment: .init(widget.alignment),
                fontName: String(engine: widget.font_name), fontSize: widget.font_size, color: widget.color_rgba, padding: widget.padding,
                canFill: widget.can_fill != 0, explanation: String(engine: widget.detail)
            )
        }
        return DocumentForm(info: info, fields: fields)
    }

    // MARK: Filling in

    private func makePlan(_ changes: [FieldChange], match: FontFace?, cancelled: () -> Bool) throws -> FillPlan {
        let form = try readForm()
        for change in changes {
            guard change.field.document == id, change.field.revision == form.revision, form.form.fields.indices.contains(change.field.id) else { throw EngineError.outOfDate }
            if !change.field.canFill { throw EngineError.refused(change.field.explanation) }
            guard change.value.suits(change.field) else { throw EngineError.refused("This field can't hold such a value.") }
            // C text ends at the first NUL, which would silently cut the value short.
            if case .text(let text) = change.value, FieldText.hasUnknownLetter(text) { throw EngineError.refused("The new text contains an unknown letter.") }
        }
        try renewFonts()
        var names: Set<String> = []
        for change in changes where !change.field.kind.isSwitch && names.insert(change.field.fontName).inserted { supply(fonts.fullVersions(of: change.field.fontName)) }
        if let match, supply([match]) == 0, !suppliedFonts.contains(match) { throw EngineError.unusableFont("\(match.fullName) can't be used.") }
        func attempt() throws -> FillPlan {
            if cancelled() { throw CancellationError() }
            return try planOnce(changes, in: form, match: match)
        }
        var plan = try attempt()
        // The form can name another font than the one that was asked for.
        let others = Set(plan.refusedLetters.map(\.fontName)).subtracting(names)
        if supply(others.sorted().flatMap(fonts.fullVersions)) > 0 { plan = try attempt() }
        if let missing = plan.refusedLetters.first, supply(fonts.suggestions(for: missing.fontName)) > 0 { plan = try attempt() }
        return plan
    }

    private func planOnce(_ changes: [FieldChange], in form: FormHandle, match: FontFace?) throws -> FillPlan {
        let memory = ChangeMemory(), list = changes.map(memory.change)
        let font = match.flatMap { suppliedFonts.firstIndex(of: $0) } ?? -1
        var pointer: OpaquePointer?
        try check(withExtendedLifetime(memory) { qc_form_plan(form.pointer, list, Int32(list.count), Int32(font), &pointer) })
        guard let pointer else { throw EngineError.internalError("no plan") }
        let fill = FillHandle(pointer, of: handle)
        var info = qc_fill_info()
        try check(qc_fill_get_info(pointer, &info))
        let letters = try (0..<info.letter_count).map { index -> PlannedLetter in
            var letter = qc_letter()
            try check(qc_fill_get_letter(pointer, index, &letter))
            return PlannedLetter(
                text: String(engine: letter.text), step: FontStep(letter.step), fontName: String(engine: letter.font_name),
                explanation: String(engine: letter.detail), isUnsupported: letter.unsupported != 0
            )
        }
        let candidates = try (0..<info.candidate_count).compactMap { index -> FontCandidate? in
            var candidate = qc_candidate()
            try check(qc_fill_get_candidate(pointer, index, &candidate))
            guard suppliedFonts.indices.contains(Int(candidate.font_id)) else { return nil }
            return FontCandidate(
                face: suppliedFonts[Int(candidate.font_id)], score: candidate.score, shape: candidate.shape, width: candidate.width,
                weight: candidate.weight, slant: candidate.slant, xHeight: candidate.x_height,
                coversAllLetters: candidate.covers_all != 0, isAllowed: candidate.allowed != 0, explanation: String(engine: candidate.detail)
            )
        }
        return FillPlan(
            changes: changes, canApply: info.can_apply != 0, message: String(engine: info.message), letters: letters, candidates: candidates,
            consequences: FillConsequences(rawValue: info.flags), requiredConsent: EditConsent(rawValue: info.needs_consent), handle: fill
        )
    }

    private func perform(_ plan: FillPlan, accepting consent: EditConsent) throws -> FillReceipt {
        guard plan.handle.document === handle else { throw EngineError.internalError("the plan belongs to another document") }
        let before = try currentState().revision
        var result = qc_edit_result()
        let status = qc_fill_apply(plan.handle.pointer, consent.rawValue, &result)
        let message = String(engine: result.message)
        switch status {
        case QC_OK: break
        case QC_ERR_REFUSED: throw EngineError.refused(message)
        case QC_ERR_NEEDS_CONSENT: throw EngineError.needsConsent(plan.requiredConsent.subtracting(consent), message)
        case QC_ERR_VERIFY: throw EngineError.failedCheck(message)
        case QC_ERR_STALE: throw EngineError.outOfDate
        case QC_ERR_PERMISSION: throw EngineError.notAllowed
        default: throw EngineError.internalError(message)
        }
        let state = try currentState()
        if state.revision != before {
            closePages()
            openForm = nil
        }
        return FillReceipt(
            message: message, lettersChecked: Int(result.letters_checked), pagesCompared: Int(result.pages_compared), consequences: plan.consequences, state: state
        )
    }
}

/// Keeps what the changes in C point to.
private final class ChangeMemory {
    private var texts: [UnsafeMutablePointer<CChar>] = []
    private var lists: [UnsafeMutableBufferPointer<Int32>] = []

    deinit {
        texts.forEach { free($0) }
        lists.forEach { $0.deallocate() }
    }

    func change(_ change: FieldChange) -> qc_field_change {
        var out = qc_field_change()
        out.widget = Int32(change.field.id)
        switch change.value {
        case .isOn(let isOn): out.is_on = isOn ? 1 : 0
        case .text(let text):
            if let copy = strdup(text) {
                texts.append(copy)
                out.text = UnsafePointer(copy)
            }
        case .options(let options) where !options.isEmpty:
            let list = UnsafeMutableBufferPointer<Int32>.allocate(capacity: options.count)
            _ = list.initialize(from: options.map(Int32.init))
            lists.append(list)
            out.options = UnsafePointer(list.baseAddress)
            out.option_count = Int32(options.count)
        case .options: break
        }
        return out
    }
}

private extension FormInfo.Kind {
    init(_ kind: qc_form_kind) {
        switch kind {
        case QC_FORM_FIELDS: self = .fields
        case QC_FORM_WITH_XFA: self = .withAdobeCopy
        case QC_FORM_ONLY_XFA: self = .onlyAdobe
        default: self = .none
        }
    }
}

private extension FormField.Kind {
    init(_ type: qc_field_type) {
        switch type {
        case QC_FIELD_TEXT: self = .text
        case QC_FIELD_CHECKBOX: self = .checkBox
        case QC_FIELD_RADIO: self = .radioButton
        case QC_FIELD_DROPDOWN: self = .dropDown
        case QC_FIELD_LIST: self = .list
        case QC_FIELD_SIGNATURE: self = .signature
        default: self = .button
        }
    }
}

private extension FormField.Alignment {
    init(_ anchor: qc_anchor) {
        switch anchor {
        case QC_ANCHOR_CENTER: self = .center
        case QC_ANCHOR_RIGHT: self = .right
        default: self = .left
        }
    }
}
