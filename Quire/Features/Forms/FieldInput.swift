import UIKit

/// Something that lies on a field: placed in the screen's points, turned as the field is. While the pages move it is only
/// shifted and stretched, which the system can animate. Once they rest it is laid out again at its real size.
class FieldView: UIView {
    let field: FormField
    private(set) var scale: CGFloat = 0

    init(field: FormField) {
        self.field = field
        super.init(frame: .zero)
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    /// `center` is that of the field on the screen, `scale` the size of a point of the page there.
    func place(center: CGPoint, scale: CGFloat, isResting: Bool) {
        if self.scale == 0 || (isResting && abs(scale - self.scale) > 0.0001) {
            self.scale = scale
            let isSideways = field.rotation % 180 != 0
            transform = .identity
            bounds = CGRect(x: 0, y: 0, width: (isSideways ? field.area.height : field.area.width) * scale, height: (isSideways ? field.area.width : field.area.height) * scale)
            layOut()
        }
        self.center = center
        let stretch = scale / self.scale
        transform = CGAffineTransform(rotationAngle: CGFloat(field.rotation) * .pi / 180).scaledBy(x: stretch, y: stretch)
    }

    /// Everything inside, for `bounds` and `scale`.
    func layOut() {}

    static let still: [String: any CAAction] = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
}

/// The text of a field, as it is typed and until the page shows the same: the system's own text field, or text view for several
/// lines, in the place, the size and the font of the form.
final class FieldInputView: FieldView {
    let fonts: FieldFonts
    /// nil for a list, which only gets the frame.
    private(set) var line: FieldLine?
    private(set) var lines: FieldLines?
    /// Hides the old value in the picture of the page.
    private let paper = CAShapeLayer()
    private let outline = CAShapeLayer()
    private var ink = UIColor.black
    private var isRestyling = false
    /// What the letters were given their look for. Doing it again would end a selection.
    private var styled = ""
    /// The picture of the page has a value here. Stays, because the field could be typed in again while that changes.
    var coversPage = false { didSet { if coversPage != oldValue { paper.isHidden = !coversPage } } }

    var input: (UIView & UITextInput)? { line ?? lines }
    var text: String { line?.text ?? lines?.text ?? "" }

    init(field: FormField, text: String, isText: Bool, fonts: FieldFonts) {
        self.fonts = fonts
        super.init(field: field)
        for shape in [paper, outline] {
            shape.actions = Self.still
            layer.addSublayer(shape)
        }
        paper.isHidden = true
        outline.fillColor = nil
        outline.lineWidth = 1
        outline.isHidden = true
        guard isText else { return }
        if field.traits.contains(.multiline) {
            let lines = FieldLines()
            self.lines = lines
            addSubview(lines)
        } else {
            let line = FieldLine()
            line.textAlignment = field.traits.contains(.comb) ? .left : NSTextAlignment(field.alignment)
            self.line = line
            addSubview(line)
        }
        input?.isUserInteractionEnabled = false
        set(text)
    }

    // MARK: Looks

    func color(ink: UIColor, paper color: UIColor, frame: UIColor) {
        self.ink = ink
        paper.fillColor = color.cgColor
        outline.strokeColor = frame.cgColor
        // Called for every letter. Setting it again could end letters that are still being put together.
        if let line, line.textColor != ink { line.textColor = ink }
        if let lines, lines.textColor != ink { lines.textColor = ink }
        input?.tintColor = frame
        restyle()
    }

    /// Ready for typing, or only to be looked at until the page shows the same.
    var isActive = false {
        didSet {
            outline.isHidden = !isActive
            input?.isUserInteractionEnabled = isActive
            if !isActive { lines?.setContentOffset(.zero, animated: false) }
        }
    }

    func set(_ text: String) {
        guard text != self.text || scale == 0 else { return }
        line?.text = text
        lines?.text = text
        restyle()
    }

