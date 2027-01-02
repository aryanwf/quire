import SwiftUI

/// The way of a change: to the draft in memory, to the draft on the disk, to the file. And back.
extension Marking {
    /// There is something to store.
    var hasPending: Bool { arriving != nil || !early.isEmpty || draft?.isEmpty == false }

    /// Something to say or to ask, which has to be seen in every mode.
    var needsAttention: Bool { question != nil || problem != nil }

    /// Pass false for `isFinal` if another change follows at once.
    func mutate(isFinal: Bool = true, _ change: @escaping @Sendable (inout MarkDraft) -> Void) {
        guard draft != nil else { return }
        change(&draft!)
        writer.change(change)
        updateSteps()
        if isFinal { reconsider() }
    }

    func updateSteps() {
        let now = draft?.steps(after: editing.steps) ?? editing.steps
        if now != steps { steps = now }
    }

    func draftWritten(_ failure: String?) {
        let sentence = "There is no room to keep this mark. It is lost if the app ends now."
        if let failure {
            problem = "\(sentence) (\(failure))"
        } else if problem?.hasPrefix(sentence) == true {
            problem = nil
        }
    }

    // MARK: Beginning

    /// Reads the changes that an earlier run left, or begins with none. After the document has changed in another way, too.
    func load() async {
        loads += 1
        let load = loads, drafts = MarkDraftStore(copy: copy), sizes = pageSizes
        ask(nil)
        if let found = try? await marker?.markPermissions(), load == loads { permissions = found }
        await writer.wait()
        let (found, note) = await Task.detached(priority: .userInitiated) { () -> (MarkDraft?, String?) in
            let found = drafts.load(pageSizes: sizes)
            return (found.draft ?? (try? drafts.begin()), found.note)
        }.value
        guard load == loads else { return }
        guard let found else { return problem = "This document's file can't be read, so marks can't be stored." }
        draft = found
        writer.begin(with: found)
        let waiting = early
        early = []
        for change in waiting {
            let size = pageSizes[change.page]
            mutate { _ = $0.add(change, pageSize: size) }
        }
        isBreakingAllowed = isBreakingAllowed || found.breaksSignature
        if isBreakingAllowed, !found.breaksSignature { mutate { $0.allowBreakingSignature() } }
        editing.readSteps()
        updateSteps()
        if !found.isEmpty {
            problem = Self.sentence(about: found.refused) ?? note
            for page in Set(found.entries.map(\.change.page)) { show(page: page) }
        } else if let note {
            problem = note
        }
        reconsider()
        // What was tried before, and perhaps ended the app, isn't tried again without being asked.
        hasNews = !waiting.isEmpty || (!found.isTried && !found.made.isEmpty)
        storeSoon()
    }

    static func sentence(about refused: [MarkDraft.Entry]) -> String? {
        guard let first = refused.first?.refusal else { return nil }
        return refused.count == 1 ? "This mark couldn't be stored. \(first)" : "\(refused.count) marks couldn't be stored. \(first)"
    }

    /// A line was edited, or a step through the history was made. The file is another one now. After a field was filled in, all
    /// marks are still there, so the selected one can stay selected.
    func documentChanged(keepsSelection: Bool = false) {
        let before = keepsSelection ? selected : nil
        loads += 1
        revision += 1
        draft = nil
        stored = [:]
        hidden = [:]
        absent = [:]
        stale = []
        images = images.filter { $0.value.frame == nil }
        words = [:]
        select(nil)
        problem = nil
        ask(nil)
        overlay?.drawAll()
        look(at: canvas?.shownPages ?? [])
        reloads += 1
        let number = reloads
        loading = Task {
            await load()
            if let before, reloads == number, !isClosed {
                await look(at: before.page)
                while looking.contains(before.page), !isClosed { try? await Task.sleep(for: .milliseconds(20)) }
                // Meanwhile someone can have touched something else, or gone elsewhere.
                if selected == nil, note == nil, scope == .all || scope == .stamps, marks(onPage: before.page).contains(where: { $0.id == before.id }) { select(before) }
            }
            if reloads == number { loading = nil }
        }
    }

    // MARK: Storing

