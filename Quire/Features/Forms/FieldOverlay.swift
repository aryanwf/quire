import SwiftUI
import UIKit

/// The form on the pages: a faint tint where something can be filled in, the field that is typed in, and values that the pictures
/// of the pages don't show yet.
final class FieldOverlay: UIView, PageOverlay, UITextFieldDelegate, UITextViewDelegate, UIGestureRecognizerDelegate {
    private let filling: Filling
    private let signing: Signing
    private(set) weak var canvas: PageCanvasView?
    private let values = UIView(), tints = UIView()
    private var sheets: [Int: FieldTintView] = [:]
    private var inputs: [Int: FieldInputView] = [:]
    private var ticks: [Int: FieldTickView] = [:]
    private var active: FieldInputView?
    /// Has the keyboard while a list is the open field.
    private let holder = FieldLine()
    private lazy var menu = FieldMenu(filling: filling)
    private lazy var elements = FieldElements(filling: filling, signing: signing, overlay: self)
    private let beside = UITapGestureRecognizer()
    /// Where the pages were before the first field was opened.
    private var before: (camera: PageCanvasView.Camera, page: Int)?
    private var width: CGFloat = 0
    /// The pages are on their way to the field.
    private var isMoving = false
    private var isPlacing = false
    private var watches = 0
    private var papers: [String: UIColor] = [:]

