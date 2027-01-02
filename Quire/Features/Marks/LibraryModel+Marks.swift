import Foundation

extension LibraryModel {
    /// For everything that takes a document's file: first the marks and fields get into it that were left over when the app ended.
    /// Nothing else changes the file meanwhile. `note` says that some of them can't be stored, and so are missing.
    func withAllMarks<T: Sendable>(
        of record: DocumentRecord, _ work: @escaping @Sendable (WorkingCopy) async throws -> T
    ) async throws -> (value: T, note: String?) {
        let copy = try store.copy(of: record), id = record.id
        // The reader has its own way to store them.
        let isOpen = reader?.id == id
        if isOpen {
            _ = await reader?.filling.storeAll()
            _ = await reader?.marking.flush()
        }
        return try await gate.run(id) { [self] in
            if !isOpen {
                _ = await finishMarks(of: id, in: copy)
                if await FormSaver.finish(copy) { update(id) { $0.editedAt = Date() } }
            }
            let value = try await work(copy)
            let isIncomplete = await Task.detached(priority: .userInitiated) { MarkDraftStore(copy: copy).hasLeftover }.value
            let isUnfilled = await Task.detached(priority: .userInitiated) { FormDraftStore(copy: copy).hasLeftover }.value
            if isUnfilled { return (value, FillWords.waiting(record.title)) }
            return (value, isIncomplete ? "Some marks on “\(record.title)” aren't stored yet, so they are missing here. Open it to see why." : nil)
        }
    }

    /// Only inside the gate, while the document isn't open. Returns what there is to tell.
    func finishMarks(of id: UUID, in copy: WorkingCopy) async -> String? {
        let before = Self.mark(copy.working), note = await MarkSaver.finish(copy)
        // Its cover looks different now.
        if before != Self.mark(copy.working) { update(id) { $0.editedAt = Date() } }
        return note
    }
}
