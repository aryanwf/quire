import Foundation

/// Stores a new arrangement of a document's pages. The state before it is kept as a version, and everything was
/// checked before the document changes.
enum PageSaver {
    static let label = "Before changing the pages"

    /// The checked file, not stored yet. Can be cancelled. Remove it afterwards.
    static func prepare(
        _ arrangement: PageArrangement, of copy: WorkingCopy, inserted: [URL], options: PageWriter.Options = [],
        progress: @escaping @Sendable (_ pagesDone: Int, _ pageCount: Int) -> Void = { _, _ in }
    ) async throws -> (file: URL, receipt: PagesReceipt) {
        let file = newDraft()
        let receipt = try await PageWriter.write(arrangement.items, from: [copy.working] + inserted, to: file, options: options, progress: progress)
        return (file, receipt)
    }

    /// Makes a prepared file the document. It is one step for undo, like an edited line.
    static func commit(_ file: URL, _ arrangement: PageArrangement, of copy: WorkingCopy, avoiding taken: [Int]) throws {
        let versions = VersionStore(copy: copy)
        let numbers = versions.list().flatMap { $0.order ?? [] } + FormDraftStore(copy: copy).pageNumbers + taken
        try versions.commit(fileAt: file, label: label, order: arrangement.order(after: versions.pageOrder(), avoiding: numbers))
        PageDraftStore(copy: copy).forget()
    }

    /// Stores changes that were left on the table when the app ended. If that isn't possible they stay there. Call it
    /// before the document is opened, one at a time per document.
    static func finish(_ copy: WorkingCopy, avoiding taken: [Int] = []) async {
        let drafts = PageDraftStore(copy: copy)
        guard drafts.exists else { return }
        drafts.tidy()
        guard var draft = drafts.load(), !draft.isTried else { return }
        draft.isTried = true
        do {
            try drafts.save(draft)
            let (file, _) = try await prepare(draft.arrangement, of: copy, inserted: drafts.files(of: draft))
            defer { try? FileManager.default.removeItem(at: file) }
            try commit(file, draft.arrangement, of: copy, avoiding: taken)
            drafts.tidy()
        } catch {}
    }

    /// A new document with these pages. Sources that none of them come from are left out. Remove it afterwards.
    static func extract(
        _ items: [PageItem], from sources: [URL],
        progress: @escaping @Sendable (_ pagesDone: Int, _ pageCount: Int) -> Void = { _, _ in }
    ) async throws -> (file: URL, receipt: PagesReceipt) {
        var used: [Int] = []
        let items = items.map { item -> PageItem in
            guard case .page(let source, let number) = item.origin else { return item }
            if !used.contains(source) { used.append(source) }
            var item = item
            item.origin = .page(source: used.firstIndex(of: source) ?? 0, number: number)
            return item
        }
        let file = newDraft()
        // Blank pages alone still need a document to be taken from.
        let files = used.isEmpty ? Array(sources.prefix(1)) : used.map { sources[$0] }
        // The signed document itself stays as it is, so there is nothing to ask.
        let receipt = try await PageWriter.write(items, from: files, to: file, options: [.extract, .breakSignature], progress: progress)
        return (file, receipt)
    }

    /// Hidden, and named so that `PDFUnlocker.removeLeftovers` finds it after a crash.
    static func newDraft() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(".quire-edit-\(UUID().uuidString)")
    }
}
