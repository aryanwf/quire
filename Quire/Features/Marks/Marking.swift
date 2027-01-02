import SwiftUI

/// Pen, highlights, shapes, notes and stamps of one open document: the tool in the hand, what is selected, and the changes that
/// aren't in the file yet. Those are kept on the disk from the first one on, and stored in quiet moments.
///
/// Places are in the page's points, from its top left as displayed.
@MainActor
@Observable
final class Marking {
    /// Which marks a tap reaches, and whether a finger draws. The reader sets it from its mode.
    enum Scope {
        /// Edit and Pages.
        case none
        /// A tap opens a note, or the small menu of another mark.
        case reading
        /// Mark: everything.
        case all
        /// Sign: stamps can be selected, and one finger scrolls.
        case stamps
    }

    enum Row { case tools, shapes, stamps, look }

    struct Selected: Equatable {
        let page: Int
        let id: String
    }

    /// A note, or the comment on another mark, while it is on the screen.
    struct OpenNote: Equatable {
        let page: Int
        /// As it was before.
        let mark: Mark
        /// Put on the page with this touch.
        let isNew: Bool
        let canWrite: Bool
        let canDelete: Bool
        let replyCount: Int
        /// The change in the draft that has the words so far.
        var entry: Int?
        var kept: String
    }

    let marker: (any DocumentMarker)?
    let copy: WorkingCopy
    let pageSizes: [CGSize]
    let editing: LineEditing

    var scope = Scope.none { didSet { if scope != oldValue { scopeChanged() } } }
    var settings = MarkSettings.load() { didSet { if settings != oldValue { settings.save() } } }
    var row = Row.tools
    var isPickingPicture = false
    var permissions: MarkPermissions?
    /// The selected mark as it is now.
    private(set) var selection: PageMark?
    private(set) var selected: Selected?
    var note: OpenNote?
    var noteText = ""
    var isNoteFocused = false
    /// On the screen, where the open note is.
    var notePlace = CGPoint.zero
    var steps = HistorySteps()
    /// Why something wasn't done or stored, as a sentence.
    var problem: String?
    /// Asked before the first mark on a signed document is stored.
    var asked: MarkQuestion?
    var question: String? { asked == nil ? nil : scope == .stamps ? "Signing here makes the digital signature invalid." : "This mark makes the digital signature invalid." }
    var consent: String { scope == .stamps ? "Sign anyway" : "Mark anyway" }
    /// Something else has to wait until the marks are stored, and that takes a moment.
    var isWaiting = false
    private let readOnlyReason: String?

    var isNight = false { didSet { if isNight != oldValue { overlay?.drawAll() } } }
    @ObservationIgnored weak var canvas: PageCanvasView?
    @ObservationIgnored weak var overlay: MarkOverlay?
    /// Marks on text are announced with their words, which can be read from now on, or are others than before.
    @ObservationIgnored var navigator: (any DocumentNavigator)? {
        didSet {
            readings += 1
            words = [:]
            overlay?.textWasRead()
        }
    }
    @ObservationIgnored private(set) var readings = 0
    /// Whether the navigator was looked for. A document without one has no text to highlight.
    @ObservationIgnored var hasReadText = false
    /// Marks are in the file now. Its text and pages are the same.
    @ObservationIgnored var onChange: (() -> Void)?

    /// Fields that were filled in before the marks that wait go into the file first. Set by the reader.
    @ObservationIgnored var fieldsFirst: (() async -> Void)?
    @ObservationIgnored var hasFieldsWaiting: (() -> Bool)?

