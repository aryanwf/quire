import SwiftUI

/// Signing one open document: a tap on a page puts a signature, initials or the date there. Everything after that, such as
/// moving, storing and undoing, is up to `Marking`, for which a signature is a stamp.
///
/// Signatures are only ever in memory here. Opened ones are forgotten when the app goes to the background, and all of them
/// when the document is closed.
@MainActor
@Observable
final class Signing {
    enum Page { case pad, saved }

    /// Something that went differently, as a sentence above the row.
    struct Problem: Equatable {
        let text: String
        /// Saved ones are still locked. They can be asked for again, or a new one is drawn.
        var isLocked = false
    }

    /// What the saved ones are opened for.
    private enum Reason { case tap, list }

    private struct Target {
        let page: Int
        let point: CGPoint
        /// The signature field it goes into.
        var field: FormField?
    }

    let marking: Marking
    let filling: Filling
    private let saved = SavedSignatures.shared

    var isOn = false { didSet { if isOn != oldValue { modeChanged() } } }
    private(set) var hand = SignatureHand()
    private(set) var savedCount = 0
    /// What the sheet shows. It keeps its page while it goes down.
    private(set) var page = Page.pad
    private(set) var pad: PadModel?
    var isSheetPresented = false
    private(set) var problem: Problem?
    private(set) var listProblem: String?
    /// Only in the list, and only if something in it could get a better lock.
    private(set) var lockOffer: LockOffer?
    private(set) var isLocking = false
    /// Asked in place of Face ID where nothing can be locked.
    private(set) var question = ""
    /// The alert is up. It can say that it's gone before its button says what was touched, so an answer may take a moment longer.
    var isAsked = false { didSet { if oldValue, !isAsked { expectAnswer(within: 1) } } }
    /// The app isn't in front, and the system takes a picture of it. Nobody should find a signature there.
    private(set) var isCovered = false
    private(set) var hasPlaced = false
    private var notice: (mark: String, text: String)?
    var ink = Signing.storedInk { didSet { UserDefaults.standard.set(Int(ink), forKey: Self.inkKey) } }

    @ObservationIgnored weak var overlay: SigningOverlay?
    /// With a sentence it is higher than usual, and the handle for turning makes room for it.
    @ObservationIgnored var dockHeight: CGFloat = 0 { didSet { if dockHeight != oldValue { overlay?.pagesSettled() } } }
    /// Where the signature goes. Kept until one stands there, whatever happens in between.
    @ObservationIgnored private var target: Target?
    /// nil if nobody is being asked.
    @ObservationIgnored private var opening: Reason?
    /// The last one, for "Try again".
    @ObservationIgnored private var lastReason = Reason.tap
    @ObservationIgnored private var rounds = 0
    @ObservationIgnored private var asking: (number: Int, answer: CheckedContinuation<Bool, Never>)?
    @ObservationIgnored private var questions = 0
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    static let inks: [UInt32] = [MarkColors.inks[0], MarkColors.inks[3]]
    private static let inkKey = "signing.ink"
    private static var storedInk: UInt32 { inks.first { Int($0) == UserDefaults.standard.integer(forKey: inkKey) } ?? inks[0] }

