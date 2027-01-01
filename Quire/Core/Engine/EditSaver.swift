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
    ///
    /// A step back to a stroke of the pen makes the file again, from the version before the marks. If that can't be done,
    /// undo goes on to the nearest state before it, redo to the next one that can be had, and `EditingState.note` says so.
    func undo() async throws -> EditingState {
        try await step(to: { try versions.undoTarget(skipping: $0) }) { try versions.undo(to: $0, skipping: $1) }
    }

    func redo() async throws -> EditingState {
        try await step(to: { try versions.redoTarget(skipping: $0) }) { try versions.redo(to: $0, skipping: $1) }
    }

    /// The same while the document isn't open. false when there is no such step. Marks that were left over are stored first,
    /// because they were made on the pages as they are now, and are the newest steps.
    static func undo(closed copy: WorkingCopy) async throws -> Bool {
        let versions = VersionStore(copy: copy)
        return try await withoutCancellation {
            _ = await MarkSaver.finish(copy, includingUndone: true)
            guard let found = try await find(versions.undoTarget) else { return false }
            defer { found.cleanUp() }
            return try versions.undo(to: found.file, skipping: found.skipped)
        }
    }

    static func redo(closed copy: WorkingCopy) async throws -> Bool {
        let versions = VersionStore(copy: copy)
        return try await withoutCancellation {
            _ = await MarkSaver.finish(copy, includingUndone: true)
            guard let found = try await find(versions.redoTarget) else { return false }
            defer { found.cleanUp() }
            return try versions.redo(to: found.file, skipping: found.skipped)
        }
    }

    private struct Found: Sendable {
        let target: HistoryTarget
        /// How many states before it couldn't be had.
        let skipped: Int
        /// Ready to be shown.
        let file: URL

        /// A file that was made for this step isn't needed any longer.
        func cleanUp() { if file != target.file { try? FileManager.default.removeItem(at: file) } }
    }

    private static func find(_ target: (Int) throws -> HistoryTarget?, order: [Int]?? = nil) async throws -> Found? {
        var skipped = 0, problem: (any Error)?
        while true {
            do {
                guard let found = try target(skipped) else { break }
                if let order, found.order != order { throw EngineError.needsReopening }
                return Found(target: found, skipped: skipped, file: try await found.make())
            } catch where isLasting(error) {
                problem = problem ?? error
                skipped += 1
            }
        }
        guard let problem else { return nil }
        throw EngineError.refused("The marks of this step can't be made again. \(problem.localizedDescription)")
    }

    /// Whether trying again would end the same way. A full disk is no reason to give up a state.
    private static func isLasting(_ error: any Error) -> Bool {
        switch error {
        case is MarkRefusal, is DocumentError: return true
        case EngineError.refused, EngineError.failedCheck, EngineError.needsConsent, EngineError.notAllowed: return true
        default: return false
        }
    }

    private func step(
        to target: @escaping @Sendable (Int) throws -> HistoryTarget?, storing store: @escaping @Sendable (URL, Int) throws -> Bool
    ) async throws -> EditingState {
        try await withoutCancellation {
            // Bookmarks and the place in the book have to follow their pages.
            guard let found = try await Self.find(target, order: .some(versions.pageOrder())) else { return withStoredSteps(try await editor.state()) }
            defer { found.cleanUp() }
            var state = try await editor.replace(with: found.file)
            try await orTakeBack { _ = try store(found.file, found.skipped) }
            state = withStoredSteps(state)
            if found.skipped > 0 {
                let steps = found.skipped == 1 ? "one step" : "\(found.skipped) steps"
                state.note = "The marks of \(steps) couldn't be made again, so this is the nearest state."
            }
            return state
        }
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

extension HistoryTarget {
    /// The state as a file: the version itself, or a new file with its marks, to be removed afterwards. The engine makes
    /// the same of them every time, and checks it again.
    func make() async throws -> URL {
        guard !changes.isEmpty else { return file }
        let document = try await QuireEngine().openDocument(file)
        guard let marker = document.marker else { throw DocumentError.unreadable(document.readOnlyReason ?? "it can't be changed") }
        _ = try await marker.apply(changes, accepting: breaksSignature ? .breakSignature : [])
        let made = PageSaver.newDraft()
        do {
            try await document.save(to: made)
        } catch {
            try? FileManager.default.removeItem(at: made)
            throw error
        }
        return made
    }
}

/// Runs to the end, also when whoever waits for it is gone. Off the main thread.
func withoutCancellation<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await Task.detached(priority: .userInitiated) { try await work() }.value
}
