import Foundation

/// Edits that are on the disk when they return. The state before each one is kept as a version. If an edit can't be
/// stored it is taken back, so the screen never shows something the file doesn't contain.
///
/// One call at a time per document.
struct EditSaver: Sendable {
    let editor: any LineEditor
    let copy: WorkingCopy

    func apply(_ plan: EditPlan, accepting consent: EditConsent = []) async throws -> EditReceipt {
        try await withoutCancellation {
            let before = try await editor.state().revision
            let receipt = try await editor.apply(plan, accepting: consent)
            // The same text again changes nothing.
            guard receipt.state.revision != before else { return receipt }
            try await store(label: "Before editing page \(plan.line.page + 1)", takeBack: editor.undo)
            return receipt
        }
    }

    func undo() async throws -> EditingState {
        try await withoutCancellation {
            let before = try await editor.state()
            guard before.canUndo else { return before }
            let state = try await editor.undo()
            try await store(label: "Before undoing", takeBack: editor.redo)
            return state
        }
    }

    private func store(label: String, takeBack: () async throws -> EditingState) async throws {
        do {
            let file = Self.newDraft()
            defer { try? FileManager.default.removeItem(at: file) }
            try await editor.save(to: file)
            try VersionStore(copy: copy).commit(fileAt: file, label: label)
        } catch {
            _ = try await takeBack()
            throw EngineError.cannotSave("The change couldn't be stored, so it was taken back. (\(error.localizedDescription))")
        }
    }

    /// Hidden, and named so that `PDFUnlocker.removeLeftovers` finds it after a crash.
    fileprivate static func newDraft() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(".quire-edit-\(UUID().uuidString)")
    }
}

extension PDFUnlocker {
    /// Replaces the working copy with an unlocked one. The original in the library stays locked.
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
        _ = try await withoutCancellation { try VersionStore(copy: copy).commit(fileAt: file, label: "Before unlocking") }
        return receipt
    }
}

/// Runs to the end, also when whoever waits for it is gone. Off the main thread.
private func withoutCancellation<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await Task.detached(priority: .userInitiated) { try await work() }.value
}
