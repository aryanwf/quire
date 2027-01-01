import Foundation
import Observation

/// The fonts the user brought along. Files are read and written off the main thread, one change at a time.
@MainActor
@Observable
final class FontImporter {
    enum Result {
        /// The fonts that can now be used, and a sentence if others in the file can't.
        case added([FontFace], note: String?)
        /// Why not, as a sentence.
        case failed(String)
    }

    static let shared = FontImporter(folder: FontLibrary.standard.imported)

    private(set) var families: [FontFamily] = []
    private(set) var isLoaded = false
    private(set) var isImporting = false
    @ObservationIgnored private let folder: FontFolder
    @ObservationIgnored private var last: Task<Void, Never>?

    init(folder: FontFolder) {
        self.folder = folder
    }

    var count: Int { families.reduce(0) { $0 + $1.files.reduce(0) { $0 + $1.faces.count } } }

    func load() async {
        guard !isLoaded else { return }
        _ = await change { _ in }
    }

    /// Takes in a copy the file picker made for this app, and deletes that copy, whatever comes of it. The engine
    /// uses the fonts from the next plan on.
    func `import`(copyAt url: URL) async -> Result {
        isImporting = true
        defer { isImporting = false }
        switch await change({ folder in
            defer { try? FileManager.default.removeItem(at: url) }
            return try folder.addFile(url)
        }) {
        case .success(let (faces, leftOut)):
            guard let reason = leftOut.first else { return .added(faces, note: nil) }
            let note = leftOut.count == 1 ? "One font in the file was left out." : "\(leftOut.count) fonts in the file were left out."
            return .added(faces, note: "\(note) \(reason)")
        case .failure(let error):
            return .failed(error.localizedDescription)
        }
    }

    /// Removes the file with every font in it. Returns why it failed, if it did.
    func remove(_ file: FontFamily.File) async -> String? {
        guard let face = file.all.first else { return nil }
        guard case .failure(let error) = await change({ try $0.remove(face) }) else { return nil }
        return "The font couldn't be removed. (\(error.localizedDescription))"
    }

    private func change<T: Sendable>(_ work: @escaping @Sendable (FontFolder) throws -> T) async -> Swift.Result<T, Error> {
        let before = last, folder = folder
        let task = Task.detached(priority: .userInitiated) { () -> (Swift.Result<T, Error>, [FontFamily]) in
            await before?.value
            let result = Swift.Result { try work(folder) }
            return (result, FontFamily.all(in: folder.facesByFile()))
        }
        last = Task { _ = await task.value }
        let (result, found) = await task.value
        families = found
        isLoaded = true
        return result
    }
}
