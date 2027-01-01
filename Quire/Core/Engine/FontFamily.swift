/// Imported fonts the way people think of them: a family, and the files its styles came in.
struct FontFamily: Identifiable, Equatable, Sendable {
    struct File: Identifiable, Equatable, Sendable {
        /// This family's fonts in the file.
        let faces: [FontFace]
        /// Every font in the file, also of other families. They can only be removed together.
        let all: [FontFace]

        var id: String { all.map(\.id).joined(separator: " ") }
        /// "Regular, Bold italic"
        var styles: String { faces.map(\.styleName).joined(separator: ", ") }
        var removalQuestion: String {
            guard all.count == 1, let face = all.first else { return "Remove all \(all.count) fonts in this file?" }
            return "Remove “\(face.familyName) \(face.styleName)”?"
        }
        var removalNote: String {
            let note = "Documents that already use it keep their letters. To use it again, import the file again."
            guard all.count > 1 else { return note }
            let names = all.map { "\($0.familyName) \($0.styleName)" }.joined(separator: ", ")
            return "They came in one file, so they go together: \(names). Documents that already use them keep their letters."
        }
    }

    let name: String
    let files: [File]

    var id: String { name }

    static func all(in files: [[FontFace]]) -> [FontFamily] {
        let names = Set(files.joined().map(\.familyName))
        return names.sorted { ($0.lowercased(), $0) < ($1.lowercased(), $1) }.map { name in
            let parts = files.compactMap { all -> File? in
                let faces = all.filter { $0.familyName == name }.sorted { $0.styleOrder < $1.styleOrder }
                return faces.isEmpty ? nil : File(faces: faces, all: all)
            }
            return FontFamily(name: name, files: parts.sorted { $0.faces[0].styleOrder < $1.faces[0].styleOrder })
        }
    }
}

extension FontFace {
    /// "Regular", "Bold italic", or what the font itself adds to its family's name, such as "Condensed Bold".
    var styleName: String {
        if fullName.hasPrefix(familyName + " ") { return String(fullName.dropFirst(familyName.count + 1)) }
        let weights = ["Thin", "Extra light", "Light", "Regular", "Medium", "Semibold", "Bold", "Extra bold", "Black"]
        let word = weights[min(max((weight + 50) / 100, 1), 9) - 1]
        guard isItalic else { return word }
        return word == "Regular" ? "Italic" : word + " italic"
    }

    fileprivate var styleOrder: (Int, Int, String) { (weight, isItalic ? 1 : 0, postScriptName) }
}
