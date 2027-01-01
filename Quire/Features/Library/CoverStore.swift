import UIKit

/// Covers drawn from first pages. They live in the Caches folder, so the system may clear them at any time.
actor CoverStore {
    static let pixelWidth = 760

    private let engine: any DocumentEngine
    private let recent = NSCache<NSString, UIImage>()
    private let folder = URL.cachesDirectory.appendingPathComponent("Covers", isDirectory: true)
    /// Documents whose cover was being drawn when the app last ended. One of them may have ended it, so they get no cover
    /// until they have been opened.
    private var suspects = Set(UserDefaults.standard.stringArray(forKey: CoverStore.drawingKey) ?? [])
    private var drawing: Set<String> = []
    private static let drawingKey = "covers.drawing"
    private var running: [String: Task<UIImage?, Never>] = [:]

    init(engine: any DocumentEngine) {
        self.engine = engine
        recent.countLimit = 60
    }

    func cover(of record: DocumentRecord, in store: LibraryStore) async -> UIImage? {
        // An edit changes the name, so an old cover is never shown.
        let name = "\(record.id.uuidString)-\(Int((record.editedAt?.timeIntervalSince1970 ?? 0) * 1000))"
        if let image = recent.object(forKey: name as NSString) { return image }
        if let task = running[name] { return await task.value }
        let task = Task { await make(name, record: record, store: store) }
        running[name] = task
        let image = await task.value
        running[name] = nil
        if let image { recent.setObject(image, forKey: name as NSString) }
        return image
    }

    func trust(_ id: UUID) {
        suspects.remove(id.uuidString)
        rememberDrawing()
    }

    func remove(_ id: UUID) {
        recent.removeAllObjects()
        suspects.remove(id.uuidString)
        rememberDrawing()
        for name in files() where name.hasPrefix(id.uuidString) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
    }

    /// Removes the covers of documents that are gone.
    func keepOnly(_ ids: Set<UUID>) {
        for name in files() where !(UUID(uuidString: String(name.prefix(36))).map(ids.contains) ?? false) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private func files() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    private func rememberDrawing() {
        UserDefaults.standard.set(Array(suspects.union(drawing)), forKey: Self.drawingKey)
    }

    private func make(_ name: String, record: DocumentRecord, store: LibraryStore) async -> UIImage? {
        let file = folder.appendingPathComponent(name + ".jpg")
        if let image = UIImage(contentsOfFile: file.path) { return await image.byPreparingForDisplay() ?? image }
        let id = record.id.uuidString
        guard !suspects.contains(id) else { return nil }
        drawing.insert(id)
        rememberDrawing()
        defer {
            drawing.remove(id)
            rememberDrawing()
        }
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
