import UIKit

/// A frame with handles around something on a page, for moving and resizing it by hand. It knows places in the page's
/// points, and nothing about what is inside.
///
/// Put it on top of the pages and call `attach(to:)` with the view that has the gestures of the pages, so that two fingers on
/// the object still move the pages.
final class PlacementView: UIView, UIGestureRecognizerDelegate {
    enum Subject: Equatable {
        case box(Placement)
        case line(LinePlacement)
    }

    /// nil when nothing is selected.
    var subject: Subject? { didSet { if subject != oldValue { draw() } } }
    var canMove = true
    var canResize = true { didSet { if canResize != oldValue { draw() } } }
    var rules = Placement.Rules(pageSize: .zero)
    var ink = UIColor.systemBlue { didSet { draw() } }
    /// From the page's points to this view, and back.
    var toScreen: ((CGPoint) -> CGPoint)?
    var toPage: ((CGPoint) -> CGPoint)?

    var onBegin: (() -> Void)?
    /// Called for every movement.
    var onChange: ((Subject) -> Void)?
    /// Called once the finger has left, with the last place.
    var onEnd: ((Subject) -> Void)?
    /// A tap on the object, in the page's points.
    var onTap: ((CGPoint) -> Void)?

    private(set) var isDragging = false
    let pan = UIPanGestureRecognizer()
    let tap = UITapGestureRecognizer()
    private let frameLine = CAShapeLayer(), dots = CAShapeLayer()
    private var handles: [HandleElement] = []

    private enum Grip: Equatable {
        case whole
        case corner(Placement.Handle)
        case end(LinePlacement.Handle)
    }

    private var grip: Grip?
    private var start: (subject: Subject, point: CGPoint)?

