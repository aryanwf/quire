import Foundation

/// The states of a document as the history lists them, newest first.
struct VersionHistory: Sendable {
    struct Item: Identifiable, Equatable, Sendable {
        /// nil is the original.
        let version: DocumentVersion?
        /// "Before editing page 2"
        let title: String
        /// What was changed then.
        let change: String?

        var id: String { version?.id.uuidString ?? "original" }
        /// For VoiceOver, which would read the arrow.
        var spokenChange: String? { change.map(TextChange.spoken) }
    }

    /// What one line of the list stands for. A form leaves a state for every field, and those of one go would fill the screen.
    enum Row: Identifiable, Equatable, Sendable {
        case item(Item)
        /// At least three in a row, newest first.
        case filling([Item])

        var id: String {
            switch self {
            case .item(let item): return item.id
            // The oldest stays the same while more are added.
            case .filling(let items): return "filling " + (items.last?.id ?? "")
            }
        }
    }

    static func rows(_ items: [Item]) -> [Row] {
        var rows: [Row] = [], run: [Item] = []
        func close() {
            rows += run.count < 3 ? run.map(Row.item) : [.filling(run)]
            run = []
        }
        for item in items {
            if item.version?.isBeforeFilling == true {
                run.append(item)
            } else {
                close()
                rows.append(.item(item))
            }
        }
        close()
        return rows
    }

    /// "Before filling in pages 1, 3", for several states at once. They can come from before pages were moved, so this is what
    /// was said then.
    static func title(of items: [Item]) -> String {
        DocumentVersion.fillingLabel(pages: Set(items.compactMap { $0.version?.page }).sorted())
    }

    static let originalTitle = "The original, as you opened it"

    let items: [Item]
    /// Bytes that the earlier states take up. The original isn't counted.
    let size: Int64
    /// There is nothing to go back to.
    let isUnchanged: Bool

    /// A state that is the same as the present one isn't listed. Reads files, so not on the main thread.
    init(of store: VersionStore) {
        let versions = store.list().filter { !store.isCurrent($0) }
        items = versions.map { Item(version: $0, title: $0.label, change: $0.change) }
            + [Item(version: nil, title: Self.originalTitle, change: nil)]
        size = store.storageUsed()
        isUnchanged = versions.isEmpty && FileManager.default.contentsEqual(atPath: store.copy.original.path, andPath: store.copy.working.path)
    }
}

/// A change of a line in words: “Invoice total 120” → “Invoice total 345”.
enum TextChange {
    /// The longest text that is shown whole.
    static let limit = 40
    private static let context = 12

    static func describe(from old: String, to new: String) -> String {
        let old = Array(oneLine(old)), new = Array(oneLine(new))
        if new.isEmpty { return "\(quoted(shortened(old))) removed" }
        if old == new { return "The look of \(quoted(shortened(old)))" }
        if old.count <= limit, new.count <= limit { return "\(quoted(String(old))) → \(quoted(String(new)))" }

        var start = 0
        while start < min(old.count, new.count), old[start] == new[start] { start += 1 }
        var end = 0
        while end < min(old.count, new.count) - start, old[old.count - 1 - end] == new[new.count - 1 - end] { end += 1 }
        return "\(quoted(part(old, start, end))) → \(quoted(part(new, start, end)))"
    }

    static func spoken(_ change: String) -> String {
        change.replacingOccurrences(of: "” → “", with: "” became “")
    }

    /// “The tenant pays…”, on one line.
    static func quote(_ text: String) -> String { quoted(shortened(Array(oneLine(text)))) }

    /// The letters that differ, with the words around them.
    private static func part(_ text: [Character], _ start: Int, _ end: Int) -> String {
        var from = start, to = text.count - end
        // Whole words, unless they are very long.
        while from > 0, start - from < context || (text[from - 1] != " " && start - from < 2 * context) { from -= 1 }
        while to < text.count, to - (text.count - end) < context || (text[to] != " " && to - (text.count - end) < 2 * context) { to += 1 }
        let middle = shortened(Array(text[start..<(text.count - end)]))
        return (from > 0 ? "…" : "") + String(text[from..<start]) + middle + String(text[(text.count - end)..<to]) + (to < text.count ? "…" : "")
    }

    private static func shortened(_ text: [Character]) -> String {
        guard text.count > limit else { return String(text) }
        return String(text.prefix(limit / 2 - 1)) + "…" + String(text.suffix(limit / 2))
    }

    private static func quoted(_ text: String) -> String { "“\(text)”" }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
