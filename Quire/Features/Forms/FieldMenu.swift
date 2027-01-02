import UIKit

/// The system's menu for a drop-down or a list, at its field.
///
/// One button goes to the field that was touched, rather than one lying on each of them: buttons above the pages would take the
/// touches that scroll, and a form can have hundreds.
@MainActor
final class FieldMenu {
    let button = UIButton(type: .custom)
    private let filling: Filling
    private var field: FormField?

    init(filling: Filling) {
        self.filling = filling
        button.showsMenuAsPrimaryAction = true
        button.preferredMenuElementOrder = .fixed
        button.isAccessibilityElement = false
    }

    /// Before iOS 17.4 a menu can't be opened by code. There the button lies under the finger in time, see `FieldOverlay.hitTest`.
    static var opensByItself: Bool {
        if #available(iOS 17.4, *) { return true }
        return false
    }

    func prepare(for field: FormField, frame: CGRect) {
        self.field = field
        button.frame = frame
        button.menu = menu(for: field)
    }

    func open() {
        if #available(iOS 17.4, *) { button.performPrimaryAction() }
    }

    private func menu(for field: FormField) -> UIMenu {
        let filling = filling, isMany = field.traits.contains(.multiSelect), chosen = filling.waiting.options(of: field)
        let options = field.options.enumerated().map { place, title in
            UIAction(title: title, attributes: isMany ? .keepsMenuPresented : [], state: chosen.contains(place) ? .on : .off) { [weak self] _ in
                guard isMany else { return filling.choose([place], in: field) }
                // The choice before this one can be in the file by now.
                let now = filling.waiting.options(of: filling.current(field))
                filling.choose(now.contains(place) ? now.filter { $0 != place } : (now + [place]).sorted(), in: field)
                self?.refresh()
            }
        }
        var first: [UIMenuElement] = []
        let text = filling.waiting.text(of: field)
        if field.traits.contains(.customText) {
            let own = chosen.isEmpty && !text.isEmpty
            first.append(UIAction(title: "Other…", subtitle: own ? text : nil, state: own ? .on : .off) { _ in filling.typeOwn(in: field) })
        }
        if !chosen.isEmpty || !text.isEmpty {
            first.append(UIAction(title: "Clear", attributes: isMany ? .keepsMenuPresented : []) { [weak self] _ in
                filling.choose([], in: field)
                if isMany { self?.refresh() }
            })
        }
        let list = UIMenu(options: isMany ? .displayInline : [.displayInline, .singleSelection], children: options)
        // At the top, because nobody would find them below two hundred countries.
        return first.isEmpty ? UIMenu(children: [list]) : UIMenu(children: [UIMenu(options: .displayInline, children: first), list])
    }

    /// The ticks of a menu that stays open.
    private func refresh() {
        guard let field else { return }
        let menu = menu(for: filling.current(field))
        button.menu = menu
        button.contextMenuInteraction?.updateVisibleMenu { _ in menu }
    }
}
