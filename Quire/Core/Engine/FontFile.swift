import Foundation

/// One font, wherever it comes from.
struct FontFace: Identifiable, Hashable, Sendable {
    enum Origin: String, Sendable {
        case installed, imported, bundled
    }

    enum Style: Sendable {
        case serif, sansSerif, unknown
    }

    let origin: Origin
    let postScriptName: String
    let familyName: String
    let fullName: String
    /// 100 to 900, 400 is regular.
    let weight: Int
    let isItalic: Bool
    let isMonospaced: Bool
    let style: Style

    var id: String { "\(origin.rawValue):\(postScriptName)" }
}

/// Reads the tables of a TrueType or OpenType font. Imported files can hold anything, so every offset is checked.
struct FontFile {
    /// Parts of the file they were read from, not copies.
    private let tables: [String: Data]

    init(tables: [String: Data]) throws {
        self.tables = tables
        guard !tables.keys.contains("fvar") else {
            throw EngineError.unusableFont("This is a variable font, with many styles in one file. \(AppInfo.name) can't use those yet. Choose a file for a single style.")
        }
        guard tables["glyf"] != nil || tables["CFF "] != nil, tables["head"] != nil, tables["cmap"] != nil else {
            throw EngineError.unusableFont("This font has no letter shapes that can be put into a PDF.")
        }
    }

    /// A collection holds several fonts, any other file one. Members that can't be used are left out, unless
    /// that leaves nothing.
    static func all(in data: Data) throws -> [FontFile] { try read(data).fonts }

    /// Also says why members were left out.
    static func read(_ data: Data) throws -> (fonts: [FontFile], leftOut: [Error]) {
        let data = Data(data)
        guard !data.isEmpty else { throw EngineError.unusableFont("This file is empty.") }
        let kind = data.tag(at: 0) ?? ""
        if ["wOFF", "wOF2"].contains(kind) {
            throw EngineError.unusableFont("This is a font for websites. Choose the .ttf or .otf file of the same font.")
        }
        var offsets = [0]
        if kind == "ttcf" {
            guard let count = data.u32(at: 8), count > 0, count <= 256 else { throw damaged }
            offsets = (0..<count).compactMap { data.u32(at: 12 + $0 * 4) }
        } else if !outlineKinds.contains(kind) {
            throw EngineError.unusableFont("This isn't a font \(AppInfo.name) can use. Choose a .ttf, .otf, .ttc or .otc file.")
        }
        var found: [FontFile] = [], leftOut: [Error] = []
        for offset in offsets {
            do { found.append(try FontFile(data: data, at: offset)) } catch { leftOut.append(error) }
        }
        guard !found.isEmpty else { throw leftOut.first ?? damaged }
        return (found, leftOut)
    }

    private static let outlineKinds = ["\u{0}\u{1}\u{0}\u{0}", "OTTO", "true"]
    private static var damaged: EngineError { .unusableFont("This font file is damaged or incomplete.") }

    /// Whether the font's maker lets it be put into documents that are still edited. The same rule as `mayEmbed` in
    /// core/src/fonts.cpp: without a statement it's allowed, and the most generous one counts.
    var isEmbeddable: Bool {
        guard let os2 = tables["OS/2"], !os2.isEmpty, os2.u16(at: 0) != 0xFFFF else { return true }
        guard let type = os2.u16(at: 8), type & 0x0200 == 0 else { return false }
        return type & 0x000F == 0 || type & 0x0008 != 0
    }

    func requireEmbeddable() throws {
        guard !isEmbeddable else { return }
        guard let os2 = tables["OS/2"], os2.count >= 10 else { throw Self.damaged }
        let name = name(4) ?? name(6) ?? "this font"
        throw EngineError.unusableFont("The maker of \(name) doesn't allow it to be put into documents that can be edited, so \(AppInfo.name) can't use it.")
    }

    private init(data: Data, at start: Int) throws {
        let bad = Self.damaged
        guard let kind = data.tag(at: start), Self.outlineKinds.contains(kind),
              let count = data.u16(at: start + 4), count <= 200 else { throw bad }
        var tables: [String: Data] = [:], total = 0
        for index in 0..<count {
            let record = start + 12 + index * 16
            guard let tag = data.tag(at: record), let offset = data.u32(at: record + 8), let length = data.u32(at: record + 12),
                  offset + length <= data.count else { throw bad }
            // Tables that overlap could make a small file unfold into gigabytes.
            total += length
            guard total <= data.count else { throw bad }
            tables[tag] = data[offset..<offset + length]
        }
        try self.init(tables: tables)
    }

