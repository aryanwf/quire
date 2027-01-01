#if canImport(CoreText)
import CoreText
import Foundation

/// The iPhone's fonts.
///
/// iOS lists only its built-in fonts. One installed with a configuration profile can still be had by its exact
/// PostScript name, which is what a PDF contains. Fonts installed by other apps need an entitlement that a
/// sideloaded app can't count on, so the user has to import those as files.
final class InstalledFonts: FontProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var known: [FontFace]?

    func faces() -> [FontFace] {
        lock.withLock {
            if let known { return known }
            let collection = CTFontCollectionCreateFromAvailableFonts(nil)
            let descriptors = CTFontCollectionCreateMatchingFontDescriptors(collection) as? [CTFontDescriptor] ?? []
            let found = descriptors.compactMap(Self.face)
            known = found
            return found
        }
    }

    func face(named postScriptName: String) -> FontFace? {
        Self.descriptor(named: postScriptName).flatMap(Self.face)
    }

    /// Rebuilt from the font's tables, so it doesn't depend on where iOS keeps the file or on being allowed to
    /// open it.
    func data(for face: FontFace) throws -> Data {
        guard face.origin == .installed, let descriptor = Self.descriptor(named: face.postScriptName) else {
            throw EngineError.unusableFont("\(face.fullName) isn't installed.")
        }
        let font = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
        guard CTFontCopyPostScriptName(font) as String == face.postScriptName,
              let tags = CTFontCopyAvailableTables(font, []) else {
            throw EngineError.unusableFont("\(face.fullName) can't be read.")
        }
        var tables: [String: Data] = [:]
        for index in 0..<CFArrayGetCount(tags) {
            // The array holds plain numbers in place of pointers.
            let tag = CTFontTableTag(UInt(bitPattern: CFArrayGetValueAtIndex(tags, index)))
            guard let table = CTFontCopyTable(font, tag, []) else { continue }
            let name = [24, 16, 8, 0].map { Unicode.Scalar(UInt8(truncatingIfNeeded: tag >> $0)) }
            tables[String(String.UnicodeScalarView(name))] = table as Data
        }
        return try FontFile(tables: tables).data()
    }

    private static func descriptor(named name: String) -> CTFontDescriptor? {
        let wanted = CTFontDescriptorCreateWithAttributes([kCTFontNameAttribute: name] as CFDictionary)
        // With the name as a mandatory key, iOS doesn't answer with a substitute.
        guard let found = CTFontDescriptorCreateMatchingFontDescriptor(wanted, NSSet(object: kCTFontNameAttribute)),
              CTFontDescriptorCopyAttribute(found, kCTFontNameAttribute) as? String == name else { return nil }
        return found
    }

    private static func face(_ descriptor: CTFontDescriptor) -> FontFace? {
        func text(_ key: CFString) -> String? { CTFontDescriptorCopyAttribute(descriptor, key) as? String }
        // Names with a dot belong to the system's interface fonts.
        guard let name = text(kCTFontNameAttribute), !name.hasPrefix("."), let family = text(kCTFontFamilyNameAttribute), !family.hasPrefix(".") else {
            return nil
        }
        // iOS lists the app's own fonts too. They come from the app's folder.
        if let file = CTFontDescriptorCopyAttribute(descriptor, kCTFontURLAttribute) as? URL,
           file.resolvingSymlinksInPath().path.hasPrefix(Bundle.main.bundleURL.resolvingSymlinksInPath().path + "/") { return nil }
        let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [String: Any] ?? [:]
        let bits = (traits[kCTFontSymbolicTrait as String] as? NSNumber)?.uint32Value ?? 0
        let weight = (traits[kCTFontWeightTrait as String] as? NSNumber)?.doubleValue ?? 0
        let style: FontFace.Style
        switch bits >> 28 {
        case 1...5, 7: style = .serif
        case 8: style = .sansSerif
        default: style = .unknown
        }
        return FontFace(
            origin: .installed, postScriptName: name, familyName: family, fullName: text(kCTFontDisplayNameAttribute) ?? name,
            weight: weightClass(weight), isItalic: bits & CTFontSymbolicTraits.traitItalic.rawValue != 0,
            isMonospaced: bits & CTFontSymbolicTraits.traitMonoSpace.rawValue != 0, style: style
        )
    }

    /// From Core Text's -1...1 to 100...900.
    private static func weightClass(_ weight: Double) -> Int {
        let steps: [(Double, Int)] = [(-0.8, 100), (-0.6, 200), (-0.4, 300), (0, 400), (0.23, 500), (0.3, 600), (0.4, 700), (0.56, 800), (0.62, 900)]
        return steps.min { abs($0.0 - weight) < abs($1.0 - weight) }?.1 ?? 400
    }
}
#endif