    /// Two seconds after the last touch, unless a finger is on the page or a note is being written.
    func storeSoon() {
        timer?.cancel()
        guard hasNews, question == nil, !isClosed, storesByItself else { return }
        timer = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, !isHandDown, note == nil, question == nil, hasNews, !editing.isTyping else { return }
            await flush()
        }
    }

    /// Stores what is waiting. With `includingUndone` also what was taken back, as steps for redo: call it like that before the
    /// document changes in any other way. Returns false if something is left that could be stored: a question is open, or
    /// there is no room. What was refused stays on its page, and doesn't count.
    ///
    /// Fields call it without `afterFields`, because they would wait for themselves.
    @discardableResult
    func flush(includingUndone: Bool = false, retrying: Bool = false, afterFields: Bool = true) async -> Bool {
        keepNote()
        timer?.cancel()
        if afterFields { await fieldsFirst?() }
        while true {
            if let arriving {
                await arriving.value
            } else if let storing {
                _ = await storing.value
            } else if draft == nil, let loading {
                await loading.value
            } else {
                break
            }
        }
        if draft == nil, !early.isEmpty { await load() }
        guard hasPending else { return true }
        guard draft != nil else { return false }
        guard question == nil else { return false }
        let task = Task { () -> Bool in
            defer { storing = nil }
            return await store(includingUndone: includingUndone, retrying: retrying)
        }
        storing = task
        return await task.value
    }

    /// For everything that changes or reads the file in another way. nil if all marks are in it, apart from those that were refused
    /// before; otherwise the reason not to go ahead, as a sentence.
    func storeAll() async -> String? {
        if await flush(includingUndone: true) { return nil }
        if question != nil { return "First choose what happens to the mark that makes the digital signature invalid." }
        return problem ?? "First the marks on this document have to be stored."
    }

    private func store(includingUndone: Bool, retrying: Bool) async -> Bool {
        guard let marker, let editor = editing.editor else { return false }
        let saver = MarkSaver(marker: marker, editor: editor, copy: copy), time = BackgroundTime("Store the marks")
        defer { time.end() }
        var retrying = retrying, isReloaded = false
        hasNews = false
        while let batch = draft?.nextBatch(includingUndone: includingUndone, retrying: retrying) {
            retrying = false
            do {
                let (result, state) = try await gate.run(copy.id) { [onStored] in
                    let done = try await saver.store(batch)
                    if !done.result.stored.isEmpty { onStored() }
                    return done
                }
                await settle(batch, result, state)
            } catch EngineError.needsConsent {
                draft?.cancel(batch)
                showAgain()
                ask(MarkQuestion(entries: Set(batch.made.map(\.number))))
                return false
            } catch EngineError.outOfDate where !isReloaded {
                draft?.cancel(batch)
                isReloaded = true
                revision += 1
                stored = [:]
                await load()
                showAgain()
                guard question == nil else { return false }
            } catch {
                draft?.cancel(batch)
                showAgain()
                problem = error.localizedDescription
                announce(error.localizedDescription)
                return false
            }
        }
        return true
    }

    /// An attempt makes the marks and takes them back, and after that the engine shows everything that it had left out.
    private func showAgain() {
        stale.formUnion(hidden.filter { !$0.value.isEmpty }.keys)
        hidden = [:]
        showAll()
    }

    private func settle(_ batch: MarkBatch, _ result: StoredMarks, _ state: EditingState) async {
        let changes = batch.made.filter { result.stored.contains($0.number) }.map(\.change)
        var fresh: [Int: [PageMark]] = [:]
        for page in Set(changes.map(\.page)) { fresh[page] = try? await marker?.marks(onPage: page) }
        if result.breaksSignature { await readPermissions() }

        // From here on everything happens at once, so that the page never shows a mark twice or not at all.
        mutate { $0.settle(result) }
        editing.stepsChanged(to: HistorySteps(canUndo: state.canUndo, canRedo: state.canRedo))
        if let draft, draft.isEmpty {
            var next = MarkDraft(base: draft.base, order: draft.order)
            if isBreakingAllowed { next.allowBreakingSignature() }
            self.draft = next
            writer.begin(with: next)
        }
        for (page, marks) in fresh {
            let ids = changes.filter { $0.page == page }.reduce(into: Set<String>()) { $0.formUnion($1.ids) }
            stored[page] = marks
            absent[page, default: []].formUnion(ids)
            for id in ids { words[id] = nil }
        }
        for page in Set(changes.map(\.page)) where fresh[page] == nil { stored[page] = nil }
        for case .change(let id, let edit) in changes.flatMap(\.actions) where edit.color != nil || edit.width != nil || edit.strokes != nil { images[id] = nil }
        // The engine shows everything again after a change.
        stale.formUnion(fresh.keys)
        stale.formUnion(hidden.filter { !$0.value.isEmpty }.keys)
        hidden = [:]
        updateSteps()
        updateSelection()
        if let sentence = Self.sentence(about: draft?.refused ?? []) {
            problem = sentence
            announce(sentence)
        } else if result.repliesRemoved > 0 {
            problem = result.repliesRemoved == 1 ? "An answer by someone else went with the mark. Undo brings both back." : "\(result.repliesRemoved) answers by others went with the mark. Undo brings them back."
        } else {
            problem = nil
        }
        showAll()
        if !changes.isEmpty, !isClosed { onChange?() }
    }

    /// Before something that reads or changes the file. `go` runs at once if there is nothing to wait for, and not at all if the
    /// marks can't be stored: then the dock says why.
    func storeFirst(_ go: @escaping @MainActor () -> Void) {
        endTouch()
        closeNote()
        select(nil)
        guard hasPending || storing != nil || loading != nil || hidden.contains(where: { !$0.value.isEmpty }) else { return go() }
        let slow = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { isWaiting = true }
        }
        Task {
            let reason = await storeAll()
            slow.cancel()
            isWaiting = false
            if let reason {
                Haptics.warning()
                return announce(reason)
            }
            await showWhole()
            go()
        }
    }

    /// Other parts of the app draw the same pages, and they need all marks.
    private func showWhole() async {
        for (page, ids) in hidden where !ids.isEmpty && draft?.changed(onPage: page).isEmpty != false {
            try? await marker?.hide([], onPage: page)
            hidden[page] = []
            stale.insert(page)
        }
    }

    func tryAgain() {
        problem = nil
        Task { await flush(retrying: true) }
    }

    /// For marks that can't be stored: the only way to be rid of them.
    func removeRefused() {
        let refused = draft?.refused.map(\.number) ?? []
        giveUp(refused)
        announce("Removed")
    }

    // MARK: Undo and redo

    func undo() { travel([true]) }
    func redo() { travel([false]) }

    /// What isn't stored yet changes at once. Everything else is in the history that Edit and Pages share, and takes a moment.
    func travel(_ steps: [Bool]) {
        guard !steps.isEmpty else { return }
        endTouch()
        closeNote()
        select(nil)
        timer?.cancel()
        var steps = steps
        if !queue.isRunning, arriving == nil, hasFieldsWaiting?() != true { while let next = steps.first, stepInDraft(isBack: next) { steps.removeFirst() } }
        queue.add(steps) { [weak self] isBack in await self?.step(isBack: isBack) ?? false }
    }

    private func stepInDraft(isBack: Bool) -> Bool {
        guard case .made(let change)? = isBack ? draft?.undo() : draft?.redo() else { return false }
        writer.change { _ = isBack ? $0.undo() : $0.redo() }
        hasNews = true
        updateSteps()
        reconsider()
        show(page: change.page)
        Haptics.impact()
        announce(isBack ? "Undone" : "Redone")
        storeSoon()
        return true
    }

    private func step(isBack: Bool) async -> Bool {
        await prepare()
        while editing.isStoring { try? await Task.sleep(for: .milliseconds(20)) }
        await fieldsFirst?()
        await loading?.value
        await arriving?.value
        guard !isClosed else { return false }
        if stepInDraft(isBack: isBack) { return true }
        guard isBack ? steps.canUndo : steps.canRedo else { return true }
        if let reason = await storeAll() {
            Haptics.warning()
            announce(reason)
            return false
        }
        let (isDone, sentence) = await editing.travel(isBack: isBack)
        await loading?.value
        if let sentence { problem = sentence }
        updateSteps()
        return isDone
    }
}
