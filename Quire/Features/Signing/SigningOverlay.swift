import UIKit

/// What signing adds to the pages: a handle for turning what is selected, and for VoiceOver a way to sign without finding the
/// place by touch.
final class SigningOverlay: UIView, PageOverlay {
    private let signing: Signing
    private weak var canvas: PageCanvasView?
    private let handle = TurnHandle()
    private let stem = CAShapeLayer()
    /// `now` is where the finger has turned it. The frame can go back to the stored place for a moment, when marks arrive in the file.
    private var turning: (start: Placement, finger: CGPoint, side: Turning.Side, now: Placement?)?
    private var side = Turning.Side.bottom
    private var isStraight = true

    private var marking: Marking { signing.marking }
    private var frameView: PlacementView? { marking.overlay?.placement }

    init(signing: Signing, canvas: PageCanvasView) {
        self.signing = signing
        self.canvas = canvas
        super.init(frame: canvas.bounds)
        stem.actions = ["path": NSNull(), "strokeColor": NSNull(), "hidden": NSNull()]
        stem.lineWidth = 1
        layer.addSublayer(stem)
        handle.isHidden = true
        let pan = UIPanGestureRecognizer(target: self, action: #selector(dragged))
        pan.maximumNumberOfTouches = 1
        handle.addGestureRecognizer(pan)
        handle.onStep = { [weak self] in self?.step($0) }
        handle.onStraight = { [weak self] in self?.straighten() }
        addSubview(handle)
        signing.overlay = self
        frameView?.onDraw = { [weak self] in self?.follow() }
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    /// Only the handle takes touches.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        !handle.isHidden && MarkGeometry.distance(handle.center, point) <= Turning.reach ? handle : nil
    }

    func pagesMoved() { follow() }
    func pagesSettled() { follow() }
    func roomChanged() { follow() }

    /// Another mode, or another thing to place.
    func update() {
        follow()
        guard signing.isOn else {
            canvas?.pageActions = nil
            return
        }
        let name: String
        switch signing.hand.item {
        case .signature: name = "Sign here"
        case .initials: name = "Put initials here"
        case .date: name = "Put the date here"
        }
        canvas?.pageActions = { [weak signing] page in
            [UIAccessibilityCustomAction(name: name) { _ in
                signing?.sign(inMiddleOf: page)
                return true
            }]
        }
    }

    // MARK: The handle

    /// What can be turned: a stamp that was made here, so that its look is known to turn along.
    private var subject: (page: Int, mark: PageMark, place: Placement)? {
        guard signing.isOn, let selected = marking.selected, let found = marking.selection, found.mark.kind == .stamp, found.id.hasPrefix("quire-"),
              found.abilities.isSuperset(of: [.move, .resize]), case .box(let place)? = frameView?.subject else { return nil }
        return (selected.page, found, place)
    }

    private func free(_ canvas: PageCanvasView) -> CGRect {
        var area = canvas.freeArea
        let dock = canvas.bounds.maxY - canvas.safeAreaInsets.bottom - signing.dockHeight - Spacing.xs
        if dock < area.maxY { area.size.height = max(dock - area.minY, 0) }
        return area
    }

    private func follow() {
        guard let canvas, let subject,
              let found = Turning.handle(beside: PlacementGrip.frame(around: subject.place.corners.map { canvas.place($0, onPage: subject.page) }), in: free(canvas), side: turning?.side) else {
            handle.isHidden = true
            stem.isHidden = true
            if accessibilityElements?.isEmpty != true { accessibilityElements = [] }
            return
        }
        let color = marking.isNight ? AppColor.ribbonAtNight : AppColor.ribbon, path = CGMutablePath()
        path.move(to: found.edge)
        path.addLine(to: found.place)
        side = found.side
        stem.path = path
        stem.strokeColor = color.withAlphaComponent(0.7).cgColor
        stem.isHidden = false
        handle.center = found.place
        handle.ink = color
        handle.accessibilityValue = Turning.spoken(subject.place.angle)
        if handle.isHidden {
            handle.isHidden = false
            accessibilityElements = [handle]
        }
    }

    private func rules(onPage page: Int) -> Placement.Rules { Placement.Rules(pageSize: marking.pageSizes[page], keepsProportions: true) }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        guard let canvas, let subject else {
            if turning != nil { finish(nil) }
            return
        }
        let place = gesture.location(in: canvas)
        switch gesture.state {
        case .began:
            let way = gesture.translation(in: canvas), first = CGPoint(x: place.x - way.x, y: place.y - way.y)
            turning = (subject.place, canvas.pagePoint(first, onPage: subject.page), side, nil)
            isStraight = Turning.degrees(subject.place.angle) % 90 == 0
            marking.isHandDown = true
            canvas.isHeld = true
            turn(to: canvas.pagePoint(place, onPage: subject.page), subject)
        case .changed: turn(to: canvas.pagePoint(place, onPage: subject.page), subject)
        case .ended, .cancelled, .failed: finish(subject)
        default: break
        }
    }

