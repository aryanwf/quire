import SwiftUI

/// Edit mode for one open document: the line being changed, what there is to say about the last tap, and the way back.
@MainActor
@Observable
final class LineEditing {
    static let hint = "Tap a line to change it"

    /// Why a tap didn't open a line, said where the finger is.
    struct Callout: Equatable {
        let text: String
        let page: Int
        /// Of the line, in the page's points. Empty when it is about the page.
        var corners: [CGPoint] = []
        /// On the screen.
        let point: CGPoint
    }

    /// nil when nothing in this document can be changed. `problem` then says why.
    let editor: (any LineEditor)?
    let problem: String?
    let copy: WorkingCopy
    private(set) var session: LineSession?
    private(set) var callout: Callout?
    private(set) var note = LineEditing.hint {
        didSet { if note != Self.hint { announce(note) } }
    }
    private(set) var steps = HistorySteps()
    /// There are earlier versions to look at.
    private(set) var hasHistory = false
    /// The last changes were to lines, so there is a page before them to show.
    private(set) var canCompare = false
    private(set) var isStoring = false
    private(set) var isComparing = false
    /// The author forbids changes. The owner password lifts that.
    private(set) var isRestricted = false
    /// The colours of the text on the page of the line, most used first.
    private(set) var pageColors: [UInt32] = []
    /// What came of importing a font while a line is open.
    private(set) var fontNote: String?
    /// Set to have the keyboard come back, for example after a sheet.
    var wantsKeyboard = false

    // Told by the reader.
    var isOn = false { didSet { if isOn != oldValue { modeChanged() } } }
    var isNight = false
    var page = 0

