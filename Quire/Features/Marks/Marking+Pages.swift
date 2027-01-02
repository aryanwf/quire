import SwiftUI

/// What is on the pages. A mark is drawn in two ways: as part of the page's picture, which the engine makes from the file, or by
/// the overlay, if it is new, changed or in the hand. Whatever the picture lacks is drawn by the overlay until the next picture
/// is on the screen, so nothing flashes.
extension Marking {
    /// Of a page as it is now, from the lowest to the topmost.
    func marks(onPage page: Int) -> [PageMark] {
        let known = stored[page] ?? []
        var marks = known.map(\.mark)
        if let draft { marks = draft.marks(onPage: page, over: marks) }
        for change in early where change.page == page { change.apply(to: &marks) }
        let byID = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        return marks.map { mark in
            var mark = mark
            if mark.kind == .stamp, mark.shape == nil { mark.shape = shapes[mark.id] }
            var found = byID[mark.id]?.changed(to: mark) ?? PageMark(new: mark)
            // Nothing is offered that would fail.
            if !canMark { found.abilities = [] }
            return found
        }
    }

    /// The mark under a finger, without answers to others and without those that nothing can be done with.
    func mark(at point: CGPoint, onPage page: Int) -> PageMark? {
        let reach = 14 / Double(max(canvas?.pointSize(onPage: page) ?? 1, 0.0001))
        let usable = marks(onPage: page).filter { !$0.isReply && (!$0.abilities.isEmpty || $0.takesNote) }
        guard let found = MarkFinder.mark(at: point, in: usable, reach: reach) else { return nil }
        // While reading, the inside of a box belongs to the page.
        return scope == .reading && MarkFinder.distance(to: found, from: point) > reach ? nil : found
    }

    private func changed(onPage page: Int) -> Set<String> {
        early.reduce(into: draft?.changed(onPage: page) ?? []) { if $1.page == page { $0.formUnion($1.ids) } }
    }

    /// Those that the overlay should draw.
    private func lifted(onPage page: Int) -> Set<String> {
        var ids = changed(onPage: page)
        if let selected, selected.page == page, isSelectionLoose, let selection, !usesImage(selection, onPage: page) || images[selected.id]?.isReady(atNight: isNight) == true { ids.insert(selected.id) }
        if scope == .all, tool == .erase { ids.formUnion(erasable(onPage: page).map(\.id)) }
        return ids
    }

    func erasable(onPage page: Int) -> [Mark] {
        marks(onPage: page).filter { $0.mark.kind == .ink && $0.abilities.isSuperset(of: [.delete, .resize]) }.map(\.mark)
    }

    /// What the overlay draws on a page.
    func loose(onPage page: Int) -> [PageMark] {
        let lifted = lifted(onPage: page), changed = changed(onPage: page), gone = absent[page] ?? []
        let known = Set((stored[page] ?? []).map(\.id))
        return marks(onPage: page).compactMap { found in
            var found = found
            if let moving, moving.id == found.id, selected?.page == page { found = moving }
            // A light mark over its own picture would look twice as dark for a moment.
            let isNew = !known.contains(found.id), isOpaque = !found.mark.isMarker
            guard gone.contains(found.id) || (lifted.contains(found.id) && (isNew || (changed.contains(found.id) && isOpaque))) else { return nil }
            if let eraser, eraser.page == page {
                guard let rest = eraser.work.remaining(of: found.mark) else { return nil }
                found = found.changed(to: rest)
            }
            return found
        }
    }

    /// The colours of felt markers that are on a page without being in its picture, or may be next.
    func tintColors(onPage page: Int) -> Set<UInt32> {
        let lifted = lifted(onPage: page), gone = absent[page] ?? []
        var colors = Set(marks(onPage: page).filter { $0.mark.isMarker && (lifted.contains($0.id) || gone.contains($0.id)) }.map(\.mark.color))
        if (scope == .all && tool == .highlight) || isTextSelected { colors.insert(settings[.highlight].color) }
        return colors
    }

    /// Brings a page up to date after a change, at once with the overlay and then with its picture.
    func show(page: Int) {
        overlay?.draw(page: page)
        guard let marker, !isClosed, pageSizes.indices.contains(page) else { return }
        guard let known = stored[page] else {
            Task { await look(at: page) }
            return
        }
        let wanted = lifted(onPage: page).intersection(known.map(\.id))
        guard wanted != hidden[page] ?? [] || stale.contains(page) else { return }
        hidden[page] = wanted
        stale.remove(page)
        let round = (rounds[page] ?? 0) + 1
        rounds[page] = round
        Task {
            try? await marker.hide(wanted, onPage: page)
            guard rounds[page] == round, let canvas else { return }
            canvas.redraw(page: page) { [weak self] in
                guard let self, self.rounds[page] == round else { return }
                self.absent[page] = wanted
                self.overlay?.draw(page: page)
            }
        }
    }

    func showAll() {
        for page in Set(canvas?.shownPages ?? []).union(hidden.filter { !$0.value.isEmpty }.keys).union(stale) { show(page: page) }
    }