    @ObservationIgnored let gate: WriteGate
    @ObservationIgnored let onStored: () -> Void
    @ObservationIgnored let writer: MarkDraftWriter
    @ObservationIgnored var draft: MarkDraft?
    /// Made while the draft is being prepared.
    @ObservationIgnored var early: [MarkChange] = []
    @ObservationIgnored var loads = 0
    /// Grows when the pages look different for another reason than a mark.
    @ObservationIgnored var revision = 0
    @ObservationIgnored var storing: Task<Bool, Never>?
    @ObservationIgnored var loading: Task<Void, Never>?
    @ObservationIgnored var reloads = 0
    @ObservationIgnored private var preparing: Task<Void, Never>?
    /// The finger has left, but which words it went over is still being looked up.
    @ObservationIgnored private(set) var arriving: Task<Void, Never>?
    @ObservationIgnored private var arrivals = 0
    @ObservationIgnored var timer: Task<Void, Never>?
    @ObservationIgnored var typing: Task<Void, Never>?
    /// false keeps marks out of the file until something asks for them, for pictures of marks that aren't stored.
    @ObservationIgnored var storesByItself = true
    /// There is text selected while reading, and a highlight may be next.
    @ObservationIgnored var isTextSelected = false { didSet { if isTextSelected, !oldValue { overlay?.prepareTints() } } }
    /// There are changes that nobody has tried to store yet.
    @ObservationIgnored var hasNews = false
    @ObservationIgnored var isBreakingAllowed = false
    @ObservationIgnored let queue = StepQueue()
    /// A finger draws, or moves something.
    @ObservationIgnored var isHandDown = false { didSet { if oldValue, !isHandDown { storeSoon() } } }
    @ObservationIgnored private(set) var isClosed = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    // What the pages show, see Marking+Pages.
    @ObservationIgnored var stored: [Int: [PageMark]] = [:]
    @ObservationIgnored var looking: Set<Int> = []
    /// Left out by the engine, as last asked for.
    @ObservationIgnored var hidden: [Int: Set<String>] = [:]
    /// Missing in the picture of the page that is on the screen, so the overlay draws them.
    @ObservationIgnored var absent: [Int: Set<String>] = [:]
    @ObservationIgnored var stale: Set<Int> = []
    @ObservationIgnored var rounds: [Int: Int] = [:]
    @ObservationIgnored var images: [String: MarkImage] = [:]
    @ObservationIgnored var imagesOnTheWay: Set<String> = []
    /// Of stamps that were placed here. The file doesn't give them back.
    @ObservationIgnored var shapes: [String: MarkShape] = [:]
    @ObservationIgnored var words: [String: String] = [:]
    /// The selected mark while it is moved.
    @ObservationIgnored var moving: PageMark?
    @ObservationIgnored var eraser: (page: Int, work: StrokeEraser)?

