import Foundation

/// Stores marks. A batch is checked by the engine, and then becomes the working copy with every change as a step for
/// undo. If it can't be stored it is taken back, so the open document never shows something the file doesn't contain;
/// the marks stay in the draft.
///
/// One call at a time per document, as for `EditSaver`, which does undo and redo for all kinds of changes.
struct MarkSaver: Sendable {
    let marker: any DocumentMarker
    let editor: any LineEditor
    let copy: WorkingCopy

    /// How often a batch is tried again in parts, when it isn't known which change is the bad one.
    static let mostAttempts = 24

    /// Changes that can't be made are left out and come back with the reason; all others are stored. Pass the result to
    /// `MarkDraft.settle`. On an error nothing was stored: call `MarkDraft.cancel`.
    ///
    /// Throws `EngineError.outOfDate` if the document isn't the one the marks were made on any more. Then load the draft
    /// again. Throws `EngineError.needsConsent` if a signature would break: ask, call `MarkDraft.allowBreakingSignature`,
    /// and try the next batch.
    func store(_ batch: MarkBatch) async throws -> (result: StoredMarks, state: EditingState) {
        try await withoutCancellation {
            guard try PageDraftStore.digest(of: copy.working) == batch.base else { throw EngineError.outOfDate }
            let versions = VersionStore(copy: copy), before = try await editor.state().revision
            let (made, refused, receipt) = try await apply(batch)
            var result = StoredMarks(stored: [], refused: refused, digest: batch.base)
            guard !made.isEmpty || batch.made.isEmpty else { return (result, withStoredSteps(try await editor.state())) }

            // What belongs to a mark that isn't there can't be done again either.
            let lost = MarkBatch.related(to: Set(refused.keys), in: batch.made + batch.undone)
            let undone = batch.undone.filter { !lost.contains($0.number) }, all = (made + undone).map(\.number)
            let isChanged = try await editor.state().revision != before
            let file = PageSaver.newDraft()
            defer { try? FileManager.default.removeItem(at: file) }
            do {
                if isChanged { try await editor.save(to: file) }
                result.digest = try versions.commitMarks(
                    fileAt: made.isEmpty ? nil : isChanged ? file : copy.working, made: made.map(\.change), undone: undone.map(\.change),
                    stamp: MarkStamp(draft: batch.draft, entries: all), breaksSignature: receipt?.signature == .breaks
                )
            } catch {
                if isChanged { _ = try await editor.undo() }
                throw EngineError.cannotSave("The marks couldn't be stored yet. They are kept and will be tried again. (\(error.localizedDescription))")
            }
            result.stored = Set(all)
            result.breaksSignature = receipt?.signature == .breaks
            result.repliesRemoved = receipt?.repliesRemoved ?? 0
            return (result, withStoredSteps(try await editor.state()))
        }
    }

    /// Everything in the draft, also what was taken back. Call it before the document changes in any other way: before a line
    /// is edited, before its pages are changed, and before a step through the history. That keeps the steps in their
    /// order, and marks on the pages that they were made on. Returns what is left, which is what was refused. `save` is
    /// called after every batch, to bring the draft on the disk up to date.
    func storeAll(_ draft: MarkDraft, save: @Sendable (inout MarkDraft) throws -> Void) async throws -> MarkDraft {
        var draft = draft
        while let batch = draft.nextBatch(includingUndone: true) {
            draft.settle(try await store(batch).result)
            try? save(&draft)
        }
        return draft
    }

    /// Stores marks that were left over when the app ended, and returns what there is to tell, as a sentence. Call it before
    /// the document is opened, after `PageSaver.finish`, one at a time per document. What can't be stored stays in the
    /// draft, and the reader shows it: load the draft once the document is open.
    static func finish(_ copy: WorkingCopy, includingUndone: Bool = false) async -> String? {
        let drafts = MarkDraftStore(copy: copy)
        guard drafts.exists, let document = try? await QuireEngine().openDocument(copy.working) else { return nil }
        let found = drafts.load(pageSizes: document.pageSizes)
        guard var draft = found.draft, !draft.isTried, includingUndone || !draft.made.isEmpty, let saver = MarkSaver(document: document, copy: copy) else { return found.note }
        draft.noteTrying()
        guard (try? drafts.save(&draft)) != nil else { return found.note }
        var refused = 0
        while let batch = draft.nextBatch(includingUndone: includingUndone) {
            guard let (result, _) = try? await saver.store(batch) else {
                draft.cancel(batch)
                break
            }
            draft.settle(result)
            refused += result.refused.count
            // Otherwise a crash in the next part would be tried again and again.
            if draft.entries.count > draft.refused.count { draft.noteTrying() }
            try? drafts.save(&draft)
        }
        guard refused > 0 else { return found.note }
        return refused == 1 ? "One mark couldn't be stored. It is still on its page." : "\(refused) marks couldn't be stored. They are still on their pages."
    }

