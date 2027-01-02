import SwiftUI
import UIKit

/// The line being typed, on the page: its picture, the outline, and the system's own text editing in the places where
/// the letters really are. All of it is drawn in the screen's points, so it is fine at every zoom.
final class LineOverlay: UIView, PageOverlay, UITextViewDelegate, UIGestureRecognizerDelegate {
    private let editing: LineEditing
    private weak var canvas: PageCanvasView?
    private var session: LineSession?

    private let picture = CALayer()
    /// The picture of the line before this one, until the page shows the same.
    private let lastPicture = CALayer()
    private var last: LineSession?
    private let outline = CAShapeLayer()
    private let underlines = CAShapeLayer()
    private let marker = CAShapeLayer()
    private let words = UIView()
    private let field = LineTextView()
    private let beside = UITapGestureRecognizer()
    /// Where the pages were before the first line was opened.
    private var cameraBefore: PageCanvasView.Camera?
    private var width: CGFloat = 0
    private var isMoving = false
    private var isPlacing = false
    private var watches = 0
    private var keptText: String?
    /// Typed on the way from one line to the next.
    private var waiting = ""
    private var spokenLines: [SpokenLine] = []
    private var speaking: Task<Void, Never>?

    init(editing: LineEditing, canvas: PageCanvasView) {
        self.editing = editing
        self.canvas = canvas
        super.init(frame: canvas.bounds)
        clipsToBounds = true
        // Nothing slides or fades by itself.
        let still: [String: any CAAction] = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull()]
        for sublayer in [lastPicture, picture] {
            sublayer.actions = still
            sublayer.contentsGravity = .resize
            layer.addSublayer(sublayer)
        }
        addSubview(words)
        words.isAccessibilityElement = false
        for shape in [underlines, outline, marker] {
            shape.actions = still
            shape.fillColor = nil
            shape.lineWidth = 1
            shape.lineJoin = .round
            layer.addSublayer(shape)
        }
        underlines.lineWidth = 1.5
        outline.opacity = 0
        addSubview(field)
        field.isHidden = true
        field.delegate = self
        field.onEscape = { [weak self] in self?.editing.finish() }
        editing.completeInput = { [weak self] in self?.field.unmarkText() }

        beside.addTarget(self, action: #selector(tappedBeside))
        beside.isEnabled = false
        beside.delegate = self
        canvas.addGestureRecognizer(beside)
        observe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    /// Only the line itself takes touches. Everything else belongs to the pages.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let found = super.hitTest(point, with: event)
        return found === self || found === words ? nil : found
    }

    // MARK: Following the session

