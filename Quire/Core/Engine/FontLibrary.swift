import Foundation

/// A place fonts come from. Called on the engine's thread.
protocol FontProvider: Sendable {
    func faces() -> [FontFace]
    /// Also finds a font that `faces` can't list.
    func face(named postScriptName: String) -> FontFace?
    /// A complete TrueType or OpenType file with just this font.
    func data(for face: FontFace) throws -> Data
}

extension FontProvider {
    func face(named postScriptName: String) -> FontFace? {
        faces().first { $0.postScriptName == postScriptName }
    }
}

/// Fonts the engine may use when a document's own font lacks a letter.
final class FontLibrary: Sendable {
    let imported: FontFolder
    private let providers: [any FontProvider]

    /// The user's own files come first, then the iPhone's fonts, then the app's.
    init(imported: FontFolder, others: [any FontProvider]) {
        self.imported = imported
        providers = [imported] + others
    }

    /// Changes when the user imports or removes a font.
    var version: Int { imported.version }

    func faces() -> [FontFace] { providers.flatMap { $0.faces() } }

    func data(for face: FontFace) throws -> Data {
        for provider in providers {
            if let data = try? provider.data(for: face) { return data }
        }
        throw EngineError.unusableFont("\(face.fullName) can't be read.")
    }

    /// Fonts with the name a PDF gives its font. The engine still compares outlines and widths before it believes
    /// that they are the same.
    func fullVersions(of pdfFontName: String) -> [FontFace] {
        guard !pdfFontName.isEmpty else { return [] }
        let spellings = [pdfFontName, pdfFontName.replacingOccurrences(of: ",", with: "-")]
        let wanted = Self.plain(pdfFontName)
        var found: [FontFace] = []
        for provider in providers {
            let listed = provider.faces().filter {
                !wanted.isEmpty && [$0.postScriptName, $0.fullName].contains { Self.plain($0) == wanted }
            }
            found += listed.isEmpty ? spellings.compactMap { provider.face(named: $0) }.prefix(1) : listed.prefix(2)
        }
        return found
    }

    /// Fonts worth comparing when letters are missing, one per family. The engine ranks them by their shapes.
    func suggestions(for pdfFontName: String, limit: Int = 10) -> [FontFace] {
        let traits = NameTraits(pdfFontName)
        func distance(_ face: FontFace) -> Int {
            var distance = abs(face.weight - traits.weight) / 100
            if face.isItalic != traits.isItalic { distance += 6 }
            if face.isMonospaced != traits.isMonospaced { distance += 5 }
            if let style = traits.style, face.style != .unknown, face.style != style { distance += 4 }
            if face.origin == .installed, !Self.latinFamilies.contains(face.familyName) { distance += 20 }
            return distance
        }
        var families = Set<String>()
        let found = faces().map { (face: $0, distance: distance($0)) }
            .filter { $0.distance < 20 }
            .sorted { ($0.distance, $0.face.id) < ($1.distance, $1.face.id) }
            .filter { families.insert($0.face.familyName).inserted }
            .map(\.face)
        // A font someone took the trouble to import is always on offer.
        return Array(found.prefix(limit)) + found.dropFirst(limit).filter { $0.origin == .imported }.prefix(limit)
    }

    /// The same comparison as the engine's: no punctuation, case, or the endings that only some names have.
    private static func plain(_ name: String) -> String {
        var name = String(name.unicodeScalars.filter { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil) }).lowercased()
        for ending in ["regular", "mt", "ps"] where name.hasSuffix(ending) { name.removeLast(ending.count) }
        return name
    }

    /// Text families on the iPhone. The others are for one script or for display.
    private static let latinFamilies: Set<String> = [
        "American Typewriter", "Arial", "Avenir", "Avenir Next", "Avenir Next Condensed", "Baskerville", "Bodoni 72", "Charter",
        "Cochin", "Copperplate", "Courier", "Courier New", "Didot", "Futura", "Georgia", "Gill Sans", "Helvetica",
        "Helvetica Neue", "Hoefler Text", "Iowan Old Style", "Menlo", "Optima", "Palatino", "Rockwell", "Seravek",
        "Times", "Times New Roman", "Trebuchet MS", "Verdana"
    ]

    private struct NameTraits {
        var weight = 400
        var isItalic = false
        var isMonospaced = false
        var style: FontFace.Style?

        init(_ name: String) {
            let name = name.lowercased()
            func has(_ words: String...) -> Bool { words.contains { name.contains($0) } }
            if has("black", "heavy") { weight = 900 }
            else if has("semibold", "demi") { weight = 600 }
            else if has("bold", "cmbx") { weight = 700 }
            else if has("medium") { weight = 500 }
            else if has("light") { weight = 300 }
            isItalic = has("italic", "oblique", "cmti", "cmsl")
            isMonospaced = has("mono", "courier", "consol", "typewriter", "cmtt", "menlo")
            if has("sans", "helvetica", "arial", "calibri", "verdana", "segoe", "roboto", "frutiger", "myriad", "univers") {
                style = .sansSerif
            } else if has("serif", "times", "roman", "garamond", "georgia", "minion", "cambria", "palatino", "book", "cmr", "cmbx", "cmti") {
                style = .serif
            }
        }
    }
}

/// Font files in one folder: the app's own, or the ones the user imported.
final class FontFolder: FontProvider, @unchecked Sendable {
    private struct Entry {
        let face: FontFace
        let file: URL
    }

    static let largestFile = 60 << 20
    /// Of font files.
    static let endings = ["ttf", "otf", "ttc", "otc"]

