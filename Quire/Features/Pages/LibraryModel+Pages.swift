import Foundation

extension LibraryModel {
    typealias Progress = @MainActor @Sendable (_ pagesDone: Int, _ pageCount: Int) -> Void

    /// Makes a new arrangement the document. It has to be opened again afterwards. Throws `PagesError` or
    /// `CancellationError`; then nothing has changed. `onStoring` is called when it is too late to cancel.
    func storePages(
        _ arrangement: PageArrangement, startingFrom order: [Int]?, of id: UUID, inserted: [URL], options: PageWriter.Options, progress: @escaping Progress,
        onStoring: @MainActor () -> Void
    ) async throws -> PagesReceipt {
        await gate.wait(for: id)
        guard let record = record(id) else { throw DocumentError.unreadable("its file is missing") }
        let copy = try store.copy(of: record), before = Self.mark(copy.working)
        let (file, receipt) = try await PageSaver.prepare(arrangement, of: copy, inserted: inserted, options: options) { done, count in
            Task { await progress(done, count) }
        }
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        onStoring()
        try await changeHistory(of: id) {
            guard Self.mark(copy.working) == before else { throw PagesError.failed("The document was changed in the meantime.") }
            guard VersionStore(copy: copy).pageOrder() == order else { throw PagesError.failed("The document was changed in the meantime.") }
            try PageSaver.commit(file, arrangement, of: copy, avoiding: record.lostBookmarks)
        }
        return receipt
    }

    /// Stores a change, undoes one or goes back to a version. Bookmarks and the place in the book follow their pages.
    func changeHistory(of id: UUID, _ change: @escaping @Sendable () async throws -> Void) async throws {
        try await gate.run(id) { [self] in
            guard let record = record(id) else { throw DocumentError.unreadable("its file is missing") }
            let versions = VersionStore(copy: try store.copy(of: record))
            let order = try await Task.detached(priority: .userInitiated) {
                try await change()
                return versions.pageOrder()
            }.value
            // The reader still shows the old pages, so what it reports from now on would be on the wrong ones.
            if order != self.record(id)?.order, reader?.id == id { reader?.onChange = nil }
            update(id) {
                $0.pagesMoved(to: order)
                $0.editedAt = Date()
            }
        }
    }

    /// Puts a new document with these pages on the shelf.
    func makeDocument(_ items: [PageItem], from sources: [URL], titled title: String, progress: @escaping Progress) async throws -> (DocumentRecord, PagesReceipt) {
        let (file, receipt) = try await PageSaver.extract(items, from: sources) { done, count in
            Task { await progress(done, count) }
        }
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        return (try await add(file, titled: title), receipt)
    }
}
