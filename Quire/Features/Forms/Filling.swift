import SwiftUI

/// Filling in the form of one open document, in Read and in Sign: the field that is being typed in, the values on their way to
/// the file, and what there is to ask or to tell.
///
/// The next field can be typed in while the last one is being stored. Until the page shows a new value, `FieldOverlay` does.
@MainActor
@Observable
final class Filling {
    /// The keyboard is up for this field.
    struct Open: Equatable {
        let field: FormField
        var text: String
        /// false for a list, whose entries are in a menu. The keyboard stays for the field after it.
        let isText: Bool
        /// Something was typed, so there is something to store.
        var isTouched = false
    }

    struct Problem: Identifiable, Equatable {
        enum Kind: Equatable {
            /// A font lacks letters of a value that is waiting.
            case letters([FontCandidate])
            /// The value can't be stored as it is.
            case refused
            /// Storing failed, and can be tried again.
            case failed
            case signature
            case lost(FieldDraft)
            case told
        }

        let id = UUID()
        let text: String
        let kind: Kind
        /// Of the value that waits for the answer.
        var item: Int?

        static func == (first: Problem, second: Problem) -> Bool { first.id == second.id }
    }

    /// Why the open field can't be left like this.
    struct Obstacle: Equatable {
        let text: String
        var candidates: [FontCandidate] = []
        /// Another font would help.
        var needsFont = false
    }

    private enum Step {
        case type(FormField, String?)
        case choose(FormField)
        case turn(FormField, Bool)
    }

    let filler: (any FormFiller)?
    let copy: WorkingCopy
    let marking: Marking
    let fonts = FieldFonts()
    private let saver: FormSaver?
    private let drafts: FormDraftStore
    private let writer: FormDraftWriter

    /// nil until it was read, which is after the first page was drawn.
    private(set) var form: DocumentForm?
    private(set) var names: [Int: String] = [:]
    private(set) var open: Open?
    private(set) var waiting = WaitingFields()
    private(set) var problems: [Problem] = []
    private(set) var obstacle: Obstacle?
    /// About the open field. Nothing that stops anyone.
    private(set) var note: String?
    private(set) var callout: LineEditing.Callout?
    /// The author forbids filling it in. The owner password lifts that.
    private(set) var isRestricted = false
    /// Something else has to wait until the fields are stored, and that takes a moment.
    private(set) var isWaiting = false
    /// Since the document was opened. From then on there is an Undo while reading, too.
    private(set) var hasFilled = false
    /// The font picked for missing letters, for the whole form.
    private(set) var match: FontFace?
    /// Set to have the keyboard come back, for example after a sheet.
    var wantsKeyboard = false

    // Told by the reader.
    var mode = ReaderMode.read {
        didSet {
            guard mode != oldValue else { return }
            callout = nil
            // Nothing was typed yet, and here nothing could be.
            if afterConsent != nil, !isTypingAllowed { answer(false) }
        }
    }
    var areControlsVisible = true
    var isNight = false

    @ObservationIgnored weak var canvas: PageCanvasView?
    @ObservationIgnored weak var overlay: FieldOverlay?
    /// A value is in the file now. Its text, lines and pages are the same.
    @ObservationIgnored var onChange: (() -> Void)?
    /// Letters that are still being put together, as in Japanese, are taken as they are.
    @ObservationIgnored var completeInput: (() -> Void)?

    @ObservationIgnored private let gate: WriteGate
    @ObservationIgnored private let onStored: () -> Void
    @ObservationIgnored private var beginning: Task<Void, Never>?
    @ObservationIgnored private var storing: Task<Void, Never>?
    @ObservationIgnored private var examining: Task<Void, Never>?
    @ObservationIgnored private var keeps: [Int: Task<FieldDraft, any Error>] = [:]
    @ObservationIgnored private var named: Set<Int> = []
    @ObservationIgnored private var consent: EditConsent = []
    /// What the question about the signature is holding up.
    @ObservationIgnored private var afterConsent: Step?
    @ObservationIgnored private var saidTooLong: Set<Int> = []
    /// The text that `obstacle` is about.
    @ObservationIgnored private var judged = ""
    @ObservationIgnored private var reads = 0
    /// Of `form`. Asked for with every letter, and a form can have thousands of fields.
    @ObservationIgnored private var order: FieldOrder?
    @ObservationIgnored private var resuming: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var observer: (any NSObjectProtocol)?

