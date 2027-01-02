#if targetEnvironment(simulator)
import SwiftUI

/// Filling in the made-up "Membership Form", as if by hand, for screenshots. Everything goes the normal way.
///
/// form            the fields while reading              form-sign                 and in Sign, with the required ones
/// form-typing     a field with the keyboard             form-code, form-notes     cells, and several lines
/// form-full       more than the cells hold              form-long                 more than the box shows
/// form-missing    a letter that the font lacks          form-menu, form-other     a list, and an entry of one's own
/// form-filled     filled in and stored                  form-bare                 without the controls
/// form-question   the question about a signature        form-explained            a field for a digital signature, while reading
/// form-signed     a signature in its field              form-last                 a field on another page, after Next
/// form-adobe      a form for Adobe's programs only
@MainActor
enum FormScenario {
    static func show(_ name: String, in reader: ReaderSession) async {
        // Said again for every picture.
        for file in ["Notices.json", "SigningNotice"] { try? FileManager.default.removeItem(at: reader.copy.folder.appendingPathComponent(file)) }
        let filling = reader.filling
        await filling.begin()
        reader.mode = ["form-sign", "form-signed"].contains(name) ? .sign : .read
        func field(_ name: String, _ choice: String = "") -> FormField? { filling.form?.fields.first { $0.name == name && (choice.isEmpty || $0.choice == choice) } }
        func tap(_ name: String, _ choice: String = "") async {
            guard let field = field(name, choice) else { return }
            let size = field.pageSize
            reader.tapped(page: field.page, at: CGPoint(x: field.area.midX / size.width, y: field.area.midY / size.height))
            try? await Task.sleep(for: .milliseconds(900))
        }
        func type(_ text: String) async {
            // Through the keyboard's own way, with its limits.
            (filling.overlay?.typingElement as? any UIKeyInput)?.insertText(text)
            try? await Task.sleep(for: .milliseconds(900))
        }
        switch name {
        case "form-bare": reader.setControls(visible: false)
        case "form-typing":
            await tap("person.first")
            await type("Maren")
        case "form-code":
            await tap("code")
            await type("K204")
        case "form-full":
            await tap("code")
            await type("K204")
            filling.wasFull()
        case "form-notes":
            await tap("notes")
            await type("Please send the letters to the mill. I am there on most days, and the gate is open until six.")
        case "form-long":
            await tap("person.first")
            await type("Maren Annegret Elisabeth Charlotte Wilhelmine Dorothea Friederike")
        case "form-missing":
            await tap("person.first")
            await type("Марина")
        case "form-menu": await tap("district")
        case "form-other":
            reader.go(to: 1)
            try? await Task.sleep(for: .milliseconds(500))
            await tap("address")
        case "form-question": await tap("person.first")
        case "form-explained": await tap("signature")
        case "form-signed":
            reader.signing.draw()
            reader.signing.pad?.drawing = SignScenario.drawing()
            reader.signing.finishPad()
            try? await Task.sleep(for: .milliseconds(900))
            await tap("signature")
        case "form-filled", "form-last":
            await tap("person.first")
            await type("Maren")
            filling.go(forward: true)
            try? await Task.sleep(for: .milliseconds(600))
            await type("Lindqvist")
            filling.go(forward: true)
            try? await Task.sleep(for: .milliseconds(600))
            await type("K204")
            filling.finish()
            if let country = field("country") { filling.choose([3], in: country) }
            await tap("rules")
            await tap("pays", "year")
            guard name == "form-last" else {
                _ = await filling.storeAll()
                return
            }
            await tap("notes")
            filling.go(forward: true)
            try? await Task.sleep(for: .milliseconds(900))
            await type("2027-14")
        default: break
        }
    }
}
#endif