    @ObservationIgnored weak var canvas: PageCanvasView?
    /// The page and everything else that reads the file have to be loaded again.
    @ObservationIgnored var onChange: (() -> Void)?
    /// Changes the stored file while it is closed, and opens it again. For states that the open document can't show.
    @ObservationIgnored var reopen: ((@escaping @Sendable () async throws -> Void) async throws -> Void)?
    /// Stores marks that are waiting, so that they come before the next change. Lines are read after that. Returns why there
    /// can't be another change yet, as a sentence, or nil.
    @ObservationIgnored var beforeReading: (() async -> String?)?
    /// Undo and Redo were tapped, and not all of it is done.
    private(set) var isTravelling = false
    @ObservationIgnored let queue = StepQueue()
    @ObservationIgnored private let pageSizes: [CGSize]
    @ObservationIgnored private let gate: WriteGate
    /// Called once the change is on the disk, also if the reader was closed in the meantime.
    @ObservationIgnored private let onStored: () -> Void
    @ObservationIgnored private var finding: Task<Void, Never>?
    @ObservationIgnored private var comparing: Task<Void, Never>?
    @ObservationIgnored private var before: (url: URL, pictures: PagePictures)?
    /// Whether an unfinished line from last time was looked for. Another one has to wait for that.
    @ObservationIgnored private(set) var hasLooked = false
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    init(document: any OpenDocument, copy: WorkingCopy, gate: WriteGate, onStored: @escaping () -> Void) {
        editor = document.lineEditor
        problem = document.lineEditor == nil ? document.readOnlyReason ?? "This document can only be read." : nil
        pageSizes = document.pageSizes
        self.copy = copy
        self.gate = gate
        self.onStored = onStored
        for name in [UIApplication.willResignActiveNotification, UIApplication.didReceiveMemoryWarningNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.interrupted(isMemoryLow: name == UIApplication.didReceiveMemoryWarningNotification) }
            })
        }
    }

    private var saver: EditSaver? { editor.map { EditSaver(editor: $0, copy: copy) } }
    private var versions: VersionStore { VersionStore(copy: copy) }
    private var drafts: LineDraftStore { LineDraftStore(copy: copy) }

    /// A line is open and can be typed in.
    var isTyping: Bool { session.map { $0.phase != .closed } ?? false }
    /// Between two lines too, so that the keyboard doesn't leave and come back.
    var holdsKeyboard: Bool { isTyping || isMovingOn }
    private(set) var isMovingOn = false
    /// From Done, or a tap beside the line, until that is carried out or refused. Keys wait that long.
    private(set) var isEnding = false
    /// Letters that are still being put together, as in Japanese, are taken as they are.
    @ObservationIgnored var completeInput: (() -> Void)?
    var acceptsChanges: Bool { !isEnding && session?.acceptsChanges == true }
    /// The page whose lines VoiceOver finds.
    var spokenPage: Int? { isOn && session == nil && editor != nil && !isStoring ? page : nil }

    func readSteps() {
        steps = versions.steps()
        hasHistory = !versions.list().isEmpty
        canCompare = versions.stateBeforeLineEdits() != nil
    }

    /// Marks were stored, which is a step, too.
    func stepsChanged(to steps: HistorySteps) {
        if steps != self.steps { self.steps = steps }
    }

    private func modeChanged() {
        callout = nil
        guard isOn else {
            finding?.cancel()
            compare(false)
            return before = nil
        }
        readSteps()
        guard let editor else { return note = problem ?? "" }
        note = Self.hint
        Task {
            _ = await beforeReading?()
            guard isOn, let state = try? await editor.state() else { return }
            isRestricted = !state.isEditingAllowed
            if isRestricted { note = EngineError.notAllowed.localizedDescription }
            // Read ahead, so that the first tap is answered at once.
            _ = try? await editor.page(page)
        }
    }

    /// Opens the line that was being typed when the app was closed, if it is still there. Returns whether there is one.
    func resume() async -> Bool {
        defer { hasLooked = true }
        guard !hasLooked, let editor, let (draft, line, lines) = try? await drafts.resume(with: editor), !isClosed else { return false }
        let match = draft.match.flatMap { id in FontLibrary.standard.faces().first { $0.id == id } }
        await open(line, among: lines, resuming: draft, match: match)
        announce("Your unfinished line is open again")
        return true
    }

    // MARK: Choosing a line

    /// `point` is in the page's points, `place` where that is on the screen, `reach` how far a finger may miss.
    /// With `end`, everything from `point` to there is selected.
    func tapped(page: Int, at point: CGPoint, to end: CGPoint? = nil, place: CGPoint, reach: CGFloat) {
        guard !isStoring, !isTyping, hasLooked else { return }
        callout = nil
        finding?.cancel()
        finding = Task {
            guard let editor else { return show(Callout(text: problem ?? "", page: page, point: place)) }
            do {
                if let reason = await beforeReading?() { return show(Callout(text: reason, page: page, point: place)) }
                let found = try await editor.page(page)
                try Task.checkCancellation()
                if let line = LineFinder.line(at: point, in: found.lines, reach: reach) {
                    if let refusal = line.refusal {
                        show(Callout(text: refusal.explanation, page: page, corners: line.corners, point: place))
                    } else {
                        await open(line, among: found.lines, caretNear: point, to: end)
                    }
                } else {
                    show(Callout(text: isRestricted ? EngineError.notAllowed.localizedDescription : EditRefusal.sentence(for: found.kind), page: page, point: place))
                }
            } catch is CancellationError {
            } catch {
                show(Callout(text: error.localizedDescription, page: page, point: place))
            }
        }
    }

    /// From VoiceOver, where lines are found by listening.
    func choose(_ line: EditableLine) {
        guard !isStoring, !isTyping, hasLooked else { return }
        if let refusal = line.refusal { return announce(refusal.explanation) }
        finding?.cancel()
        finding = Task {
            if let reason = await beforeReading?() { return announce(reason) }
            let lines = await lines(onPage: line.page)
            // Found before marks were stored, it would be out of date.
            guard let now = lines.first(where: { $0.id == line.id && $0.text == line.text }) else { return }
            await open(now, among: lines)
        }
    }

    func lines(onPage page: Int) async -> [EditableLine] {
        _ = await beforeReading?()
        return (try? await editor?.page(page).lines) ?? []
    }

    private func show(_ callout: Callout) {
        withAppAnimation { self.callout = callout }
        announce(callout.text)
    }

    func dismissCallout() {
        if callout != nil { withAppAnimation { callout = nil } }
    }

    private func open(
        _ line: EditableLine, among lines: [EditableLine], caretNear point: CGPoint? = nil, to end: CGPoint? = nil, resuming draft: LineDraft? = nil, match: FontFace? = nil
    ) async {
        guard let editor, pageSizes.indices.contains(line.page) else { return }
        callout = nil
        fontNote = nil
        var uses: [UInt32: Int] = [:]
        for other in lines where other.isEditable { uses[other.color >> 8, default: 0] += other.text.count }
        pageColors = uses.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.map(\.key)
        let next = LineSession(line: line, pageSize: pageSizes[line.page], editor: editor, drafts: drafts, resuming: draft, match: match)
        next.develop = { [weak self] image in self?.isNight == true ? await PagePictures.night(image) : image }
        next.store = { [weak self] plan, consent in
            guard let self, let saver = self.saver else { throw EngineError.outOfDate }
            let state = try await self.change { try await saver.apply(plan, accepting: consent).state }
            guard state.revision != plan.line.revision else { throw EngineError.failedCheck("Nothing was changed.") }
            self.note = "Saved"
        }
        // A few milliseconds, and the caret stands where the finger was.
        await next.settle()
        guard !isTyping, !isStoring, !isClosed, !Task.isCancelled else { return next.leave() }
        if let point, let offset = next.layout?.offset(nearest: point) {
            let other = end.flatMap { next.layout?.offset(nearest: $0) } ?? offset
            next.select(min(offset, other)..<max(offset, other))
        }
        withAppAnimation { session = next }
    }

    /// For letters that the document's font lacks. The line follows at once.
    func importFont(copyAt url: URL) {
        fontNote = nil
        Task {
            switch await FontImporter.shared.import(copyAt: url) {
            case .added(let faces, let note):
                session?.fontsChanged()
                await session?.settle()
                guard let session else { return }
                let name = faces.first.map { faces.count == 1 ? $0.fullName : "\($0.familyName), \(faces.count) fonts" } ?? ""
                let helped = session.plan?.step == .completed
                fontNote = [helped ? nil : "\(name) was added. It isn't this document's font, but you can choose it as a match.", note].compactMap { $0 }.joined(separator: " ")
                if fontNote?.isEmpty == true { fontNote = nil }
            case .failed(let reason):
                fontNote = reason
            }
            if let fontNote { announce(fontNote) }
        }
    }

    // MARK: Ending a line

    func finish(accepting isAccepted: Bool = false) {
        guard let session, acceptsChanges else { return }
        completeInput?()
        isEnding = true
        Task {
            let isDone = await end(session, accepting: isAccepted)
            isEnding = false
            if isDone { await leave(session) }
        }
    }

    private func end(_ session: LineSession, accepting isAccepted: Bool) async -> Bool {
        await session.finish(accepting: isAccepted)
        if session.phase == .closed { return true }
        // The row above the keyboard says what is missing.
        Haptics.warning()
        let asked = session.notes.filter(\.needsConsent).map(\.text).joined(separator: " ")
        announce(session.phase == .asking ? "\(asked) Apply anyway?" : session.refusal ?? session.label.text)
        return false
    }

    func putBack() {
        completeInput?()
        session?.putBack()
    }

    func cancel() {
        guard let session, session.phase != .saving else { return }
        session.cancel()
        withAppAnimation { self.session = nil }
        wantsKeyboard = false
    }

    /// A tap next to the line means that it is done. If there is another line, that one is next, and the keyboard stays.
    func tappedBeside(page: Int, at point: CGPoint, place: CGPoint, reach: CGFloat) {
        guard let current = session, acceptsChanges else { return }
        completeInput?()
        isMovingOn = true
        isEnding = true
        Task {
            defer {
                isMovingOn = false
                isEnding = false
            }
            guard await end(current, accepting: false), let editor else { return }
            // Read again, because the page is another one now.
            let found = try? await editor.page(page)
            guard let found, let line = LineFinder.line(at: point, in: found.lines, reach: reach) else { return await leave(current) }
            if let refusal = line.refusal {
                await leave(current)
                return show(Callout(text: refusal.explanation, page: page, corners: line.corners, point: place))
            }
            await open(line, among: found.lines, caretNear: point)
            if self.session === current { await leave(current) }
        }
    }

    private func leave(_ session: LineSession) async {
        // The picture of the line gives way to the page once that shows the same.
        await canvas?.redrawn(page: session.line.page)
        guard self.session === session else { return }
        withAppAnimation { self.session = nil }
        wantsKeyboard = false
    }

    /// The reader closes. What was typed is kept for the next time, and nothing is stored any more behind its back,
    /// unless that has begun already.
    func close() {
        isClosed = true
        session?.keepDraft()
        session?.leave()
        finding?.cancel()
        comparing?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    private func interrupted(isMemoryLow: Bool) {
        session?.keepDraft()
        if isMemoryLow, !isComparing { before = nil }
    }

    // MARK: Undo, redo and earlier versions

    func undo() { travel([true]) }
    func redo() { travel([false]) }

    func travel(_ steps: [Bool]) {
        guard !steps.isEmpty else { return }
        isTravelling = true
        queue.add(steps) { [weak self] isBack in
            guard let self else { return false }
            let isDone = self.isClosed || (isBack ? self.steps.canUndo : self.steps.canRedo) == false ? true : await self.travel(isBack: isBack).isDone
            if self.queue.waiting.isEmpty || !isDone { self.isTravelling = false }
            return isDone
        }
    }

    /// One step through the stored history. `note` is what there is to tell beyond that it was done, as a sentence.
    func travel(isBack: Bool) async -> (isDone: Bool, note: String?) {
        let copy = copy
        if isBack { return await step("Undone", { try await $0.undo() }, closed: { _ = try await EditSaver.undo(closed: copy) }) }
        return await step("Redone", { try await $0.redo() }, closed: { _ = try await EditSaver.redo(closed: copy) })
    }

    /// nil is the original.
    func restore(_ version: DocumentVersion?) {
        let versions = versions
        Task {
            if let version {
                await step("The earlier version is back", { try await $0.restore(version) }, closed: { try versions.restore(version) })
            } else {
                await step("The original is back", { try await $0.restoreOriginal() }, closed: { try versions.restoreOriginal() })
            }
        }
    }

    @discardableResult
    private func step(
        _ done: String, _ work: @escaping @Sendable (EditSaver) async throws -> EditingState, closed: @escaping @Sendable () async throws -> Void
    ) async -> (isDone: Bool, note: String?) {
        guard !isStoring, !isTyping else { return (false, nil) }
        callout = nil
        isStoring = true
        let reason = await beforeReading?()
        isStoring = false
        if let reason {
            note = reason
            Haptics.warning()
            return (false, reason)
        }
        do {
            guard let saver else { throw EngineError.needsReopening }
            let state = try await change { try await work(saver) }
            note = state.note ?? done
            Haptics.impact()
            return (true, state.note)
        } catch EngineError.needsReopening {
            isStoring = true
            defer { isStoring = false }
            do {
                try await reopen?(closed)
                return (true, nil)
            } catch {
                note = error.localizedDescription
            }
        } catch {
            note = error.localizedDescription
        }
        return (false, note)
    }

    @discardableResult
    private func change(_ work: @escaping @MainActor () async throws -> EditingState) async throws -> EditingState {
        isStoring = true
        // A call or a switch to another app doesn't stop a change halfway.
        let time = UIApplication.shared.beginBackgroundTask(withName: "Store the change")
        defer {
            isStoring = false
            UIApplication.shared.endBackgroundTask(time)
        }
        let state = try await gate.run(copy.id) { [onStored] in
            let state = try await work()
            onStored()
            return state
        }
        readSteps()
        before = nil
        onChange?()
        return state
    }

    // MARK: Comparing

    /// Shows the pages as they were before the edits, until the next touch.
    func compare(_ isOld: Bool) {
        guard isOld else {
            comparing?.cancel()
            if isComparing {
                canvas?.compare(with: nil)
                withAppAnimation { isComparing = false }
            }
            return
        }
        guard isOn, !isTyping, !isStoring, steps.canUndo else { return }
        callout = nil
        comparing = Task {
            guard let pictures = await picturesBefore(), !Task.isCancelled else { return }
            Haptics.impact()
            canvas?.compare(with: pictures)
            withAppAnimation { isComparing = true }
            announce("Before your edits")
        }
    }

    private func picturesBefore() async -> PagePictures? {
        let versions = versions
        guard let url = await Task.detached(operation: { versions.stateBeforeLineEdits() }).value else { return nil }
        if let before, before.url == url { return before.pictures }
        // From the disk and only to look at, so it takes little memory.
        guard let document = try? await QuireEngine().openToRead(url), document.pageSizes == pageSizes else { return nil }
        let pictures = PagePictures(document: document)
        before = (url, pictures)
        return pictures
    }

    private func announce(_ text: String) {
        if !text.isEmpty { UIAccessibility.post(notification: .announcement, argument: text) }
    }
}
