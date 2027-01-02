import Foundation

/// Something about the form of a document that is worth saying once.
enum FormNotice: String, Codable, CaseIterable, Sendable {
    case scriptsDontRun
    case adobeCopyLeftOut
    case onlyForAdobe

    var sentence: String {
        switch self {
        case .scriptsDontRun: return "This form calculates or formats some values by itself. That doesn't happen here, so check them."
        case .adobeCopyLeftOut: return "This form had a second copy for Adobe's programs. It was left out, because it no longer matched the document."
        case .onlyForAdobe: return "Only Adobe's programs can show and fill in this form."
        }
    }
}

/// Remembers in the document's folder what was said, so that it isn't said again, also not after opening it again.
struct FormNotices: Sendable {
    let copy: WorkingCopy

    private static let lock = NSLock()
    private var file: URL { copy.folder.appendingPathComponent("Notices.json") }

    /// The sentences to show now: those that were never returned before. Call it when they can be shown, not earlier.
    func take(_ notices: Set<FormNotice>) -> [String] {
        guard !notices.isEmpty else { return [] }
        return Self.lock.withLock {
            // As text, so that a notice by a newer version of the app isn't forgotten.
            let said = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            let new = FormNotice.allCases.filter { notices.contains($0) && !said.contains($0.rawValue) }
            guard !new.isEmpty else { return [] }
            if let data = try? JSONEncoder().encode(said + new.map(\.rawValue)) { try? AtomicFile.write(data, to: file) }
            return new.map(\.sentence)
        }
    }
}
