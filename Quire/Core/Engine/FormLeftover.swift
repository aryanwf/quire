import Foundation

extension FormDraftStore {
    /// Whether values aren't in the document, apart from those whose page was deleted. Reads files, so not on the main thread.
    var hasLeftover: Bool {
        guard exists, let drafts = try? list() else { return false }
        let order = PageOrder(VersionStore(copy: copy).pageOrder())
        return drafts.contains { order.place(of: $0.page) != nil }
    }
}

extension FormSaver {
    /// Stores values that were left over when the app ended, while the document isn't open: for everything that takes its file.
    /// Also those that were being typed, because they are what was last seen. What needs an answer stays for the reader.
    ///
    /// One at a time per document, after `MarkSaver.finish`. Returns whether the document changed.
    static func finish(_ copy: WorkingCopy) async -> Bool {
        let drafts = FormDraftStore(copy: copy)
        guard drafts.hasLeftover, let document = try? await QuireEngine().openDocument(copy.working), let saver = FormSaver(document: document, copy: copy),
              let form = try? await saver.filler.form(), let left = try? drafts.resume(in: form) else { return false }
        var isChanged = false
        for item in left.found {
            let names = (try? await saver.filler.fieldNames(onPage: item.field.page)) ?? [:]
            guard case .stored? = try? await saver.store(item.draft, names: names) else { continue }
            isChanged = true
        }
        return isChanged
    }
}
