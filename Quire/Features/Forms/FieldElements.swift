import UIKit

/// The fields for VoiceOver, each where it is on its page, in the order of the form. The text of the page stays reachable beside them.
@MainActor
final class FieldElements {
    private let filling: Filling
    private let signing: Signing
    private weak var overlay: FieldOverlay?
    private var known: [Int: Element] = [:]
    private var isWaiting = false

    init(filling: Filling, signing: Signing, overlay: FieldOverlay) {
        self.filling = filling
        self.signing = signing
        self.overlay = overlay
    }

    /// Asked for what it says and where it is in the moment in which that is needed. A page can have hundreds of them.
    private final class Element: UIAccessibilityElement {
        var field: FormField
        weak var owner: FieldElements?

        init(field: FormField, owner: FieldElements, container: UIView) {
            self.field = field
            self.owner = owner
            super.init(accessibilityContainer: container)
            accessibilityIdentifier = "field \(field.name)\(field.kind == .radioButton ? " \(field.choice)" : "")"
        }

        override var accessibilityFrameInContainerSpace: CGRect {
            get { MainActor.assumeIsolated { owner?.frame(of: field) ?? .zero } }
            set {}
        }
        override var accessibilityFrame: CGRect {
            get { MainActor.assumeIsolated { owner?.screenFrame(of: field) ?? .zero } }
            set {}
        }
        override var accessibilityLabel: String? {
            get { MainActor.assumeIsolated { owner?.label(of: field) } }
            set {}
        }
        override var accessibilityValue: String? {
            get { MainActor.assumeIsolated { owner?.value(of: field) } }
            set {}
        }
        override var accessibilityHint: String? {
            get { MainActor.assumeIsolated { owner?.hint(of: field) } }
            set {}
        }
        override var accessibilityTraits: UIAccessibilityTraits {
            get { MainActor.assumeIsolated { owner?.traits(of: field) ?? .none } }
            set {}
        }

        override func accessibilityActivate() -> Bool {
            MainActor.assumeIsolated { owner?.activate(field) }
            // Otherwise VoiceOver would tap the page here.
            return true
        }
    }

    /// Many changes in a row need this only once.
    func updateSoon() {
        guard !isWaiting else { return }
        isWaiting = true
        Task { [weak self] in
            guard let self else { return }
            self.isWaiting = false
            self.update()
        }
    }

    func update() {
        guard let overlay, let canvas = overlay.canvas else { return }
        if let typing = overlay.typingElement {
            overlay.accessibilityElements = [typing]
            return canvas.setPagesHidden(true, by: overlay)
        }
        canvas.setPagesHidden(false, by: overlay)
        guard filling.isTypingAllowed, filling.hasFields || filling.isRestricted || filling.mode == .sign else {
            known = [:]
            if overlay.accessibilityElements?.isEmpty != true { overlay.accessibilityElements = [] }
            return
        }
        let pages = canvas.shownPages.filter { canvas.frame(ofPage: $0).intersects(canvas.bounds) }
        var elements: [Element] = []
        for field in pages.flatMap(filling.fields(onPage:)) where field.kind != .button {
            let element = known[field.id] ?? Element(field: field, owner: self, container: overlay)
            element.field = field
            elements.append(element)
        }
        let isSame = elements.count == overlay.accessibilityElements?.count && zip(elements, overlay.accessibilityElements ?? []).allSatisfy { $0 === ($1 as AnyObject) }
        known = Dictionary(elements.map { ($0.field.id, $0) }, uniquingKeysWith: { $1 })
        if !isSame { overlay.accessibilityElements = elements }
    }

    func element(for field: FormField) -> Any? { known[field.id] }

    private func frame(of field: FormField) -> CGRect {
        guard let canvas = overlay?.canvas else { return .zero }
        let first = canvas.place(field.area.origin, onPage: field.page), last = canvas.place(CGPoint(x: field.area.maxX, y: field.area.maxY), onPage: field.page)
        return CGRect(x: first.x, y: first.y, width: max(last.x - first.x, 1), height: max(last.y - first.y, 1))
    }

    private func screenFrame(of field: FormField) -> CGRect {
        guard let overlay else { return .zero }
        return UIAccessibility.convertToScreenCoordinates(frame(of: field), in: overlay)
    }

    private func label(of field: FormField) -> String { FillWords.label(of: field, name: filling.names[field.id]) }

    private func value(of field: FormField) -> String { FieldWords.value(of: field, typed: filling.waiting.value(of: field)) }

    private func hint(of field: FormField) -> String {
        if field.kind == .signature, !field.traits.contains(.signed), filling.mode == .sign { return "Puts your signature here" }
        let hint = FieldWords.hint(for: field)
        guard field.canFill else { return hint }
        let action = field.kind.isSwitch ? "" : field.kind.isChoice ? "Shows the choices." : "Opens it for typing."
        return [action, hint].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func traits(of field: FormField) -> UIAccessibilityTraits {
        guard field.canFill || field.kind == .signature else { return .staticText }
        return field.kind.isSwitch && filling.waiting.isOn(field) ? [.button, .selected] : .button
    }

    private func activate(_ field: FormField) { filling.activate(field) { [signing] in signing.sign(into: $0) } }
}
