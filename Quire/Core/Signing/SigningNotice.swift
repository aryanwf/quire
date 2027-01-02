import Foundation

/// Said once for every document, with the first signature on it.
struct SigningNotice: Sendable {
    static let sentence = "This is a picture of a signature, not a certified digital one."
    let copy: WorkingCopy
    private var file: URL { copy.folder.appendingPathComponent("SigningNotice") }

    /// The sentence, if it wasn't said before. Call it when it can be shown.
    func take() -> String? {
        guard !FileManager.default.fileExists(atPath: file.path) else { return nil }
        // If this fails, it is said again. That is better than not at all.
        try? Data().write(to: file)
        return Self.sentence
    }
}
