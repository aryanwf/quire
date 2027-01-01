import Foundation

struct Licence: Equatable, Identifiable {
    let name: String
    let text: String
    var id: String { name }
}

/// The licence texts in the app bundle: one file per font (`OFL-InstrumentSerif.txt`), and one file with everything
/// that is linked into the app, in which each licence has its name between two long rules.
enum LicenceList {
    static let collection = "ThirdPartyLicences"

    static func read(_ files: [URL]) -> [Licence] {
        files.flatMap { file -> [Licence] in
            let name = file.deletingPathExtension().lastPathComponent
            guard name == collection || name.hasPrefix("OFL-"), let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
            return name == collection ? split(text) : [Licence(name: spaced(String(name.dropFirst(4))), text: text)]
        }
        .sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    /// If the file looks different than expected, all of it is shown under one name rather than left out.
    static func split(_ text: String) -> [Licence] {
        let lines = text.components(separatedBy: "\n")
        func isRule(_ index: Int) -> Bool {
            lines.indices.contains(index) && lines[index].count >= 60 && lines[index].allSatisfy { $0 == "=" }
        }
        let heads = lines.indices.filter { isRule($0) && isRule($0 + 2) && !lines[$0 + 1].isEmpty }
        guard !heads.isEmpty else { return [Licence(name: "Third-party software", text: text)] }
        return heads.enumerated().map { position, head in
            let end = position + 1 < heads.count ? heads[position + 1] : lines.count
            let body = lines[(head + 3)..<end].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return Licence(name: lines[head + 1], text: body)
        }
    }

    private static func spaced(_ name: String) -> String {
        name.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
    }
}
