import UIKit

/// Covers drawn from first pages. They live in the Caches folder, so the system may clear them at any time.
actor CoverStore {
    static let pixelWidth = 760

    private let engine: any DocumentEngine
    private let recent = NSCache<NSString, UIImage>()
    private let folder = URL.cachesDirectory.appendingPathComponent("Covers", isDirectory: true)
    private var running: [String: Task<UIImage?, Never>] = [:]

    init(engine: any DocumentEngine) {
        self.engine = engine
        recent.countLimit = 60
    }

    func cover(of record: DocumentRecord, in store: LibraryStore) async -> UIImage? {
        // An edit changes the name, so an old cover is never shown.
        let name = "\(record.id.uuidString)-\(Int(record.editedAt?.timeIntervalSince1970 ?? 0))"
        if let image = recent.object(forKey: name as NSString) { return image }
        if let task = running[name] { return await task.value }
        let task = Task { await make(name, record: record, store: store) }
        running[name] = task
        let image = await task.value
        running[name] = nil
        if let image { recent.setObject(image, forKey: name as NSString) }
        return image
    }

    private func make(_ name: String, record: DocumentRecord, store: LibraryStore) async -> UIImage? {
        let file = folder.appendingPathComponent(name + ".jpg")
        if let image = UIImage(contentsOfFile: file.path) { return await image.byPreparingForDisplay() ?? image }
        guard let copy = try? store.copy(of: record), let document = try? await engine.open(copy.working), let size = document.pageSizes.first else { return nil }
        let width = PageLayout.pixelWidth(for: size, width: CGFloat(Self.pixelWidth), scale: 1, maxPixels: 2_000_000)
        guard let picture = try? await document.renderPage(0, pixelWidth: width) else { return nil }
        let image = UIImage(cgImage: picture)
        if let data = image.jpegData(compressionQuality: 0.85) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        return image
    }
}
