import SwiftUI
import UIKit

/// The line being typed, on the page: its picture, the outline, the caret and the selection. All of it is drawn in the
/// screen's own points, so it is fine at every zoom. The typing itself goes through a text field that can't be seen.
final class LineOverlay: UIView, PageOverlay, UITextFieldDelegate, UIGestureRecognizerDelegate, UIEditMenuInteractionDelegate {
    private let editing: LineEditing
    private weak var canvas: PageCanvasView?
    private var session: LineSession?

    private let picture = CALayer()
    private let selection = CAShapeLayer()
    private let outline = CAShapeLayer()
    private let underlines = CAShapeLayer()
    private let caret = UIView()
    private let words = UIView()
    private let field = LineField()
    private let marker = CAShapeLayer()
    private var typingGestures: [UIGestureRecognizer] = []
    private lazy var menu = UIEditMenuInteraction(delegate: self)
    /// Where the pages were before the line was opened.
    private var cameraBefore: PageCanvasView.Camera?
    private var isMoving = false
    private var width: CGFloat = 0
    private var watches = 0
    private var keptText: String?
    private var caretBeforeTap: Int?
    private var isDragging = false
    private var spokenLines: [SpokenLine] = []
    private var speaking: Task<Void, Never>?

    init(editing: LineEditing, canvas: PageCanvasView) {
        self.editing = editing
        self.canvas = canvas
        super.init(frame: canvas.bounds)
        clipsToBounds = true
        for shape in [selection, outline, underlines, marker] {
            shape.fillColor = nil
            shape.lineWidth = 1
            shape.lineJoin = .round
        }
        underlines.lineWidth = 1.5
        // Nothing slides or fades by itself.
        let still: [String: any CAAction] = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull()]
        picture.actions = still
        for shape in [selection, outline, underlines, marker] { shape.actions = still }
        picture.contentsGravity = .resize
        layer.addSublayer(picture)
        layer.addSublayer(selection)
        addSubview(words)
        for shape in [underlines, outline, marker] { layer.addSublayer(shape) }
        addSubview(caret)
        addSubview(field)
        outline.opacity = 0
        caret.isHidden = true
        caret.layer.cornerRadius = 1
        words.isAccessibilityElement = false

