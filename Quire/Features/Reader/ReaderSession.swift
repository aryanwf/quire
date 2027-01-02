import Foundation
import Observation
import UIKit

/// What can be done with an open document. `ReaderSession.modes` says which of them are offered.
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
    let editing: LineEditing
    let pages: PagesModel
    let marking: Marking
    let signing: Signing
    let filling: Filling
    var modes: [ReaderMode] { ReaderMode.allCases.filter { $0 != .sign || signing.isOffered } }

    var mode = ReaderMode.read {
        didSet {
            // First the marks are on their way to the file, then lines are read from it.
            marking.scope = mode == .read ? .reading : mode == .mark ? .all : mode == .sign ? .stamps : .none
            editing.isOn = mode == .edit
            signing.isOn = mode == .sign
            filling.mode = mode
            selection?.clear()
        }
    }
    var isExportPresented = false
    private(set) var currentPage: Int {
        didSet { editing.page = currentPage }
    }
    private(set) var bookmarks: [Int]
    private(set) var outline: [OutlineItem] = []
    private(set) var navigator: (any DocumentNavigator)?
    private(set) var areControlsVisible = true { didSet { filling.areControlsVisible = areControlsVisible } }
    private(set) var isScrolling = false
    var pendingLink: URL?
    var isNight: Bool {
        didSet {
            UserDefaults.standard.set(isNight, forKey: Self.nightKey)
            editing.isNight = isNight
            marking.isNight = isNight
            filling.isNight = isNight
        }
    }

    @ObservationIgnored private(set) var position: ReadingPosition
    @ObservationIgnored weak var canvas: PageCanvasView? {
        didSet {
            editing.canvas = canvas
            marking.canvas = canvas
            filling.canvas = canvas
        }
    }
    @ObservationIgnored weak var selection: SelectionOverlay?
    @ObservationIgnored var onChange: ((ReaderSession) -> Void)?
    @ObservationIgnored var onClose: (() -> Void)?
    /// The first page is drawn and the document was read for search.
    @ObservationIgnored var onReady: ((ReaderSession) -> Void)?
    @ObservationIgnored private var waiting: (() -> Void)?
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
        editing = LineEditing(document: document, copy: copy, gate: gate, onStored: onEdit)
        pages = PagesModel(document: record.id, copy: copy, open: document)
        marking = Marking(document: document, copy: copy, gate: gate, editing: editing, onStored: onEdit)
        filling = Filling(document: document, copy: copy, gate: gate, marking: marking, onStored: onEdit)
        signing = Signing(marking: marking, filling: filling)
        filling.isNight = isNight
        filling.onChange = { [weak self] in self?.pages.documentChanged() }
        marking.fieldsFirst = { [weak filling] in await filling?.settle() }
        marking.hasFieldsWaiting = { [weak filling] in filling?.hasWaiting ?? false }
        marking.isNight = isNight
        marking.scope = .reading
        marking.onChange = { [weak self] in self?.pages.documentChanged() }
        editing.page = currentPage
        editing.isNight = isNight
        editing.onChange = { [weak self] in self?.documentChanged() }
        editing.beforeReading = { [weak self] in await self?.storeAll() }
        pages.beforeChange = { [weak self] in await self?.storeAll() }
    }

    /// Fields and marks, before the file is read or changed in another way. Returns why that can't be yet, as a sentence, or nil.
    private func storeAll() async -> String? {
        if let reason = await filling.storeAll() { return reason }
        return await marking.storeAll()
    }

    /// Search, outline and links come after the first page, so they never delay it.
    func prepare() async {
        guard navigator == nil else { return }
        await marking.prepare()
        if await editing.resume() {
            mode = .edit
        } else if let waiting {
            waiting()
        } else if pages.hasDraft, await storeAll() == nil {
            mode = .pages
        }
        waiting = nil
        await loadNavigator()
        marking.hasReadText = true
        // A line that is open again was made on the page as it is. Then the fields follow with the next thing that is stored.
        if mode != .edit { await filling.resume() }
        isPrepared = true
        reportReady()
        await pages.prepareEarly()
    }

    /// Right after opening, an unfinished line may still be looked up. It goes before everything else.
    func afterUnfinishedLine(_ go: @escaping () -> Void) {
        if editing.hasLooked { go() } else { waiting = go }
    }

    private func loadNavigator() async {
        let url = copy.working
        reads += 1
        let read = reads
        let found = await Task.detached(priority: .utility) { PDFKitNavigator(url: url) }.value
        guard let found, read == reads else { return }
        navigator = found
        search.navigator = found
        marking.navigator = found
        canvas?.readText()
        let items = await found.outline()
        if read == reads { outline = items }
    }

    private func documentChanged() {
        canvas?.reload()
        selection?.clear()
        marking.documentChanged()
        filling.documentChanged()
        pages.documentChanged()
        // Hits from before the edit could point to the wrong place.
        search.close()
        Task { await loadNavigator() }
    }

    func firstPageDrawn() {
        isDrawn = true
        reportReady()
        Task { await filling.begin() }
    }

    private func reportReady() {
        if isDrawn, isPrepared { onReady?(self) }
    }

    // MARK: Getting around

    func go(to page: Int) {
        mode = .read
        let target = ReadingPosition(page: min(max(page, 0), pageCount - 1))
        guard let canvas else {
            // Just opened: the canvas begins where the session says.
            position = target
            currentPage = target.page
            onChange?(self)
            return
        }
        canvas.show(target)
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
        if selection?.hasSelection == true {
            selection?.clear()
            return
        }
        if editing.isComparing { return editing.compare(false) }
        if mode == .edit, let canvas {
            let size = document.pageSizes[page], point = CGPoint(x: point.x * size.width, y: point.y * size.height)
            return editing.tapped(page: page, at: point, place: canvas.place(point, onPage: page), reach: reach(onPage: page))
        }
        let size = document.pageSizes[page], own = CGPoint(x: point.x * size.width, y: point.y * size.height)
        filling.dismissCallout()
        if mode == .sign, marking.note == nil, marking.selected == nil, signing.tapped(page: page, at: own) { return }
        if marking.note != nil || marking.selected != nil || marking.scope != .reading, marking.tapped(page: page, at: own) { return }
        guard mode != .mark, mode != .sign else { return }
        // The sign of a note can lie on a field.
        if marking.mark(at: own, onPage: page)?.mark.kind != .note, filling.tapped(page: page, at: own) { return }
        guard let navigator else { return marking.tapped(page: page, at: own) ? () : toggleControls() }
        Task {
            // While reading, a link below a highlight is a link.
            let links = await navigator.links(onPage: page)
            switch links.first(where: { $0.area.insetBy(dx: -0.01, dy: -0.006).contains(point) })?.target {
            case .page(let target): go(to: target)
            case .web(let url): pendingLink = url
            case nil: if !marking.tapped(page: page, at: own) { toggleControls() }
            }
        }
    }

    /// `point` is in fractions of the page.
    func isField(at point: CGPoint, onPage page: Int) -> Bool {
        guard mode == .read, document.pageSizes.indices.contains(page) else { return false }
        let size = document.pageSizes[page]
        return filling.takes(page: page, at: CGPoint(x: point.x * size.width, y: point.y * size.height))
    }

    func pageChanged(_ page: Int) {
        // The canvas reports this during layout, when SwiftUI doesn't accept changes.
        Task { currentPage = page }
    }

    /// From the menu of selected text, without going to Edit first.
    func edit(_ selected: PageSelection) {
        guard let canvas else { return }
        let size = document.pageSizes[selected.page]
        func own(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x * size.width, y: point.y * size.height) }
        let start = own(selected.start), end = own(selected.areas.count == 1 ? selected.end : CGPoint(x: selected.areas[0].maxX, y: selected.areas[0].midY))
        mode = .edit
        editing.tapped(page: selected.page, at: start, to: end, place: canvas.place(start, onPage: selected.page), reach: reach(onPage: selected.page))
    }

    /// How far a finger may miss, in the page's points.
    private func reach(onPage page: Int) -> CGFloat { 14 / max(canvas?.pointSize(onPage: page) ?? 1, 0.0001) }

    func scrolled() {
        editing.dismissCallout()
        filling.dismissCallout()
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
