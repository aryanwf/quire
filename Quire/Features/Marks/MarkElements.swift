import UIKit

/// The marks for VoiceOver, each where it is on its page. In Mark mode the lines of the page can be found as well, and marked
/// without drawing.
@MainActor
final class MarkElements {
    private let marking: Marking
    private weak var overlay: MarkOverlay?
    private var elements: [Element] = []
    private var lines: [Element] = []
    private var isWaiting = false
    private var reading: Task<Void, Never>?
    private var speaking: Task<Void, Never>?

    init(marking: Marking, overlay: MarkOverlay) {
        self.marking = marking
        self.overlay = overlay
    }

    private final class Element: UIAccessibilityElement {
        var page = 0
        /// Of the mark, or the words of the line.
        var key = ""
        var area = CGRect.null
        var onActivate: (() -> Void)?
        var onAdjust: ((Bool) -> Void)?

        override func accessibilityActivate() -> Bool {
            onActivate?()
            // Otherwise VoiceOver would tap the page here, which draws a dot.
            return true
        }

        override func accessibilityIncrement() { onAdjust?(true) }
        override func accessibilityDecrement() { onAdjust?(false) }
    }

    /// Many changes in a row need this only once.
    func updateSoon() {
        guard !isWaiting else { return }
        isWaiting = true
        Task { [weak self] in
            guard let self else { return }
            self.isWaiting = false
            if !self.marking.isHandDown { self.update() }
        }
    }

    func update() {
        reading?.cancel()
        speaking?.cancel()
        guard let overlay, let canvas = overlay.canvas, marking.scope != .none else {
            elements = []
            lines = []
            if let overlay { overlay.canvas?.setPagesHidden(false, by: overlay) }
            overlay?.accessibilityElements = []
            return
        }
        let found = canvas.shownPages.flatMap { page in
            marking.marks(onPage: page).filter { !$0.isReply && (!$0.abilities.isEmpty || $0.mark.text != nil || $0.mark.kind != .other) }.map { (page, $0) }
        }
        let old = elements
        elements = found.map { element(for: $0.1, onPage: $0.0, among: old, in: overlay) }
        publish()
        reading = Task { [weak self] in
            for (index, (page, mark)) in found.enumerated() where mark.mark.kind.isOnText {
                guard let words = await self?.marking.wordsBelow(mark, onPage: page), !Task.isCancelled, let self else { continue }
                if self.elements.indices.contains(index) { self.elements[index].accessibilityLabel = mark.spoken(words: words) }
            }
        }
        speakLines()
    }

    /// The one that was there, so that VoiceOver stays on it. Otherwise a new one.
    private func element(_ key: String, onPage page: Int, among old: [Element], in overlay: MarkOverlay) -> Element {
        let element = old.first { $0.key == key && $0.page == page } ?? Element(accessibilityContainer: overlay)
        element.key = key
        element.page = page
        return element
    }

    private func publish() {
        guard let overlay else { return }
        var all: [Any] = elements
        all += lines
        if marking.selected != nil { all.append(overlay.placement) }
        overlay.accessibilityElements = all
        follow()
    }

    /// The pages moved.
    func follow() {
        guard let canvas = overlay?.canvas else { return }
        for element in elements + lines where !element.area.isNull {
            let start = canvas.place(element.area.origin, onPage: element.page), end = canvas.place(CGPoint(x: element.area.maxX, y: element.area.maxY), onPage: element.page)
            element.accessibilityFrameInContainerSpace = CGRect(x: start.x, y: start.y, width: max(end.x - start.x, 1), height: max(end.y - start.y, 1))
        }
    }

    // MARK: A mark

