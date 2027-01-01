import Foundation
import Observation
import UIKit

/// What can be done with an open document. Only modes that work are offered; the others join `ReaderSession.modes` when they do.
enum ReaderMode: String, CaseIterable, Identifiable {
    case read, edit, mark, sign, pages

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

/// One document on the reading desk.
@MainActor
@Observable
final class ReaderSession: Identifiable {
    nonisolated let id: UUID
    let document: any OpenDocument
    let copy: WorkingCopy
    let search: ReaderSearch
    /// nil when the engine can't change this document.
    let editing: LineEditing?
    let modes: [ReaderMode]

    var mode = ReaderMode.read
    private(set) var currentPage: Int
    private(set) var bookmarks: [Int]
    private(set) var outline: [OutlineItem] = []
    private(set) var navigator: (any DocumentNavigator)?
    private(set) var areControlsVisible = true
    private(set) var isScrolling = false
    var pendingLink: URL?
    var isNight: Bool {
        didSet { UserDefaults.standard.set(isNight, forKey: Self.nightKey) }
    }

    @ObservationIgnored private(set) var position: ReadingPosition
    @ObservationIgnored weak var canvas: PageCanvasView?
    @ObservationIgnored var onChange: ((ReaderSession) -> Void)?
    @ObservationIgnored var onClose: (() -> Void)?
    /// The first page is drawn and the document was read for search.
    @ObservationIgnored var onReady: ((ReaderSession) -> Void)?
    @ObservationIgnored private var isDrawn = false
    @ObservationIgnored private var isPrepared = false
    @ObservationIgnored private var hidePageTab: Task<Void, Never>?
    /// Counts reads of the file, so that a slow one can't replace a later one.
    @ObservationIgnored private var reads = 0
    private static let nightKey = "reader.night"

    var pageCount: Int { document.pageSizes.count }
    var isBookmarked: Bool { bookmarks.contains(currentPage) }

    /// `onEdit` is called for every stored edit, even one that is finished after the session has ended.
    init(record: DocumentRecord, copy: WorkingCopy, document: any OpenDocument, gate: WriteGate, onEdit: @escaping () -> Void) {
        id = record.id
        self.copy = copy
        self.document = document
        let last = document.pageSizes.count - 1
        position = record.position.page <= last ? record.position : ReadingPosition(page: last)
        currentPage = min(max(record.position.page, 0), last)
        bookmarks = record.bookmarks.filter { (0...last).contains($0) }
        isNight = UserDefaults.standard.bool(forKey: Self.nightKey)
        search = ReaderSearch(pageCount: document.pageSizes.count)
        editing = document.lineEditor.map { LineEditing(editor: $0, copy: copy, gate: gate, onStored: onEdit) }
        modes = editing == nil ? [.read, .pages] : [.read, .edit, .pages]
        editing?.onChange = { [weak self] in await self?.documentChanged() }
    }

    /// Search, outline and links come after the first page, so they never delay it.
    func prepare() async {
        guard navigator == nil else { return }
        await loadNavigator()
        isPrepared = true
        reportReady()
    }

    private func loadNavigator() async {
        let url = copy.working
        reads += 1
        let read = reads
        let found = await Task.detached(priority: .utility) { PDFKitNavigator(url: url) }.value
        guard let found, read == reads else { return }
        navigator = found
        search.navigator = found
        canvas?.readText()
        let items = await found.outline()
        if read == reads { outline = items }
    }

    private func documentChanged() async {
        canvas?.reload()
        // Hits from before the edit could point to the wrong place.
        search.close()
        await loadNavigator()
    }

    func firstPageDrawn() {
        isDrawn = true
        reportReady()
    }

    private func reportReady() {
        if isDrawn, isPrepared { onReady?(self) }
    }

    // MARK: Getting around

    func go(to page: Int) {
        mode = .read
        canvas?.show(ReadingPosition(page: min(max(page, 0), pageCount - 1)))
    }

    func scrub(to page: Int) {
        scrolled()
        guard page != currentPage, (0..<pageCount).contains(page) else { return }
        canvas?.scrub(to: page)
        Haptics.selection()
    }

    func endScrubbing() {
        canvas?.endScrubbing()
    }

    func showHit(_ index: Int) {
        guard let hit = search.select(index) else { return }
        mode = .read
        canvas?.show(page: hit.page, area: hit.areas.first)
        UIAccessibility.post(notification: .announcement, argument: "Page \(hit.page + 1). \(hit.excerpt.before)\(hit.excerpt.match)\(hit.excerpt.after)")
    }

