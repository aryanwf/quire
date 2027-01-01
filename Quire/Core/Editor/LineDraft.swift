import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A line that was being typed. Kept on the disk until it is stored or given up, so that a call or a crash doesn't
/// cost any words.
struct LineDraft: Codable, Equatable, Sendable {
    let page: Int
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

    private var file: URL { copy.folder.appendingPathComponent("Draft.json") }

    func load() -> LineDraft? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(LineDraft.self, from: $0) }
    }

    func save(_ draft: LineDraft) {
        guard let data = try? JSONEncoder().encode(draft) else { return }
        try? AtomicFile.write(data, to: file)
    }

    func clear() {
        try? FileManager.default.removeItem(at: file)
    }
}
