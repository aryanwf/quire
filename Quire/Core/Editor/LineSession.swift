import Foundation
import Observation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// One line while it is being changed.
///
/// Every change is planned at once, which takes a few milliseconds, and sketched with the real letters in their real
/// places. As soon as the typing pauses, the edit is made and checked on a copy, and the sketch gives way to a picture
/// of that copy. What the engine refuses is never shown as if it were on the page.
@MainActor
@Observable
final class LineSession {
    enum Phase: Equatable {
        case typing
        /// Waiting for an answer about what the edit brings with it.
        case asking
        case saving
        case closed
    }

    struct Picture {
        enum Kind: Equatable { case backdrop, sketch, checked }

        let image: CGImage
        let part: PagePart
        let kind: Kind
    }

    private struct Draft: Equatable {
        var text: String
        var options = EditOptions()
        var revision: Int
        /// In pixels. 0 until the page is on the screen.
        var pageWidth: CGFloat = 0
        var isNight = false
        var fonts = 0
    }

    private(set) var line: EditableLine
    private(set) var phase = Phase.typing
    /// UTF-16 offsets.
    private(set) var selection: Range<Int>
    private(set) var plan: EditPlan?
    private(set) var layout: LineLayout?
    /// nil while the page itself shows what there is to show.
    private(set) var picture: Picture?
    /// The typed text, when it can't be shown in the document's own letters because the edit is refused.
    private(set) var standIn: String?
    /// Fonts to choose from, best first. They stay while one of them is tried.
    private(set) var candidates: [FontCandidate] = []
    /// Why there is no plan, or why the last change wasn't stored.
    private(set) var problem: String?
    /// The result for everything typed so far has been checked.
    private(set) var isSettled = false
    private var draft: Draft
    private var setAside: Draft?
    @ObservationIgnored private var asked: EditConsent = []

    var text: String { draft.text }
    var options: EditOptions { draft.options }
    let pageSize: CGSize

    /// Makes the edit for good. Throws if it couldn't be stored; then the document is as it was.
    @ObservationIgnored var store: ((EditPlan, EditConsent) async throws -> Void)?
    /// Turns a picture into what the screen shows, for night reading.
    @ObservationIgnored var develop: (CGImage) async -> CGImage = { $0 }
    @ObservationIgnored private let editor: any LineEditor
    @ObservationIgnored private let drafts: LineDraftStore?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var resting: Task<Void, Error>?
    @ObservationIgnored private var saving: Task<Void, Error>?
    @ObservationIgnored private var done: Draft?
    @ObservationIgnored private var backdrop: LineBackdrop?
    @ObservationIgnored private var isHurried = false
    /// How long the last check took. Large files take longer, so it is started less often.
    @ObservationIgnored private var checkTime: TimeInterval = 0

    init(line: EditableLine, pageSize: CGSize, editor: any LineEditor, drafts: LineDraftStore? = nil, resuming kept: LineDraft? = nil, match: FontFace? = nil) {
        self.line = line
        self.pageSize = pageSize
        self.editor = editor
        self.drafts = drafts
        var draft = Draft(text: kept?.text ?? line.text, revision: line.revision)
        if let kept { draft.options = EditOptions(anchor: kept.anchor, match: match, size: kept.size, color: kept.color) }
        self.draft = draft
        let end = draft.text.utf16.count
        selection = end..<end
        update()
    }

    // MARK: What the user does

    /// Nothing can be typed while the line is being stored.
    var acceptsChanges: Bool { phase == .typing || phase == .asking }

    func type(_ text: String, selection: Range<Int>) {
        guard acceptsChanges else { return }
        self.selection = selection
        // A line has one line. Text fields let line breaks through when pasting.
        let text = text.contains(where: \.isNewline) ? String(text.map { $0.isNewline ? " " : $0 }) : text
        change { $0.text = text }
    }

    func select(_ range: Range<Int>) { selection = range }

    func choose(_ anchor: LineAnchor) { change { $0.options.anchor = anchor } }
    func choose(_ match: FontFace?) { change { $0.options.match = match } }
    func choose(size: Double?) {
        // NaN isn't equal to itself, so it would never be done.
        if let size, !size.isFinite { return }
        change { $0.options.size = size }
    }
    func choose(color: UInt32?) { change { $0.options.color = color } }

    /// The fonts to complete or match with have changed.
    func fontsChanged() { change { $0.fonts += 1 } }