    func toggleBookmark() {
        if let index = bookmarks.firstIndex(of: currentPage) {
            bookmarks.remove(at: index)
        } else {
            bookmarks = (bookmarks + [currentPage]).sorted()
        }
        Haptics.impact()
        onChange?(self)
    }

    func toggleControls() {
        // Hidden controls are out of reach for VoiceOver.
        setControls(visible: !areControlsVisible || UIAccessibility.isVoiceOverRunning)
    }

    func setControls(visible: Bool) {
        withAppAnimation { areControlsVisible = visible }
    }

    func close() {
        onClose?()
    }

    // MARK: From the canvas

    func tapped(page: Int, at point: CGPoint) {
        if mode == .edit, let editing {
            let size = document.pageSizes[page]
            return editing.tapped(page: page, at: CGPoint(x: point.x * size.width, y: point.y * size.height))
        }
        guard let navigator else { return toggleControls() }
        Task {
            let links = await navigator.links(onPage: page)
            switch links.first(where: { $0.area.insetBy(dx: -0.01, dy: -0.006).contains(point) })?.target {
            case .page(let target): go(to: target)
            case .web(let url): pendingLink = url
            case nil: toggleControls()
            }
        }
    }

    func pageChanged(_ page: Int) {
        // The canvas reports this during layout, when SwiftUI doesn't accept changes.
        Task { currentPage = page }
    }

    func scrolled() {
        if !isScrolling { withAppAnimation { isScrolling = true } }
        hidePageTab?.cancel()
    }

    func settled(at position: ReadingPosition) {
        self.position = position
        onChange?(self)
        hidePageTab?.cancel()
        hidePageTab = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled, isScrolling { withAppAnimation { isScrolling = false } }
        }
    }
}

/// The search within one document.
@MainActor
@Observable
final class ReaderSearch {
    enum Phase { case closed, list, page }

    private(set) var phase = Phase.closed
    private(set) var hits: [SearchHit] = []
    private(set) var selected: Int?
    private(set) var searchedPages = 0
    private(set) var isRunning = false
    private(set) var foundText = false
    private(set) var isCutShort = false
    var query = "" {
        didSet { if query != oldValue { restart() } }
    }

    let pageCount: Int
    @ObservationIgnored var navigator: (any DocumentNavigator)?
    @ObservationIgnored private var work: Task<Void, Never>?
    private static let maxHits = 2_000

    init(pageCount: Int) {
        self.pageCount = pageCount
    }

    var hasQuery: Bool { PageTextSearch(query) != nil }

    var highlights: PageHighlights? {
        guard phase == .page, !hits.isEmpty else { return nil }
        let current = selected.map { hits[$0] }
        return PageHighlights(
            areas: Dictionary(grouping: hits, by: \.page).mapValues { $0.flatMap(\.areas) },
            currentPage: current?.page, currentAreas: current?.areas ?? []
        )
    }

    func open() { withAppAnimation { phase = .list } }

    func close() {
        work?.cancel()
        withAppAnimation { phase = .closed }
        query = ""
    }

    func select(_ index: Int) -> SearchHit? {
        guard hits.indices.contains(index) else { return nil }
        selected = index
        withAppAnimation { phase = .page }
        return hits[index]
    }

    private func restart() {
        work?.cancel()
        hits = []
        selected = nil
        searchedPages = 0
        foundText = false
        isCutShort = false
        guard let search = PageTextSearch(query), let navigator else {
            isRunning = false
            return
        }
        isRunning = true
        work = Task {
            // Waits for a pause in the typing.
            try? await Task.sleep(for: .milliseconds(250))
            for page in 0..<pageCount {
                guard !Task.isCancelled else { return }
                let found = await navigator.hits(for: search, onPage: page)
                var hasText = foundText || !found.isEmpty
                if !hasText { hasText = await !navigator.text(onPage: page).isEmpty }
                guard !Task.isCancelled else { return }
                if hasText != foundText { foundText = hasText }
                if !found.isEmpty { hits += found }
                if page % 10 == 9 || page == pageCount - 1 { searchedPages = page + 1 }
                if hits.count >= Self.maxHits {
                    isCutShort = true
                    break
                }
            }
            isRunning = false
        }
    }
}