    override func layOut() {
        outline.path = CGPath(roundedRect: bounds.insetBy(dx: -2, dy: -2), cornerWidth: 3, cornerHeight: 3, transform: nil)
        let border = field.padding / 2 * scale
        if field.traits.contains(.comb), let count = field.maxLength, count > 0 {
            // The lines between the cells may be part of the page.
            let cells = CGMutablePath(), width = bounds.width / CGFloat(count)
            for index in 0..<count {
                let cell = CGRect(x: CGFloat(index) * width, y: 0, width: width, height: bounds.height).insetBy(dx: min(1.2 * scale, width / 4), dy: border)
                if !cell.isNull { cells.addRect(cell) }
            }
            paper.path = cells
        } else {
            paper.path = CGPath(rect: bounds.insetBy(dx: min(border, bounds.width / 4), dy: min(border, bounds.height / 4)), transform: nil)
        }
        line?.frame = bounds
        lines?.frame = bounds
        restyle()
    }

    /// The size can follow from the text, and the letters of a field with cells stand apart.
    func restyle() {
        guard scale > 0, !isRestyling else { return }
        isRestyling = true
        defer { isRestyling = false }
        let text = text, name = field.fontName
        let layout = FieldLayout(field, text: text) { [fonts] in fonts.width(of: $0, in: name) }
        let font = fonts.font(name, size: layout.size * scale)
        if let line {
            var lead = layout.margin * scale
            if field.traits.contains(.comb), let count = field.maxLength, count > 0 {
                let widths = text.map { fonts.width(of: $0, in: name) * layout.size * scale }
                let cells = FieldLayout.cells(widths, cell: bounds.width / CGFloat(count), count: count, alignment: field.alignment)
                lead = cells.lead
                // Letters that are still being put together stay as the system shows them.
                if line.markedTextRange == nil { space(line, by: cells.gaps, font: font) }
            } else if line.font != font {
                line.font = font
            }
            // Much higher than the letters, which stand in its middle. One that is only as high as them doesn't show them.
            let middle = layout.baseline * scale - font.ascender + font.lineHeight / 2, height = 2 * ceil(font.lineHeight)
            line.area = CGRect(x: lead, y: middle - height / 2, width: max(bounds.width - lead - layout.margin * scale, 1), height: height)
        }
        if let lines {
            let height = layout.line * scale, style = NSMutableParagraphStyle()
            style.minimumLineHeight = height
            style.maximumLineHeight = height
            style.alignment = NSTextAlignment(field.alignment)
            let look: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink, .paragraphStyle: style]
            let key = key(font)
            if lines.markedTextRange == nil, styled != key {
                styled = key
                lines.typingAttributes = look
                lines.textStorage.setAttributes(look, range: NSRange(location: 0, length: lines.textStorage.length))
            }
            // In a line of fixed height the letters stand at its bottom.
            let side = layout.margin * scale
            lines.textContainerInset = UIEdgeInsets(top: max(layout.baseline * scale - height - font.descender, 0), left: side, bottom: 0, right: side)
        }
    }

    private func key(_ font: UIFont) -> String { "\(font.pointSize) \(ink.hash) \(text)" }

    private func space(_ line: FieldLine, by gaps: [Double], font: UIFont) {
        let key = key(font)
        guard styled != key else { return }
        styled = key
        let text = NSMutableAttributedString(string: line.text ?? "", attributes: [.font: font, .foregroundColor: ink])
        var place = 0
        for (letter, gap) in zip(line.text ?? "", gaps) {
            let length = String(letter).utf16.count
            text.addAttribute(.kern, value: gap, range: NSRange(location: place, length: length))
            place += length
        }
        let selection = line.selectedTextRange
        line.attributedText = text
        line.selectedTextRange = selection
    }

    // MARK: VoiceOver

    /// A list has no text field that could speak for it.
    var onActivate: (() -> Void)?
    var onEscape: (() -> Void)?

    override func accessibilityActivate() -> Bool {
        onActivate?()
        return onActivate != nil
    }

    override func accessibilityPerformEscape() -> Bool {
        onEscape?()
        return onEscape != nil
    }

    // MARK: Touch

    /// Small fields are hard to hit, but the next ones are close.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { isActive && bounds.insetBy(dx: -6, dy: -4).contains(point) }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard self.point(inside: point, with: event), let input else { return nil }
        return input.hitTest(convert(CGPoint(x: min(max(point.x, 0), bounds.width - 0.5), y: min(max(point.y, 0), bounds.height - 0.5)), to: input), with: event) ?? input
    }
}

private extension NSTextAlignment {
    init(_ alignment: FormField.Alignment) { self = alignment == .left ? .left : alignment == .center ? .center : .right }
}