    private func observe() {
        watches += 1
        let watch = watches
        withObservationTracking {
            follow()
            draw()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.watches == watch else { return }
                self.observe()
                self.keepUp()
            }
        }
    }

    /// A line that grows out of sight takes the page with it.
    private func keepUp() {
        guard let plan = session?.plan, plan.text != keptText, !isMoving else { return }
        keptText = plan.text
        keepInSight()
    }

    private func follow() {
        if let next = editing.session, next !== session, editing.isTyping {
            begin(next)
        } else if session != nil, !editing.holdsKeyboard, canvas?.isTyping == true {
            end()
        }
        if editing.session == nil, session != nil { disappear() }
        if let session, editing.isTyping, field.text != session.text, field.markedTextRange == nil { refill(with: session) }
        if !editing.isEnding, !waiting.isEmpty {
            let letters = waiting
            waiting = ""
            if editing.isTyping { field.insertText(letters) }
        }
        if editing.wantsKeyboard, editing.isTyping, !field.isFirstResponder { focusSoon() }
        speakLines(ofPage: editing.spokenPage)
    }

    private func begin(_ next: LineSession) {
        let isNextLine = canvas?.isTyping == true
        if let session { keepPicture(of: session) }
        if cameraBefore == nil { cameraBefore = canvas?.camera }
        session = next
        width = canvas?.camera.width ?? 0
        canvas?.isTyping = true
        if !isNextLine { canvas?.wasMoved = false }
        beside.isEnabled = true
        keptText = nil
        clear()
        outline.opacity = 0
        field.isHidden = false
        field.undoManager?.removeAllActions()
        refill(with: next)
        isMoving = true
        if !field.isFirstResponder { field.becomeFirstResponder() }
        place(next.selection)
        Task { [weak self] in
            // By then the keyboard has said how much of the screen it takes.
            if !isNextLine { try? await Task.sleep(for: .milliseconds(80)) }
            self?.approach()
        }
    }

    private func refill(with session: LineSession) {
        let selection = session.selection
        isPlacing = true
        field.text = session.text
        isPlacing = false
        place(selection)
    }

    private func approach() {
        guard let session, let canvas, editing.isTyping else { return isMoving = false }
        let line = session.line
        canvas.show(line: line.corners, fontSize: line.fontSize, focus: caretPoint(of: session), onPage: line.page, mayZoom: true) { [weak self] in
            guard let self else { return }
            self.isMoving = false
            self.keepInSight()
            self.observe()
            if self.editing.isTyping { self.fade(self.outline, to: 1) }
            UIAccessibility.post(notification: .layoutChanged, argument: self.field)
        }
    }

    /// The picture of the line stays until the page shows the same.
    private func end() {
        beside.isEnabled = false
        field.resignFirstResponder()
        field.isHidden = true
        canvas?.isTyping = false
    }

    private func disappear() {
        if canvas?.isTyping == true { end() }
        session = nil
        fade(outline, to: 0)
        clear()
        if let cameraBefore, let canvas, !canvas.wasMoved, cameraBefore.width == canvas.camera.width { canvas.move(to: cameraBefore, animated: true) }
        cameraBefore = nil
    }

    private func keepPicture(of session: LineSession) {
        guard session.picture?.kind == .checked else { return }
        last = session
        lastPicture.contents = picture.contents
        lastPicture.frame = picture.frame
        let page = session.line.page
        Task { [weak self] in
            await self?.canvas?.redrawn(page: page)
            guard let self, self.last === session else { return }
            self.last = nil
            self.lastPicture.contents = nil
        }
    }

    private func clear() {
        picture.contents = nil
        underlines.path = nil
        words.subviews.forEach { $0.removeFromSuperview() }
    }

    private func fade(_ layer: CALayer, to opacity: Float) {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = layer.presentation()?.opacity ?? layer.opacity
        animation.duration = UIAccessibility.isReduceMotionEnabled ? 0.15 : (opacity == 0 ? 0.45 : 0.2)
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.opacity = opacity
        layer.add(animation, forKey: "fade")
    }

    // MARK: Following the pages

    func pagesMoved() { if !isMoving { draw() } }

    func pagesSettled() {
        guard let canvas else { return }
        if !isMoving { session?.shown(pageWidth: canvas.pageWidth, isNight: editing.isNight) }
        draw()
        speakLines(ofPage: editing.spokenPage)
    }

    func roomChanged() {
        guard session != nil, editing.isTyping, !isMoving, let canvas else { return }
        guard canvas.camera.width == width else {
            // The phone was turned, which also took the zoom back.
            width = canvas.camera.width
            isMoving = true
            return approach()
        }
        keepInSight()
    }

    private func keepInSight() {
        guard let session, let canvas, editing.isTyping else { return }
        let corners = session.layout?.outline ?? session.line.corners
        canvas.show(line: corners, fontSize: session.line.fontSize, focus: caretPoint(of: session), onPage: session.line.page, mayZoom: false) {}
        session.shown(pageWidth: canvas.pageWidth, isNight: editing.isNight)
    }

    // MARK: Where things are

    /// The start of the line, how far its carets are along it, all in the page's points.
    private struct Track {
        let start: LineLayout.Caret
        let columns: [(offset: Int, distance: CGFloat)]

        var length: CGFloat { columns.last?.distance ?? 0 }

        func distance(at offset: Int) -> CGFloat { (columns.last { $0.offset <= offset } ?? columns.first)?.distance ?? 0 }

        /// `up` is in parts of 1 em from the baseline.
        func point(_ distance: CGFloat, up: CGFloat) -> CGPoint {
            let size = max(hypot(start.up.x, start.up.y), 0.0001)
            return CGPoint(
                x: start.point.x - start.up.y / size * distance + start.up.x * up, y: start.point.y + start.up.x / size * distance + start.up.y * up
            )
        }
    }

    private func track(of session: LineSession) -> Track {
        if session.standIn == nil, let layout = session.layout { return Track(start: layout.caret(at: 0), columns: layout.columns) }
        // In the app's own type, because the edit is refused.
        let line = session.line, corners = line.corners, text = (session.standIn ?? line.text)
        var up = CGPoint(x: 0, y: -line.fontSize)
        if corners.count == 4 {
            let x = corners[3].x - corners[0].x, y = corners[3].y - corners[0].y, length = max(hypot(x, y), 0.001)
            up = CGPoint(x: x / length * line.fontSize, y: y / length * line.fontSize)
        }
        let font = Self.font(100)
        var columns: [(offset: Int, distance: CGFloat)] = [(0, 0)], offset = 0
        for index in text.indices {
            offset += text[index].utf16.count
            columns.append((offset, (String(text[...index]) as NSString).size(withAttributes: [.font: font]).width / 100 * line.fontSize))
        }
        return Track(start: LineLayout.Caret(point: line.baselineStart, up: up), columns: columns)
    }

    private func caretPoint(of session: LineSession) -> CGPoint {
        let track = track(of: session)
        return track.point(track.distance(at: session.selection.upperBound), up: 0.35)
    }

    // MARK: Drawing

    private var ink: UIColor { editing.isNight ? AppColor.ribbonAtNight : AppColor.ribbon }

    private func draw() {
        drawCallout()
        if let last { lay(lastPicture, over: last) }
        // While the pages fly to the line, only the page itself is to be seen.
        guard let session, let canvas, !isMoving else { return }
        let page = session.line.page
        func place(_ point: CGPoint) -> CGPoint { canvas.place(point, onPage: page) }

        picture.contents = session.picture?.image
        lay(picture, over: session)
        guard editing.isTyping else { return underlines.path = nil }

        words.subviews.forEach { $0.removeFromSuperview() }
        let track = track(of: session)
        if let text = session.standIn {
            let label = word(text, at: place(track.start.point), up: screen(track.start.up), color: editing.isNight ? .lightGray : .darkGray)
            if session.picture == nil { label.backgroundColor = editing.isNight ? AppColor.nightPage : .white }
        }
        let lines = UIBezierPath()
        if session.standIn == nil, let layout = session.layout {
            for mark in layout.missing {
                let label = word(mark.text, at: place(mark.place.start), up: screen(mark.place.up), color: ink)
                let wanted = distance(place(mark.place.start), place(mark.place.end))
                if label.bounds.width > wanted, wanted > 1 { label.transform = label.transform.scaledBy(x: wanted / label.bounds.width, y: 1) }
            }
            for mark in layout.foreign {
                let drop = 0.16
                lines.move(to: place(CGPoint(x: mark.place.start.x - mark.place.up.x * drop, y: mark.place.start.y - mark.place.up.y * drop)))
                lines.addLine(to: place(CGPoint(x: mark.place.end.x - mark.place.up.x * drop, y: mark.place.end.y - mark.place.up.y * drop)))
            }
        }
        underlines.path = lines.cgPath
        underlines.strokeColor = ink.cgColor

        let corners = [track.point(0, up: -0.25), track.point(track.length, up: -0.25), track.point(track.length, up: 0.92), track.point(0, up: 0.92)].map(place)
        outline.path = frame(around: corners, by: 4)
        outline.strokeColor = ink.withAlphaComponent(0.45).cgColor

        // The text view lies along the line, so that for the system this is ordinary, upright text.
        let scale = canvas.pointSize(onPage: page)
        let size = CGSize(width: distance(corners[0], corners[1]), height: distance(corners[0], corners[3]))
        field.tintColor = ink
        field.lay(
            columns: track.columns.map { ($0.offset, $0.distance * scale) }, size: size,
            center: CGPoint(x: (corners[0].x + corners[2].x) / 2, y: (corners[0].y + corners[2].y) / 2),
            angle: atan2(track.start.up.x, -track.start.up.y)
        )
    }

    private func lay(_ layer: CALayer, over session: LineSession) {
        guard let shown = session.picture, let canvas else { return layer.contents = nil }
        let area = shown.part.area, size = session.pageSize, page = session.line.page
        let first = canvas.place(CGPoint(x: area.minX * size.width, y: area.minY * size.height), onPage: page)
        let last = canvas.place(CGPoint(x: area.maxX * size.width, y: area.maxY * size.height), onPage: page)
        layer.frame = CGRect(x: first.x, y: first.y, width: last.x - first.x, height: last.y - first.y)
    }

    /// Words in the app's own type, which nobody takes for the document's.
    @discardableResult
    private func word(_ text: String, at start: CGPoint, up: CGPoint, color: UIColor) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = Self.font(min(max(hypot(up.x, up.y), 1), 400))
        label.textColor = color
        label.isAccessibilityElement = false
        label.sizeToFit()
        // Turned around the start of its baseline.
        label.layer.anchorPoint = CGPoint(x: 0, y: label.font.ascender / max(label.bounds.height, 1))
        label.center = start
        label.transform = CGAffineTransform(rotationAngle: atan2(up.x, -up.y))
        words.addSubview(label)
        return label
    }

    private static func font(_ size: CGFloat) -> UIFont { UIFont(name: AppFont.Weight.regular.fontName, size: size) ?? .systemFont(ofSize: size) }

    private func screen(_ vector: CGPoint) -> CGPoint {
        guard let canvas, let session else { return .zero }
        let scale = canvas.pointSize(onPage: session.line.page)
        return CGPoint(x: vector.x * scale, y: vector.y * scale)
    }

    private func distance(_ first: CGPoint, _ second: CGPoint) -> CGFloat { hypot(first.x - second.x, first.y - second.y) }

    /// Around a rectangle that can be turned.
    private func frame(around corners: [CGPoint], by margin: CGFloat) -> CGPath {
        guard corners.count == 4 else { return CGMutablePath() }
        let width = distance(corners[0], corners[1]), height = distance(corners[0], corners[3])
        let angle = atan2(corners[3].x - corners[0].x, corners[0].y - corners[3].y)
        let box = CGRect(x: -margin, y: -height - margin, width: width + 2 * margin, height: height + 2 * margin)
        var transform = CGAffineTransform(translationX: corners[0].x, y: corners[0].y).rotated(by: angle)
        return CGPath(roundedRect: box, cornerWidth: 3, cornerHeight: 3, transform: &transform)
    }

    private func drawCallout() {
        guard let callout = editing.callout, callout.corners.count == 4, let canvas else { return marker.path = nil }
        marker.path = frame(around: callout.corners.map { canvas.place($0, onPage: callout.page) }, by: 4)
        marker.strokeColor = UIColor.gray.cgColor
        marker.lineDashPattern = [3, 3]
    }

    // MARK: Typing

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard editing.acceptsChanges else {
            if editing.isMovingOn, !text.contains(where: \.isNewline) { waiting += text }
            return false
        }
        if text == "\n" {
            editing.finish()
            return false
        }
        // A line has one line, whatever is pasted.
        if text.contains(where: \.isNewline) {
            textView.selectedRange = range
            textView.insertText(String(text.trimmingCharacters(in: .newlines).map { $0.isNewline ? " " : $0 }))
            return false
        }
        return true
    }

    func textViewDidChange(_ textView: UITextView) {
        guard !isPlacing else { return }
        session?.type(field.text, selection: field.range)
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        // While typing, this comes before the text itself is passed on.
        guard !isPlacing, let session, editing.isTyping, field.text == session.text, session.selection != field.range else { return }
        session.select(field.range)
    }

    func textViewDidBeginEditing(_ textView: UITextView) { editing.wantsKeyboard = false }

    /// Only what can be done to one line of a document.
    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        UIMenu(children: suggestedActions.filter { ($0 as? UIMenu)?.identifier == .standardEdit })
    }

    private func focusSoon() {
        // A sheet on its way out still holds the keyboard.
        Task { [weak self] in
            for _ in 0..<20 {
                guard let self, self.editing.isTyping, !self.field.isFirstResponder else { return }
                if self.window != nil, self.field.becomeFirstResponder() { return }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func place(_ range: Range<Int>) {
        isPlacing = true
        field.selectedRange = NSRange(location: range.lowerBound, length: range.count)
        isPlacing = false
        session?.select(range)
    }

    // MARK: Touch

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !(touch.view?.isDescendant(of: field) ?? false)
    }

    @objc private func tappedBeside(_ gesture: UITapGestureRecognizer) {
        // A double tap has a second tap, which comes while the page is on its way.
        guard let canvas, !isMoving else { return }
        let (page, point) = canvas.place(of: gesture), size = canvas.pageSize(page)
        editing.tappedBeside(
            page: page, at: CGPoint(x: point.x * size.width, y: point.y * size.height), place: gesture.location(in: canvas),
            reach: 14 / max(canvas.pointSize(onPage: page), 0.0001)
        )
    }

    // MARK: VoiceOver

    /// Three fingers turn the page, as they do while reading.
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard !editing.isTyping, let canvas else { return false }
        let step: Int
        switch direction {
        case .down, .left, .next: step = 1
        case .up, .right, .previous: step = -1
        @unknown default: return false
        }
        guard canvas.turnPage(by: step) else { return false }
        UIAccessibility.post(notification: .pageScrolled, argument: nil)
        return true
    }

    /// The lines of the page take the page's place, each where it is, so that they can be found and chosen by touch.
    private func speakLines(ofPage page: Int?) {
        speaking?.cancel()
        guard let page, UIAccessibility.isVoiceOverRunning, let canvas else {
            spokenLines = []
            canvas?.setPagesHidden(editing.holdsKeyboard, by: self)
            accessibilityElements = editing.holdsKeyboard ? [field] : []
            return
        }
        speaking = Task { [weak self, editing] in
            let lines = await editing.lines(onPage: page)
            guard !Task.isCancelled, let self else { return }
            let origin = canvas.place(.zero, onPage: page), scale = canvas.pointSize(onPage: page)
            self.spokenLines = lines.map { line in
                let spoken = SpokenLine(accessibilityContainer: self)
                spoken.accessibilityFrameInContainerSpace = CGRect(
                    x: origin.x + line.bounds.minX * scale, y: origin.y + line.bounds.minY * scale, width: line.bounds.width * scale, height: line.bounds.height * scale
                )
                spoken.accessibilityLabel = line.text
                spoken.accessibilityTraits = line.isEditable ? .button : .staticText
                spoken.accessibilityHint = line.isEditable ? "Changes this line" : line.refusal?.explanation
                spoken.onActivate = { editing.choose(line) }
                return spoken
            }
            canvas.setPagesHidden(!self.spokenLines.isEmpty, by: self)
            self.accessibilityElements = self.spokenLines
        }
    }
}

