import Foundation

/// Edits that are on the disk when they return. The state before each one is kept as a version, and undo and redo lead
/// through those versions, also after the document was closed. If a change can't be stored it is taken back, so the
/// screen never shows something the file doesn't contain.
///
/// One call at a time per document. The states that come back say what the stored history can undo and redo, not
/// what the editor can.
struct EditSaver: Sendable {
    let editor: any LineEditor
    let copy: WorkingCopy

    private var versions: VersionStore { VersionStore(copy: copy) }

    /// Cheap: it reads one small file.
    func steps() -> HistorySteps { versions.steps() }

    func apply(_ plan: EditPlan, accepting consent: EditConsent = []) async throws -> EditReceipt {
        try await withoutCancellation {
            let before = try await editor.state().revision
            let receipt = try await editor.apply(plan, accepting: consent)
            // The same text again changes nothing.
            if receipt.state.revision != before {
                try await orTakeBack {
                    let file = Self.newDraft()
                    defer { try? FileManager.default.removeItem(at: file) }
                    try await editor.save(to: file)
                    try versions.commit(
                        fileAt: file, label: DocumentVersion.lineEditLabel(page: plan.line.page), page: plan.line.page,
                        change: TextChange.describe(from: plan.line.text, to: plan.text)
                    )
                }
            }
            return EditReceipt(
                message: receipt.message, lettersChecked: receipt.lettersChecked, pagesCompared: receipt.pagesCompared,
                state: withStoredSteps(receipt.state)
            )
        }
    }

    /// Like `redo`, `restore` and `restoreOriginal`, this throws `EngineError.needsReopening` and changes nothing when the
    /// open document can't show the other state, for example because pages were added. Then call the function of the same
    /// name of `VersionStore`, and open the document again.
    func undo() async throws -> EditingState {
        try await show(versions.undoFile()) { try versions.undo() }
    }

    func redo() async throws -> EditingState {
        try await show(versions.redoFile()) { try versions.redo() }
    }

    func restore(_ version: DocumentVersion) async throws -> EditingState {
        try await show(versions.isCurrent(version) ? nil : versions.file(of: version)) { try versions.restore(version) }
    }

    func restoreOriginal() async throws -> EditingState {
        let isCurrent = FileManager.default.contentsEqual(atPath: copy.original.path, andPath: copy.working.path)
        return try await show(isCurrent ? nil : copy.original) { try versions.restoreOriginal() }
    }

    /// Shows another state and then stores it. Without a file there is nothing to do.
    private func show(_ file: URL?, storing store: @escaping @Sendable () throws -> Void) async throws -> EditingState {
        try await withoutCancellation {
            guard let file else { return withStoredSteps(try await editor.state()) }
            // Bookmarks and the place in the book have to follow their pages.
            guard versions.pageOrder() == versions.pageOrder(of: file) else { throw EngineError.needsReopening }
            let state = try await editor.replace(with: file)
            try await orTakeBack(store)
            return withStoredSteps(state)
        }
    }

    private func orTakeBack(_ store: () async throws -> Void) async throws {
        do {
            try await store()
        } catch {
            _ = try await editor.undo()
            throw EngineError.cannotSave("The change couldn't be stored, so it was taken back. (\(error.localizedDescription))")
        }
    }

    private func withStoredSteps(_ state: EditingState) -> EditingState {
        let steps = steps()
        return EditingState(
            revision: state.revision, canUndo: steps.canUndo, canRedo: steps.canRedo, isSigned: state.isSigned,
            isEditingAllowed: state.isEditingAllowed
        )
    }

    /// Hidden, and named so that `PDFUnlocker.removeLeftovers` finds it after a crash.
    fileprivate static func newDraft() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(".quire-edit-\(UUID().uuidString)")
    }
}

extension PDFUnlocker {
    /// Replaces the working copy with an unlocked one. The original in the library stays locked, and undo doesn't lead
    /// back to the locked file.
    static func unlock(
        _ copy: WorkingCopy, password: PasswordBuffer, progress: @escaping @Sendable (_ pagesDone: Int, _ pageCount: Int) -> Void = { _, _ in }
    ) async throws -> UnlockReceipt {
        defer { password.wipe() }
        // Decrypting and comparing takes up to eight times the size of the file in memory.
        let size = (try? copy.working.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= QuireDocument.largestEditable else {
            throw UnlockError.failed("This file is too large to unlock on an iPhone.")
        }
        let file = EditSaver.newDraft()
        defer { try? FileManager.default.removeItem(at: file) }
        let receipt = try await unlock(copy.working, to: file, password: password, progress: progress)
        _ = try await withoutCancellation {
            try VersionStore(copy: copy).commit(fileAt: file, label: "Before unlocking", isUndoable: false)
        }
        return receipt
    }
}

/// Runs to the end, also when whoever waits for it is gone. Off the main thread.
private func withoutCancellation<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await Task.detached(priority: .userInitiated) { try await work() }.value
}
