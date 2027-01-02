import UIKit

/// Turns what a finger does in Mark mode into marks: strokes of the pen, highlighted words, shapes, and what the eraser takes.
@MainActor
final class MarkDrawing: NSObject, UIGestureRecognizerDelegate {
    let capture = StrokeCapture()
    private let marking: Marking
    private weak var overlay: MarkOverlay?
    private var canvas: PageCanvasView? { overlay?.canvas }

    private var page = 0
    /// What the finger draws now. The tool can't change while it does.
    private var tool = MarkTool.pen
    private var points: [CGPoint] = []
    private var stroke = LiveStroke()
    private var calming = StrokeCalming()
    private var shape: Mark?
    private var isSnapped = false
    private var highlighting: TextHighlighting?
    /// The line on the page stays until the words below it are known.
    private var isFinishing = false
    /// The touch only ended something, such as a note.
    private var isSpent = false
    /// It began beside the pages, where there is nothing to draw on.
    private var isOutside = false
    private var group: StrokeGrouping?
    private var last: (page: Int, area: CGRect, end: TimeInterval)?

    /// In points of the screen. Below it a touch is a tap.
    private static let slack: CGFloat = 6
    private static let eraserRadius: CGFloat = 14

    init(marking: Marking, overlay: MarkOverlay) {
        self.marking = marking
        self.overlay = overlay
        super.init()
        capture.isEnabled = false
        capture.delegate = self
        capture.onPhase = { [weak self] phase in self?.follow(phase) }
    }

    /// Ends what the finger is doing and keeps it.
    func finish() { capture.stop() }