private final class SpokenLine: UIAccessibilityElement {
    var onActivate: (() -> Void)?

    override func accessibilityActivate() -> Bool {
        onActivate?()
        return onActivate != nil
    }
}

/// The system's text editing with its carets moved to where the document's letters are. Its own letters are invisible,
/// because the page shows them.
private final class LineTextView: UITextView {
    var onEscape: (() -> Void)?
    private var columns: [(offset: Int, x: CGFloat)] = [(0, 0)]

    init() {
        super.init(frame: .zero, textContainer: nil)
        backgroundColor = .clear
        textColor = .clear
        // Small, so that the invisible letters never need a second line or a scroll.
        font = .systemFont(ofSize: 0.5)
        isScrollEnabled = false
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = false
        textContainer.size = CGSize(width: 100_000, height: 1_000)
        clipsToBounds = false
        textDragInteraction?.isEnabled = false
        returnKeyType = .done
        // What is typed is what goes on the page. Nothing changes a word by itself.
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        if #available(iOS 18, *) { writingToolsBehavior = .none }
        accessibilityLabel = "Line"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    var range: Range<Int> { selectedRange.location == NSNotFound ? 0..<0 : selectedRange.location..<selectedRange.location + selectedRange.length }

    func lay(columns: [(offset: Int, x: CGFloat)], size: CGSize, center: CGPoint, angle: CGFloat) {
        let isSame = columns.count == self.columns.count && zip(columns, self.columns).allSatisfy { $0.offset == $1.offset && abs($0.x - $1.x) < 0.1 }
            && abs(bounds.width - size.width) < 0.1 && abs(bounds.height - size.height) < 0.1
        self.columns = columns
        transform = .identity
        bounds = CGRect(origin: .zero, size: size)
        self.center = center
        transform = CGAffineTransform(rotationAngle: angle)
        // The letters arrive a moment after the key, and the caret has to follow them.
        if !isSame {
            for case let display as UITextSelectionDisplayInteraction in interactions { display.setNeedsSelectionUpdate() }
        }
    }

    private func x(_ position: UITextPosition) -> CGFloat {
        let offset = offset(from: beginningOfDocument, to: position)
        // A letter that isn't laid out yet is put behind the last one.
        return (columns.last { $0.offset <= offset } ?? columns[0]).x
    }

    override func caretRect(for position: UITextPosition) -> CGRect { CGRect(x: x(position) - 1, y: 0, width: 2, height: bounds.height) }

    override func firstRect(for range: UITextRange) -> CGRect {
        let start = x(range.start)
        return CGRect(x: start, y: 0, width: max(x(range.end) - start, 1), height: bounds.height)
    }

    override func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { range.isEmpty ? [] : [LineSelectionRect(firstRect(for: range))] }

    override func closestPosition(to point: CGPoint) -> UITextPosition? {
        let offset = columns.min { abs($0.x - point.x) < abs($1.x - point.x) }?.offset ?? 0
        return position(from: beginningOfDocument, offset: min(offset, (text as NSString).length))
    }

    override func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        guard let found = closestPosition(to: point) else { return nil }
        if compare(found, to: range.start) == .orderedAscending { return range.start }
        return compare(found, to: range.end) == .orderedDescending ? range.end : found
    }

