import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A page on the light table: where it comes from, and what was done to it.
struct PageItem: Identifiable, Codable, Equatable, Sendable {
    enum Origin: Codable, Equatable, Sendable {
        /// Source 0 is the document itself.
        case page(source: Int, number: Int)
        case blank(CGSize)
    }

    enum Crop: Codable, Equatable, Sendable {
        case unchanged
        /// Shows all of the page again.
        case whole
        /// Fractions of the page as its source shows it, from the top left.
        case to(CGRect)
    }

    let id: Int
    var origin: Origin
    /// Clockwise: 0, 90, 180 or 270. On top of the page's own rotation.
    var turn = 0
    var crop = Crop.unchanged

    /// The part of the source's picture that shows.
    var visibleArea: CGRect {
        if case .to(let area) = crop { return area }
        return CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    /// As displayed, when the source shows the page at `size`.
    func displayedSize(of size: CGSize) -> CGSize {
        let area = visibleArea
        let part = CGSize(width: size.width * area.width, height: size.height * area.height)
        return turn % 180 == 0 ? part : CGSize(width: part.height, height: part.width)
    }
}

/// The order and the state of a document's pages while they are being rearranged. Nothing here touches a file.
struct PageArrangement: Codable, Equatable, Sendable {
    private(set) var items: [PageItem]
    /// How many documents pages were inserted from. They are the sources after the document itself.
    private(set) var insertedSources = 0
    let originalCount: Int
    private var nextID: Int

    init(pageCount: Int) {
        originalCount = pageCount
        items = (0..<pageCount).map { PageItem(id: $0, origin: .page(source: 0, number: $0)) }
        nextID = pageCount
    }

    var isUnchanged: Bool {
        items.count == originalCount && items.enumerated().allSatisfy {
            $1.origin == .page(source: 0, number: $0) && $1.turn == 0 && $1.crop == .unchanged
        }
    }

    func index(of id: Int) -> Int? { items.firstIndex { $0.id == id } }

    // MARK: Changes

    /// Puts the pages, in their present order, before the page that is now at `index`, or at the end.
    mutating func move(_ ids: Set<Int>, before index: Int) {
        let index = min(max(index, 0), items.count)
        let moved = items.filter { ids.contains($0.id) }
        let place = items[..<index].filter { !ids.contains($0.id) }.count
        items.removeAll { ids.contains($0.id) }
        items.insert(contentsOf: moved, at: place)
    }

    mutating func turn(_ ids: Set<Int>, by degrees: Int = 90) {
        change(ids) { $0.turn = (($0.turn + degrees) % 360 + 360) % 360 }
    }

    /// The copies follow the last of the pages. Returns them.
    @discardableResult
    mutating func duplicate(_ ids: Set<Int>) -> Set<Int> {
        guard let last = items.lastIndex(where: { ids.contains($0.id) }) else { return [] }
        let copies = items.filter { ids.contains($0.id) }.enumerated().map { offset, item in
            PageItem(id: nextID + offset, origin: item.origin, turn: item.turn, crop: item.crop)
        }
        nextID += copies.count
        items.insert(contentsOf: copies, at: last + 1)
        return Set(copies.map(\.id))
    }

    /// false, and nothing changes, if no page would be left.
    @discardableResult
    mutating func delete(_ ids: Set<Int>) -> Bool {
        let rest = items.filter { !ids.contains($0.id) }
        guard !rest.isEmpty else { return false }
        items = rest
        return true
    }

    /// `area` is in fractions of the page as it is displayed now.
    mutating func crop(_ ids: Set<Int>, to area: CGRect) {
        change(ids) { item in
            guard case .page = item.origin else { return }
            let inside = Self.turned(area, by: -item.turn), shown = item.visibleArea
            item.crop = .to(CGRect(
                x: shown.minX + inside.minX * shown.width, y: shown.minY + inside.minY * shown.height,
                width: inside.width * shown.width, height: inside.height * shown.height
            ))
        }
    }

    mutating func showWhole(_ ids: Set<Int>) {
        change(ids) { item in
            if case .page = item.origin { item.crop = .whole }
        }
    }

    @discardableResult
    mutating func insertBlank(size: CGSize, at index: Int) -> Set<Int> { insert([.blank(size)], at: index) }

    /// Pages of another document, which becomes the next source.
    @discardableResult
    mutating func insertDocument(pages: [Int], at index: Int) -> Set<Int> {
        insertedSources += 1
        return insert(pages.map { .page(source: insertedSources, number: $0) }, at: index)
    }

    private mutating func insert(_ origins: [PageItem.Origin], at index: Int) -> Set<Int> {
        let new = origins.enumerated().map { PageItem(id: nextID + $0, origin: $1) }
        nextID += new.count
        items.insert(contentsOf: new, at: min(max(index, 0), items.count))
        return Set(new.map(\.id))
    }