    private func turn(to point: CGPoint, _ subject: (page: Int, mark: PageMark, place: Placement)) {
        guard let turning, let old = subject.mark.frame,
              let turned = Turning.turned(turning.start, from: turning.finger, to: point, rules: rules(onPage: subject.page)) else { return }
        if turned.isStraight, !isStraight { Haptics.selection() }
        isStraight = turned.isStraight
        self.turning?.now = turned.placement
        marking.moving = subject.mark.changed(to: subject.mark.placed(from: old, to: turned.placement))
        marking.overlay?.draw(page: subject.page)
        frameView?.subject = .box(turned.placement)
    }

    private func finish(_ subject: (page: Int, mark: PageMark, place: Placement)?) {
        defer {
            turning = nil
            canvas?.isHeld = false
            marking.isHandDown = false
            follow()
        }
        if let subject, let now = turning?.now { store(now, subject) } else { marking.moving = nil }
    }

    /// One step for undo.
    private func store(_ place: Placement, _ subject: (page: Int, mark: PageMark, place: Placement)) {
        guard let old = subject.mark.frame else { return }
        var new = subject.mark.placed(from: old, to: place)
        new.modified = .wholeSecond
        marking.moving = nil
        guard var change = MarkChange.change(subject.mark.mark, to: new, page: subject.page) else { return }
        // Its outline has other sides now, but the signature is as large as before.
        change.summary.verb = .moved
        guard marking.add(change) else {
            marking.show(page: subject.page)
            frameView?.subject = nil
            marking.overlay?.frameSelection()
            return
        }
        marking.announce(Turning.spoken(place.angle))
    }

    private func step(_ degrees: Int) {
        guard let subject else { return }
        store(Turning.step(subject.place, by: degrees, rules: rules(onPage: subject.page)), subject)
    }

    private func straighten() {
        guard let subject else { return }
        store(Turning.set(subject.place, to: 0, rules: rules(onPage: subject.page)), subject)
        Haptics.selection()
    }
}

private final class TurnHandle: UIView {
    var onStep: ((Int) -> Void)?
    var onStraight: (() -> Void)?
    var ink = UIColor.systemBlue {
        didSet {
            guard ink != oldValue else { return }
            dot.strokeColor = ink.cgColor
            sign.tintColor = ink
        }
    }
    private let dot = CAShapeLayer()
    private let sign = UIImageView(image: UIImage(systemName: "arrow.clockwise", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)))

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 2 * Turning.reach, height: 2 * Turning.reach))
        dot.path = CGPath(ellipseIn: bounds.insetBy(dx: 10, dy: 10), transform: nil)
        dot.fillColor = UIColor.white.cgColor
        dot.strokeColor = ink.cgColor
        dot.lineWidth = 1.5
        layer.addSublayer(dot)
        sign.contentMode = .center
        sign.frame = bounds
        sign.tintColor = ink
        addSubview(sign)
        isAccessibilityElement = true
        accessibilityIdentifier = "turn"
        accessibilityLabel = "Turn"
        accessibilityTraits = .adjustable
        accessibilityHint = "Swipe up or down to turn it by 5 degrees"
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Straight") { [weak self] _ in
            self?.onStraight?()
            return true
        }]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    override func accessibilityIncrement() { onStep?(5) }
    override func accessibilityDecrement() { onStep?(-5) }
}