    override func characterRange(at point: CGPoint) -> UITextRange? {
        guard let index = columns.lastIndex(where: { $0.x <= point.x }) ?? columns.indices.first, index + 1 < columns.count,
              let start = position(from: beginningOfDocument, offset: columns[index].offset),
              let end = position(from: beginningOfDocument, offset: columns[index + 1].offset) else { return nil }
        return textRange(from: start, to: end)
    }

    /// Small letters are hard to hit.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // The handles of a selection need room. Otherwise the lines above and below are close, and they count too.
        let margin = selectedRange.length > 0 ? max(10, (minimumTarget - bounds.height) / 2) : 4
        return bounds.insetBy(dx: -22, dy: -margin).contains(point)
    }

    override var keyCommands: [UIKeyCommand]? { [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escape))] }

    @objc private func escape() { onEscape?() }

    override func accessibilityPerformEscape() -> Bool {
        onEscape?()
        return true
    }
}

private final class LineSelectionRect: UITextSelectionRect {
    private let area: CGRect

    init(_ area: CGRect) { self.area = area }

    override var rect: CGRect { area }
    override var writingDirection: NSWritingDirection { .leftToRight }
    override var containsStart: Bool { true }
    override var containsEnd: Bool { true }
    override var isVertical: Bool { false }
}