        field.delegate = self
        field.addTarget(self, action: #selector(typed), for: .editingChanged)
        field.onEscape = { [weak self] in self?.editing.cancel() }

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        let twice = UITapGestureRecognizer(target: self, action: #selector(tappedTwice))
        twice.numberOfTapsRequired = 2
        let drag = UILongPressGestureRecognizer(target: self, action: #selector(dragged))
        drag.minimumPressDuration = 0.25
        typingGestures = [tap, twice, drag]
        for gesture in typingGestures {
            gesture.isEnabled = false
            gesture.delegate = self
            canvas.addGestureRecognizer(gesture)
        }
        canvas.addInteraction(menu)
        observe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    /// Touches belong to the pages. The gestures of the line are on the canvas too.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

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
        let isTyping = editing.isTyping
        if let next = editing.session, next !== session, isTyping {
            begin(next)
        } else if let session, !isTyping, canvas?.isTyping == true {
            end(session)
        }
        if editing.session == nil, session != nil, !isTyping { disappear() }
        if editing.wantsKeyboard, isTyping, !field.isFirstResponder { focusSoon() }
        speakLines(ofPage: editing.spokenPage)
    }

    private func begin(_ next: LineSession) {
        session = next
        cameraBefore = canvas?.camera
        width = canvas?.camera.width ?? 0
        canvas?.isTyping = true
        canvas?.wasMoved = false
        typingGestures.forEach { $0.isEnabled = true }
        outline.opacity = 0
        keptText = nil
        clear()
        field.text = next.text
        field.accessibilityLabel = "Line"
        // A text field puts its caret at the end when it gets the keyboard, now or a moment later.
        let start = next.selection
        field.becomeFirstResponder()
        place(start)
        DispatchQueue.main.async { [weak self] in
            if let self, self.session === next, next.text == self.field.text, !next.isChanged { self.place(start) }
        }
        // By then the keyboard has said how much of the screen it takes.
        isMoving = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            self?.approach()
        }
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

    /// The keyboard goes at once. The picture of the line stays until the page shows the same.
    private func end(_ session: LineSession) {
        typingGestures.forEach { $0.isEnabled = false }
        caret.isHidden = true
        menu.dismissMenu()
        field.resignFirstResponder()
        canvas?.isTyping = false
    }

    private func disappear() {
        session = nil
        fade(outline, to: 0)
        clear()
        field.text = ""
        field.frame = .zero
        if let cameraBefore, let canvas, !canvas.wasMoved, cameraBefore.width == canvas.camera.width { canvas.move(to: cameraBefore, animated: true) }
        cameraBefore = nil
    }

    private func clear() {
        picture.contents = nil
        selection.path = nil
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

    private func caretPoint(of session: LineSession) -> CGPoint {
        let place = caretPlace(of: session)
        return CGPoint(x: place.point.x + place.up.x * 0.35, y: place.point.y + place.up.y * 0.35)
    }

    // MARK: Drawing

    private var ink: UIColor { editing.isNight ? AppColor.ribbonAtNight : AppColor.ribbon }

    private func draw() {
        drawCallout()
        // While the pages fly to the line, only the page itself is to be seen.
        guard let session, let canvas, !isMoving else { return }
        let page = session.line.page, size = session.pageSize
        func place(_ point: CGPoint) -> CGPoint { canvas.place(point, onPage: page) }

        if let shown = session.picture {
            let area = shown.part.area, first = place(CGPoint(x: area.minX * size.width, y: area.minY * size.height))
            let last = place(CGPoint(x: area.maxX * size.width, y: area.maxY * size.height))
            picture.contents = shown.image
            picture.frame = CGRect(x: first.x, y: first.y, width: last.x - first.x, height: last.y - first.y)
        } else {
            picture.contents = nil
        }
        guard editing.isTyping else {
            selection.path = nil
            underlines.path = nil
            return
        }

        words.subviews.forEach { $0.removeFromSuperview() }
        var edge = session.layout?.outline ?? session.line.corners
        if let text = session.standIn {
            let start = standInStart(of: session)
            let label = word(text, at: place(start.point), up: screen(start.up), color: editing.isNight ? .lightGray : .darkGray)
            if session.picture == nil { label.backgroundColor = editing.isNight ? AppColor.nightPage : .white }
            let end = standInCaret(of: session, at: text.utf16.count).point
            edge = edge.indices.map { index in
                let up = index < 2 ? -0.25 : 0.92, base = index == 1 || index == 2 ? end : start.point
                return CGPoint(x: base.x + start.up.x * up, y: base.y + start.up.y * up)
            }
        }
        for mark in session.standIn == nil ? session.layout?.missing ?? [] : [] {
            let label = word(mark.text, at: place(mark.place.start), up: screen(mark.place.up), color: ink)
            let wanted = distance(place(mark.place.start), place(mark.place.end))
            if label.bounds.width > wanted, wanted > 1 { label.transform = label.transform.scaledBy(x: wanted / label.bounds.width, y: 1) }
        }

        let lines = UIBezierPath()
        for mark in session.standIn == nil ? session.layout?.foreign ?? [] : [] {
            let drop = 0.16
            lines.move(to: place(CGPoint(x: mark.place.start.x - mark.place.up.x * drop, y: mark.place.start.y - mark.place.up.y * drop)))
            lines.addLine(to: place(CGPoint(x: mark.place.end.x - mark.place.up.x * drop, y: mark.place.end.y - mark.place.up.y * drop)))
        }
        underlines.path = lines.cgPath
        underlines.strokeColor = ink.cgColor

        outline.path = frame(around: edge.map(place), by: 4)
        outline.strokeColor = ink.withAlphaComponent(0.75).cgColor
        let corners = session.standIn == nil ? session.layout?.corners(of: session.selection) : nil
        selection.path = corners.map { frame(around: $0.map(place), by: 0) }
        selection.fillColor = ink.withAlphaComponent(0.2).cgColor

        drawCaret(of: session)
        let box = (outline.path?.boundingBoxOfPath ?? .zero).insetBy(dx: 0, dy: -4).intersection(canvas.freeArea)
        if !box.isNull, field.frame != box { field.frame = box }
    }

    private func drawCaret(of session: LineSession) {
        guard let canvas, field.isFirstResponder, session.selection.isEmpty else { return caret.isHidden = true }
        let place = caretPlace(of: session), up = screen(place.up)
        let point = canvas.place(place.point, onPage: session.line.page), size = hypot(up.x, up.y)
        guard size > 0 else { return }
        let middle = CGPoint(x: point.x + up.x * 0.33, y: point.y + up.y * 0.33)
        let wasHidden = caret.isHidden, moved = distance(caret.center, middle) > 0.5
        caret.isHidden = false
        caret.transform = .identity
        caret.bounds = CGRect(x: 0, y: 0, width: 2, height: max(size * 1.15, 12))
        caret.center = middle
        caret.transform = CGAffineTransform(rotationAngle: atan2(up.x, -up.y))
        caret.backgroundColor = ink
        guard wasHidden || moved else { return }
        // Steady while it moves, like the system's.
        let blink = CAKeyframeAnimation(keyPath: "opacity")
        blink.values = [1, 1, 0, 0, 1]
        blink.keyTimes = [0, 0.5, 0.6, 0.9, 1]
        blink.duration = 1.1
        blink.repeatCount = .infinity
        caret.layer.add(blink, forKey: "blink")
    }

    private func caretPlace(of session: LineSession) -> LineLayout.Caret {
        if session.standIn == nil, let layout = session.layout { return layout.caret(at: session.selection.upperBound) }
        return standInCaret(of: session, at: session.standIn == nil ? 0 : session.selection.upperBound)
    }

    private func standInStart(of session: LineSession) -> LineLayout.Caret {
        let line = session.line, corners = line.corners
        guard corners.count == 4 else { return LineLayout.Caret(point: line.baselineStart, up: CGPoint(x: 0, y: -line.fontSize)) }
        let up = CGPoint(x: corners[3].x - corners[0].x, y: corners[3].y - corners[0].y), length = max(hypot(up.x, up.y), 0.001)
        return LineLayout.Caret(point: line.baselineStart, up: CGPoint(x: up.x / length * line.fontSize, y: up.y / length * line.fontSize))
    }

    private func standInCaret(of session: LineSession, at offset: Int) -> LineLayout.Caret {
        let start = standInStart(of: session), text = (session.standIn ?? "") as NSString
        let width = (text.substring(to: min(offset, text.length)) as NSString).size(withAttributes: [.font: Self.font(100)]).width / 100
        return LineLayout.Caret(point: CGPoint(x: start.point.x - start.up.y * width, y: start.point.y + start.up.x * width), up: start.up)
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
        let angle = width > 0.01 ? atan2(corners[1].y - corners[0].y, corners[1].x - corners[0].x) : atan2(corners[3].x - corners[0].x, corners[0].y - corners[3].y)
        let box = CGRect(x: -margin, y: -height - margin, width: width + 2 * margin, height: height + 2 * margin)
        var transform = CGAffineTransform(translationX: corners[0].x, y: corners[0].y).rotated(by: angle)
        return CGPath(roundedRect: box, cornerWidth: margin > 0 ? 3 : 0, cornerHeight: margin > 0 ? 3 : 0, transform: &transform)
    }

    private func drawCallout() {
        guard let callout = editing.callout, callout.corners.count == 4, let canvas else { return marker.path = nil }
        marker.path = frame(around: callout.corners.map { canvas.place($0, onPage: callout.page) }, by: 4)
        marker.strokeColor = UIColor.gray.cgColor
        marker.lineDashPattern = [3, 3]
    }

    // MARK: Typing

    @objc private func typed() {
        session?.type(field.text ?? "", selection: field.range)
    }

    func textFieldDidChangeSelection(_ textField: UITextField) {
        guard let session, editing.isTyping else { return }
        // While typing, this comes before `typed`.
        if field.text == session.text { session.select(field.range) }
    }

    func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        session?.acceptsChanges ?? false
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        editing.finish()
        return false
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        editing.wantsKeyboard = false
        draw()
    }

    func textFieldDidEndEditing(_ textField: UITextField) { draw() }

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
        guard let start = field.position(from: field.beginningOfDocument, offset: range.lowerBound),
              let end = field.position(from: start, offset: range.count) else { return }
        field.selectedTextRange = field.textRange(from: start, to: end)
        session?.select(range)
    }

    // MARK: Touch

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        typingGestures.contains(gesture) && typingGestures.contains(other)
    }