    init(document: any OpenDocument, copy: WorkingCopy, gate: WriteGate, marking: Marking, onStored: @escaping () -> Void) {
        filler = document.formFiller
        saver = FormSaver(document: document, copy: copy)
        self.copy = copy
        self.gate = gate
        self.marking = marking
        self.onStored = onStored
        drafts = FormDraftStore(copy: copy)
        writer = FormDraftWriter(store: drafts)
        writer.onResult = { [weak self] failure in
            Task { @MainActor in self?.letterKept(failure) }
        }
        observer = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            // Every letter is on its way already. The app may not come back, so this waits for the last one.
            MainActor.assumeIsolated { self?.writer.flush() }
        }
    }

    // MARK: The form

    /// The form was looked for, whatever came of it.
    private(set) var isReady = false
    /// Without any, nothing about forms appears anywhere.
    var hasFields: Bool { form?.info.isFillingAllowed == true }
    var isTypingAllowed: Bool { mode == .read || mode == .sign }
    /// The keyboard is up, and takes the place of the controls.
    var holdsKeyboard: Bool { open != nil }
    var problem: Problem? { problems.first }
    /// Something to say or to ask, which has to be seen in every mode.
    var needsAttention: Bool { problem != nil || isWaiting }
    var hasWaiting: Bool { !waiting.unstored.isEmpty }
    /// Fields are tinted as long as the controls are there.
    var isTinted: Bool { hasFields && isTypingAllowed && (areControlsVisible || mode == .sign || holdsKeyboard) }

    func fields(onPage page: Int) -> [FormField] { form?.page(page).fields ?? [] }
    /// As the file has it now. Whoever keeps a field for a while, such as an open menu, asks with this one.
    func current(_ field: FormField) -> FormField { form?.current(field) ?? field }
    func name(of field: FormField) -> String { names[field.id] ?? FieldNames.name(of: field) ?? FieldWords.type(of: field) }

    /// Right after the first page is on the screen, so that a form with thousands of fields never delays it.
    func begin() async {
        if let beginning { return await beginning.value }
        let task = Task {
            if filler != nil { await read() }
            isReady = true
            guard let info = form?.info, !isClosed else { return }
            if info.kind == .onlyAdobe { tell([.onlyForAdobe]) }
            if !info.isFillingAllowed, info.kind != .none { isRestricted = (try? await marking.editing.editor?.state().isEditingAllowed) == false }
            if info.isFillingAllowed { await fonts.prepare(Set(form?.fields.filter { !$0.kind.isSwitch }.map(\.fontName) ?? [])) }
        }
        beginning = task
        await task.value
    }

    private func read() async {
        reads += 1
        let read = reads
        guard let found = try? await filler?.form(), read == reads, !isClosed else { return }
        order = nil
        form = found
    }

    /// Needs the words on the page, so it is done for pages that are looked at.
    func findNames(onPages pages: [Int]) {
        guard hasFields || mode == .sign else { return }
        for page in pages where !named.contains(page) && !fields(onPage: page).isEmpty { Task { await findNames(onPage: page) } }
    }

    private func findNames(onPage page: Int) async {
        guard named.insert(page).inserted else { return }
        guard let found = try? await filler?.fieldNames(onPage: page) else {
            named.remove(page)
            return
        }
        names.merge(found) { $1 }
    }

    /// A line was edited, or a step through the history was made.
    func documentChanged() {
        for item in waiting.items where item.state == .stored { waiting.remove(item.id) }
        // In a document that was just opened the form is read later.
        if form != nil { Task { await read() } }
    }

    // MARK: A tap

    func field(onPage page: Int, at point: CGPoint) -> FormField? {
        guard isTypingAllowed, let form, form.info.kind != .none else { return nil }
        return FieldOrder.field(at: point, in: form.page(page).fields, scale: Double(canvas?.pointSize(onPage: page) ?? 1))
    }

    /// Whether a tap here does something with the form.
    func takes(page: Int, at point: CGPoint) -> Bool { action(onPage: page, at: point) != .none }

    private func action(onPage page: Int, at point: CGPoint) -> FieldTap { field(onPage: page, at: point).map(action) ?? .none }

    private func action(on field: FormField) -> FieldTap {
        let field = current(field)
        return FieldTap(on: field, in: form?.info ?? FormInfo(kind: .none, isFillingAllowed: false, hasScripts: false, message: ""), isSigning: mode == .sign, isOn: waiting.isOn(field))
    }

    /// In the page's points. false if the tap isn't for a field. `sign` puts a signature into one.
    func tapped(page: Int, at point: CGPoint, sign: ((FormField) -> Void)? = nil) -> Bool {
        dismissCallout()
        let action = action(onPage: page, at: point)
        perform(action, at: canvas?.place(point, onPage: page) ?? .zero, page: page, sign: sign)
        return action != .none
    }

    /// From VoiceOver.
    func activate(_ field: FormField, sign: ((FormField) -> Void)? = nil) {
        perform(action(on: field), at: canvas?.place(CGPoint(x: field.area.midX, y: field.area.midY), onPage: field.page) ?? .zero, page: field.page, sign: sign)
    }

    private func perform(_ action: FieldTap, at place: CGPoint, page: Int, sign: ((FormField) -> Void)?) {
        switch action {
        case .type(let field): begin(.type(field, nil))
        case .choose(let field): begin(.choose(field))
        case .turn(let field, let isOn): if waiting.isOn(field) != isOn { begin(.turn(field, isOn)) }
        case .sign(let field): sign?(field)
        case .explain(let sentence):
            withAppAnimation { callout = LineEditing.Callout(text: sentence, page: page, point: place) }
            announce(sentence)
        case .none: break
        }
    }

    func dismissCallout() {
        if callout != nil { withAppAnimation { callout = nil } }
    }

    /// Beside the open field. Boxes are ticked while the keyboard stays; free paper means that it is done.
    func tappedBeside(page: Int, at point: CGPoint) {
        let action = action(onPage: page, at: point)
        switch action {
        case .turn(let field, let isOn): if waiting.isOn(field) != isOn { begin(.turn(field, isOn)) }
        case .type(let field) where field.id != open?.field.id: if canLeave() { begin(.type(field, nil)) }
        case .choose(let field): if open?.isText == false || canLeave() { begin(.choose(field)) }
        case .type: break
        default: finish()
        }
    }

    /// A signature that would break is asked about before anything is typed.
    private func begin(_ step: Step) {
        let field: FormField
        switch step {
        case .type(let found, _), .choose(let found), .turn(let found, _): field = found
        }
        guard !field.traits.contains(.locked) || isBreakingAllowed else {
            leaveOpen()
            afterConsent = step
            return ask()
        }
        switch step {
        case .type(let field, let text): type(in: field, text: text)
        case .choose(let field): choose(in: field, isStop: open != nil)
        case .turn(let field, let isOn):
            Haptics.selection()
            enqueue(.isOn(isOn), for: field)
            announce(FieldWords.value(of: field, typed: .isOn(isOn)))
        }
    }

    // MARK: Typing

    private func type(in field: FormField, text: String?) {
        leaveOpen()
        marking.select(nil)
        let field = current(field)
        open = Open(field: field, text: text ?? waiting.text(of: field), isText: true, isTouched: text != nil)
        Task { await findNames(onPage: field.page) }
        if text != nil { examine() }
    }

    /// The menu of a drop-down. As a stop on the way of Next, it also takes the place of the field before it.
    private func choose(in field: FormField, isStop: Bool) {
        let field = current(field)
        if isStop {
            leaveOpen()
            open = Open(field: field, text: waiting.text(of: field), isText: false)
            Task { await findNames(onPage: field.page) }
        }
        overlay?.showMenu(for: field)
    }

    /// For "Other…".
    func typeOwn(in field: FormField) { type(in: field, text: nil) }

    func choose(_ options: [Int], in field: FormField) {
        Haptics.selection()
        enqueue(.options(options), for: field)
        if open?.field.id == field.id { open?.text = waiting.text(of: field) }
        announce(FieldWords.value(of: field, typed: .options(options)))
    }

    /// Called for every letter.
    func typed(_ text: String) {
        guard var now = open, now.isText, text != now.text else { return }
        now.text = text
        now.isTouched = true
        open = now
        note = nil
        writer.type(.text(text), in: now.field, match: match?.id)
        examine()
    }

    /// More was typed or pasted than the field holds.
    func wasFull() {
        guard let most = open?.field.maxLength else { return }
        Haptics.warning()
        let sentence = most == 1 ? "There is room for one letter." : "There is room for \(most) letters."
        if note != sentence { announce(sentence) }
        note = sentence
    }

    private func letterKept(_ failure: String?) {
        let sentence = "This iPhone has no room to keep what you type. It is lost if the app ends now."
        if let failure {
            if open != nil { note = "\(sentence) (\(failure))" }
        } else if note?.hasPrefix(sentence) == true {
            note = nil
        }
    }

    /// In a pause of the typing: which letters are missing, and whether all of it shows.
    private func examine() {
        examining?.cancel()
        guard let now = open, now.isText, let filler else { return }
        let match = match
        examining = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            do {
                // Another field that was stored in the meantime has made this one out of date.
                guard let field = try await filler.form().current(now.field) else { return }
                let plan = try await filler.plan([FieldChange(field: field, value: .text(now.text))], match: match)
                if !Task.isCancelled, open?.field.id == now.field.id, open?.text == now.text { judge(plan) }
            } catch EngineError.refused(let sentence) {
                if !Task.isCancelled, open?.text == now.text { show(Obstacle(text: sentence)) }
            } catch {}
        }
    }

    private func judge(_ plan: FillPlan) {
        show(Self.obstacle(in: plan))
        let isTooLong = plan.consequences.contains(.tooLong)
        if isTooLong, let id = open?.field.id, saidTooLong.insert(id).inserted { announce(FillWords.tooLong) }
        if isTooLong { note = FillWords.tooLong } else if note == FillWords.tooLong { note = nil }
    }

    private func show(_ next: Obstacle?) {
        judged = open?.text ?? ""
        guard next != obstacle else { return }
        if let next, next.text != obstacle?.text {
            Haptics.warning()
            announce(next.text)
        }
        obstacle = next
    }

    private static func obstacle(in plan: FillPlan) -> Obstacle? {
        let refused = plan.refusedLetters
        if let letter = refused.first {
            if let hopeless = refused.first(where: \.isUnsupported) {
                return Obstacle(text: hopeless.explanation.isEmpty ? FillWords.missing([hopeless.text]) : hopeless.explanation)
            }
            return Obstacle(text: FillWords.missing(letter.text.isEmpty ? [] : refused.map(\.text)), candidates: plan.candidates.filter(\.isAllowed), needsFont: true)
        }
        return plan.canApply || !plan.requiredConsent.isEmpty ? nil : Obstacle(text: plan.message)
    }

    // MARK: The bar

    var canGoBack: Bool { stop(forward: false) != nil }
    var canGoOn: Bool { stop(forward: true) != nil }

    private func stop(forward: Bool) -> FormField? {
        guard let open, let form else { return nil }
        let way = order ?? FieldOrder(form)
        order = way
        return way.typed(from: open.field, forward: forward)
    }

    /// Letters that can't be stored keep the field open, as long as that is known.
    private func canLeave() -> Bool {
        completeInput?()
        // One that was corrected since is looked at again when it is stored.
        guard let open, open.isText, open.isTouched, open.text == judged, let obstacle else { return true }
        Haptics.warning()
        announce(obstacle.text)
        return false
    }

    /// Previous and Next. The keyboard stays, and the field before is stored in the background.
    func go(forward: Bool) {
        guard let next = stop(forward: forward) else { return finish() }
        guard canLeave() else { return }
        begin(next.kind.isChoice ? .choose(next) : .type(next, nil))
    }

    func finish() {
        guard open != nil, canLeave() else { return }
        leaveOpen()
    }

    /// The way out of a value that can't be stored.
    func putBack() {
        guard var now = open else { return }
        completeInput?()
        examining?.cancel()
        now.text = current(now.field).value
        // Stored like any other, which also ends what was kept of it.
        now.isTouched = true
        open = now
        obstacle = nil
        note = nil
        writer.type(.text(now.text), in: now.field, match: nil)
    }

    private func leaveOpen() {
        guard let now = open else { return }
        completeInput?()
        examining?.cancel()
        let last = open ?? now
        open = nil
        obstacle = nil
        note = nil
        wantsKeyboard = false
        if last.isText, last.isTouched { enqueue(.text(last.text), for: last.field) }
    }

    // MARK: Fonts

    func choose(_ face: FontFace?) {
        match = face
        Haptics.selection()
        if let now = open, now.isText {
            writer.type(.text(now.text), in: now.field, match: face?.id)
            examine()
        }
        tryAgain()
    }

    /// For letters that the form's font lacks.
    func importFont(copyAt url: URL) {
        Task {
            switch await FontImporter.shared.import(copyAt: url) {
            case .added(let faces, let sentence):
                await fonts.prepare(Set(form?.fields.map(\.fontName) ?? []))
                // The form's own font is found by its name. Any other one is offered as a match.
                examine()
                tryAgain()
                if let sentence { tell(sentence) } else if let face = faces.first, open == nil, problems.isEmpty { tell("\(face.fullName) was added.") }
            case .failed(let reason): tell(reason)
            }
        }
    }

    // MARK: Storing

    /// On the page at once, on the disk a moment later, and then in the file, one after the other.
    private func enqueue(_ value: FieldValue, for field: FormField, resuming draft: FieldDraft? = nil) {
        let before = Set(waiting.items.map(\.id)), id = waiting.add(value, for: field)
        keeps[id] = draft.map { draft in Task { draft } } ?? writer.keep(value, in: field, match: match?.id)
        forget(before.subtracting(waiting.items.map(\.id)))
        hasFilled = true
        storeNext()
    }

    private func forget(_ items: Set<Int>) {
        for id in items { keeps[id] = nil }
        problems.removeAll { $0.item.map(items.contains) == true }
    }

    private var isBreakingAllowed: Bool { consent.contains(.breakSignature) || marking.isBreakingAllowed }
    private var isAsking: Bool { problems.contains { $0.kind == .signature } }

    private func storeNext() {
        guard storing == nil, !isClosed, waiting.next != nil, !isAsking else { return }
        storing = Task {
            let time = BackgroundTime("Store the fields")
            while !isClosed, !isAsking, let item = waiting.next { await store(item) }
            storing = nil
            time.end()
        }
    }

    private func store(_ item: WaitingFields.Item) async {
        guard let saver, let keep = keeps[item.id] else { return waiting.remove(item.id) }
        waiting.set(item.id, to: .storing)
        do {
            let draft = try await keep.value
            // Marks and fields go into the file in the order in which they were made.
            while marking.isHandDown, !isClosed { try await Task.sleep(for: .milliseconds(50)) }
            guard await marking.flush(includingUndone: true, afterFields: false) else {
                return hold(item, marking.problem ?? "First the marks on this document have to be stored.", .failed)
            }
            await findNames(onPage: item.field.page)
            guard !isClosed else { return waiting.set(item.id, to: .waiting) }
            let accepted: EditConsent = isBreakingAllowed ? .breakSignature : [], names = names
            let outcome = try await gate.run(copy.id) { [onStored] in
                let outcome = try await saver.store(draft, accepting: accepted, names: names)
                if case .stored = outcome { onStored() }
                return outcome
            }
            switch outcome {
            case .stored(let receipt): await stored(item, receipt)
            case .question(let plan): question(about: item, plan)
            case .noField:
                waiting.remove(item.id)
                keeps[item.id] = nil
                add(Problem(text: FillWords.lost(draft), kind: .lost(draft)))
            }
        } catch {
            hold(item, error.localizedDescription, .failed)
        }
    }

    private func stored(_ item: WaitingFields.Item, _ receipt: FillReceipt) async {
        keeps[item.id] = nil
        if isClosed { return waiting.remove(item.id) }
        waiting.set(item.id, to: .stored)
        await read()
        // A mark that was picked up while this was being stored isn't taken out of the hand.
        while marking.isHandDown, !isClosed { try? await Task.sleep(for: .milliseconds(50)) }
        guard !isClosed else { return }
        marking.editing.readSteps()
        marking.documentChanged(keepsSelection: true)
        onChange?()
        // What the overlay shows gives way in the moment in which the page shows the same.
        let pages = Set(form?.fields.filter { $0.number == item.field.number }.map(\.page) ?? [item.field.page])
        if let canvas {
            var left = pages.count
            for page in pages {
                canvas.redraw(page: page) { [weak self] in
                    left -= 1
                    if left == 0 { self?.isOnPage(item.id) }
                }
            }
        } else {
            waiting.remove(item.id)
        }
        let isOther = open?.field.id != item.field.id
        if receipt.consequences.contains(.tooLong), isOther, saidTooLong.insert(item.field.id).inserted {
            tell(FillWords.about(name(of: item.field), FillWords.tooLong))
        }
        if receipt.consequences.contains(.fontChanged), match == nil { tell(FillWords.about(name(of: item.field), receipt.message)) }
        tell(receipt.consequences.notices)
    }

    private func isOnPage(_ id: Int) {
        waiting.remove(id)
        overlay?.update()
    }

    private func question(about item: WaitingFields.Item, _ plan: FillPlan) {
        if plan.canApply, !plan.requiredConsent.isEmpty {
            waiting.set(item.id, to: .held)
            return ask()
        }
        let found = Self.obstacle(in: plan) ?? Obstacle(text: plan.message)
        hold(item, FillWords.about(name(of: item.field), found.text), found.needsFont ? .letters(found.candidates) : .refused)
    }

    private func hold(_ item: WaitingFields.Item, _ sentence: String, _ kind: Problem.Kind) {
        // Then `close` stores it.
        guard !isClosed else { return waiting.set(item.id, to: .waiting) }
        waiting.set(item.id, to: .held)
        add(Problem(text: sentence, kind: kind, item: item.id))
    }

    // MARK: Problems

    private func add(_ problem: Problem) {
        // The same once is enough, for example if nothing can be stored.
        guard !problems.contains(where: { $0.text == problem.text }) else { return }
        withAppAnimation { problems.append(problem) }
        if problem.kind != .told { Haptics.warning() }
        announce(problem.text)
    }

    private func tell(_ sentence: String) { add(Problem(text: sentence, kind: .told)) }

    /// Of the page tools, for someone who went on to another mode meanwhile.
    func tell(_ notices: Set<FormNotice>) { FormNotices(copy: copy).take(notices).forEach { tell($0) } }

    private func ask() { add(Problem(text: FillWords.signatureQuestion, kind: .signature)) }

    func close(_ problem: Problem) { withAppAnimation { problems.removeAll { $0 == problem } } }

    /// Once, and then not again as long as the document is open.
    func answer(_ isAccepted: Bool) {
        problems.removeAll { $0.kind == .signature }
        let step = afterConsent
        afterConsent = nil
        guard isAccepted else {
            for item in waiting.held { giveUp(item.id) }
            if case .type(let field, _?)? = step { dropDraft(of: field) }
            return
        }
        consent.insert(.breakSignature)
        tryAgain()
        if let step { begin(step) }
    }

    /// Everything that waits for an answer gets another chance, with the font that is chosen now.
    func tryAgain() {
        for item in waiting.held { keeps[item.id] = writer.keep(item.value, in: item.field, match: match?.id) }
        waiting.retry()
        problems.removeAll { $0.item != nil }
        storeNext()
    }

    /// Opens the field of a value that couldn't be stored, with that value in it.
    func goToField(of problem: Problem) {
        guard let item = problem.item.flatMap(waiting.item) else { return close(problem) }
        let text = waiting.text(of: item.field)
        waiting.remove(item.id)
        forget([item.id])
        begin(item.field.kind == .text || item.field.traits.contains(.customText) ? .type(item.field, text) : .choose(item.field))
    }

    /// The field stays as it was.
    func takeBack(_ problem: Problem) {
        if let id = problem.item { giveUp(id) }
        close(problem)
        storeNext()
    }

    private func giveUp(_ id: Int) {
        let keep = keeps[id]
        waiting.remove(id)
        forget([id])
        Task { [writer] in if let draft = try? await keep?.value { writer.remove(draft) } }
    }

    private func dropDraft(of field: FormField) {
        let store = drafts
        Task.detached { for draft in (try? store.list()) ?? [] where draft.name == field.name && draft.isTyping { try? store.remove(draft) } }
    }

    func copyLost(_ problem: Problem) {
        guard case .lost(let draft) = problem.kind else { return }
        UIPasteboard.general.string = FillWords.text(of: draft)
        announce("Copied")
        dismissLost(problem)
    }

    func dismissLost(_ problem: Problem) {
        if case .lost(let draft) = problem.kind { writer.remove(draft) }
        close(problem)
    }

    // MARK: Before something else

    /// For marks, whose place in the history is after what was filled in before them. The open field stays open.
    func settle() async { await storing?.value }

    /// For everything that changes or reads the file in another way. nil if all values are in it, otherwise the reason not to go
    /// ahead, as a sentence.
    func storeAll() async -> String? {
        await resume(mayOpen: false)
        leaveOpen()
        storeNext()
        await settle()
        return hasWaiting ? FillWords.first : nil
    }

    /// `go` runs at once if there is nothing to wait for, and not at all if something can't be stored: then the dock says why.
    func storeFirst(_ go: @escaping @MainActor () -> Void) {
        guard open != nil || hasWaiting || storing != nil else { return go() }
        let slow = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { isWaiting = true }
        }
        Task {
            let reason = await storeAll()
            slow.cancel()
            isWaiting = false
            guard let reason else { return go() }
            Haptics.warning()
            if problems.isEmpty { tell(reason) } else { announce(reason) }
        }
    }

    // MARK: After the app ended

    /// Looks for values that an earlier run left. They are stored, and the field that was being typed in is open again.
    func resume(mayOpen: Bool = true) async {
        if let resuming { return await resuming.value }
        guard !isClosed, filler != nil else { return }
        let task = Task { await lookForLeftovers(mayOpen: mayOpen) }
        resuming = task
        await task.value
    }

    private func lookForLeftovers(mayOpen: Bool) async {
        guard drafts.exists else { return }
        await begin()
        let store = drafts
        guard let form, let left = try? await Task.detached(operation: { try store.resume(in: form) }).value, !isClosed else { return }
        for draft in left.lost { add(Problem(text: FillWords.lost(draft), kind: .lost(draft))) }
        if let id = left.found.last(where: { $0.draft.match != nil })?.draft.match { match = await filler?.font(withID: id) }
        // The document could be used before this was read, so some of it can be from now. That goes its own way already.
        let found = left.found.filter { item in
            !waiting.items.contains { $0.field.number == item.field.number } && !(open?.isTouched == true && open?.field.number == item.field.number)
        }
        for (index, item) in found.enumerated() {
            if mayOpen, isTypingAllowed, open == nil || open?.field.id == item.field.id, index == found.count - 1, item.draft.isTyping, case .text(let text) = item.value {
                begin(.type(item.field, text))
                announce("Your unfinished field is open again")
            } else {
                enqueue(item.value, for: item.field, resuming: item.draft)
            }
        }
    }

    /// The same document was opened again, for example after an undo.
    func takeOver(from old: Filling) {
        match = old.match
        consent = old.consent
        hasFilled = old.hasFilled
        saidTooLong = old.saidTooLong
    }

    /// The reader closes. What isn't stored yet is stored all the same, before anyone can open the document again. What needs an
    /// answer is kept for the next time.
    func close() {
        guard !isClosed else { return }
        leaveOpen()
        isClosed = true
        examining?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        guard let saver, waiting.unstored.contains(where: { $0.state != .held }) else { return }
        let accepted: EditConsent = isBreakingAllowed ? .breakSignature : [], time = BackgroundTime("Store the fields")
        gate.start(copy.id) { [self] in
            defer { time.end() }
            for item in waiting.unstored where item.state != .held {
                guard let draft = try? await keeps[item.id]?.value, case .stored? = try? await saver.store(draft, accepting: accepted, names: names) else { continue }
                onStored()
            }
        }
    }

    private func announce(_ text: String) {
        if !text.isEmpty { UIAccessibility.post(notification: .announcement, argument: text) }
    }
}