    // MARK: Gestures

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let overlay, let canvas, marking.draws else { return false }
        // This touch only stops the pages.
        if canvas.stopGliding() { return false }
        if overlay.placement.isTouched {
            // The second finger beside an object in the hand.
            overlay.placement.letGo()
            return false
        }
        let isOnPages = touch.view === canvas || (touch.view?.isDescendant(of: canvas) == true && touch.view?.isDescendant(of: overlay) != true)
        return isOnPages && !overlay.placement.takes(touch.location(in: overlay))
    }

    /// Two fingers move and zoom the pages, and the first of them has been drawing until then.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    private func follow(_ phase: StrokeCapture.Phase) {
        switch phase {
        case .began: begin()
        case .moved: move()
        case .ended: end(isTap: capture.reach < Self.slack)
        case .interrupted:
            // For example by a call. A touch that hadn't gone anywhere meant nothing yet.
            if capture.reach < 12 { drop() } else { end(isTap: false) }
        case .dropped: drop()
        }
    }

    // MARK: One touch

    private func begin() {
        guard let canvas, let first = capture.samples.first else { return }
        marking.isHandDown = true
        isSpent = false
        if marking.note != nil {
            marking.closeNote()
            isSpent = true
            return
        }
        tool = marking.tool
        page = canvas.page(at: first.place)
        isOutside = !canvas.frame(ofPage: page).contains(first.place)
        guard !isOutside else { return }
        points = []
        stroke = LiveStroke()
        calming = StrokeCalming(scale: pageScale)
        shape = nil
        isSnapped = false
        takePoints()
        switch tool {
        case .erase:
            marking.eraser = (page, StrokeEraser())
            overlay?.showRing(at: first.place, radius: Self.eraserRadius)
        case .highlight:
            if let point = points.first { highlighting = TextHighlighting(marking: marking, page: page, from: point) { [weak self] in self?.showHighlight($0) } }
        default: break
        }
    }

    private func move() {
        guard !isSpent, !isOutside else { return }
        let from = points.count
        takePoints()
        if tool == .erase {
            erase(from: max(from - 1, 0))
            overlay?.showRing(at: capture.samples.last?.place, radius: Self.eraserRadius)
            return
        }
        guard capture.reach >= Self.slack, let canvas else { return }
        if capture.isSettled { canvas.isHeld = true }
        if marking.selected != nil { marking.select(nil) }
        switch tool {
        case .pen: showStroke(marking.settings[.ink])
        case .highlight:
            guard let highlighting, let point = points.last else { return }
            highlighting.move(to: point)
            if highlighting.hasText == false { showStroke(markerStyle) }
        case .line, .arrow, .rectangle, .ellipse: showShape()
        default: break
        }
    }

    private func end(isTap: Bool) {
        defer { clear() }
        guard !isSpent else { return }
        if isOutside {
            if isTap { marking.select(nil) }
            return
        }
        let from = points.count
        takePoints()
        if tool == .erase {
            erase(from: max(from - 1, 0))
            if finishErasing() || !isTap { return }
        }
        if isTap { return tap() }
        switch tool {
        case .pen: finishStroke(marking.settings[.ink], points: steady)
        case .highlight: finishHighlight(isTap: false)
        case .line, .arrow, .rectangle, .ellipse:
            showShape()
            finishShape()
        default: break
        }
    }

    private func drop() {
        highlighting?.cancel()
        clear()
    }

    private func clear() {
        canvas?.isHeld = false
        if !isFinishing { overlay?.showLive(nil) }
        isFinishing = false
        overlay?.showRing(at: nil)
        if marking.eraser != nil {
            marking.eraser = nil
            overlay?.draw(page: page)
        }
        highlighting = nil
        shape = nil
        points = []
        marking.isHandDown = false
    }

    /// Those measured since the last time, on the page.
    private func takePoints() {
        guard let canvas else { return }
        for sample in capture.samples.dropFirst(points.count) { points.append(pagePoint(sample.place, canvas)) }
    }

    private func pagePoint(_ place: CGPoint, _ canvas: PageCanvasView) -> CGPoint {
        let size = canvas.pageSize(page), point = canvas.pagePoint(place, onPage: page)
        return CGPoint(x: min(max(point.x, 0), size.width), y: min(max(point.y, 0), size.height))
    }

    private var pageScale: Double { Double(max(canvas?.pointSize(onPage: page) ?? 1, 0.0001)) }

    // MARK: A tap

    private func tap() {
        guard let point = points.first else { return }
        let isBusy = marking.selected != nil
        // The dot of an i often lies on the line of another letter.
        if tool == .pen, !isBusy, isBesideLastStroke(point) { return finishStroke(marking.settings[.ink], points: [point]) }
        if isBusy || marking.mark(at: point, onPage: page) != nil {
            highlighting?.cancel()
            marking.tapped(page: page, at: point)
        } else if tool == .pen {
            finishStroke(marking.settings[.ink], points: [point])
        } else if tool == .highlight {
            finishHighlight(isTap: true)
        }
    }

    private func isBesideLastStroke(_ point: CGPoint) -> Bool {
        guard let last, last.page == page, let now = capture.samples.first?.time, now - last.end <= StrokeGrouping.longestPause else { return false }
        return MarkGeometry.distance(last.area, CGRect(origin: point, size: .zero)) * pageScale <= 60
    }

    // MARK: The pen

    private var markerStyle: PenStyle { PenStyle(color: marking.settings[.highlight].color, width: MarkerStripe.width, multiplies: true) }

    /// The points as they are drawn. A finger is less steady than a pencil, which tells its force.
    private var steady: [CGPoint] {
        guard capture.samples.first.map({ $0.force < 0 }) ?? true else { return points }
        calming.add(Array(points.dropFirst(calming.points.count)))
        return calming.points
    }

    private func showStroke(_ style: PenStyle) {
        guard let canvas else { return }
        let ahead = capture.predicted.map { pagePoint($0.place, canvas) }
        let mark = Mark(id: "", kind: .ink, color: style.color, opacity: style.opacity, width: style.width, multiplies: style.multiplies)
        overlay?.showLive(stroke.path(through: steady, ahead: ahead), as: mark, width: style.width, onPage: page)
    }

    private func finishStroke(_ style: PenStyle, points: [CGPoint]) {
        guard let start = capture.samples.first?.time, let end = capture.samples.last?.time else { return }
        addStroke(points, style, from: start, to: end, onPage: page, forces: capture.samples.map(\.force))
    }

    private func addStroke(_ points: [CGPoint], _ style: PenStyle, from start: TimeInterval, to end: TimeInterval, onPage page: Int, forces: [Double] = []) {
        guard !points.isEmpty else { return }
        let knowsForces = points.count == forces.count && forces.allSatisfy { $0 >= 0 }
        let drawn = StrokeThinning.thinned(Stroke(points: points, forces: knowsForces ? forces : nil), width: style.width)
        let (change, group) = StrokeGrouping.change(
            adding: drawn, from: start, to: end, style: style, page: page, pageSize: marking.pageSizes[page], after: group, marks: marking.marks(onPage: page).map(\.mark)
        )
        guard marking.add(change) else { return }
        self.group = group
        last = (page, CGRect(around: drawn.points), end)
    }

    // MARK: The highlighter

    private func showHighlight(_ found: PageSelection) {
        let corners = TextMarks.corners(of: found, pageSize: marking.pageSizes[page])
        let mark = Mark(id: "", kind: .highlight, points: corners, color: marking.settings[.highlight].color, multiplies: true)
        overlay?.showLive(mark.path.map { MarkLayers.outline($0.steps) }, as: mark, onPage: page)
    }

    private func finishHighlight(isTap: Bool) {
        guard let highlighting else { return }
        if !isTap, highlighting.hasText == false { return finishStroke(markerStyle, points: MarkerStripe.straightened(steady)) }
        let points = steady, style = markerStyle, marking = marking, page = page
        guard let start = capture.samples.first?.time, let end = capture.samples.last?.time else { return }
        isFinishing = true
        highlighting.finish(at: points.last) { [weak self] found, turn in
            if let found {
                // Dragging over words that are marked already shouldn't take that away. A tap does.
                if isTap || !marking.isMarked(found, as: .highlight, turn: turn) { marking.mark(found, as: .highlight, turn: turn) }
            } else if !isTap {
                self?.addStroke(MarkerStripe.straightened(points), style, from: start, to: end, onPage: page)
            }
            self?.overlay?.showLive(nil)
        }
    }

    // MARK: Shapes

    private func showShape() {
        guard let start = points.first, var end = points.last else { return }
        if tool == .line || tool == .arrow {
            let snapped = LineSnap.end(from: start, to: end)
            if snapped.isSnapped, !isSnapped { Haptics.selection() }
            isSnapped = snapped.isSnapped
            end = snapped.point
        }
        let style = marking.settings[tool.kind]
        let mark = Mark(id: Mark.newID(), kind: tool.kind, points: [start, end], color: style.color, opacity: style.opacity, width: style.width, modified: .wholeSecond)
        shape = mark
        guard let path = mark.path else { return }
        overlay?.showLive(MarkLayers.outline(path.steps), as: mark, width: path.width, onPage: page)
    }

    /// A tiny one was a slip.
    private func finishShape() {
        guard let shape, let start = shape.points.first, let end = shape.points.last, MarkGeometry.distance(start, end) * pageScale >= 10 else { return }
        if marking.add(.add(shape, page: page)) { marking.announce("\(tool.title) drawn") }
    }

    // MARK: The eraser

    private func erase(from first: Int) {
        guard var eraser = marking.eraser, first < points.count else { return }
        let marks = marking.erasable(onPage: page), radius = Double(Self.eraserRadius) / pageScale
        var isNew = false
        for index in max(first, 0)..<points.count {
            if eraser.work.move(from: points[max(index - 1, 0)], to: points[index], radius: radius, over: marks) { isNew = true }
        }
        guard isNew else { return }
        marking.eraser = eraser
        Haptics.selection()
        overlay?.draw(page: page)
    }

    private func finishErasing() -> Bool {
        guard let eraser = marking.eraser else { return false }
        marking.eraser = nil
        guard let change = eraser.work.change(of: marking.erasable(onPage: page), page: page) else { return false }
        guard marking.add(change) else { return true }
        marking.announce(change.summary.count == 1 ? "1 stroke erased" : "\(change.summary.count) strokes erased")
        return true
    }
}

