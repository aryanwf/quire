import SwiftUI

extension Marking {
    /// Puts the sign of a note where the finger is, and opens it.
    func addNote(at point: CGPoint, onPage page: Int, text: String? = nil) {
        let size = pageSizes[page], sign = Mark.noteSize
        let corner = CGPoint(
            x: min(max(point.x - sign.width / 2, 0), max(size.width - sign.width, 0)), y: min(max(point.y - sign.height / 2, 0), max(size.height - sign.height, 0))
        )
        let mark = Mark(id: Mark.newID(), kind: .note, points: [corner], color: settings[.note].color, text: text, modified: .wholeSecond)
        guard add(.add(mark, page: page)) else { return }
        Haptics.impact()
        open(PageMark(new: mark), onPage: page, isNew: true)
    }

    func open(_ found: PageMark, onPage page: Int, isNew: Bool = false) {
        closeNote()
        select(nil)
        timer?.cancel()
        let text = found.mark.text ?? ""
        noteText = text
        placeNote(found, onPage: page)
        let note = OpenNote(
            page: page, mark: found.mark, isNew: isNew, canWrite: canMark && found.abilities.contains(.write), canDelete: canMark && found.abilities.contains(.delete),
            replyCount: found.replyCount, entry: isNew ? draft?.entries.last?.number : nil, kept: text
        )
        // One that has words is read first. Touching them brings the keyboard.
        isNoteFocused = note.canWrite && text.isEmpty
        withAppAnimation { self.note = note }
    }

    /// Where the paper goes, in the screen's points.
    func placeNote(_ found: PageMark? = nil, onPage page: Int? = nil) {
        guard let canvas, let page = page ?? note?.page, let box = found?.bounds ?? note.map({ note in marks(onPage: page).first { $0.id == note.mark.id }?.bounds ?? .null }), !box.isNull else { return }
        let place = canvas.place(CGPoint(x: box.midX, y: box.midY), onPage: page)
        if place != notePlace { notePlace = place }
    }

    /// Called for every letter. The words are on the disk a second later.
    func noteTyped() {
        typing?.cancel()
        typing = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { keepNote() }
        }
    }

    /// Puts the words so far into the draft. Together with the note itself they are one step for undo.
    func keepNote() {
        typing?.cancel()
        guard var note, note.canWrite, noteText != note.kept else { return }
        let text = noteText, isEmpty = text.allSatisfy(\.isWhitespace)
        var mark = note.mark
        mark.text = isEmpty ? nil : text
        mark.modified = .wholeSecond
        // The change that has the words so far gives way, unless it is in the file already.
        var base = note.mark
        if takeBack(note.entry) {
            if note.isNew {
                add(.add(mark, page: note.page))
                note.entry = draft?.entries.last?.number
                note.kept = text
                self.note = note
                return
            }
        } else if note.entry != nil || note.isNew {
            base = marks(onPage: note.page).first { $0.id == note.mark.id }?.mark ?? base
        }
        if let change = MarkChange.change(base, to: mark, page: note.page) {
            add(change)
            note.entry = draft?.entries.last?.number
        } else {
            note.entry = nil
            reconsider()
            show(page: note.page)
        }
        note.kept = text
        self.note = note
    }

    /// Undoes the last change if it is this one, so that another one can take its place.
    @discardableResult
    private func takeBack(_ entry: Int?) -> Bool {
        guard let entry, storing == nil, draft?.made.last?.number == entry else { return false }
        mutate(isFinal: false) { _ = $0.undo() }
        return true
    }

    /// A tap beside it means that it is done. A note without words is taken away again.
    func closeNote() {
        guard note != nil else { return }
        keepNote()
        guard let note else { return }
        withAppAnimation { self.note = nil }
        defer { storeSoon() }
        guard note.canWrite, note.mark.kind == .note, noteText.allSatisfy(\.isWhitespace) else { return }
        if note.isNew, let entry = note.entry, storing == nil, draft?.made.last?.number == entry {
            mutate { $0.giveUp(entry) }
            return show(page: note.page)
        }
        takeBack(note.entry)
        defer { reconsider() }
        guard let now = marks(onPage: note.page).first(where: { $0.id == note.mark.id }) else { return }
        add(.remove(now.mark, page: note.page))
    }

    func deleteNote() {
        guard let note else { return }
        typing?.cancel()
        withAppAnimation { self.note = nil }
        takeBack(note.entry)
        reconsider()
        show(page: note.page)
        if let found = marks(onPage: note.page).first(where: { $0.id == note.mark.id }) { delete(found, onPage: note.page) } else { announce("Deleted") }
        storeSoon()
    }

    /// "Maren, 2 answers"
    var noteHead: String? {
        guard let note else { return nil }
        let answers = note.replyCount == 0 ? nil : note.replyCount == 1 ? "1 answer" : "\(note.replyCount) answers"
        let parts = [note.mark.author, answers].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}