    init(filling: Filling, signing: Signing, canvas: PageCanvasView) {
        self.filling = filling
        self.signing = signing
        self.canvas = canvas
        super.init(frame: canvas.bounds)
        clipsToBounds = true
        addSubview(values)
        addSubview(tints)
        tints.isUserInteractionEnabled = false
        tints.alpha = 0
        addSubview(menu.button)
        addSubview(holder)
        holder.isQuiet = true
        holder.delegate = self
        holder.tintColor = .clear
        holder.isAccessibilityElement = false
        filling.completeInput = { [weak self] in self?.completeInput() }
        beside.addTarget(self, action: #selector(tappedBeside))
        beside.isEnabled = false
        beside.delegate = self
        canvas.addGestureRecognizer(beside)
        filling.overlay = self
        NotificationCenter.default.addObserver(self, selector: #selector(contrastChanged), name: UIAccessibility.darkerSystemColorsStatusDidChangeNotification, object: nil)
        observe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    /// Only the open field takes touches. Everything else belongs to the pages.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let active, let found = active.hitTest(convert(point, to: active), with: event) { return found }
        // Here the system opens the menu by itself, and only from a button that was touched.
        guard !FieldMenu.opensByItself, filling.isTypingAllowed, let canvas else { return nil }
        let page = canvas.page(at: point)
        guard let field = filling.field(onPage: page, at: canvas.pagePoint(point, onPage: page)), field.canFill, field.kind.isChoice,
              !field.traits.contains(.locked) else { return nil }
        menu.prepare(for: field, frame: frame(of: field))
        return menu.button
    }

    // MARK: Following

    private func observe() {
        watches += 1
        let watch = watches
        withObservationTracking {
            update()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.watches == watch else { return }
                self.observe()
            }
        }
    }

    /// Brings everything up to date. Cheap if nothing has changed.
    func update() {
        follow(filling.open)
        showValues()
        showTints()
        if filling.wantsKeyboard, active != nil, !isFirst { focusSoon() }
        // What VoiceOver says depends on these as well.
        _ = (filling.names, filling.isRestricted)
        elements.updateSoon()
    }

    private var isFirst: Bool { active?.input?.isFirstResponder == true || holder.isFirstResponder }

    private func follow(_ open: Filling.Open?) {
        if let open {
            if active?.field.id != open.field.id || (active?.input != nil) != open.isText { begin(open) }
            if let active, !open.isText { active.accessibilityValue = FieldWords.value(of: filling.current(open.field), typed: filling.waiting.value(of: open.field)) }
            if let active, open.isText, active.input?.markedTextRange == nil, active.text != open.text {
                isPlacing = true
                active.set(open.text)
                isPlacing = false
            }
        } else if active != nil {
            end()
        }
    }

    private func begin(_ open: Filling.Open) {
        guard let canvas else { return }
        let isNext = active != nil
        if !isNext {
            before = (canvas.camera, open.field.page)
            canvas.wasMoved = false
        }
        width = canvas.camera.width
        let old = active
        // One that is still waiting for the page already shows the value.
        inputs.removeValue(forKey: open.field.id)?.removeFromSuperview()
        let view = FieldInputView(field: open.field, text: open.text, isText: open.isText, fonts: filling.fonts)
        active = view
        values.addSubview(view)
        color(view)
        place(view, isResting: true)
        view.isActive = true
        canvas.isTyping = true
        beside.isEnabled = true
        setKeyboard(of: view)
        // Straight from one to the other, so the keyboard stays.
        if open.isText { view.input?.becomeFirstResponder() } else { holder.becomeFirstResponder() }
        putCaretAtEnd(of: view)
        if let old { retire(old) }
        isMoving = true
        Task { [weak self] in
            // By then the keyboard has said how much of the screen it takes.
            if !isNext { try? await Task.sleep(for: .milliseconds(80)) }
            self?.approach()
        }
    }

    /// It stays as it is until the page shows the same, if something was typed in it.
    private func retire(_ view: FieldInputView) {
        view.isActive = false
        if view.input != nil, filling.waiting.value(of: view.field) != nil {
            inputs[view.field.id]?.removeFromSuperview()
            inputs[view.field.id] = view
        } else {
            view.removeFromSuperview()
        }
    }

    private func end() {
        guard let view = active, let canvas else { return }
        active = nil
        view.input?.resignFirstResponder()
        holder.resignFirstResponder()
        retire(view)
        canvas.isTyping = false
        beside.isEnabled = false
        isMoving = false
        goBack(from: view.field)
        UIAccessibility.post(notification: .layoutChanged, argument: elements.element(for: view.field))
    }

    /// As far away as before. On another page it stays there, and only the zoom goes back.
    private func goBack(from field: FormField) {
        defer { before = nil }
        guard let before, let canvas, !canvas.wasMoved, before.camera.width == canvas.camera.width else { return }
        if field.page == before.page { return canvas.move(to: before.camera, animated: true) }
        let now = canvas.camera
        guard abs(now.zoom - before.camera.zoom) > 0.01 else { return }
        let middle = canvas.freeArea.midY
        canvas.move(
            to: PageCanvasView.Camera(
                zoom: before.camera.zoom, corner: CGPoint(x: before.camera.corner.x, y: now.corner.y + middle / now.zoom - middle / before.camera.zoom), width: now.width
            ), animated: true
        )
    }

    // MARK: Showing the field

    private func approach() {
        guard let active, canvas != nil else { return isMoving = false }
        let field = active.field
        show(field, mayZoom: true) { [weak self] in
            guard let self, self.active === active else { return }
            self.isMoving = false
            self.placeAll(isResting: true)
            self.followCaret()
            if let input = active.input { UIAccessibility.post(notification: .layoutChanged, argument: input) }
        }
    }

    /// Nearer only if the letters would be too small to read. The next fields then stay at the same size.
    private func show(_ field: FormField, mayZoom: Bool, completion: @escaping () -> Void = {}) {
        guard let canvas else { return completion() }
        let area = field.area, size = min(max(field.fontSize, 1), Double(min(area.width, area.height))), isTiny = CGFloat(size) * canvas.pointSize(onPage: field.page) < 12
        let low = [CGPoint(x: area.minX, y: area.maxY), CGPoint(x: area.maxX, y: area.maxY), CGPoint(x: area.maxX, y: area.minY), CGPoint(x: area.minX, y: area.minY)]
        // Along the text, which can run up or down.
        let corners = field.rotation % 180 == 0 ? low : [low[1], low[2], low[3], low[0]]
        canvas.show(
            line: corners, fontSize: isTiny ? CGFloat(size) : 1000, focus: focus(in: field), onPage: field.page, mayZoom: mayZoom, completion: completion
        )
    }

    /// The caret, in the page's points, as far as the field is higher than what is free.
    private func focus(in field: FormField) -> CGPoint {
        guard let canvas, let lines = active?.lines, active?.field.id == field.id, let end = lines.selectedTextRange?.end else {
            return field.rotation == 0 ? CGPoint(x: min(field.area.minX + 30, field.area.midX), y: field.area.midY) : CGPoint(x: field.area.midX, y: field.area.midY)
        }
        let caret = lines.caretRect(for: end)
        guard !caret.isNull, !caret.isInfinite else { return CGPoint(x: field.area.midX, y: field.area.midY) }
        let point = canvas.pagePoint(lines.convert(CGPoint(x: caret.midX, y: caret.midY), to: canvas), onPage: field.page)
        return CGPoint(x: min(max(point.x, field.area.minX), field.area.maxX), y: min(max(point.y, field.area.minY), field.area.maxY))
    }

    private func followCaret() {
        guard let active, !isMoving else { return }
        show(active.field, mayZoom: false)
    }

    // MARK: Values that the page doesn't show yet

    private func showValues() {
        guard let canvas else { return }
        let shown = canvas.shownPages
        var texts: Set<Int> = [], switches: Set<Int> = []
        for page in shown {
            for field in filling.waiting.changed(among: filling.fields(onPage: page)) where field.id != active?.field.id {
                if field.kind.isSwitch {
                    switches.insert(field.id)
                    let view = ticks[field.id] ?? FieldTickView(field: field)
                    if ticks[field.id] == nil {
                        ticks[field.id] = view
                        values.addSubview(view)
                        place(view, isResting: true)
                    }
                    view.show(filling.waiting.isOn(field), ink: color(of: field), paper: paper(of: field))
                } else if field.kind != .list {
                    // All entries of a list are on the page, and the menu shows which ones are chosen.
                    texts.insert(field.id)
                    let text = filling.waiting.text(of: field)
                    if let view = inputs[field.id] {
                        view.set(text)
                    } else {
                        let view = FieldInputView(field: field, text: text, isText: true, fonts: filling.fonts)
                        inputs[field.id] = view
                        values.addSubview(view)
                        place(view, isResting: true)
                    }
                }
            }
        }
        for (id, view) in inputs where !texts.contains(id) {
            view.removeFromSuperview()
            inputs[id] = nil
        }
        for (id, view) in ticks where !switches.contains(id) {
            view.removeFromSuperview()
            ticks[id] = nil
        }
        for view in inputs.values { color(view) }
        if let active { color(active) }
    }

    private func color(_ view: FieldInputView) {
        let field = view.field
        // Once its value is in the file, the next picture of the page has it, whatever is typed by then.
        if !(filling.form?.current(field) ?? field).value.isEmpty { view.coversPage = true }
        view.color(ink: color(of: field), paper: paper(of: field), frame: accent)
    }

    private var accent: UIColor { filling.isNight ? AppColor.ribbonAtNight : AppColor.ribbon }
    private func color(of field: FormField) -> UIColor { UIColor(cgColor: MarkLayers.color(field.color >> 8, isNight: filling.isNight)) }

    /// The page's own colour below a field.
    private func paper(of field: FormField) -> UIColor {
        let key = "\(field.id) \(filling.isNight)"
        if let known = papers[key] { return known }
        let plain = filling.isNight ? AppColor.nightPage : .white
        guard let canvas, let pixels = canvas.pixels(of: field.place, onPage: field.page), let found = FieldTint.paper(pixels) else { return plain }
        let color = UIColor(red: CGFloat(found >> 16 & 0xFF) / 255, green: CGFloat(found >> 8 & 0xFF) / 255, blue: CGFloat(found & 0xFF) / 255, alpha: 1)
        papers[key] = color
        return color
    }

    // MARK: Tints

    private func showTints() {
        guard let canvas else { return }
        let isTinted = filling.isTinted, isNight = filling.isNight, isStrong = UIAccessibility.isDarkerSystemColorsEnabled
        let isAsking = filling.mode == .sign || filling.holdsKeyboard, isSigning = filling.mode == .sign && signing.marking.canMark
        let shown = Set(isTinted ? canvas.shownPages : [])
        for page in shown {
            let fields = filling.fields(onPage: page)
            guard !fields.isEmpty else { continue }
            let sheet = sheets[page] ?? FieldTintView(pageSize: canvas.pageSize(page))
            if sheets[page] == nil {
                sheets[page] = sheet
                tints.addSubview(sheet)
            }
            let waiting = filling.waiting
            sheet.show(
                fields.filter { $0.canFill || (isSigning && $0.kind == .signature && !$0.traits.contains(.signed)) }.map(\.area),
                edges: !isAsking ? [] : fields.filter { $0.canFill && $0.traits.contains(.required) && !$0.kind.isSwitch && waiting.text(of: $0).isEmpty }.map(\.area),
                color: accent, strength: FieldTint.strength(isNight: isNight, hasMoreContrast: isStrong), edge: FieldTint.edge(hasMoreContrast: isStrong)
            )
            place(sheet, page: page, isResting: true)
        }
        let alpha: CGFloat = isTinted ? 1 : 0
        if tints.alpha != alpha { UIView.animate(withDuration: 0.25, delay: 0, options: .beginFromCurrentState) { self.tints.alpha = alpha } }
    }

    @objc private func contrastChanged() { update() }

    // MARK: Places

    private func frame(of field: FormField) -> CGRect {
        guard let canvas else { return .zero }
        let first = canvas.place(field.area.origin, onPage: field.page), last = canvas.place(CGPoint(x: field.area.maxX, y: field.area.maxY), onPage: field.page)
        return CGRect(x: first.x, y: first.y, width: last.x - first.x, height: last.y - first.y)
    }

    private func place(_ view: FieldView, isResting: Bool) {
        guard let canvas else { return }
        let frame = frame(of: view.field)
        view.place(center: CGPoint(x: frame.midX, y: frame.midY), scale: canvas.pointSize(onPage: view.field.page), isResting: isResting)
    }

    private func place(_ sheet: FieldTintView, page: Int, isResting: Bool) {
        guard let canvas else { return }
        sheet.place(over: canvas.frame(ofPage: page), isResting: isResting, pixels: max(traitCollection.displayScale, 1))
    }

    private func placeAll(isResting: Bool) {
        for view in inputs.values { place(view, isResting: isResting) }
        for view in ticks.values { place(view, isResting: isResting) }
        if let active { place(active, isResting: isResting) }
        for (page, sheet) in sheets { place(sheet, page: page, isResting: isResting) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        values.frame = bounds
        tints.frame = bounds
    }

    func pagesMoved() {
        guard let canvas else { return }
        let shown = Set(canvas.shownPages)
        for (page, sheet) in sheets where !shown.contains(page) {
            sheet.removeFromSuperview()
            sheets[page] = nil
        }
        placeAll(isResting: false)
    }

    func pagesSettled() {
        guard let canvas else { return }
        placeAll(isResting: !isMoving)
        showValues()
        showTints()
        filling.findNames(onPages: canvas.shownPages)
        elements.update()
    }

    func roomChanged() {
        placeAll(isResting: !isMoving)
        guard active != nil, !isMoving, let canvas else { return }
        guard canvas.camera.width == width else {
            // The phone was turned, which also took the zoom back.
            width = canvas.camera.width
            isMoving = true
            return approach()
        }
        followCaret()
    }

    // MARK: The menu

    func showMenu(for field: FormField) {
        Task { [weak self] in
            guard let self else { return }
            // As a stop after another field, the pages move to it first.
            for _ in 0..<40 where self.isMoving { try? await Task.sleep(for: .milliseconds(25)) }
            self.menu.prepare(for: field, frame: self.frame(of: field))
            // The menu opens where the button is on the screen, and there it is only after the next frame.
            try? await Task.sleep(for: .milliseconds(50))
            self.menu.open()
        }
    }

    // MARK: Typing

    private func setKeyboard(of view: FieldInputView) {
        let field = view.field, wanted = FieldTyping.keyboard(for: field, name: filling.name(of: field))
        let kind: UIKeyboardType = wanted.kind == .email ? .emailAddress : wanted.kind == .numbers ? .numbersAndPunctuation : .default
        let capitals: UITextAutocapitalizationType = wanted.capitals == .none ? .none : wanted.capitals == .words ? .words : .sentences
        let keys = FieldKeys(
            onNext: { [weak self] in self?.filling.go(forward: true) }, onPrevious: { [weak self] in self?.filling.go(forward: false) },
            onEnd: { [weak self] in self?.filling.finish() }
        )
        holder.keys = keys
        let label = FillWords.label(of: field, name: filling.name(of: field)), hint = FieldWords.hint(for: field)
        if view.input == nil {
            view.isAccessibilityElement = true
            view.accessibilityIdentifier = "choosing"
            view.accessibilityTraits = .button
            view.accessibilityLabel = label
            view.accessibilityHint = "Shows the choices."
            view.onActivate = { [weak self] in self?.showMenu(for: field) }
            view.onEscape = { [weak self] in self?.filling.finish() }
        }
        if let line = view.line {
            line.keys = keys
            line.delegate = self
            line.addTarget(self, action: #selector(lineChanged), for: .editingChanged)
            line.keyboardType = kind
            line.autocapitalizationType = capitals
            line.autocorrectionType = wanted.corrects ? .default : .no
            line.spellCheckingType = wanted.corrects ? .default : .no
            line.smartQuotesType = .no
            line.smartDashesType = .no
            line.smartInsertDeleteType = .no
            line.inlinePredictionType = .no
            line.returnKeyType = filling.canGoOn ? .next : .done
            line.accessibilityIdentifier = "typing"
            line.accessibilityLabel = label
            line.accessibilityHint = hint
            line.isAccessibilityElement = true
        }
        if let lines = view.lines {
            lines.keys = keys
            lines.delegate = self
            lines.keyboardType = kind
            lines.autocapitalizationType = capitals
            lines.autocorrectionType = wanted.corrects ? .default : .no
            lines.spellCheckingType = wanted.corrects ? .default : .no
            lines.smartQuotesType = .no
            lines.smartDashesType = .no
            lines.accessibilityIdentifier = "typing"
            lines.accessibilityLabel = label
            lines.accessibilityHint = hint
        }
    }

    private func putCaretAtEnd(of view: FieldInputView) {
        guard let input = view.input else { return }
        input.selectedTextRange = input.textRange(from: input.endOfDocument, to: input.endOfDocument)
    }

    private func focusSoon() {
        // A sheet on its way out still holds the keyboard.
        Task { [weak self] in
            for _ in 0..<20 {
                guard let self, let active = self.active, !self.isFirst else { break }
                if self.window != nil, active.input.map({ $0.becomeFirstResponder() }) ?? self.holder.becomeFirstResponder() { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            self?.filling.wantsKeyboard = false
        }
    }

    private func completeInput() {
        guard let input = active?.input, input.markedTextRange != nil else { return }
        input.unmarkText()
        changed()
    }

    /// What was typed, once it is in the field.
    private func changed() {
        guard !isPlacing, let active, let input = active.input else { return }
        if input.markedTextRange == nil, let caret = input.selectedTextRange?.end {
            let found = FieldTyping.limited(active.text, most: active.field.maxLength, caret: input.offset(from: input.beginningOfDocument, to: caret))
            if found.text != active.text {
                isPlacing = true
                active.set(found.text)
                if let place = input.position(from: input.beginningOfDocument, offset: found.caret) { input.selectedTextRange = input.textRange(from: place, to: place) }
                isPlacing = false
                filling.wasFull()
            }
        }
        active.restyle()
        filling.typed(active.text)
        if active.lines != nil { followCaret() }
    }

    /// Returns whether the system may go on by itself.
    private func accepts(_ text: String, in range: NSRange, of view: FieldInputView) -> Bool {
        guard let input = view.input, input.markedTextRange == nil, !text.isEmpty else { return true }
        let (fitting, isCut) = FieldTyping.insertion(of: text, in: range, of: view.text, field: view.field)
        if isCut { Task { [filling] in filling.wasFull() } }
        guard fitting != text else { return true }
        if !fitting.isEmpty, let start = input.position(from: input.beginningOfDocument, offset: range.location),
           let end = input.position(from: start, offset: range.length), let place = input.textRange(from: start, to: end) {
            input.selectedTextRange = place
            input.insertText(fitting)
            changed()
        }
        return false
    }

    func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        guard textField !== holder, let active, active.line === textField else { return false }
        return accepts(string, in: range, of: active)
    }

    @objc private func lineChanged(_ sender: UITextField) { if sender === active?.line { changed() } }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        filling.go(forward: true)
        return false
    }

    func textFieldDidBeginEditing(_ textField: UITextField) { Task { [filling] in filling.wantsKeyboard = false } }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard let active, active.lines === textView else { return false }
        return accepts(text, in: range, of: active)
    }

    func textViewDidChange(_ textView: UITextView) { if textView === active?.lines { changed() } }
    func textViewDidBeginEditing(_ textView: UITextView) { Task { [filling] in filling.wantsKeyboard = false } }

    // MARK: Touch

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let active else { return false }
        return !(touch.view?.isDescendant(of: active) ?? false) && touch.view !== menu.button
    }

    @objc private func tappedBeside(_ gesture: UITapGestureRecognizer) {
        // A double tap has a second tap, which comes while the page is on its way.
        guard let canvas, !isMoving else { return }
        let (page, point) = canvas.place(of: gesture), size = canvas.pageSize(page)
        filling.tappedBeside(page: page, at: CGPoint(x: point.x * size.width, y: point.y * size.height))
    }

    // MARK: VoiceOver

    /// While a field is open it is the only thing here, and the bar leads on.
    var typingElement: UIView? { active.map { $0.input ?? $0 } }

    /// Three fingers turn the page, as they do while reading.
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard active == nil, let canvas else { return false }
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
}

/// The fields of one page, as one faint shape in the page's points.
private final class FieldTintView: UIView {
    private let fill = CAShapeLayer(), line = CAShapeLayer()
    private let pageSize: CGSize
    private var areas: [CGRect] = [], edges: [CGRect] = []

