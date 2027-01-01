import UIKit

/// The system's small menu for a mark that was touched while reading.
@MainActor
final class MarkMenu: NSObject, UIEditMenuInteractionDelegate {
    private let marking: Marking
    private weak var overlay: MarkOverlay?
    private(set) lazy var interaction = UIEditMenuInteraction(delegate: self)
    private var target: (mark: PageMark, page: Int)?

    init(marking: Marking, overlay: MarkOverlay) {
        self.marking = marking
        self.overlay = overlay
    }

    func show(_ mark: PageMark, onPage page: Int) {
        target = (mark, page)
        let box = box
        guard !box.isNull else { return }
        interaction.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: box.midX, y: box.minY)))
    }

    func pagesMoved() {
        guard target != nil else { return }
        target = nil
        interaction.dismissMenu()
    }

    /// On the screen.
    private var box: CGRect {
        guard let target, let canvas = overlay?.canvas, !target.mark.bounds.isNull else { return .null }
        let area = target.mark.bounds
        return CGRect(around: [canvas.place(area.origin, onPage: target.page), canvas.place(CGPoint(x: area.maxX, y: area.maxY), onPage: target.page)])
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let target else { return nil }
        let marking = marking, found = target.mark, page = target.page
        var items: [UIMenuElement] = []
        if found.abilities.contains(.delete) { items.append(UIAction(title: "Delete") { _ in marking.delete(found, onPage: page) }) }
        if found.abilities.contains(.recolor) { items.append(UIMenu(title: "Colour", children: Self.colors(of: found) { marking.recolor(found, onPage: page, to: $0) })) }
        if found.mark.text != nil || found.abilities.contains(.write) {
            items.append(UIAction(title: found.mark.text == nil ? "Add note" : "Note") { _ in marking.open(found, onPage: page) })
        }
        return items.isEmpty ? nil : UIMenu(children: items)
    }

    static func colors(of found: PageMark, choose: @escaping (UInt32) -> Void) -> [UIAction] {
        MarkColors.choices(for: found.mark.kind).map { color in
            let dot = UIGraphicsImageRenderer(size: CGSize(width: 22, height: 22)).image { context in
                UIColor(cgColor: MarkLayers.color(color, isNight: false)).setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 2, y: 2, width: 18, height: 18))
            }.withRenderingMode(.alwaysOriginal)
            return UIAction(title: MarkColors.name(color).capitalizedFirst, image: dot, state: color == found.mark.color ? .on : .off) { _ in choose(color) }
        }
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        let box = box
        return box.isNull ? .null : box.insetBy(dx: 0, dy: -6)
    }
}

extension Marking {
    func recolor(_ found: PageMark, onPage page: Int, to color: UInt32) {
        // As it is now: it may have changed since the menu was made.
        guard let now = marks(onPage: page).first(where: { $0.id == found.id }) else { return }
        restyle(now, onPage: page, to: PenStyle(color: color, opacity: now.mark.opacity, width: now.mark.width, multiplies: now.mark.multiplies))
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