/// Follows a finger over text, word by word. Looking up words takes a moment, so there is one question at a time, always
/// about the newest place.
@MainActor
final class TextHighlighting {
    /// nil until it is known. Without text below its beginning, the highlighter is a felt marker.
    private(set) var hasText: Bool?
    private let marking: Marking
    private let page: Int
    private let first: CGPoint
    private let show: (PageSelection) -> Void
    private var word: PageSelection?
    private var found: PageSelection?
    private var wanted: CGPoint?
    private var work: Task<Void, Never>?
    private var isCancelled = false

    init(marking: Marking, page: Int, from point: CGPoint, show: @escaping (PageSelection) -> Void) {
        self.marking = marking
        self.page = page
        self.show = show
        first = Self.fraction(point, marking.pageSizes[page])
        work = Task { await begin() }
    }

    private static func fraction(_ point: CGPoint, _ size: CGSize) -> CGPoint { CGPoint(x: point.x / max(size.width, 0.01), y: point.y / max(size.height, 0.01)) }

    private func begin() async {
        // Right after opening, the text is still being read.
        for _ in 0..<40 where marking.navigator == nil && !marking.hasReadText { try? await Task.sleep(for: .milliseconds(50)) }
        word = await marking.navigator?.word(at: first, onPage: page)
        found = word
        hasText = word != nil
        await look()
    }

    func move(to point: CGPoint) {
        wanted = Self.fraction(point, marking.pageSizes[page])
        guard work == nil, hasText == true else { return }
        work = Task { await look() }
    }

    private func look() async {
        defer { work = nil }
        guard let word, let navigator = marking.navigator, let area = word.areas.first else { return }
        while let target = wanted, !isCancelled {
            wanted = nil
            if area.contains(target) {
                found = word
            } else {
                let isBefore = target.y < area.minY || (target.y <= area.maxY && target.x < area.midX)
                let end = await navigator.word(at: target, onPage: page)
                let to = end.map { isBefore ? $0.start : $0.end } ?? target
                if let more = await navigator.selection(from: isBefore ? word.end : word.start, to: to, onPage: page) {
                    if more.text != found?.text { Haptics.selection() }
                    found = more
                }
            }
            if let found, !isCancelled { show(found) }
        }
    }

    /// `done` gets what the finger went over, or nil if there is no text.
    func finish(at point: CGPoint?, done: @escaping (PageSelection?, Int) -> Void) {
        if let point { wanted = Self.fraction(point, marking.pageSizes[page]) }
        let before = work
        marking.soon { [self] in
            await before?.value
            await look()
            guard !isCancelled else { return }
            var turn = 0
            if let found { turn = await marking.turn(of: found) }
            done(found, turn)
        }
    }

    func cancel() { isCancelled = true }
}