    let folder: URL
    let origin: FontFace.Origin
    private let lock = NSLock()
    private var known: [Entry]?
    private var changes = 0

    var version: Int { lock.withLock { changes } }

    init(_ folder: URL, origin: FontFace.Origin) {
        self.folder = folder
        self.origin = origin
    }

    func faces() -> [FontFace] { entries().map(\.face) }

    func data(for face: FontFace) throws -> Data {
        guard let entry = entries().first(where: { $0.face == face }) else {
            throw EngineError.unusableFont("\(face.fullName) isn't here any more.")
        }
        let fonts = try FontFile.all(in: Data(contentsOf: entry.file))
        guard let font = fonts.first(where: { (try? $0.face(origin: origin)) == face }) else {
            throw EngineError.unusableFont("\(face.fullName) can't be read.")
        }
        return font.data()
    }

    /// Copies a font file the user picked. Returns the fonts in it.
    func add(_ source: URL) throws -> [FontFace] { try addFile(source).faces }

    /// Also says why fonts in a collection were left out. Reads and writes files, so call it off the main thread.
    func addFile(_ source: URL) throws -> (faces: [FontFace], leftOut: [String]) {
        let scoped = source.startAccessingFile()
        defer { if scoped { source.stopAccessingFile() } }
        let data: Data
        do {
            let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= Self.largestFile else {
                throw EngineError.unusableFont("This font file is larger than \(Self.largestFile >> 20) MB, which is too large for \(AppInfo.name).")
            }
            data = try Data(contentsOf: source)
        } catch let error as EngineError {
            throw error
        } catch {
            throw EngineError.unusableFont("The font file couldn't be read. (\(error.localizedDescription))")
        }
        let content = try FontFile.read(data)
        var faces: [FontFace] = [], leftOut = content.leftOut
        for font in content.fonts {
            do {
                try font.requireEmbeddable()
                faces.append(try font.face(origin: origin))
            } catch { leftOut.append(error) }
        }
        if faces.isEmpty, let reason = leftOut.first { throw reason }
        let isFont = Self.endings.contains(source.pathExtension.lowercased())
        defer { reload() }
        let older = Dictionary(grouping: files().flatMap(Self.names(in:)), by: \.file)
        let file = folder.appendingPathComponent("\(UUID().uuidString).\(isFont ? source.pathExtension : "ttf")")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            throw EngineError.unusableFont("The font couldn't be stored. (\(error.localizedDescription))")
        }
        // Older files with nothing but the same fonts have no use any more. The newest of a name counts.
        let added = Set(faces.map(\.postScriptName))
        for (file, names) in older where added.isSuperset(of: names.map(\.name)) { try? FileManager.default.removeItem(at: file) }
        return (faces, leftOut.map(\.localizedDescription))
    }

    /// The fonts of each file, newest file first. They can only be removed together.
    func facesByFile() -> [[FontFace]] {
        let entries = entries()
        var files: [URL] = []
        for entry in entries where files.last != entry.file { files.append(entry.file) }
        return files.map { file in entries.filter { $0.file == file }.map(\.face) }
    }

    /// Removes the file, with every font in it.
    func remove(_ face: FontFace) throws {
        guard let entry = entries().first(where: { $0.face == face }) else { return }
        defer { reload() }
        try FileManager.default.removeItem(at: entry.file)
    }

    private func reload() {
        lock.withLock {
            known = nil
            changes += 1
        }
    }

    /// Newest first.
    private func files() -> [URL] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []
        return found.filter { Self.endings.contains($0.pathExtension.lowercased()) }
            .map { file in (file, (try? file.resourceValues(forKeys: keys))?.contentModificationDate ?? .distantPast) }
            .sorted { ($1.1, $0.0.lastPathComponent) < ($0.1, $1.0.lastPathComponent) }
            .map(\.0)
    }

    private static func names(in file: URL) -> [(file: URL, name: String)] {
        guard let data = try? Data(contentsOf: file), let fonts = try? FontFile.all(in: data) else { return [] }
        return fonts.filter(\.isEmbeddable).compactMap { font in (try? font.face(origin: .imported)).map { (file, $0.postScriptName) } }
    }

    private func entries() -> [Entry] {
        lock.withLock {
            if let known { return known }
            var names = Set<String>()
            let found = files()
                .flatMap { file -> [Entry] in
                    guard let data = try? Data(contentsOf: file), let fonts = try? FontFile.all(in: data) else { return [] }
                    return fonts.filter(\.isEmbeddable).compactMap { font in (try? font.face(origin: origin)).map { Entry(face: $0, file: file) } }
                }
                .filter { names.insert($0.face.postScriptName).inserted }
            known = found
            return found
        }
    }
}

private extension URL {
    #if canImport(ObjectiveC)
    func startAccessingFile() -> Bool { startAccessingSecurityScopedResource() }
    func stopAccessingFile() { stopAccessingSecurityScopedResource() }
    #else
    func startAccessingFile() -> Bool { false }
    func stopAccessingFile() {}
    #endif
}

extension FontLibrary {
    static let standard: FontLibrary = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var others: [any FontProvider] = []
        #if canImport(CoreText)
        others.append(InstalledFonts())
        #endif
        if let bundled = Bundle.main.resourceURL { others.append(FontFolder(bundled, origin: .bundled)) }
        return FontLibrary(imported: FontFolder(support.appendingPathComponent("Fonts", isDirectory: true), origin: .imported), others: others)
    }()
}
