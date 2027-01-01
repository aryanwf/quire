import SwiftUI
import UIKit

/// Holds what is typed, so that SwiftUI never gets a copy of a password.
@MainActor
@Observable
final class PasswordInput {
    private(set) var isEmpty = true
    private(set) var isShown = false
    @ObservationIgnored fileprivate weak var field: UITextField?

    /// Empties the field. Wipe the result when it's no longer needed.
    func take() -> PasswordBuffer {
        let password = PasswordBuffer(field?.text ?? "")
        clear()
        return password
    }

    func clear() {
        field?.text = nil
        isEmpty = true
        show(false)
    }

    func show(_ isShown: Bool) {
        guard isShown != self.isShown else { return }
        self.isShown = isShown
        guard let field else { return }
        let text = field.text ?? ""
        field.isSecureTextEntry = !isShown
        // Otherwise the next letter would replace everything, and the cursor would keep the place of the dots.
        if field.isFirstResponder, !text.isEmpty {
            field.text = nil
            field.insertText(text)
        }
    }

    func focus() { field?.becomeFirstResponder() }
    func resign() { field?.resignFirstResponder() }

    fileprivate func changed() { isEmpty = field?.text?.isEmpty ?? true }
}

/// A system text field, because SwiftUI's can't show a hidden text without losing the keyboard.
///
/// It has no content type on purpose. iOS then offers to fill in a password someone has stored, but it asks to
/// store one only for apps that belong to a website.
struct PasswordField: UIViewRepresentable {
    let input: PasswordInput
    let prompt: String
    let allowsEmpty: Bool
    let isLocked: Bool
    let onSubmit: () -> Void

    func makeUIView(context: Context) -> UITextField {
        let field = SilentTextField()
        field.isSecureTextEntry = true
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.returnKeyType = .go
        field.adjustsFontSizeToFitWidth = false
        field.textColor = UIColor(AppColor.ink)
        field.tintColor = UIColor(AppColor.accent)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed), for: .editingChanged)
        input.field = field
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.view = self
        let size = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(context.environment.dynamicTypeSize))
        let base = UIFont(name: AppFont.Weight.regular.fontName, size: 22) ?? .systemFont(ofSize: 22)
        field.font = UIFontMetrics(forTextStyle: .title2).scaledFont(for: base, compatibleWith: size)
        field.attributedPlaceholder = NSAttributedString(string: prompt, attributes: [.foregroundColor: UIColor(AppColor.inkSoft)])
        field.accessibilityLabel = prompt
        field.enablesReturnKeyAutomatically = !allowsEmpty
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextField, context: Context) -> CGSize? {
        CGSize(width: min(proposal.width ?? 200, 4_000), height: max(uiView.intrinsicContentSize.height, minimumTarget))
    }

    func makeCoordinator() -> Coordinator { Coordinator(view: self) }

    @MainActor
    final class Coordinator: NSObject, UITextFieldDelegate {
        fileprivate var view: PasswordField

        init(view: PasswordField) { self.view = view }

        @objc func changed() { view.input.changed() }

        func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool { !view.isLocked }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            view.onSubmit()
            return false
        }
    }
}

private final class SilentTextField: UITextField {
    /// Undo would keep what was typed.
    override var undoManager: UndoManager? { nil }

    /// Also while the password is shown, VoiceOver and other readers of the screen get only its length.
    override var accessibilityValue: String? {
        get {
            let count = text?.count ?? 0
            return count == 0 ? nil : count == 1 ? "1 character" : "\(count) characters"
        }
        set {}
    }
}
