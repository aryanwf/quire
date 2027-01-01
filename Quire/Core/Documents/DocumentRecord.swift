import Foundation

/// Where the reader was: a page, and how far down that page the top of the screen was.
struct ReadingPosition: Codable, Equatable, Sendable {
    var page = 0
    /// 0 is the top of the page, 1 its bottom.
    var offset = 0.0
}

/// What the library knows about a document. Stored next to the document's own files, so a damaged record never
/// affects another document, and the library can be rebuilt from the files alone.
struct DocumentRecord: Codable, Identifiable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        /// Stored, but not opened yet.
        case new
        case ready
        case locked
        case unreadable
    }

    let id: UUID
    var title: String
    var addedAt: Date
    var openedAt: Date?
    var editedAt: Date?
    /// Set while the document is in Recently deleted.
    var deletedAt: Date?
    var status: Status = .new
    /// Why the document is unreadable, as a sentence.
    var problem: String?
    var pageCount: Int?
    /// Height of the first page divided by its width, so the cover's place is known before it is drawn.
    var coverAspect: Double?
    var position = ReadingPosition()
    var bookmarks: [Int] = []
    /// Which page is which in the state that the bookmarks and the position belong to, see `PageOrder`.
    var order: [Int]?
    /// On pages that were deleted, by their numbers in `PageOrder`. They come back with the page.
    var lostBookmarks: [Int] = []

    var lastUsedAt: Date { max(openedAt ?? addedAt, addedAt) }

    init(id: UUID, title: String, addedAt: Date) {
        self.id = id
        self.title = title
        self.addedAt = addedAt
    }

    /// Everything but the identity may be missing, so older and newer versions of the app can read each other's records.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        addedAt = try values.decode(Date.self, forKey: .addedAt)
        openedAt = try values.decodeIfPresent(Date.self, forKey: .openedAt)
        editedAt = try values.decodeIfPresent(Date.self, forKey: .editedAt)
        deletedAt = try values.decodeIfPresent(Date.self, forKey: .deletedAt)
        status = (try? values.decodeIfPresent(Status.self, forKey: .status)) ?? .new
        problem = try values.decodeIfPresent(String.self, forKey: .problem)
        pageCount = try values.decodeIfPresent(Int.self, forKey: .pageCount)
        coverAspect = try values.decodeIfPresent(Double.self, forKey: .coverAspect)
        position = try values.decodeIfPresent(ReadingPosition.self, forKey: .position) ?? ReadingPosition()
        bookmarks = try values.decodeIfPresent([Int].self, forKey: .bookmarks) ?? []
        order = try values.decodeIfPresent([Int].self, forKey: .order)
        lostBookmarks = try values.decodeIfPresent([Int].self, forKey: .lostBookmarks) ?? []
    }

    /// Takes bookmarks and the place in the book along when the pages have changed.
    mutating func pagesMoved(to: [Int]?) {
        let from = order
        guard from != to else { return }
        self.order = to
        let old = PageOrder(from), new = PageOrder(to)
        let marked = Set(bookmarks.map(old.number) + lostBookmarks)
        bookmarks = marked.compactMap(new.place).sorted()
        lostBookmarks = marked.filter { new.place(of: $0) == nil }.sorted()
        if let page = new.place(of: old.number(at: position.page)) {
            position.page = page
        } else {
            // On to the next page that is still there, or back to the last one before.
            let count = from?.count ?? pageCount ?? 0
            let later = (position.page + 1..<max(count, position.page + 1)).lazy.compactMap { new.place(of: old.number(at: $0)) }.first
            let earlier = (0..<max(position.page, 0)).reversed().lazy.compactMap { new.place(of: old.number(at: $0)) }.first
            position = ReadingPosition(page: later ?? earlier ?? 0)
        }
    }

    mutating func toggleBookmark(_ page: Int) {
        if let index = bookmarks.firstIndex(of: page) {
            bookmarks.remove(at: index)
        } else {
            bookmarks.append(page)
            bookmarks.sort()
        }
    }
}

extension Array where Element == DocumentRecord {
    /// The documents on the shelf, last used first.
    var shelf: [DocumentRecord] {
        filter { $0.deletedAt == nil }.sorted { ($0.lastUsedAt, $0.id.uuidString) > ($1.lastUsedAt, $1.id.uuidString) }
    }

    var recentlyDeleted: [DocumentRecord] {
        filter { $0.deletedAt != nil }.sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }

    /// Documents whose title contains every word of the query, ignoring case and accents.
    func matching(_ query: String) -> [DocumentRecord] {
        let words = query.foldedForSearch.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return self }
        return filter { record in
            let title = record.title.foldedForSearch
            return words.allSatisfy { title.contains($0) }
        }
    }
}

extension String {
    var foldedForSearch: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
