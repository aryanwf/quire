import SwiftUI
import UIKit

/// The paper that a finger or a pencil writes on.
struct SignaturePad: UIViewRepresentable {
    let pad: PadModel
    let ink: UInt32
    let isNight: Bool
    let isCovered: Bool

    func makeUIView(context: Context) -> SignaturePadView {
        let view = SignaturePadView(drawing: pad.drawing)
        view.onFinish = { [weak pad] in pad?.drawing = $0 }
        return view
    }

    func updateUIView(_ view: SignaturePadView, context: Context) {
        view.show(pad.drawing)
        view.color = MarkLayers.color(ink, isNight: isNight)
        view.line = MarkLayers.color(0xB5AFA1, isNight: isNight)
        view.isCovered = isCovered
    }
}

final class SignaturePadView: UIView {
    /// Called after every stroke.
    var onFinish: ((InkDrawing) -> Void)?
    var color = UIColor.black.cgColor { didSet { for layer in [done, live] { layer.fillColor = color } } }
    var line = UIColor.gray.cgColor { didSet { rule.strokeColor = line } }
    var isCovered = false { didSet { sheet.isHidden = isCovered } }

    private var drawing: InkDrawing
    private var space = PadSpace(size: .zero)
    private var points: [InkPoint] = []
    private let capture = StrokeCapture()
    private let sheet = CALayer(), done = CAShapeLayer(), live = CAShapeLayer(), rule = CAShapeLayer()

    init(drawing: InkDrawing) {
        self.drawing = drawing
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        for layer in [sheet, done, live, rule] { layer.actions = MarkLayers.still }
        layer.addSublayer(rule)
        layer.addSublayer(sheet)
        sheet.anchorPoint = .zero
        sheet.addSublayer(done)
        sheet.addSublayer(live)
        // The rest of the hand often lies on the glass.
        capture.isDroppedBySecondFinger = false
        capture.onPhase = { [weak self] in self?.follow($0) }
        addGestureRecognizer(capture)
        isAccessibilityElement = true
        accessibilityIdentifier = "signature paper"
        accessibilityLabel = "Paper to sign on"
        // VoiceOver lets the finger draw here.
        accessibilityTraits = .allowsDirectInteraction
        accessibilityHint = "Draw with one finger. Without drawing, choose Type."
        draw()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    /// What the model has, unless the finger is ahead of it.
    func show(_ new: InkDrawing) {
        guard !capture.isFollowing, new.strokes.count != drawing.strokes.count else { return }
        drawing = new
        if new.isEmpty { space = PadSpace(size: bounds.size) }
        draw()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard space.size != bounds.size else { return }
        // Its points were measured on the old paper.
        capture.stop()
        space = PadSpace(size: bounds.size, ink: drawing.box)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: PadSpace.margin, y: space.origin.y))
        path.addLine(to: CGPoint(x: bounds.width - PadSpace.margin, y: space.origin.y))
        rule.path = path
        rule.lineWidth = 1
        draw()
    }

    private func follow(_ phase: StrokeCapture.Phase) {
        if phase == .began { points = [] }
        let start = capture.samples.first?.time ?? 0
        for sample in capture.samples.dropFirst(points.count) {
            let place = space.ink(at: sample.place)
            points.append(InkPoint(x: place.x, y: place.y, time: sample.time - start, force: sample.force < 0 ? nil : sample.force))
        }
        switch phase {
        case .began, .moved: drawing.follow(points)
        case .ended, .interrupted:
            drawing.follow(points)
            drawing.finish()
            points = []
            onFinish?(drawing)
        case .dropped:
            drawing.drop()
            points = []
        }
        draw()
    }

    private func draw() {
        let scale = max(traitCollection.displayScale, 1) * max(space.scale, 1)
        for layer in [done, live] where layer.contentsScale != scale { layer.contentsScale = scale }
        sheet.position = space.origin
        sheet.setAffineTransform(CGAffineTransform(scaleX: space.scale, y: space.scale))
        done.path = MarkLayers.outline(drawing.done)
        live.path = MarkLayers.outline(drawing.live)
        accessibilityValue = drawing.strokes.isEmpty ? "Empty" : drawing.strokes.count == 1 ? "1 stroke" : "\(drawing.strokes.count) strokes"
    }
}

/// A finished signature, standing on the line.
struct InkPath: Shape {
    let shape: MarkShape

    init(_ shape: SignatureShape) { self.shape = MarkShape(shape) }

    func path(in rect: CGRect) -> Path {
        let box = PadSpace(size: rect.size).box(for: shape.size)
        return Path(MarkLayers.outline(shape.steps)).applying(
            CGAffineTransform(translationX: rect.minX + box.minX, y: rect.minY + box.minY).scaledBy(x: box.width / max(shape.size.width, 1e-6), y: box.height / max(shape.size.height, 1e-6))
        )
    }
}

/// Paper in the colour of the page, with something on it.
struct SignaturePaper<Content: View>: View {
    let isNight: Bool
    var isChosen = false
    @ViewBuilder let content: Content

    var body: some View {
        let edge = RoundedRectangle(cornerRadius: Radius.sm, style: .continuous)
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { edge.fill(isNight ? Color(uiColor: AppColor.nightPage) : .white) }
            .clipShape(edge)
            .overlay { edge.strokeBorder(isChosen ? AppColor.accent : AppColor.hairline, lineWidth: isChosen ? 1.5 : 1) }
    }
}
