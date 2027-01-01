import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A line that was being typed. Kept on the disk until it is stored or given up, so that a call or a crash doesn't
/// cost any words.
struct LineDraft: Codable, Equatable, Sendable {
    var page: Int
    /// Which page is which in the state that `page` belongs to, see `PageOrder`.
    var order: [Int]?
    /// The line as it is in the document, and where it starts.
    let line: String
    let x: Double, y: Double
    var text: String
    var anchor: LineAnchor
    /// The id of the font chosen for missing letters.
    var match: String?
    var size: Double?
    var color: UInt32?

    init(line: EditableLine, text: String, options: EditOptions) {
        page = line.page
        self.line = line.text
        x = line.baselineStart.x
        y = line.baselineStart.y
        self.text = text
        anchor = options.anchor
        match = options.match?.id
        size = options.size
        color = options.color
    }

    /// The same line, if it is still there as it was.
    func find(in lines: [EditableLine]) -> EditableLine? {
        lines.first { $0.isEditable && $0.text == line && hypot($0.baselineStart.x - x, $0.baselineStart.y - y) < 0.5 }
    }
}

struct LineDraftStore: Sendable {
    let copy: WorkingCopy

    /// The unfinished line, if the page still has it. One that is gone is forgotten; if the page can't be read, the
    /// draft stays for another time.
    func resume(with editor: any LineEditor) async throws -> (draft: LineDraft, line: EditableLine, lines: [EditableLine])? {
        guard var draft = load() else { return nil }
        let order = VersionStore(copy: copy).pageOrder()
        // Its page may have moved. If it was deleted, the draft waits: undo can bring the page back.
        guard let page = PageOrder(order).place(of: PageOrder(draft.order).number(at: draft.page)) else { return nil }
        draft.page = page
        draft.order = order
        let lines = try await editor.page(draft.page).lines
        guard let line = draft.find(in: lines) else {
            clear()
            return nil
        }
        return (draft, line, lines)
    }

    private var file: URL { copy.folder.appendingPathComponent("Draft.json") }

    func load() -> LineDraft? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(LineDraft.self, from: $0) }
    }

    func save(_ draft: LineDraft) {
        var draft = draft
        draft.order = VersionStore(copy: copy).pageOrder()
        guard let data = try? JSONEncoder().encode(draft) else { return }
        try? AtomicFile.write(data, to: file)
    }

    func clear() {
        try? FileManager.default.removeItem(at: file)
    }
}