    private func isOnLine(_ point: CGPoint) -> Bool {
        (outline.path?.boundingBoxOfPath ?? .null).insetBy(dx: -24, dy: -20).contains(point)
    }

    private func offset(at point: CGPoint) -> Int? {
        guard let session, let canvas else { return nil }
        let place = canvas.pagePoint(point, onPage: session.line.page)
        guard session.standIn != nil else { return session.layout?.offset(nearest: place) }
        let text = session.standIn ?? "", offsets = text.indices.map { text.utf16.distance(from: text.startIndex, to: $0) } + [text.utf16.count]
        return offsets.min { distance(standInCaret(of: session, at: $0).point, place) < distance(standInCaret(of: session, at: $1).point, place) }
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        guard isOnLine(point), let offset = offset(at: point) else { return editing.tappedBeside(point, on: canvas) }
        let isAgain = field.isFirstResponder && session?.selection == offset..<offset
        caretBeforeTap = offset
        if !field.isFirstResponder { field.becomeFirstResponder() }
        place(offset..<offset)
        if isAgain { showMenu(at: point) } else { menu.dismissMenu() }
    }

    @objc private func tappedTwice(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        guard let session, isOnLine(point), let offset = caretBeforeTap ?? offset(at: point) else { return }
        place(LineLayout.word(at: offset, in: session.text))
        showMenu(at: point)
    }