    /// The page is shown at another size or in other colours.
    func shown(pageWidth: CGFloat, isNight: Bool) {
        guard pageWidth != draft.pageWidth || isNight != draft.isNight else { return }
        draft.pageWidth = pageWidth
        draft.isNight = isNight
        update()
    }

    var isChanged: Bool { Self.isChange(draft, of: line) }

    /// What to say about the font, for the place where the caret is.
    var label: FontLabel {
        guard let plan else { return FontLabel(font: FontLabel.readable(line.fontName), source: "Original") }
        return FontLabel(plan: plan, caret: LineLayout.letter(before: selection.upperBound, in: plan.text, of: plan.letters))
    }

    /// Why this text can't be put on the page, apart from missing letters, which the label explains.
    var refusal: String? {
        if let problem { return problem }
        guard let plan, !plan.canApply, plan.refusedLetters.isEmpty, isChanged else { return nil }
        return plan.message
    }

    var notes: [EditNote] { isChanged ? plan.map(EditNote.notes) ?? [] : [] }

    // MARK: Ending

    /// Stores the edit, and closes. Without a change it just closes. Stays open if the edit can't be made or needs an answer first.
    func finish(accepting isAccepted: Bool = false) async {
        guard phase == .typing || phase == .asking else { return }
        guard isChanged else { return close() }
        if problem != nil {
            // Another try, for example after making room on the disk.
            problem = nil
            done = nil
            update()
        }
        await settle()
        guard phase == .typing || phase == .asking, let plan, plan.canApply, isSettled, problem == nil else { return }
        // Only what was asked about counts as accepted.
        guard plan.requiredConsent.isSubset(of: isAccepted ? asked : []) else {
            asked = plan.requiredConsent
            return phase = .asking
        }
        phase = .saving
        do {
            try await store?(plan, plan.requiredConsent)
            close()
        } catch {
            phase = .typing
            // The edit may have been made and taken back, which makes the line out of date.
            await findLine()
            done = nil
            problem = error.localizedDescription
        }
    }

    /// The line as it is in the document again. What was typed stays at hand, in case that was a slip.
    func putBack() {
        guard acceptsChanges, isChanged else { return }
        setAside = draft
        change {
            $0.text = line.text
            $0.options = EditOptions()
        }
        selection = text.utf16.count..<text.utf16.count
    }

    func bringBack() {
        guard acceptsChanges, let words = setAside else { return }
        change {
            $0.text = words.text
            $0.options = words.options
        }
        selection = text.utf16.count..<text.utf16.count
    }

    var canBringBack: Bool { setAside != nil && !isChanged }

    func cancel() {
        guard phase != .saving else { return }
        close()
    }

    /// Ends without touching what is written down about an unfinished line.
    func leave() {
        guard phase != .saving else { return }
        stop()
    }

    private func stop() {
        phase = .closed
        worker?.cancel()
        resting?.cancel()
        saving?.cancel()
    }

    /// Waits until everything typed so far is planned and checked.
    func settle() async {
        isHurried = true
        resting?.cancel()
        while let worker { await worker.value }
        isHurried = false
    }

    /// Writes down what is being typed, right now.
    func keepDraft() {
        saving?.cancel()
        guard let drafts, phase != .closed else { return }
        if isChanged { drafts.save(LineDraft(line: line, text: text, options: options)) } else { drafts.clear() }
    }

    private func close() {
        stop()
        drafts?.clear()
    }

    // MARK: Following the changes

    private func change(_ body: (inout Draft) -> Void) {
        guard acceptsChanges else { return }
        var next = draft
        body(&next)
        guard next != draft else { return }
        draft = next
        // Also when a letter was typed and taken back: what is shown may be from in between.
        done = nil
        asked = []
        phase = .typing
        problem = nil
        update()
        saving?.cancel()
        saving = Task { [weak self] in
            try await Task.sleep(nanoseconds: 400_000_000)
            self?.keepDraft()
        }
    }