    /// The font as a file of its own.
    func data() -> Data {
        let names = tables.keys.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }
        var power = 1, exponent = 0
        while power * 2 <= names.count { power *= 2; exponent += 1 }
        var header = Data(tables["CFF "] != nil ? "OTTO".utf8 : "\u{0}\u{1}\u{0}\u{0}".utf8)
        for value in [names.count, power * 16, exponent, (names.count - power) * 16] { header.append16(value) }
        var body = Data()
        let bodyStart = 12 + names.count * 16
        for name in names {
            guard let table = tables[name] else { continue }
            header.append(contentsOf: name.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) })
            header.append32(Self.checksum(table))
            header.append32(UInt32(bodyStart + body.count))
            header.append32(UInt32(table.count))
            body.append(table)
            body.append(Data(count: (4 - table.count % 4) % 4))
        }
        return header + body
    }

    func face(origin: FontFace.Origin) throws -> FontFace {
        guard let postScriptName = name(6) ?? name(4), !postScriptName.isEmpty else {
            throw EngineError.unusableFont("This font has no name, so documents can't refer to it.")
        }
        let os2 = tables["OS/2"] ?? Data()
        let family = name(16) ?? name(1) ?? postScriptName
        let styleBits = tables["head"]?.u16(at: 44) ?? 0
        let weight = os2.u16(at: 4).flatMap { (1...1000).contains($0) ? $0 : nil } ?? (styleBits & 1 != 0 ? 700 : 400)
        let style: FontFace.Style
        switch (os2.u16(at: 30) ?? 0) >> 8 {
        case 1...5, 7: style = .serif
        case 8: style = .sansSerif
        default: style = .unknown
        }
        return FontFace(
            origin: origin, postScriptName: postScriptName, familyName: family, fullName: name(4) ?? postScriptName,
            weight: weight, isItalic: styleBits & 2 != 0 || (os2.u16(at: 62) ?? 0) & 1 != 0,
            isMonospaced: (tables["post"]?.u32(at: 12) ?? 0) != 0, style: style
        )
    }

    private func name(_ wanted: Int) -> String? {
        guard let table = tables["name"], let count = table.u16(at: 2), let strings = table.u16(at: 4) else { return nil }
        var best: (rank: Int, text: String)?
        for index in 0..<count {
            let record = 6 + index * 12
            guard table.u16(at: record + 6) == wanted, let platform = table.u16(at: record), let language = table.u16(at: record + 4),
                  let length = table.u16(at: record + 8), let offset = table.u16(at: record + 10) else { continue }
            let start = strings + offset, rank: Int
            switch platform {
            case 0, 3: rank = language == 0x409 ? 3 : 1
            case 1: rank = language == 0 ? 2 : 0
            default: continue
            }
            // A hostile font can have thousands of records, so only better ones are read.
            guard length <= 1000, start + length <= table.count, rank > best?.rank ?? -1 else { continue }
            let text = String(data: Data(table.dropFirst(start).prefix(length)), encoding: platform == 1 ? .isoLatin1 : .utf16BigEndian)
            if let text, !text.isEmpty { best = (rank, text) }
        }
        return best?.text
    }

    private static func checksum(_ table: Data) -> UInt32 {
        table.withUnsafeBytes { bytes in
            var sum: UInt32 = 0
            let whole = bytes.count & ~3
            for start in stride(from: 0, to: whole, by: 4) { sum &+= UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: start, as: UInt32.self)) }
            for start in whole..<bytes.count { sum &+= UInt32(bytes[start]) << UInt32(24 - 8 * (start - whole)) }
            return sum
        }
    }
}

/// Big-endian numbers, by their distance from the start of the data.
private extension Data {
    func u16(at offset: Int) -> Int? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        return Int(self[startIndex + offset]) << 8 | Int(self[startIndex + offset + 1])
    }

    func u32(at offset: Int) -> Int? {
        guard let high = u16(at: offset), let low = u16(at: offset + 2) else { return nil }
        return high << 16 | low
    }

    func tag(at offset: Int) -> String? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        return String(String.UnicodeScalarView(self[startIndex + offset..<startIndex + offset + 4].map { Unicode.Scalar($0) }))
    }

    mutating func append16(_ value: Int) { append(contentsOf: [UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]) }
    mutating func append32(_ value: UInt32) {
        append16(Int(value >> 16))
        append16(Int(value & 0xFFFF))
    }
}