    private mutating func change(_ ids: Set<Int>, _ body: (inout PageItem) -> Void) {
        for index in items.indices where ids.contains(items[index].id) { body(&items[index]) }
    }

    /// An area of a picture after the picture was turned clockwise.
    static func turned(_ area: CGRect, by degrees: Int) -> CGRect {
        switch (degrees % 360 + 360) % 360 {
        case 90: return CGRect(x: 1 - area.maxY, y: area.minX, width: area.height, height: area.width)
        case 180: return CGRect(x: 1 - area.maxX, y: 1 - area.maxY, width: area.width, height: area.height)
        case 270: return CGRect(x: area.minY, y: 1 - area.maxX, width: area.height, height: area.width)
        default: return area
        }
    }

    /// Which page is which once this is stored. Copies and added pages get new numbers.
    func order(after old: [Int]?, avoiding taken: [Int]) -> [Int] {
        let before = PageOrder(old)
        var next = max(PageOrder.firstAdded, (taken.max() ?? 0) + 1, (old?.max() ?? 0) + 1)
        var used: Set<Int> = []
        return items.map { item in
            if case .page(0, let number) = item.origin, used.insert(before.number(at: number)).inserted { return before.number(at: number) }
            defer { next += 1 }
            return next
        }
    }
}

/// Gives every page a number that stays the same while pages are moved, so that it can be found in an earlier or later
/// state of the document. The pages of the original have the numbers 0, 1, 2 and so on.
struct PageOrder {
    /// Pages that were added count from here.
    static let firstAdded = 1_000_000

    private let numbers: [Int]?
    private let places: [Int: Int]

    /// nil: the pages of the original.
    init(_ numbers: [Int]?) {
        self.numbers = numbers
        places = Dictionary((numbers ?? []).enumerated().map { ($1, $0) }, uniquingKeysWith: min)
    }

    func number(at place: Int) -> Int {
        guard let numbers else { return place }
        return numbers.indices.contains(place) ? numbers[place] : -1
    }

    func place(of number: Int) -> Int? {
        guard numbers == nil else { return places[number] }
        return (0..<Self.firstAdded).contains(number) ? number : nil
    }
}

/// Ways to take documents apart and to put them together.
enum PagePlan {
    /// "1-3, 5, 8-" as page indices, one list for each part. nil if it isn't clear what is meant.
    static func parts(_ text: String, pageCount: Int) -> [[Int]]? {
        let pieces = text.split { ",;".contains($0) || $0.isNewline }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !pieces.isEmpty else { return nil }
        var parts: [[Int]] = []
        for piece in pieces {
            let ends = piece.split(omittingEmptySubsequences: false) { "-–—".contains($0) }.map { $0.trimmingCharacters(in: .whitespaces) }
            guard ends.count <= 2, ends.contains(where: { !$0.isEmpty }) else { return nil }
            let from = ends[0].isEmpty ? 1 : Int(ends[0])
            let to = ends.count == 1 ? from : ends[1].isEmpty ? pageCount : Int(ends[1])
            guard let from, let to, from >= 1, to >= from, to <= pageCount else { return nil }
            parts.append(Array(from - 1...to - 1))
        }
        return parts
    }

    static func parts(every count: Int, pageCount: Int) -> [[Int]] {
        guard count > 0 else { return [] }
        return stride(from: 0, to: pageCount, by: count).map { Array($0..<min($0 + count, pageCount)) }
    }

    /// Two stacks from a scanner that reads one side: fronts and backs by turns. The backs are often in reverse,
    /// because the stack was turned over as a whole. Pages without a partner follow in their own order.
    static func interleaved(fronts: Int, backs: Int, areBacksReversed: Bool) -> [PageItem.Origin] {
        (0..<max(fronts, backs)).flatMap { index -> [PageItem.Origin] in
            let back = areBacksReversed ? backs - 1 - index : index
            return (index < fronts ? [.page(source: 0, number: index)] : []) + (index < backs ? [.page(source: 1, number: back)] : [])
        }
    }

    /// "3", "3–5" or "3, 5–7" for page indices in ascending order.
    static func description(of pages: [Int]) -> String {
        var runs: [ClosedRange<Int>] = []
        for page in pages {
            if let last = runs.last, page == last.upperBound + 1 {
                runs[runs.count - 1] = last.lowerBound...page
            } else {
                runs.append(page...page)
            }
        }
        return runs.map { $0.count == 1 ? "\($0.lowerBound + 1)" : "\($0.lowerBound + 1)–\($0.upperBound + 1)" }.joined(separator: ", ")
    }
}