    init(marking: Marking, filling: Filling) {
        self.marking = marking
        self.filling = filling
        let center = NotificationCenter.default
        func listen(_ name: Notification.Name, _ work: @escaping @MainActor (Signing) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { work(self) } }
            })
        }
        listen(UIApplication.willResignActiveNotification) { $0.isCovered = true }
        listen(UIApplication.didBecomeActiveNotification) { $0.isCovered = false }
        listen(UIApplication.didEnterBackgroundNotification) { $0.leftTheScreen() }
    }

    // MARK: What is possible

    /// A document that forbids marks can still have fields to fill in.
    var isOffered: Bool { hasFields || (marking.marker != nil && marking.permissions?.canMark != false) }
    /// That can be filled in. They are part of this mode.
    var hasFields: Bool { filling.hasFields }

    var canChange: Bool { savedCount > 0 || !hand.held.isEmpty }

    /// Until something was placed.
    var hint: String? {
        guard isOn, !hasPlaced, marking.canMark, marking.selection == nil, problem == nil else { return nil }
        switch hand.item {
        case .signature: return "Tap where you want to sign"
        case .initials: return "Tap where your initials go"
        case .date: return "Tap where the date goes"
        }
    }

    /// The title's place belongs to Undo and Redo, or is too small for large type.
    func hintBelongsInDock(_ typeSize: DynamicTypeSize) -> Bool { marking.steps != HistorySteps() || filling.hasFilled || typeSize.isAccessibilitySize }

    /// With the first signature on a document, as long as it is selected.
    var noticeText: String? { marking.question != nil ? nil : notice.flatMap { $0.mark == marking.selected?.id ? $0.text : nil } }

    private func modeChanged() {
        savedCount = saved.count
        problem = nil
        target = nil
        notice = nil
        overlay?.update()
    }

    func choose(_ item: SignatureHand.Item) {
        hand.item = item
        problem = nil
        target = nil
        overlay?.update()
    }

    // MARK: A tap

    /// From `ReaderSession.tapped`, when nothing is selected. false if the tap isn't for a signature.
    func tapped(page: Int, at point: CGPoint) -> Bool {
        guard filling.isReady else {
            // Right after opening. A signature on a field would be hard to tell from one in it.
            Task {
                await filling.begin()
                if isOn, filling.isReady, !tapped(page: page, at: point) { marking.tapped(page: page, at: point) }
            }
            return true
        }
        let isOnStamp = marking.mark(at: point, onPage: page)?.mark.kind == .stamp
        // A signature field with a signature in it is a signature. All others can be filled in below a stamp, too.
        if !isOnStamp || filling.field(onPage: page, at: point)?.canFill == true, filling.tapped(page: page, at: point, sign: sign(into:)) { return true }
        if isOnStamp { return false }
        let slack = 12 / Double(max(marking.canvas?.pointSize(onPage: page) ?? 1, 0.0001))
        if SignaturePlacing.isOnPage(point, pageSize: marking.pageSizes[page], slack: slack) { sign(page: page, at: point) }
        return true
    }

    func sign(page: Int, at point: CGPoint, field: FormField? = nil) {
        guard isOn, marking.canMark else { return }
        target = Target(page: page, point: point, field: field)
        problem = nil
        savedCount = saved.count
        goOn()
    }

    /// An empty signature field takes the signature, as large as it fits.
    func sign(into field: FormField) {
        guard marking.canMark else {
            if let obstacle = marking.obstacle { say(Problem(text: obstacle)) }
            return
        }
        sign(page: field.page, at: CGPoint(x: field.area.midX, y: field.area.midY), field: field)
    }

    /// Without a finger on the page: in the middle of what is seen of it.
    func sign(inMiddleOf page: Int) {
        guard let canvas = marking.canvas else { return }
        let whole = canvas.frame(ofPage: page), seen = whole.intersection(canvas.freeArea), area = seen.isNull || seen.isEmpty ? whole : seen
        sign(page: page, at: canvas.pagePoint(CGPoint(x: area.midX, y: area.midY), onPage: page))
    }

    private func goOn() {
        guard isOn, let target else { return }
        switch hand.next(savedCount: savedCount) {
        case .place(let shape): place(shape, as: hand.item, text: hand.item.title, at: target)
        case .date: Task { await placeDate(at: target) }
        case .open: open(for: .tap)
        case .draw: show(.pad)
        case .explain: show(.saved)
        }
    }

    private func placeDate(at target: Target) async {
        do {
            guard let font = BundledFont.data("InstrumentSans-Regular") else { throw InkError.internalError }
            let made = try await InkMaker.shape(firstOf: SigningDate.candidates(for: Date()), font: font)
            if isOn, !isClosed { place(made.shape, as: .date, text: made.text, at: target) }
        } catch {
            say(Problem(text: error.localizedDescription))
        }
    }

    private func place(_ shape: SignatureShape, as item: SignatureHand.Item, text: String, at target: Target) {
        let size = marking.pageSizes[target.page]
        let seen = marking.canvas.map { Double($0.freeArea.width / max($0.pointSize(onPage: target.page), 0.0001)) } ?? size.width
        let own = CGSize(width: shape.width, height: shape.height)
        let frame = target.field.map { SignaturePlacing.frame(of: own, as: item, in: $0.area, turn: $0.rotation, pageSize: size) }
            ?? SignaturePlacing.frame(of: own, as: item, at: target.point, pageSize: size, seenWidth: min(seen, size.width))
        let mark = SignaturePlacing.mark(shape, text: text, color: ink, at: frame, date: .wholeSecond)
        marking.place(mark, onPage: target.page)
        guard marking.selected?.id == mark.id else { return }
        self.target = nil
        hasPlaced = true
        guard item != .date, let sentence = SigningNotice(copy: marking.copy).take() else { return }
        notice = (mark.id, sentence)
        // After what was said about the placing.
        UIAccessibility.post(notification: .announcement, argument: NSAttributedString(string: sentence, attributes: [.accessibilitySpeechQueueAnnouncement: true]))
    }

    private func say(_ problem: Problem) {
        self.problem = problem
        marking.announce(problem.text)
    }

    func closeProblem() { problem = nil }

    // MARK: Saved ones

    /// Asks once. The page stays usable meanwhile: another tap only moves the place. Whatever the answer is, or if none
    /// comes, the place is kept.
    private func open(for reason: Reason) {
        let isAsking = opening != nil
        opening = reason
        lastReason = reason
        guard !isAsking else { return }
        let round = rounds
        Task {
            let result = await saved.open { [weak self] in await self?.confirm($0) ?? false }
            let reason = opening ?? reason
            opening = nil
            guard !isClosed else { return }
            savedCount = saved.count
            switch result {
            case .opened(let contents) where round == rounds:
                hand.opened(contents)
                problem = nil
                if reason == .list { show(.saved) } else { goOn() }
            case .opened: say(Problem(text: "You left the app, so your signatures are locked again.", isLocked: true))
            case .locked(let sentence): say(Problem(text: sentence, isLocked: true))
            }
        }
    }

    func tryAgain() {
        problem = nil
        open(for: lastReason)
    }

    func change() {
        problem = nil
        // Whoever looks for another one first says later where it goes.
        target = nil
        savedCount = saved.count
        if savedCount > 0, !hand.isOpen { open(for: .list) } else { show(.saved) }
    }

    func use(_ id: UUID) {
        hand.choose(id)
        overlay?.update()
        isSheetPresented = false
        goOn()
    }

    func remove(_ id: UUID) {
        listProblem = nil
        guard hand.held.first(where: { $0.id == id })?.isSaved != false else { return hand.remove(id) }
        Task {
            do {
                try await saved.remove(id)
                hand.remove(id)
            } catch {
                listProblem = error.localizedDescription
                marking.announce(error.localizedDescription)
            }
            savedCount = saved.count
            // It may have been the only one without a lock.
            await findLockOffer()
        }
    }

    private func findLockOffer() async {
        let found = await saved.lockOffer()
        if !isClosed, !isLocking { lockOffer = found }
    }

    func lockSaved() {
        guard !isLocking else { return }
        isLocking = true
        Task {
            let result = await saved.lockAll()
            isLocking = false
            guard !isClosed else { return }
            lockOffer = result
            if let result { marking.announce(result.sentence) }
        }
    }

    // MARK: The plain question

    private func confirm(_ text: String) async -> Bool {
        answer(false)
        guard !isClosed, UIApplication.shared.applicationState != .background else { return false }
        questions += 1
        let number = questions
        return await withCheckedContinuation { continuation in
            asking = (number, continuation)
            question = text
            isAsked = true
            expectAnswer(within: 120)
        }
    }

    /// If nothing answers, that is a no.
    private func expectAnswer(within seconds: Double) {
        guard let number = asking?.number else { return }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if asking?.number == number { answer(false) }
        }
    }

    func answer(_ isAccepted: Bool) {
        let waiting = asking
        asking = nil
        isAsked = false
        waiting?.answer.resume(returning: isAccepted)
    }

    // MARK: The sheet

    func draw() {
        problem = nil
        show(.pad)
    }

    private func show(_ next: Page) {
        listProblem = nil
        if next == .pad {
            let pad = PadModel(kind: hand.item.kind ?? .signature)
            self.pad = pad
            Task { pad.keeping = await saved.keeping() }
        }
        lockOffer = nil
        if next == .saved { Task { await findLockOffer() } }
        page = next
        isSheetPresented = true
    }

    /// Done on the pad. Keeping can fail, and then the signature can be used all the same.
    func finishPad() {
        guard let pad, !pad.isFinishing, let shape = pad.finishedShape() else { return }
        pad.isFinishing = true
        Task {
            var id: UUID?, failure: String?
            if pad.keeps, pad.keeping?.isPossible == true {
                do { id = try await saved.keep(shape, kind: pad.kind) } catch { failure = error.localizedDescription }
            }
            savedCount = saved.count
            // Cancel was touched in the meantime.
            guard !isClosed, self.pad === pad, isSheetPresented else { return }
            hand.add(shape, kind: pad.kind, savedAs: id)
            overlay?.update()
            isSheetPresented = false
            goOn()
            if let failure { say(Problem(text: failure + " You can use it until you close this document.")) }
        }
    }

    func sheetClosed() {
        // Another one may be on its way up already.
        guard !isSheetPresented else { return }
        pad = nil
        listProblem = nil
    }

    // MARK: The end

    private func leftTheScreen() {
        rounds += 1
        hand.forgetOpened()
        answer(false)
        if isSheetPresented, page == .saved { isSheetPresented = false }
    }

    /// The same document was opened again, for example after an undo.
    func takeOver(from old: Signing) {
        hand = old.hand
        hasPlaced = old.hasPlaced
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        answer(false)
        hand = SignatureHand()
        target = nil
        isSheetPresented = false
        pad = nil
    }
}

enum BundledFont {
    static func data(_ name: String) -> Data? { Bundle.main.url(forResource: name, withExtension: "ttf").flatMap { try? Data(contentsOf: $0) } }
}