    init() {
        super.init(frame: .zero)
        let still: [String: any CAAction] = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "hidden": NSNull(), "position": NSNull(), "bounds": NSNull()]
        for shape in [frameLine, dots] {
            shape.actions = still
            layer.addSublayer(shape)
        }
        frameLine.fillColor = nil
        frameLine.lineWidth = 1
        dots.lineWidth = 1.5
        pan.maximumNumberOfTouches = 1
        pan.addTarget(self, action: #selector(dragged))
        tap.addTarget(self, action: #selector(tapped))
        pan.delegate = self
        tap.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    func attach(to host: UIView) {
        host.addGestureRecognizer(pan)
        host.addGestureRecognizer(tap)
    }

    /// Touches go to the pages below, and its gestures listen there.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

    /// Whether a touch at this place belongs to the object.
    func takes(_ place: CGPoint) -> Bool { grip(at: place) != nil }

    /// The pages moved.
    func follow() { if subject != nil { draw() } }

    // MARK: Where a finger is

    private var corners: [CGPoint] {
        guard let toScreen, let subject else { return [] }
        switch subject {
        case .box(let box): return box.corners.map(toScreen)
        case .line(let line): return [line.start, line.end].map(toScreen)
        }
    }

    private func grip(at place: CGPoint) -> Grip? {
        let corners = corners
        guard !corners.isEmpty else { return nil }
        let distances = corners.map { MarkGeometry.distance($0, place) }
        guard let nearest = distances.indices.min(by: { distances[$0] < distances[$1] }) else { return nil }
        let handleReach = 26.0
        if corners.count == 2 {
            let isOn = MarkGeometry.distance(place, toLine: corners) <= 22
            // A short line still has a middle to take hold of.
            let own = isOn && canMove ? max(min(handleReach, MarkGeometry.distance(corners[0], corners[1]) * 0.35), 8) : handleReach
            if canResize, distances[nearest] <= own { return .end(nearest == 0 ? .start : .end) }
            return isOn ? .whole : nil
        }
        let side = min(MarkGeometry.distance(corners[0], corners[1]), MarkGeometry.distance(corners[0], corners[3]))
        let isInside = MarkGeometry.contains(corners, place)
        let own = isInside && canMove ? min(handleReach, side * 0.3) : handleReach
        if canResize, distances[nearest] <= own { return .corner(Placement.Handle.corners[nearest]) }
        // Small things are hard to hit.
        return MarkGeometry.distance(place, toArea: corners) <= max(4, (44 - side) / 2) ? .whole : nil
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        subject != nil && takes(touch.location(in: self))
    }

    // MARK: Moving

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        if let point = toPage?(gesture.location(in: self)) { onTap?(point) }
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        guard let toPage else { return }
        let place = gesture.location(in: self)
        switch gesture.state {
        case .began:
            let way = gesture.translation(in: self), first = CGPoint(x: place.x - way.x, y: place.y - way.y)
            guard let subject, let grip = grip(at: first), grip != .whole || canMove else { return }
            self.grip = grip
            start = (subject, toPage(first))
            isDragging = true
            onBegin?()
            move(to: toPage(place))
        case .changed: move(to: toPage(place))
        case .ended, .cancelled, .failed:
            guard isDragging, let start else { return }
            isDragging = false
            grip = nil
            self.start = nil
            if let subject, subject != start.subject { onEnd?(subject) }
        default: break
        }
    }

    private func move(to point: CGPoint) {
        guard let start, let grip else { return }
        let way = CGSize(width: point.x - start.point.x, height: point.y - start.point.y), next: Subject
        switch (start.subject, grip) {
        case (.box(let box), .whole): next = .box(box.moved(by: way, rules: rules))
        case (.box(let box), .corner(let handle)): next = .box(box.resized(handle, by: way, rules: rules))
        case (.line(let line), .whole): next = .line(line.moved(by: way, rules: rules))
        case (.line(let line), .end(let end)):
            let moved = line.moved(end, by: way, rules: rules)
            let snapped = LineSnap.end(from: end == .start ? moved.end : moved.start, to: end == .start ? moved.start : moved.end)
            next = .line(end == .start ? LinePlacement(start: snapped.point, end: moved.end) : LinePlacement(start: moved.start, end: snapped.point))
        default: return
        }
        guard next != subject else { return }
        subject = next
        onChange?(next)
    }

    /// For VoiceOver: larger or smaller by a tenth, from the middle of one side.
    func resize(larger: Bool) {
        guard canResize, let subject else { return }
        let factor = larger ? 0.1 : -0.1, next: Subject
        switch subject {
        case .box(let box):
            let way = box.point(factor, factor), origin = box.point(0, 0)
            next = .box(box.resized(.bottomRight, by: CGSize(width: way.x - origin.x, height: way.y - origin.y), rules: rules))
        case .line(let line):
            next = .line(line.moved(.end, by: CGSize(width: (line.end.x - line.start.x) * factor, height: (line.end.y - line.start.y) * factor), rules: rules))
        }
        guard next != subject else { return }
        self.subject = next
        onEnd?(next)
    }

    func move(by way: CGSize) {
        guard canMove, let subject else { return }
        let next: Subject
        switch subject {
        case .box(let box): next = .box(box.moved(by: way, rules: rules))
        case .line(let line): next = .line(line.moved(by: way, rules: rules))
        }
        guard next != subject else { return }
        self.subject = next
        onEnd?(next)
    }

    // MARK: Drawing

    private func draw() {
        let corners = corners
        guard !corners.isEmpty else {
            frameLine.path = nil
            dots.path = nil
            if !handles.isEmpty { handles = [] }
            accessibilityElements = []
            return
        }
        frameLine.strokeColor = ink.withAlphaComponent(0.7).cgColor
        dots.strokeColor = ink.cgColor
        dots.fillColor = UIColor.white.cgColor
        let line = CGMutablePath()
        if corners.count == 4 {
            line.addLines(between: corners)
            line.closeSubpath()
        }
        frameLine.path = line
        let circles = CGMutablePath()
        if canResize { for corner in corners { circles.addEllipse(in: CGRect(x: corner.x - 5, y: corner.y - 5, width: 10, height: 10)) } }
        dots.path = circles
        nameHandles(at: canResize ? corners : [])
    }

    private func nameHandles(at places: [CGPoint]) {
        if handles.count != places.count {
            let names = places.count == 2 ? ["Start of the line", "End of the line"] : ["Top left corner", "Top right corner", "Bottom right corner", "Bottom left corner"]
            handles = places.indices.map { index in
                let handle = HandleElement(accessibilityContainer: self)
                handle.accessibilityLabel = names[index]
                handle.accessibilityTraits = .adjustable
                handle.accessibilityHint = "Swipe up or down to change the size"
                handle.onAdjust = { [weak self] in self?.resize(larger: $0) }
                return handle
            }
            accessibilityElements = handles
        }
        for (handle, place) in zip(handles, places) {
            handle.accessibilityFrameInContainerSpace = CGRect(x: place.x - 22, y: place.y - 22, width: 44, height: 44)
        }
    }
}

private final class HandleElement: UIAccessibilityElement {
    var onAdjust: ((Bool) -> Void)?

    override func accessibilityIncrement() { onAdjust?(true) }
    override func accessibilityDecrement() { onAdjust?(false) }
}
