import CoreText
import UIKit

/// Fonts for typing in fields: the form's own if the iPhone or the user has it, otherwise the closest of the system's.
@MainActor
final class FieldFonts {
    private var known: [String: UIFont] = [:]
    private var widths: [UIFont: [Character: Double]] = [:]

    /// Looks for the form's fonts among the imported ones. Reads files, so it is done ahead.
    func prepare(_ names: Set<String>) async {
        let wanted = names.map { FieldFace($0).name }.filter { !$0.isEmpty && UIFont(name: $0, size: 12) == nil }
        guard !wanted.isEmpty else { return }
        let found = await Task.detached(priority: .utility) { () -> [String: Data] in
            let library = FontLibrary.standard
            return wanted.prefix(20).reduce(into: [:]) { found, name in
                guard let face = library.fullVersions(of: name).first(where: { $0.origin != .installed }) else { return }
                found[name] = try? library.data(for: face)
            }
        }.value
        for (name, data) in found {
            guard let descriptor = CTFontManagerCreateFontDescriptorFromData(data as CFData) else { continue }
            known[name] = CTFontCreateWithFontDescriptor(descriptor, 12, nil) as UIFont
        }
    }

    func font(_ pdfName: String, size: CGFloat) -> UIFont {
        let face = FieldFace(pdfName)
        if let font = known[face.name] { return font.withSize(size) }
        for name in [face.name] + face.systemNames {
            guard !name.isEmpty, let font = UIFont(name: name, size: 12) else { continue }
            known[face.name] = font
            return font.withSize(size)
        }
        return .systemFont(ofSize: size)
    }

    /// Of a letter, in em.
    func width(of letter: Character, in pdfName: String) -> Double {
        let font = font(pdfName, size: 100)
        if let width = widths[font]?[letter] { return width }
        let width = Double((String(letter) as NSString).size(withAttributes: [.font: font]).width) / 100
        widths[font, default: [:]][letter] = width
        return width
    }
}
