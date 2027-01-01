import PDFKit

/// Search, outline and links from PDFKit, which reads the same stored file as the engine. It never draws and never
/// writes.
actor PDFKitNavigator: DocumentNavigator {
    private let document: PDFDocument
    private static let maxOutlineItems = 5_000

    init?(url: URL) {
        guard let document = PDFDocument(url: url), !document.isLocked, document.pageCount > 0 else { return nil }
        self.document = document
    }

    func outline() -> [OutlineItem] {
        var items: [OutlineItem] = []
        func add(_ parent: PDFOutline, level: Int) {
            // Damaged files can contain outlines that loop.
            guard level < 12 else { return }
            for index in 0..<parent.numberOfChildren where items.count < Self.maxOutlineItems {
                guard let child = parent.child(at: index) else { continue }
                let title = (child.label ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let page = (child.destination ?? (child.action as? PDFActionGoTo)?.destination)?.page
                if !title.isEmpty {
                    items.append(OutlineItem(id: items.count, title: title, level: level, page: page.flatMap(number(of:))))
                }
                add(child, level: level + 1)
            }
        }
        if let root = document.outlineRoot { add(root, level: 0) }
        return items
    }

    func text(onPage page: Int) -> String {
        autoreleasepool { document.page(at: page)?.string ?? "" }
    }

    func hits(for search: PageTextSearch, onPage page: Int) -> [SearchHit] {
        autoreleasepool {
            guard let source = document.page(at: page), let text = source.string else { return [] }
            return search.matches(in: text).map { range in
                let match = (text as NSString).substring(with: range)
                var areas: [CGRect] = []
                // PDFKit sometimes counts characters differently here. A highlight in the wrong place is worse than none.
                if let selection = source.selection(for: range), Self.letters(selection.string) == Self.letters(match) {
                    areas = selection.selectionsByLine().compactMap { area($0.bounds(for: source), on: source) }
                }
                return SearchHit(page: page, excerpt: PageTextSearch.excerpt(from: text, around: range), areas: areas)
            }
        }
    }

    func links(onPage page: Int) -> [PageLink] {
        autoreleasepool {
            guard let source = document.page(at: page) else { return [] }
            return source.annotations.compactMap { annotation in
                guard annotation.type == "Link", let area = area(annotation.bounds, on: source) else { return nil }
                let action = annotation.action
                if let url = (action as? PDFActionURL)?.url ?? annotation.url, ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                    return PageLink(area: area, target: .web(url))
                }
                let destination = (action as? PDFActionGoTo)?.destination ?? annotation.destination
                return destination?.page.flatMap(number(of:)).map { PageLink(area: area, target: .page($0)) }
            }
        }
    }

    func word(at point: CGPoint, onPage page: Int) -> PageSelection? {
        autoreleasepool {
            guard let source = document.page(at: page) else { return nil }
            let place = PageGeometry.own(point, cropBox: source.bounds(for: .cropBox), rotation: source.rotation)
            guard let found = selection(source.selectionForWord(at: place), on: source, page: page) else { return nil }
            // PDFKit answers with the nearest word, however far that is.
            let isNear = found.areas.contains { $0.insetBy(dx: -max($0.height, 0.01), dy: -max($0.height * 0.6, 0.006)).contains(point) }
            return isNear ? found : nil
        }
    }

    func selection(from start: CGPoint, to end: CGPoint, onPage page: Int) -> PageSelection? {
        autoreleasepool {
            guard let source = document.page(at: page) else { return nil }
            let places = [start, end].map { PageGeometry.own($0, cropBox: source.bounds(for: .cropBox), rotation: source.rotation) }
            return selection(source.selection(from: places[0], to: places[1]), on: source, page: page)
        }
    }

    private func selection(_ found: PDFSelection?, on source: PDFPage, page: Int) -> PageSelection? {
        guard let found, let text = found.string, text.contains(where: { !$0.isWhitespace }) else { return nil }
        let areas = found.selectionsByLine().compactMap { area($0.bounds(for: source), on: source) }
        return areas.isEmpty ? nil : PageSelection(page: page, text: text, areas: areas, canCopy: document.allowsCopying)
    }

    private func number(of page: PDFPage) -> Int? {
        let index = document.index(for: page)
        return (0..<document.pageCount).contains(index) ? index : nil
    }

    private func area(_ rect: CGRect, on page: PDFPage) -> CGRect? {
        let crop = page.bounds(for: .cropBox)
        guard crop.width > 0, crop.height > 0, !rect.isEmpty else { return nil }
        let shown = PageGeometry.displayed(rect, cropBox: crop, rotation: page.rotation)
        let isSideways = page.rotation % 180 != 0
        let width = isSideways ? crop.height : crop.width
        let height = isSideways ? crop.width : crop.height
        return CGRect(x: shown.minX / width, y: shown.minY / height, width: shown.width / width, height: shown.height / height)
    }

    private static func letters(_ text: String?) -> String {
        (text ?? "").filter { !$0.isWhitespace }
    }
}
