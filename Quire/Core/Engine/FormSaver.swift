import Foundation

/// Filled-in fields that are on the disk when they return, as one step for undo. If a change can't be stored it is taken back,
/// so the screen never shows something the file doesn't contain; the value stays in `FormDraftStore`.
///
/// One call at a time per document, as for `EditSaver`, which does undo and redo for all kinds of changes.
struct FormSaver: Sendable {
    enum Outcome: Sendable {
        case stored(FillReceipt)
        /// Nothing was changed: letters are missing, or something needs consent. The plan can be applied after asking.
        case question(FillPlan)
        /// Its page is gone, or it isn't clear which field it belongs to. The draft stays, see `FormDraftStore.resume`.
        case noField
    }

    let filler: any FormFiller
    let editor: any LineEditor
    let copy: WorkingCopy

    /// Stores a value that was typed, in the field where it belongs now: storing another one in the meantime doesn't matter.
    /// `names` are what `FormFiller.fieldNames` found for its page, for the history.
    func store(_ draft: FieldDraft, accepting consent: EditConsent = [], names: [Int: String] = [:]) async throws -> Outcome {
        let order = PageOrder(VersionStore(copy: copy).pageOrder())
        guard let page = order.place(of: draft.page) else { return .noField }
        let fields = try await filler.form(onPage: page).fields
        guard let field = draft.find(in: fields), let value = draft.value(for: field) else { return .noField }
        var match: FontFace?
        if let id = draft.match { match = await filler.font(withID: id) }
        let plan = try await filler.plan([FieldChange(field: field, value: value)], match: match)
        guard plan.canApply, plan.requiredConsent.isSubset(of: consent) else { return .question(plan) }
        return .stored(try await apply(plan, accepting: consent, names: names, finishing: draft))
    }

    /// `draft` is finished once its value is stored.
    func apply(_ plan: FillPlan, accepting consent: EditConsent = [], names: [Int: String] = [:], finishing draft: FieldDraft? = nil) async throws -> FillReceipt {
        try await withoutCancellation {
            let versions = VersionStore(copy: copy), before = try await editor.state().revision
            let receipt = try await filler.apply(plan, accepting: consent)
            // The same value again changes nothing.
            if receipt.state.revision != before {
                do {
                    let file = PageSaver.newDraft(), pages = Set(plan.changes.map(\.field.page)).sorted()
                    defer { try? FileManager.default.removeItem(at: file) }
                    try await editor.save(to: file)
                    try versions.commit(
                        fileAt: file, label: DocumentVersion.fillingLabel(pages: pages), page: pages.first, change: FieldWords.describe(plan.changes, names: names)
                    )
                } catch {
                    _ = try await editor.undo()
                    throw EngineError.cannotSave("The change couldn't be stored, so it was taken back. (\(error.localizedDescription))")
                }
            }
            // If this fails, the value is found in the document the next time.
            if let draft { try? FormDraftStore(copy: copy).finish(draft) }
            let steps = versions.steps(), state = receipt.state
            return FillReceipt(
                message: receipt.message, lettersChecked: receipt.lettersChecked, pagesCompared: receipt.pagesCompared, consequences: receipt.consequences,
                state: EditingState(
                    revision: state.revision, canUndo: steps.canUndo, canRedo: steps.canRedo, isSigned: state.isSigned, isEditingAllowed: state.isEditingAllowed
                )
            )
        }
    }
}

extension FormSaver {
    /// nil if the document can't be changed. Whether its author allows filling it in is another question, see `FormInfo`.
    init?(document: any OpenDocument, copy: WorkingCopy) {
        guard let filler = document.formFiller, let editor = document.lineEditor else { return nil }
        self.init(filler: filler, editor: editor, copy: copy)
    }
}