    @objc private func dragged(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: self)
        if gesture.state == .began { isDragging = isOnLine(point) }
        guard isDragging, gesture.state != .cancelled, gesture.state != .failed, let offset = offset(at: point) else { return }
        if session?.selection != offset..<offset {
            place(offset..<offset)
            Haptics.selection()
        }
        if gesture.state == .ended { showMenu(at: point) }
    }

    private func showMenu(at point: CGPoint) {
        guard let canvas else { return }
        menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: convert(point, to: canvas)))
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let session, editing.isTyping else { return nil }
        if !suggestedActions.isEmpty { return UIMenu(children: suggestedActions) }
        var actions: [UIAction] = []
        if !session.selection.isEmpty {
            actions.append(UIAction(title: "Cut") { [field] _ in field.cut(nil) })
            actions.append(UIAction(title: "Copy") { [field] _ in field.copy(nil) })
        }
        if UIPasteboard.general.hasStrings { actions.append(UIAction(title: "Paste") { [field] _ in field.paste(nil) }) }
        if !session.text.isEmpty { actions.append(UIAction(title: "Select all") { [field] _ in field.selectAll(nil) }) }
        return actions.isEmpty ? nil : UIMenu(children: actions)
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
            canvas?.setPagesHidden(editing.isTyping)
            accessibilityElements = editing.isTyping ? [field] : []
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
            canvas.setPagesHidden(!self.spokenLines.isEmpty)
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

/// Takes the keyboard. Its own text, caret and selection are invisible: the page shows them.
private final class LineField: UITextField {
    var onEscape: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        textColor = .clear
        tintColor = .clear
        backgroundColor = .clear
        borderStyle = .none
        returnKeyType = .done
        // What is typed is what goes on the page. Nothing changes a word by itself.
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    var range: Range<Int> {
        guard let selected = selectedTextRange else { return 0..<0 }
        let start = offset(from: beginningOfDocument, to: selected.start)
        return start..<max(start, offset(from: beginningOfDocument, to: selected.end))
    }

    override var keyCommands: [UIKeyCommand]? { [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escape))] }

    @objc private func escape() { onEscape?() }

    override func accessibilityPerformEscape() -> Bool {
        onEscape?()
        return true
    }
}
