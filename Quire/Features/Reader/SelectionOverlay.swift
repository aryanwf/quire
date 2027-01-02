import UIKit

/// Selected text while reading: a word under a resting finger, two handles to take in more, and the system's menu.
final class SelectionOverlay: UIView, PageOverlay, UIEditMenuInteractionDelegate {
    private weak var session: ReaderSession?
    private weak var canvas: PageCanvasView?
    private let marks = CAShapeLayer()
    private let first = SelectionHandle(isStart: true), last = SelectionHandle(isStart: false)
    private lazy var menu = UIEditMenuInteraction(delegate: self)
    private var selected: PageSelection? {
        didSet {
            draw()
            session?.marking.isTextSelected = selected != nil
        }
    }
    /// The end of the selection that stays while the other one is dragged.
    private var anchor: CGPoint?
    /// What the finger first rested on.
    private var word: PageSelection?
    /// Which way it runs, for marks on it.
    private var turn = 0
    private var finding: Task<Void, Never>?
    private var wanted: CGPoint?

    var hasSelection: Bool { selected != nil }

    init(session: ReaderSession, canvas: PageCanvasView) {
        self.session = session
        self.canvas = canvas
        super.init(frame: canvas.bounds)
        clipsToBounds = true
        marks.actions = ["path": NSNull(), "fillColor": NSNull()]
        layer.addSublayer(marks)
        for handle in [first, last] {
            handle.isHidden = true
            handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragged)))
            addSubview(handle)
        }
        canvas.addInteraction(menu)
        session.selection = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    /// Only the handles take touches. Everything else belongs to the pages.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard hasSelection else { return nil }
        func distance(_ handle: UIView) -> CGFloat { hypot(handle.center.x - point.x, handle.center.y - point.y) }
        return [first, last].filter { $0.frame.contains(point) }.min { distance($0) < distance($1) }
    }

    // MARK: Selecting

    func held(_ state: UIGestureRecognizer.State, page: Int, at point: CGPoint) {
        switch state {
        case .began:
            clear()
            finding = Task { [weak self] in
                guard let word = await self?.session?.navigator?.word(at: point, onPage: page), !Task.isCancelled, let self else { return }
                self.selected = word
                self.word = word
                Haptics.selection()
                self.findTurn(of: word)
            }
        case .changed:
            // The finger goes on without having left the page.
            guard let word, selected?.page == page, let area = word.areas.first else { return }
            if area.contains(point) {
                finding?.cancel()
                selected = word
            } else {
                // Backwards, the word itself stays in.
                let isBefore = point.y < area.minY || (point.y <= area.maxY && point.x < area.midX)
                extend(to: point, from: isBefore ? word.end : word.start)
            }
        case .ended:
            let finding = finding
            Task { [weak self] in
                await finding?.value
                self?.showMenu()
                UIAccessibility.post(notification: .announcement, argument: self?.selected?.text)
            }
        default: break
        }
    }

    private func findTurn(of word: PageSelection) {
        turn = 0
        Task { [weak self] in
            let turn = await self?.session?.marking.turn(of: word) ?? 0
            if self?.word == word { self?.turn = turn }
        }
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        guard let selected, let canvas else { return }
        if gesture.state == .began {
            menu.dismissMenu()
            anchor = gesture.view === first ? selected.end : selected.start
        }
        let place = canvas.place(of: gesture)
        // The finger is beside the text it points at, so that it doesn't cover it.
        let lift = 18 / max(canvas.pointSize(onPage: selected.page) * canvas.pageSize(selected.page).height, 1)
        let point = CGPoint(x: place.point.x, y: place.point.y + (gesture.view === first ? lift : -lift))
        if place.page == selected.page, let anchor { extend(to: point, from: anchor) }
        if gesture.state == .ended || gesture.state == .cancelled { showMenu() }
    }

    private func extend(to point: CGPoint, from anchor: CGPoint) {
        guard let page = selected?.page else { return }
        wanted = point
        finding?.cancel()
        finding = Task { [weak self] in
            guard let found = await self?.session?.navigator?.selection(from: anchor, to: point, onPage: page), !Task.isCancelled, let self, self.wanted == point else { return }
            if found.text != self.selected?.text { Haptics.selection() }
            self.selected = found
        }
    }

    func clear() {
        finding?.cancel()
        menu.dismissMenu()
        if selected != nil { selected = nil }
    }

    // MARK: Drawing

    func pagesMoved() { draw() }

    func pagesSettled() { if hasSelection { showMenu() } }

    func roomChanged() { draw() }

    private func place(_ area: CGRect) -> CGRect {
        guard let canvas, let selected else { return .zero }
        let size = canvas.pageSize(selected.page)
        let start = canvas.place(CGPoint(x: area.minX * size.width, y: area.minY * size.height), onPage: selected.page)
        let end = canvas.place(CGPoint(x: area.maxX * size.width, y: area.maxY * size.height), onPage: selected.page)
        return CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y)
    }

    private func draw() {
        let areas = selected?.areas.map(place) ?? []
        let path = CGMutablePath()
        for area in areas { path.addRect(area) }
        marks.path = path
        let ink = session?.isNight == true ? AppColor.ribbonAtNight : AppColor.ribbon
        marks.fillColor = ink.withAlphaComponent(0.2).cgColor
        for handle in [first, last] { handle.isHidden = areas.isEmpty }
        if let start = areas.first { first.show(at: CGPoint(x: start.minX, y: start.minY), height: start.height, color: ink) }
        if let end = areas.last { last.show(at: CGPoint(x: end.maxX, y: end.minY), height: end.height, color: ink) }
    }

    // MARK: The menu

    private func showMenu() {
        guard let canvas, let box = selected?.areas.map(place).reduce(CGRect.null, { $0.union($1) }), canvas.freeArea.intersects(box) else { return }
        let point = CGPoint(x: box.midX, y: max(box.minY, canvas.freeArea.minY))
        menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: convert(point, to: canvas)))
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let selected, let session else { return nil }
        let marking = session.marking, turn = turn
        var actions: [UIAction] = []
        func mark(_ kind: Mark.Kind, _ title: String, _ removal: String) {
            guard marking.canMark else { return }
            actions.append(UIAction(title: marking.isMarked(selected, as: kind, turn: turn) ? removal : title) { [weak self] _ in
                self?.clear()
                // Usually known by now.
                marking.soon {
                    await marking.look(at: selected.page)
                    marking.mark(selected, as: kind, turn: await marking.turn(of: selected))
                }
            })
        }
        mark(.highlight, "Highlight", "Remove highlight")
        if selected.canCopy {
            actions.append(UIAction(title: "Copy") { [weak self] _ in
                UIPasteboard.general.string = selected.text
                self?.clear()
            })
        }
        // One line at a time is what can be changed, and the word says so.
        actions.append(UIAction(title: selected.areas.count > 1 ? "Edit first line" : "Edit") { [weak self] _ in
            self?.clear()
            session.edit(selected)
        })
        mark(.underline, "Underline", "Remove underline")
        mark(.strikeout, "Strike through", "Remove strikethrough")
        return UIMenu(children: actions)
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        guard let canvas, let box = selected?.areas.map(place).reduce(CGRect.null, { $0.union($1) }), !box.isNull else { return .null }
        // The menu leaves the handles alone.
        return convert(box.insetBy(dx: 0, dy: -14), to: canvas)
    }
}

/// A line beside the text with a dot at its end, in an area a finger can hit.
private final class SelectionHandle: UIView {
    private let isStart: Bool
    private let shape = CAShapeLayer()

    init(isStart: Bool) {
        self.isStart = isStart
        super.init(frame: .zero)
        shape.actions = ["path": NSNull(), "fillColor": NSNull()]
        layer.addSublayer(shape)
        isAccessibilityElement = false
        accessibilityIdentifier = isStart ? "selection start" : "selection end"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    /// `top` is the upper corner of the text.
    func show(at top: CGPoint, height: CGFloat, color: UIColor) {
        let size = CGSize(width: 44, height: max(height + 20, 44)), dot: CGFloat = 5
        let start = isStart ? size.height - height : 0
        frame = CGRect(x: top.x - size.width / 2, y: top.y - start, width: size.width, height: size.height)
        let path = UIBezierPath(rect: CGRect(x: size.width / 2 - 1, y: start, width: 2, height: height))
        path.append(UIBezierPath(ovalIn: CGRect(x: size.width / 2 - dot, y: isStart ? start - 2 * dot : start + height, width: 2 * dot, height: 2 * dot)))
        shape.path = path.cgPath
        shape.fillColor = color.cgColor
    }
}