    init(document: any OpenDocument, copy: WorkingCopy, gate: WriteGate, editing: LineEditing, onStored: @escaping () -> Void) {
        marker = document.marker
        readOnlyReason = document.marker == nil ? document.readOnlyReason ?? "This document can only be read." : nil
        pageSizes = document.pageSizes
        self.copy = copy
        self.gate = gate
        self.editing = editing
        self.onStored = onStored
        writer = MarkDraftWriter(store: MarkDraftStore(copy: copy))
        writer.onResult = { [weak self] failure in
            Task { @MainActor in self?.draftWritten(failure) }
        }
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.interrupted(isLeaving: name == UIApplication.didEnterBackgroundNotification) }
            })
        }
    }

    // MARK: What is possible

    var canMark: Bool { permissions?.canMark == true }
    /// Why nothing can be marked, as a sentence.
    var obstacle: String? {
        if let readOnlyReason { return readOnlyReason }
        guard let permissions, !permissions.canMark else { return nil }
        return permissions.message.isEmpty ? EngineError.notAllowed.localizedDescription : permissions.message
    }
    /// The owner password would lift that.
    var isRestricted: Bool { marker != nil && permissions?.canMark == false }
    var tool: MarkTool { settings.tool }
    var draws: Bool { scope == .all && canMark && tool.usesFinger }
    /// The keyboard is up for a note, and the controls make room for it.
    var isWriting: Bool { note != nil && isNoteFocused }

    /// Before the first page is drawn.
    func prepare() async {
        if let preparing { return await preparing.value }
        let task = Task {
            guard marker != nil else { return }
            await load()
            toolChanged()
        }
        preparing = task
        await task.value
    }

    /// Work that ends in a change. Whatever needs all marks waits for it.
    func soon(_ work: @escaping @MainActor () async -> Void) {
        let before = arriving
        arrivals += 1
        let number = arrivals
        arriving = Task {
            await before?.value
            await work()
            if arrivals == number { arriving = nil }
        }
    }

    func readPermissions() async {
        if let found = try? await marker?.markPermissions() { permissions = found }
    }

    // MARK: Tools

    private func scopeChanged() {
        endTouch()
        closeNote()
        select(nil)
        row = .tools
        if scope == .all { updateSteps() }
        toolChanged()
        if scope == .none || scope == .reading, hasPending { Task { await flush(includingUndone: scope == .none) } }
    }

    func choose(_ tool: MarkTool) {
        endTouch()
        closeNote()
        select(nil)
        if tool.isShape { settings.shape = tool }
        settings.tool = tool
        row = tool.isShape ? .shapes : tool == .stamp ? .stamps : .tools
        toolChanged()
    }

    func toolChanged() {
        canvas?.isDrawing = draws
        overlay?.drawing.capture.isEnabled = draws
        overlay?.prepareTints()
        showAll()
    }

    /// What the colours in the dock are for: the selected mark, or the tool.
    var lookKind: Mark.Kind { selection?.mark.kind ?? tool.kind }

    func setLook(_ change: (inout PenStyle) -> Void) {
        let kind = lookKind
        var style = selection.map { PenStyle(color: $0.mark.color, opacity: $0.mark.opacity, width: $0.mark.width, multiplies: $0.mark.multiplies) } ?? settings[kind]
        change(&style)
        if let selected, let selection {
            restyle(selection, onPage: selected.page, to: style)
        } else {
            settings[kind] = style
            overlay?.prepareTints()
        }
        Haptics.selection()
    }

    func restyle(_ found: PageMark, onPage page: Int, to style: PenStyle) {
        var mark = found.mark
        mark.color = style.color
        mark.width = style.width
        mark.modified = .wholeSecond
        guard let change = MarkChange.change(found.mark, to: mark, page: page), add(change) else { return }
        // The next one looks the same.
        if MarkColors.choices(for: mark.kind).contains(style.color), !mark.multiplies || mark.kind == .highlight {
            settings[mark.kind].color = style.color
            if mark.kind.isLine { settings[mark.kind].width = style.width }
        }
        announce(mark.color == found.mark.color ? "Now \(MarkSettings.name(of: style.width).lowercased())" : "Now \(MarkColors.name(style.color))")
    }

    // MARK: Changing

    /// Every change goes through here. It is on the page at once, on the disk a moment later, and in the file at the next
    /// quiet moment.
    @discardableResult
    func add(_ change: MarkChange) -> Bool {
        guard canMark, pageSizes.indices.contains(change.page), !change.actions.isEmpty, !change.hasImpossibleNumbers else { return false }
        if draft == nil {
            early.append(change)
            reconsider()
        } else {
            let size = pageSizes[change.page]
            mutate { _ = $0.add(change, pageSize: size) }
        }
        problem = nil
        hasNews = true
        updateSelection()
        show(page: change.page)
        storeSoon()
        return true
    }

    /// Asks about the signature when there is a reason to, and stops asking when there isn't one any more.
    func reconsider() {
        ask(MarkQuestion.now(for: draft, early: early.count, before: asked, breaks: permissions?.signature == .breaks, isAllowed: isBreakingAllowed))
    }

    func ask(_ now: MarkQuestion?) {
        guard now != asked else { return }
        let isNew = asked == nil
        asked = now
        guard isNew, let question, !isClosed else { return }
        Haptics.warning()
        announce("\(question) \(consent)?")
    }

    func answer(_ isAccepted: Bool) {
        guard let about = asked else { return }
        asked = nil
        if isAccepted {
            isBreakingAllowed = true
            mutate { $0.allowBreakingSignature() }
            Task { await flush() }
        } else {
            let pages = Set(early.map(\.page))
            early = []
            giveUp(about.entries.sorted())
            pages.forEach(show)
        }
    }

    /// Takes changes away for good, without a way back.
    func giveUp(_ numbers: [Int]) {
        let pages = Set(draft?.entries.filter { numbers.contains($0.number) }.map(\.change.page) ?? [])
        mutate { draft in for number in numbers { draft.giveUp(number) } }
        problem = nil
        updateSelection()
        pages.forEach(show)
    }

    /// Selected text in one of the three ways, or not any more if it is like that already.
    func mark(_ found: PageSelection, as kind: Mark.Kind, turn: Int = 0) {
        let style = TextMarks.Style(kind: kind, color: settings[kind].color)
        guard let offer = TextMarks.offer(style, for: found, pageSize: pageSizes[found.page], turn: turn, marks: marks(onPage: found.page)), add(offer.change) else { return }
        Haptics.impact()
        let name = kind == .highlight ? "Highlight" : kind == .underline ? "Underline" : "Strikethrough"
        let done = kind == .highlight ? "Highlighted" : kind == .underline ? "Underlined" : "Struck through"
        announce(offer.isRemoval ? "\(name) removed" : done)
    }

    func isMarked(_ found: PageSelection, as kind: Mark.Kind, turn: Int = 0) -> Bool {
        TextMarks.isMarked(TextMarks.Style(kind: kind, color: settings[kind].color), found, pageSize: pageSizes[found.page], turn: turn, marks: marks(onPage: found.page))
    }

    func delete(_ found: PageMark, onPage page: Int) {
        guard canMark else { return }
        if selected?.id == found.id { select(nil) }
        // What couldn't be stored has nothing to be removed from. It would stay in the draft for ever.
        let refused = draft?.refusals(of: found.id, onPage: page) ?? []
        if !refused.isEmpty { giveUp(refused) }
        if let now = marks(onPage: page).first(where: { $0.id == found.id }), !add(.remove(now.mark, page: page)) { return }
        Haptics.impact()
        announce("Deleted")
    }

    /// Puts a new stamp on a page, selected and ready to be moved and resized. It is stored with the next quiet moment.
    func place(_ mark: Mark, onPage page: Int) {
        endTouch()
        shapes[mark.id] = mark.shape
        guard add(.add(mark, page: page)) else { return }
        Haptics.impact()
        select(Selected(page: page, id: mark.id))
        announce("\(PageMark(new: mark).spoken()) placed on page \(page + 1)")
    }

    // MARK: Selecting

    func select(_ next: Selected?) {
        guard next != selected else { return }
        let before = selected
        selected = next
        moving = nil
        updateSelection()
        if next != nil { row = .tools }
        if let before { show(page: before.page) }
        if let next {
            show(page: next.page)
            Task { await loadImage(of: next.id, onPage: next.page) }
        }
        overlay?.frameSelection()
    }

    func updateSelection() {
        // A permission that was taken back, for example, changes what can be done with it.
        let now = selected.flatMap { selected in marks(onPage: selected.page).first { $0.id == selected.id } }
        if selected != nil, now == nil { selected = nil }
        if now != selection { selection = now }
        overlay?.frameSelection()
    }

    /// Whether the selected mark can be moved by hand, so the page has to be drawn without it.
    var isSelectionLoose: Bool { selection.map { !$0.abilities.isDisjoint(with: [.move, .resize]) && !$0.mark.kind.isOnText } ?? false }

    /// From `ReaderSession.tapped`, and from the drawing tools. false if the tap isn't for a mark.
    @discardableResult
    func tapped(page: Int, at point: CGPoint) -> Bool {
        if note != nil {
            closeNote()
            return true
        }
        let found = mark(at: point, onPage: page)
        if let selected {
            if let found, found.id == selected.id, page == selected.page {
                if found.mark.kind == .note { open(found, onPage: page) }
            } else {
                select(found.flatMap { isReachable($0) ? Selected(page: page, id: $0.id) : nil })
            }
            return true
        }
        switch scope {
        case .none: return false
        case .reading:
            guard let found else { return false }
            if found.mark.kind == .note { open(found, onPage: page) } else { overlay?.menu.show(found, onPage: page) }
            return true
        case .stamps:
            guard let found, isReachable(found) else { return false }
            select(Selected(page: page, id: found.id))
            return true
        case .all:
            if let found {
                if tool == .note, found.mark.kind == .note { open(found, onPage: page) } else { select(Selected(page: page, id: found.id)) }
            } else if tool == .note, CGRect(origin: .zero, size: pageSizes[page]).contains(point) {
                addNote(at: point, onPage: page)
            }
            return true
        }
    }

    private func isReachable(_ found: PageMark) -> Bool { scope != .stamps || found.mark.kind == .stamp }

    // MARK: The end

    /// What a finger has begun is finished as it is.
    func endTouch() { overlay?.drawing.finish() }

    private func interrupted(isLeaving: Bool) {
        keepNote()
        writer.flush()
        guard isLeaving else { return }
        endTouch()
        if hasPending { Task { await flush() } }
    }

    /// The reader closes. What isn't stored yet is stored all the same, or else with the next opening.
    func close() {
        guard !isClosed else { return }
        endTouch()
        closeNote()
        timer?.cancel()
        isClosed = true
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        if hasPending { Task { await flush(includingUndone: true) } }
    }

    func announce(_ text: String) {
        if !text.isEmpty { UIAccessibility.post(notification: .announcement, argument: text) }
    }
}

extension Date {
    /// As the file has it.
    static var wholeSecond: Date { Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded()) }
}