    // MARK: Finding the bad ones

    private typealias Entries = [MarkDraft.Entry]

    /// Leaves the document with everything that can be made, as one change.
    private func apply(_ batch: MarkBatch) async throws -> (made: Entries, refused: [Int: String], receipt: MarkReceipt?) {
        let consent: EditConsent = batch.breaksSignature ? .breakSignature : []
        var left = batch.made, refused: [Int: String] = [:]
        func refuse(_ numbers: Set<Int>, _ reason: String) {
            for number in MarkBatch.related(to: numbers, in: left) { refused[number] = reason }
            left.removeAll { refused[$0.number] != nil }
        }
        while !left.isEmpty {
            do {
                return (left, refused, try await marker.apply(left.map(\.change), accepting: consent))
            } catch let refusal as MarkRefusal {
                if !Self.isAboutMarks(refusal.reason) { throw refusal.reason }
                refuse(Set(refusal.changes.map { left[$0].number }), refusal.localizedDescription)
            } catch let error as EngineError where Self.isAboutMarks(error) {
                // One of them spoils the result, and nobody says which.
                var attempts = Self.mostAttempts
                let bad = try await bad(Self.groups(left), error, consent, &attempts)
                guard !bad.isEmpty else { throw error }
                for (numbers, reason) in bad { refuse(numbers, reason) }
            }
        }
        return ([], refused, nil)
    }

    private static func isAboutMarks(_ error: EngineError) -> Bool {
        switch error {
        case .refused, .failedCheck: return true
        default: return false
        }
    }

    /// Changes that only make sense together, such as the strokes of a word.
    private static func groups(_ entries: Entries) -> [Entries] {
        var groups: [Entries] = [], seen: Set<Int> = []
        for entry in entries where !seen.contains(entry.number) {
            let numbers = MarkBatch.related(to: [entry.number], in: entries)
            seen.formUnion(numbers)
            groups.append(entries.filter { numbers.contains($0.number) })
        }
        return groups
    }

    /// Halves the groups until the bad ones are found. `error` is what came of all of them. After too many attempts, what
    /// wasn't shown to be good counts as bad: it stays in the draft.
    private func bad(_ groups: [Entries], _ error: EngineError, _ consent: EditConsent, _ attempts: inout Int) async throws -> [(Set<Int>, String)] {
        if groups.count == 1 { return [(Set(groups[0].map(\.number)), error.localizedDescription)] }
        var found: [(Set<Int>, String)] = []
        for half in [Array(groups[..<(groups.count / 2)]), Array(groups[(groups.count / 2)...])] {
            guard attempts > 0 else {
                found.append((Set(half.flatMap { $0 }.map(\.number)), error.localizedDescription))
                continue
            }
            attempts -= 1
            do {
                let before = try await editor.state().revision
                let after = try await marker.apply(half.flatMap { $0 }.sorted { $0.number < $1.number }.map(\.change), accepting: consent)
                if after.state.revision != before { _ = try await editor.undo() }
            } catch {
                let reason = (error as? MarkRefusal)?.reason ?? error as? EngineError
                guard let reason, Self.isAboutMarks(reason) else { throw error }
                found += try await bad(half, reason, consent, &attempts)
            }
        }
        return found
    }

    private func withStoredSteps(_ state: EditingState) -> EditingState {
        let steps = VersionStore(copy: copy).steps()
        return EditingState(
            revision: state.revision, canUndo: steps.canUndo, canRedo: steps.canRedo, isSigned: state.isSigned, isEditingAllowed: state.isEditingAllowed
        )
    }
}

extension MarkSaver {
    /// nil if the document can't be changed. Whether its author allows marks is another question, see `MarkPermissions`.
    init?(document: any OpenDocument, copy: WorkingCopy) {
        guard let marker = document.marker, let editor = document.lineEditor else { return nil }
        self.init(marker: marker, editor: editor, copy: copy)
    }
}