/// What a hardware keyboard and VoiceOver can do in any field.
@MainActor
struct FieldKeys {
    var onNext: () -> Void = {}
    var onPrevious: () -> Void = {}
    var onEnd: () -> Void = {}

    static func commands(next: Selector, previous: Selector, end: Selector) -> [UIKeyCommand] {
        let commands = [
            UIKeyCommand(input: "\t", modifierFlags: [], action: next), UIKeyCommand(input: "\t", modifierFlags: .shift, action: previous),
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: end)
        ]
        for command in commands { command.wantsPriorityOverSystemBehavior = true }
        return commands
    }
}

/// One line. `area` is where the letters go, so that they stand on the baseline of the form.
final class FieldLine: UITextField {
    var keys = FieldKeys()
    var area = CGRect.zero { didSet { if area != oldValue { setNeedsLayout() } } }
    /// For a list among the fields: the keyboard stays, and nothing can be typed.
    var isQuiet = false

    init() {
        super.init(frame: .zero)
        borderStyle = .none
        backgroundColor = .clear
        adjustsFontSizeToFitWidth = false
        clearButtonMode = .never
        returnKeyType = .next
        textDragInteraction?.isEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    override func textRect(forBounds bounds: CGRect) -> CGRect { area }
    override func editingRect(forBounds bounds: CGRect) -> CGRect { area }
    override func caretRect(for position: UITextPosition) -> CGRect { isQuiet ? .zero : super.caretRect(for: position) }

    override var keyCommands: [UIKeyCommand]? { FieldKeys.commands(next: #selector(goOn), previous: #selector(goBack), end: #selector(end)) }
    @objc private func goOn() { keys.onNext() }
    @objc private func goBack() { keys.onPrevious() }
    @objc private func end() { keys.onEnd() }

    override func accessibilityPerformEscape() -> Bool {
        keys.onEnd()
        return true
    }
}

/// Several lines. What doesn't fit can be scrolled to while typing.
final class FieldLines: UITextView {
    var keys = FieldKeys()

    init() {
        super.init(frame: .zero, textContainer: nil)
        backgroundColor = .clear
        textContainer.lineFragmentPadding = 0
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        textDragInteraction?.isEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    override var keyCommands: [UIKeyCommand]? { FieldKeys.commands(next: #selector(goOn), previous: #selector(goBack), end: #selector(end)) }
    @objc private func goOn() { keys.onNext() }
    @objc private func goBack() { keys.onPrevious() }
    @objc private func end() { keys.onEnd() }

    override func accessibilityPerformEscape() -> Bool {
        keys.onEnd()
        return true
    }
}

/// A check box or radio button that was just touched, until the page shows its real look.
final class FieldTickView: FieldView {
    private let paper = CAShapeLayer(), sign = CAShapeLayer()

    override init(field: FormField) {
        super.init(field: field)
        for shape in [paper, sign] {
            shape.actions = Self.still
            layer.addSublayer(shape)
        }
        sign.lineCap = .round
        sign.lineJoin = .round
    }

    func show(_ isOn: Bool, ink: UIColor, paper color: UIColor) {
        sign.isHidden = !isOn
        paper.fillColor = color.cgColor
        let isRadio = field.kind == .radioButton
        sign.fillColor = isRadio ? ink.cgColor : nil
        sign.strokeColor = isRadio ? nil : ink.cgColor
    }

    override func layOut() {
        // The box around it can belong to the page.
        let side = min(bounds.width, bounds.height), area = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        if field.kind == .radioButton {
            paper.path = CGPath(ellipseIn: area.insetBy(dx: side * 0.14, dy: side * 0.14), transform: nil)
            sign.path = CGPath(ellipseIn: area.insetBy(dx: side * 0.28, dy: side * 0.28), transform: nil)
        } else {
            paper.path = CGPath(rect: area.insetBy(dx: side * 0.12, dy: side * 0.12), transform: nil)
            let path = CGMutablePath()
            path.move(to: CGPoint(x: area.minX + side * 0.25, y: area.minY + side * 0.52))
            path.addLine(to: CGPoint(x: area.minX + side * 0.43, y: area.minY + side * 0.7))
            path.addLine(to: CGPoint(x: area.minX + side * 0.76, y: area.minY + side * 0.3))
            sign.path = path
            sign.lineWidth = max(side * 0.11, 1)
        }
    }
}