    private func element(for found: PageMark, onPage page: Int, among old: [Element], in overlay: MarkOverlay) -> Element {
        let element = element(found.id, onPage: page, among: old, in: overlay), marking = marking, isSelected = marking.selected?.id == found.id
        element.area = found.bounds
        element.accessibilityIdentifier = "mark " + found.mark.kind.rawValue
        element.accessibilityLabel = found.spoken(words: marking.words[found.id])
        element.accessibilityValue = found.mark.strokes.isEmpty ? nil : found.mark.strokes.count == 1 ? "1 stroke" : "\(found.mark.strokes.count) strokes"
        element.accessibilityHint = nil
        element.onAdjust = nil
        element.accessibilityTraits = isSelected ? [.button, .selected] : .button
        element.onActivate = {
            if found.mark.kind == .note || (marking.scope == .reading && found.mark.text != nil && found.takesNote) {
                marking.open(found, onPage: page)
            } else if marking.scope == .reading {
                marking.overlay?.menu.show(found, onPage: page)
            } else {
                marking.select(Marking.Selected(page: page, id: found.id))
            }
        }
        var actions: [UIAccessibilityCustomAction] = []
        func add(_ name: String, _ work: @escaping () -> Void) {
            actions.append(UIAccessibilityCustomAction(name: name) { _ in
                work()
                return true
            })
        }
        if found.takesNote {
            add(found.mark.text == nil ? "Add note" : found.abilities.contains(.write) ? "Edit note" : "Open note") { marking.open(found, onPage: page) }
        }
        if found.abilities.contains(.recolor) {
            for color in MarkColors.choices(for: found.mark.kind) where color != found.mark.color {
                add("Colour \(MarkColors.name(color))") { marking.recolor(found, onPage: page, to: color) }
            }
        }
        if isSelected {
            let placement = overlay.placement
            if placement.canMove {
                for (name, x, y) in [("Move up", 0.0, -18.0), ("Move down", 0.0, 18.0), ("Move left", -18.0, 0.0), ("Move right", 18.0, 0.0)] {
                    add(name) { placement.move(by: CGSize(width: x, height: y)) }
                }
            }
            if placement.canResize {
                element.accessibilityTraits.insert(.adjustable)
                element.accessibilityHint = "Swipe up or down to change the size"
                element.onAdjust = { placement.resize(larger: $0) }
            }
        }
        if found.abilities.contains(.delete) { add("Delete") { marking.delete(found, onPage: page) } }
        element.accessibilityCustomActions = actions
        return element
    }

    // MARK: Lines

    private func speakLines() {
        guard let overlay, let canvas = overlay.canvas else { return }
        guard marking.scope == .all, marking.canMark, UIAccessibility.isVoiceOverRunning, let editor = marking.editing.editor, let page = canvas.pageInSight else {
            lines = []
            canvas.setPagesHidden(false, by: overlay)
            return publish()
        }
        let marking = marking
        speaking = Task { [weak self] in
            guard let found = try? await editor.page(page).lines, !Task.isCancelled, let self, let overlay = self.overlay else { return }
            let old = self.lines
            self.lines = found.map { line in
                let element = self.element("\(line.id) \(line.text)", onPage: page, among: old, in: overlay)
                element.onActivate = { marking.announce("Swipe up or down for what can be done with this line") }
                element.area = line.bounds
                element.accessibilityLabel = line.text
                element.accessibilityTraits = .staticText
                element.accessibilityHint = "Has actions to mark this line. To draw by hand, double-tap and hold, then move your finger."
                let choices: [(String, Mark.Kind)] = [("Highlight", .highlight), ("Underline", .underline), ("Strike through", .strikeout)]
                element.accessibilityCustomActions = choices.map { name, kind in
                    UIAccessibilityCustomAction(name: name) { _ in
                        marking.mark(line, as: kind)
                        return true
                    }
                } + [UIAccessibilityCustomAction(name: "Add note") { _ in
                    marking.addNote(at: CGPoint(x: line.bounds.minX, y: line.bounds.minY), onPage: page)
                    return true
                }]
                return element
            }
            canvas.setPagesHidden(!self.lines.isEmpty, by: overlay)
            self.publish()
        }
    }
}

private extension Marking {
    /// A whole line, without having selected it.
    func mark(_ line: EditableLine, as kind: Mark.Kind) {
        let size = pageSizes[line.page], box = line.bounds
        guard size.width > 0, size.height > 0 else { return }
        let area = CGRect(x: box.minX / size.width, y: box.minY / size.height, width: box.width / size.width, height: box.height / size.height)
        mark(PageSelection(page: line.page, text: line.text, areas: [area], canCopy: false), as: kind, turn: ((Int((line.angle / 90).rounded()) * 90) % 360 + 360) % 360)
    }
}