    private static func isChange(_ draft: Draft, of line: EditableLine) -> Bool {
        draft.text.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces) != line.text.precomposedStringWithCanonicalMapping
            || draft.options.size != nil || draft.options.color != nil
    }

    private func update() {
        guard phase != .closed, done != draft else { return }
        isSettled = false
        resting?.cancel()
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let self, !Task.isCancelled, self.done != self.draft { await self.follow(self.draft) }
            self?.worker = nil
        }
    }

    private func follow(_ now: Draft) async {
        do {
            var options = now.options
            options.isDraft = true
            let plan = try await editor.plan(line, text: now.text, options: options)
            let isChange = Self.isChange(now, of: line)
            let backdrop = await backdrop(for: plan, now)
            if plan.canApply || !plan.refusedLetters.isEmpty || !isChange {
                let sketch = isChange ? await sketch(plan, on: backdrop, now) : nil
                // Without a sketch, the last picture stays until the next one is ready.
                show(plan, now, sketch ?? (isChange ? picture : nil))
                // Nothing was sketched on a page that isn't on the screen, or one that can't be drawn without the line.
                if isChange, sketch == nil, !plan.canApply { refuse(plan, now, await plain(backdrop)) }
            } else {
                refuse(plan, now, await plain(backdrop))
            }
            guard plan.canApply, isChange else { return settled(now) }

            if !isHurried {
                let pause = min(max(0.15, checkTime * 0.8), 1.5)
                let rest = Task { try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
                resting = rest
                _ = try? await rest.value
            }
            guard now == draft, !Task.isCancelled else { return }
            let start = Date()
            let checked = try await editor.check(plan)
            checkTime = -start.timeIntervalSinceNow
            guard now == draft, phase != .closed else { return }
            guard checked.canApply else {
                refuse(checked, now, await plain(backdrop))
                return settled(now)
            }
            if let part = part(for: checked, now), let image = try? await editor.picture(of: checked, part: part) {
                let picture = Picture(image: await develop(image), part: part, kind: .checked)
                guard now == draft else { return }
                show(checked, now, picture)
            } else {
                self.plan = checked
            }
            settled(now)
        } catch is CancellationError {
        } catch EngineError.outOfDate {
            let old = line
            await findLine()
            if line == old { fail(EngineError.outOfDate, now) }
        } catch {
            fail(error, now)
        }
    }

    private func settled(_ now: Draft) {
        done = now
        if now == draft { isSettled = true }
    }

    private func fail(_ error: Error, _ now: Draft) {
        plan = nil
        problem = error.localizedDescription
        standIn = now.text
        picture = nil
        settled(now)
    }

    private func show(_ plan: EditPlan, _ now: Draft, _ picture: Picture?) {
        guard phase != .closed else { return }
        self.plan = plan
        layout = LineLayout(text: now.text, plan: plan) ?? layout
        standIn = nil
        self.picture = picture
        if !plan.candidates.isEmpty { candidates = plan.candidates } else if plan.step < .matched { candidates = [] }
    }

    private func refuse(_ plan: EditPlan, _ now: Draft, _ picture: Picture?) {
        guard phase != .closed else { return }
        self.plan = plan
        layout = LineLayout(text: now.text, plan: plan)
        standIn = now.text
        self.picture = picture
    }

    private func findLine() async {
        let wanted = LineDraft(line: line, text: "", options: EditOptions())
        guard let found = (try? await editor.page(line.page))?.lines, let fresh = wanted.find(in: found) else { return }
        line = fresh
        backdrop = nil
        draft.revision = fresh.revision
    }

    // MARK: Pictures

    private func part(for plan: EditPlan, _ now: Draft) -> PagePart? {
        guard now.pageWidth > 0 else { return nil }
        let size = max(line.fontSize, now.options.size ?? 0)
        let area = LineCamera.strip(around: [line.bounds, plan.newBounds], fontSize: size, angle: line.angle, page: pageSize)
        return PagePart(area: area, of: pageSize, pageWidth: now.pageWidth)
    }

    /// Drawn once, and again only if the line needs more room than it covers.
    private func backdrop(for plan: EditPlan, _ now: Draft) async -> LineBackdrop? {
        guard let part = part(for: plan, now) else { return nil }
        if let backdrop, backdrop.part.pageWidth == part.pageWidth, backdrop.part.area.insetBy(dx: -0.001, dy: -0.001).contains(part.area) { return backdrop }
        backdrop = try? await editor.backdrop(for: line, part: part)
        return backdrop
    }

    private func sketch(_ plan: EditPlan, on backdrop: LineBackdrop?, _ now: Draft) async -> Picture? {
        guard let backdrop, !plan.places.isEmpty, let image = try? await editor.sketch(plan, on: backdrop) else { return nil }
        return Picture(image: await develop(image), part: backdrop.part, kind: .sketch)
    }

    private func plain(_ backdrop: LineBackdrop?) async -> Picture? {
        guard let backdrop, let image = backdrop.pixels.makeImage() else { return nil }
        return Picture(image: await develop(image), part: backdrop.part, kind: .backdrop)
    }
}