    /// Reads the marks of a page, once.
    func look(at page: Int) async {
        guard let marker, stored[page] == nil, !looking.contains(page), !isClosed else { return }
        looking.insert(page)
        let before = revision
        let found = try? await marker.marks(onPage: page)
        looking.remove(page)
        guard let found, stored[page] == nil, before == revision else { return }
        stored[page] = found
        updateSelection()
        show(page: page)
    }

    /// The pages rest, and these are on the screen or next to it.
    func look(at pages: [Int]) {
        guard scope != .none || hasPending else { return }
        for page in pages where stored[page] == nil { Task { await look(at: page) } }
    }

    // MARK: Pictures of marks

    /// Stamps, and what other programs have drawn: how they look is only in the file. In another colour, they get a look that
    /// is known.
    func usesImage(_ found: PageMark, onPage page: Int) -> Bool {
        let mark = found.mark
        if mark.shape != nil { return false }
        if mark.picture != nil || mark.path == nil { return true }
        // A picture of a felt marker alone would hide the words.
        if mark.isMarker { return false }
        guard !mark.id.hasPrefix("quire-"), !mark.kind.isOnText, mark.kind != .note, tool != .erase || scope != .all,
              let old = stored[page]?.first(where: { $0.id == mark.id })?.mark else { return false }
        return old.color == mark.color && old.width == mark.width && old.strokes.count == mark.strokes.count
    }

    /// nil if it isn't needed, or not there yet. Then it is on its way.
    func image(of found: PageMark, onPage page: Int) -> MarkImage? {
        guard usesImage(found, onPage: page) else { return nil }
        if let image = images[found.id], image.isReady(atNight: isNight) { return image }
        Task { await loadImage(of: found.id, onPage: page) }
        return nil
    }

    /// Gets the look of a mark, and that for night reading when it is needed. Off the main thread, because it can be a photo.
    func loadImage(of id: String, onPage page: Int) async {
        guard !imagesOnTheWay.contains(id), let found = marks(onPage: page).first(where: { $0.id == id }), usesImage(found, onPage: page) else { return }
        imagesOnTheWay.insert(id)
        defer { imagesOnTheWay.remove(id) }
        var image = images[id]
        if image == nil {
            if let picture = found.mark.picture { image = await MarkImage.decoded(picture) } else { image = await storedImage(of: id, onPage: page) }
        }
        guard var image else { return }
        if isNight { await image.darken() }
        images[id] = image
        show(page: page)
    }

    private func storedImage(of id: String, onPage page: Int) async -> MarkImage? {
        guard let marker, let found = stored[page]?.first(where: { $0.id == id }), !found.bounds.isNull, found.bounds.width > 0, found.bounds.height > 0 else { return nil }
        let scale = (canvas?.pageWidth ?? 1200) / max(pageSizes[page].width, 1), box = found.bounds
        let size = CGSize(width: max(box.width * scale, 1), height: max(box.height * scale, 1)), fit = min(1, (4_000_000 / (size.width * size.height)).squareRoot())
        guard let picture = try? await marker.picture(ofMark: id, onPage: page, width: max(Int(size.width * fit), 1), height: max(Int(size.height * fit), 1)) else { return nil }
        return MarkImage(day: picture, corners: [box.corners[0], box.corners[1], box.corners[3]], frame: found.frame ?? Placement(box))
    }

    // MARK: The words below

    /// Which way selected text runs: 0, 90, 180 or 270 degrees clockwise on the page as displayed.
    func turn(of found: PageSelection) async -> Int {
        guard let editor = editing.editor, let area = found.areas.first, let page = try? await editor.page(found.page) else { return 0 }
        let size = pageSizes[found.page], middle = CGPoint(x: area.midX * size.width, y: area.midY * size.height)
        guard let line = LineFinder.line(at: middle, in: page.lines, reach: 6) else { return 0 }
        return ((Int((line.angle / 90).rounded()) * 90) % 360 + 360) % 360
    }

    /// Of the document, for a mark on text.
    func wordsBelow(_ found: PageMark, onPage page: Int) async -> String? {
        if let known = words[found.id] { return known }
        let quads = found.mark.quads, size = pageSizes[page]
        guard found.mark.kind.isOnText, let navigator, let first = quads.first, let last = quads.last, size.width > 0, size.height > 0 else { return nil }
        // Just inside the first and the last letter.
        func inside(_ quad: [CGPoint], _ part: Double) -> CGPoint {
            let width = MarkGeometry.distance(quad[0], quad[1]), height = MarkGeometry.distance(quad[0], quad[3]), edge = min(0.5, height * 0.15 / max(width, 0.01))
            let along = part == 0 ? edge : 1 - edge
            let x = (quad[0].x + quad[3].x) / 2 + (quad[1].x - quad[0].x) * along, y = (quad[0].y + quad[3].y) / 2 + (quad[1].y - quad[0].y) * along
            return CGPoint(x: x / size.width, y: y / size.height)
        }
        let reading = readings, text = await navigator.selection(from: inside(first, 0), to: inside(last, 1), onPage: page)?.text
        guard reading == readings else { return nil }
        words[found.id] = text
        return text
    }
}