    init(pageSize: CGSize) {
        self.pageSize = pageSize
        super.init(frame: CGRect(origin: .zero, size: pageSize))
        isAccessibilityElement = false
        for shape in [fill, line] {
            shape.actions = FieldView.still
            shape.frame = bounds
            layer.addSublayer(shape)
        }
        line.fillColor = nil
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    func show(_ areas: [CGRect], edges: [CGRect], color: UIColor, strength: Double, edge: Double) {
        func path(_ areas: [CGRect]) -> CGPath {
            let path = CGMutablePath()
            for area in areas { path.addRect(area) }
            return path
        }
        if areas != self.areas { fill.path = path(areas) }
        if edges != self.edges { line.path = path(edges) }
        (self.areas, self.edges) = (areas, edges)
        fill.fillColor = color.withAlphaComponent(strength).cgColor
        line.strokeColor = color.withAlphaComponent(edge).cgColor
    }

    func place(over frame: CGRect, isResting: Bool, pixels: CGFloat) {
        center = CGPoint(x: frame.midX, y: frame.midY)
        let scale = CGSize(width: frame.width / max(pageSize.width, 0.01), height: frame.height / max(pageSize.height, 0.01))
        transform = CGAffineTransform(scaleX: scale.width, y: scale.height)
        guard isResting else { return }
        line.lineWidth = 1 / max(scale.width, 0.01)
        for shape in [fill, line] where shape.contentsScale != pixels * max(scale.width, 1) { shape.contentsScale = pixels * max(scale.width, 1) }
    }
}
