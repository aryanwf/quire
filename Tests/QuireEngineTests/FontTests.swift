import XCTest
#if canImport(QuireCore)
@testable import QuireCore
#else
@testable import Quire
#endif

final class FontTests: EngineTestCase {
    private func appFontFile(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Quire/Resources/Fonts/\(name)")
    }

    func testReadsNamesAndStyles() throws {
        let faces = try appFonts("Instrument").faces()
        XCTAssertEqual(faces.count, 6)
        let bold = try XCTUnwrap(faces.first { $0.postScriptName == "InstrumentSans-Bold" })
        XCTAssertEqual(bold.weight, 700)
        XCTAssertFalse(bold.isItalic)
        let italic = try XCTUnwrap(faces.first { $0.postScriptName == "InstrumentSerif-Italic" })
        XCTAssertTrue(italic.isItalic)
        XCTAssertEqual(italic.familyName, "Instrument Serif")
    }

    func testImportsReplacesAndRemoves() throws {
        let library = try appFonts()
        let file = folder.appendingPathComponent("Picked.TTF")
        try FileManager.default.copyItem(at: appFontFile("InstrumentSans-Regular.ttf"), to: file)
        let added = try library.imported.add(file)
        XCTAssertEqual(added.map(\.postScriptName), ["InstrumentSans-Regular"])
        _ = try library.imported.add(file)
        XCTAssertEqual(library.faces(), added, "the second import replaces the first")
        XCTAssertEqual(library.fullVersions(of: "InstrumentSans"), added)
        let data = try library.data(for: added[0])
        XCTAssertEqual(try FontFile.all(in: data).map { try $0.face(origin: .imported) }, added)
        // The same tables with the same checksums, which the font's maker computed.
        func checksums(_ font: Data) -> [Data] {
            (0..<Int(font[5])).map { font.subdata(in: 12 + $0 * 16..<20 + $0 * 16) }.filter { $0.prefix(4) != Data("head".utf8) }
        }
        XCTAssertEqual(checksums(data), checksums(try Data(contentsOf: file)))
        try library.imported.remove(added[0])
        XCTAssertEqual(library.faces(), [])
        XCTAssertThrowsError(try library.data(for: added[0]))
    }

    func testAnImportedFontCompletesTheDocument() async throws {
        let library = try appFonts()
        let document = try await open("letter.pdf", fonts: library)
        let line = try await line("Invoice total 120", in: document)
        let before = try await document.plan(line, text: "Invoice sum 120")
        XCTAssertFalse(before.canApply)
        _ = try library.imported.add(appFontFile("InstrumentSans-Regular.ttf"))
        let after = try await document.plan(line, text: "Invoice sum 120")
        XCTAssertEqual(after.step, .completed, after.message)
    }

    func testAnOpenDocumentFollowsImportsAndRemovals() async throws {
        let library = try appFonts(), document = try await open("letter.pdf", fonts: library)
        let line = try await line("Invoice total 120", in: document)
        _ = try library.imported.add(fixture("few-letters.ttf"))
        let few = try await document.plan(line, text: "Invoice sum 120")
        XCTAssertFalse(few.canApply)
        let full = try library.imported.add(appFontFile("InstrumentSans-Regular.ttf"))
        let completed = try await document.plan(line, text: "Invoice sum 120")
        XCTAssertEqual(completed.step, .completed, completed.message)
        try library.imported.remove(full[0])
        let again = try await document.plan(line, text: "Invoice sum 120")
        XCTAssertFalse(again.canApply, "the font is gone")
    }

    func testAFailedImportKeepsTheOldFont() throws {
        let library = try appFonts()
        let added = try library.imported.add(appFontFile("InstrumentSans-Regular.ttf"))
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o555)], ofItemAtPath: library.imported.folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: library.imported.folder.path) }
        XCTAssertThrowsError(try library.imported.add(appFontFile("InstrumentSans-Regular.ttf")))
        XCTAssertEqual(library.faces(), added)
        XCTAssertNoThrow(try library.data(for: added[0]))
    }

    private func collection(of fonts: [Data]) -> Data {
        func number(_ value: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) } }
        var collection = Data("ttcf".utf8) + Data(number(0x10000) + number(fonts.count)), at = 12 + 4 * fonts.count
        for font in fonts { collection += number(at); at += font.count }
        at = 12 + 4 * fonts.count
        for font in fonts {
            var moved = font
            for index in 0..<Int(font[5]) {
                let field = 12 + index * 16 + 8
                let offset = font[field..<field + 4].reduce(0) { $0 << 8 | Int($1) }
                moved.replaceSubrange(field..<field + 4, with: number(offset + at))
            }
            collection += moved
            at += font.count
        }
        return collection
    }

    func testReadsCollections() throws {
        let collection = collection(of: try ["InstrumentSans-Regular.ttf", "InstrumentSerif-Regular.ttf"].map { try Data(contentsOf: appFontFile($0)) })
        let found = try FontFile.all(in: collection)
        XCTAssertEqual(try found.map { try $0.face(origin: .imported).postScriptName }, ["InstrumentSans-Regular", "InstrumentSerif-Regular"])

        let file = folder.appendingPathComponent("Both.ttc"), library = try appFonts()
        try collection.write(to: file)
        _ = try library.imported.add(file)
        _ = try library.imported.add(appFontFile("InstrumentSans-Regular.ttf"))
        XCTAssertEqual(library.faces().map(\.postScriptName).sorted(), ["InstrumentSans-Regular", "InstrumentSerif-Regular"])
        // The sans is now the newer file's, so only the serif is left of the collection.
        XCTAssertEqual(library.imported.facesByFile().map { $0.map(\.postScriptName) }, [["InstrumentSans-Regular"], ["InstrumentSerif-Regular"]])
    }

    // MARK: Licences

    /// Where a table's record is in the file, and where the table itself is.
    private func table(_ tag: String, in font: Data) throws -> (record: Int, start: Int) {
        let record = try XCTUnwrap((0..<Int(font[5])).map { 12 + $0 * 16 }.first { font[$0..<$0 + 4] == Data(tag.utf8) })
        return (record, font[record + 8..<record + 12].reduce(0) { $0 << 8 | Int($1) })
    }

    private func font(_ name: String = "InstrumentSans-Regular.ttf", allowing type: Int) throws -> Data {
        var font = try Data(contentsOf: appFontFile(name))
        let start = try table("OS/2", in: font).start
        font.replaceSubrange(start + 8..<start + 10, with: [UInt8(type >> 8), UInt8(type & 0xFF)])
        return font
    }

    /// Hands its font to the engine without asking about the licence.
    private struct Unchecked: FontProvider {
        let font: Data

        func faces() -> [FontFace] { (try? FontFile.all(in: font).map { try $0.face(origin: .bundled) }) ?? [] }
        func data(for face: FontFace) throws -> Data { font }
    }

    func testTheLicenceRuleIsTheEngines() async throws {
        let url = try fixture("letter.pdf")
        func engineAllows(_ font: Data) async throws -> Bool {
            let library = FontLibrary(imported: FontFolder(folder.appendingPathComponent("none"), origin: .imported), others: [Unchecked(font: font)])
            let document = try await QuireEngine(fonts: library).openDocument(url)
            return try await document.plan(line("Invoice total 120", in: document), text: "Invoice sum 120").step == .completed
        }
        var allowed = 0
        // Every usage, alone and with "no subsetting", "bitmaps only" and bits without a meaning.
        for type in (0..<16).flatMap({ usage in [0, 0x100, 0x200, 0x300, 0x10, 0x8000].map { usage | $0 } }) {
            let font = try font(allowing: type)
            let mine = try XCTUnwrap(FontFile.all(in: font).first).isEmbeddable
            let engine = try await engineAllows(font)
            XCTAssertEqual(mine, engine, "fsType \(String(type, radix: 16))")
            if mine { allowed += 1 }
        }
        XCTAssertEqual(allowed, 9 * 4)

        // No statement at all: no table, or one of no known version.
        var unnamed = try font(allowing: 2), unknown = unnamed
        let (record, start) = try table("OS/2", in: unnamed)
        unnamed.replaceSubrange(record..<record + 4, with: Data("OS/3".utf8))
        unknown.replaceSubrange(start..<start + 2, with: [0xFF, 0xFF])
        for font in [unnamed, unknown] {
            XCTAssertTrue(try XCTUnwrap(FontFile.all(in: font).first).isEmbeddable)
            let engine = try await engineAllows(font)
            XCTAssertTrue(engine)
        }
    }

    private func refusal(_ content: Data, _ name: String = "Picked.ttf", file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let library = try appFonts(), url = folder.appendingPathComponent(name)
        try content.write(to: url)
        defer { XCTAssertEqual(library.faces(), [], file: file, line: line) }
        do {
            _ = try library.imported.add(url)
            XCTFail("It was imported", file: file, line: line)
            return ""
        } catch {
            guard case EngineError.unusableFont(let message) = error else {
                XCTFail("\(error)", file: file, line: line)
                return ""
            }
            XCTAssertFalse(message.contains("fsType") || message.contains("bits"), message, file: file, line: line)
            return message
        }
    }

    func testSaysWhyAFontCantBeImported() throws {
        let font = try Data(contentsOf: appFontFile("InstrumentSans-Regular.ttf"))
        let forbidden = try refusal(self.font(allowing: 2))
        XCTAssertTrue(forbidden.hasPrefix("The maker of Instrument Sans"), forbidden)
        XCTAssertEqual(try refusal(self.font(allowing: 4)), forbidden)
        XCTAssertTrue(try refusal(Data()).contains("empty"))
        XCTAssertTrue(try refusal(Data("wOF2".utf8) + font).contains("websites"))
        XCTAssertTrue(try refusal(Data("%PDF-1.7".utf8), "Letter.pdf").contains(".otf"))
        XCTAssertTrue(try refusal(font.prefix(font.count / 2)).contains("damaged"))

        func renaming(_ tag: String, to other: String) throws -> Data {
            var changed = font
            let record = try table(tag, in: font).record
            changed.replaceSubrange(record..<record + 4, with: Data(other.utf8))
            return changed
        }
        XCTAssertTrue(try refusal(renaming("GPOS", to: "fvar")).contains("variable"))
        XCTAssertTrue(try refusal(renaming("glyf", to: "none")).contains("letter shapes"))
        XCTAssertTrue(try refusal(renaming("name", to: "none")).contains("no name"))

        let large = folder.appendingPathComponent("Large.ttf")
        try Data().write(to: large)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(FontFolder.largestFile + 1))
        try handle.close()
        XCTAssertThrowsError(try appFonts().imported.add(large)) { XCTAssertTrue($0.localizedDescription.contains("60 MB"), "\($0)") }
        for missing in [folder.appendingPathComponent("Nothing.ttf"), folder!] {
            XCTAssertThrowsError(try appFonts().imported.add(missing)) { XCTAssertTrue($0.localizedDescription.contains("couldn't be read"), "\($0)") }
        }
    }

    func testKeepsTheAllowedFontsOfACollection() throws {
        let library = try appFonts(), file = folder.appendingPathComponent("Some.ttc")
        try collection(of: [font(allowing: 2), font("InstrumentSerif-Regular.ttf", allowing: 8), font("InstrumentSerif-Italic.ttf", allowing: 0)]).write(to: file)
        let (faces, leftOut) = try library.imported.addFile(file)
        XCTAssertEqual(faces.map(\.postScriptName), ["InstrumentSerif-Regular", "InstrumentSerif-Italic"])
        XCTAssertEqual(leftOut.count, 1)
        XCTAssertEqual(library.faces(), faces)
        XCTAssertEqual(library.imported.facesByFile(), [faces])
        XCTAssertNoThrow(try library.data(for: faces[1]))

        let family = try XCTUnwrap(FontFamily.all(in: library.imported.facesByFile()).first)
        XCTAssertEqual(family.name, "Instrument Serif")
        XCTAssertEqual(family.files.map(\.styles), ["Regular, Italic"])
        XCTAssertEqual(family.files[0].removalQuestion, "Remove all 2 fonts in this file?")
        try library.imported.remove(faces[0])
        XCTAssertEqual(library.faces(), [])

        try collection(of: [font(allowing: 2), font("InstrumentSerif-Regular.ttf", allowing: 1)]).write(to: file)
        XCTAssertThrowsError(try library.imported.add(file))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.imported.folder.path), [])
    }

    @MainActor
    func testTheImporterFollowsTheFolder() async throws {
        let library = try appFonts(), importer = FontImporter(folder: library.imported)
        await importer.load()
        XCTAssertTrue(importer.isLoaded)
        XCTAssertEqual(importer.count, 0)

        let picked = folder.appendingPathComponent("Some.ttc"), letter = try fixture("letter.pdf")
        try collection(of: [font(allowing: 2), font("InstrumentSerif-Regular.ttf", allowing: 8), font("InstrumentSerif-Italic.ttf", allowing: 8)]).write(to: picked)
        guard case .added(let faces, let note) = await importer.import(copyAt: picked) else { return XCTFail("It has two fonts to use") }
        XCTAssertEqual(faces, library.imported.faces())
        XCTAssertEqual(note?.hasPrefix("One font in the file was left out. The maker of"), true, note ?? "")
        XCTAssertEqual(importer.count, 2)
        guard case .failed(let reason) = await importer.import(copyAt: letter) else { return XCTFail("That isn't a font") }
        XCTAssertTrue(reason.contains(".otf"), reason)
        for copy in [picked, letter] { XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "the picker's copy is done with") }

        let problem = await importer.remove(importer.families[0].files[0])
        XCTAssertNil(problem)
        XCTAssertEqual(importer.families, [])
        XCTAssertEqual(library.faces(), [])
    }

    func testGroupsFontsByFamily() {
        func face(_ family: String, _ full: String, weight: Int = 400, italic: Bool = false) -> FontFace {
            FontFace(origin: .imported, postScriptName: full.replacingOccurrences(of: " ", with: ""), familyName: family, fullName: full,
                     weight: weight, isItalic: italic, isMonospaced: false, style: .serif)
        }
        let bold = face("Garamond Pro", "GaramondPro-BoldIt", weight: 700, italic: true), regular = face("Garamond Pro", "Garamond Pro")
        let condensed = face("avenir", "avenir Condensed Bold", weight: 700), stray = face("Garamond Pro", "GaramondPro-It", italic: true)
        let families = FontFamily.all(in: [[bold], [stray, condensed], [regular]])
        XCTAssertEqual(families.map(\.name), ["avenir", "Garamond Pro"])
        XCTAssertEqual(families[0].files.map(\.styles), ["Condensed Bold"])
        XCTAssertEqual(families[1].files.map(\.styles), ["Regular", "Italic", "Bold italic"])
        XCTAssertEqual(families[1].files[2].removalQuestion, "Remove “Garamond Pro Bold italic”?")
        XCTAssertTrue(families[0].files[0].removalNote.contains("Garamond Pro Italic"), "it goes with the other family's font")
        XCTAssertEqual(face("Odd", "Strange", weight: 1000).styleName, "Black")
        XCTAssertEqual(face("Odd", "Strange", weight: 1).styleName, "Thin")
    }

    func testDamagedFontsAreRefused() throws {
        let font = try Data(contentsOf: appFontFile("InstrumentSerif-Regular.ttf"))
        XCTAssertThrowsError(try FontFile.all(in: Data()))
        XCTAssertThrowsError(try FontFile.all(in: Data("wOFF".utf8) + font))
        XCTAssertThrowsError(try FontFile.all(in: font.prefix(font.count / 2)))
        // Tables that all cover the whole file.
        var unfolding = font
        unfolding.replaceSubrange(4..<6, with: [0x4E, 0x20])
        for record in stride(from: 12 + Int(font[5]) * 16, to: 12 + 0x4E20 * 16, by: 16) where record + 16 <= unfolding.count {
            unfolding.replaceSubrange(record + 8..<record + 16, with: [0, 0, 0, 0, 0, 1, 0, 0])
        }
        XCTAssertThrowsError(try FontFile.all(in: unfolding))
        var random = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            var damaged = font.prefix(600) + font.suffix(3000)
            for _ in 0..<20 { damaged[Int.random(in: 0..<600, using: &random)] = UInt8.random(in: 0...255, using: &random) }
            if let fonts = try? FontFile.all(in: damaged) { for font in fonts { _ = try? font.face(origin: .imported) } }
        }
    }

    func testDamagedFontsDontCrashTheEngine() async throws {
        let font = try Data(contentsOf: appFontFile("InstrumentSans-Regular.ttf"))
        for round in 0..<12 {
            let library = try appFonts()
            var damaged = font
            for _ in 0..<200 { damaged[Int.random(in: 400..<damaged.count)] = UInt8.random(in: 0...255) }
            let file = folder.appendingPathComponent("damaged-\(round).ttf")
            try damaged.write(to: file)
            guard (try? library.imported.add(file)) != nil else { continue }
            let document = try await open("letter.pdf", fonts: library)
            let plan = try await document.plan(line("Invoice total 120", in: document), text: "Invoice sum 120")
            if plan.canApply { _ = try? await document.apply(plan, accepting: plan.requiredConsent) }
        }
    }

    func testSuggestsSimilarFontsFirst() throws {
        let library = try appFonts("Instrument")
        XCTAssertEqual(library.suggestions(for: "TimesNewRomanPS-ItalicMT").first?.postScriptName, "InstrumentSerif-Italic")
        XCTAssertEqual(library.suggestions(for: "Arial-BoldMT").first?.postScriptName, "InstrumentSans-Bold")
        XCTAssertEqual(library.suggestions(for: "", limit: 1).count, 1)
        let sans = try appFonts("InstrumentSans"), imported = try sans.imported.add(appFontFile("InstrumentSerif-Italic.ttf"))
        XCTAssertEqual(sans.suggestions(for: "Arial-BoldMT", limit: 1).last, imported.first, "what was imported is always on offer")
    }

    #if canImport(CoreText)
    func testReadsInstalledFonts() throws {
        let installed = InstalledFonts()
        var start = Date()
        let faces = installed.faces()
        let listing = -start.timeIntervalSinceNow
        XCTAssertGreaterThan(faces.count, 100)
        XCTAssertNil(installed.face(named: "No Such Font"), "a substitute must not pass for the font")
        XCTAssertNil(installed.face(named: "InstrumentSans-Regular"), "that one is the app's")
        start = Date()
        let names = ["Helvetica", "ArialMT", "TimesNewRomanPSMT", "TimesNewRomanPS-BoldItalicMT", "Georgia", "CourierNewPSMT", "Verdana"]
        for name in names {
            let face = try XCTUnwrap(installed.face(named: name), name)
            let font = try XCTUnwrap(FontFile.all(in: installed.data(for: face)).first)
            XCTAssertEqual(try font.face(origin: .installed).postScriptName, name)
        }
        print(String(format: "MEASURED %d installed fonts listed in %.0f ms; one read in %.0f ms",
                     faces.count, listing * 1000, -start.timeIntervalSinceNow / Double(names.count) * 1000))
    }

    func testMatchesWithAnInstalledFont() async throws {
        let library = FontLibrary(imported: FontFolder(folder.appendingPathComponent("imported"), origin: .imported), others: [InstalledFonts()])
        let document = try await open("letter.pdf", fonts: library)
        let original = try await line("Invoice total 120", in: document)
        var start = Date()
        let refused = try await document.plan(original, text: "Invoice sum 120")
        let first = -start.timeIntervalSinceNow
        XCTAssertFalse(refused.canApply)
        let choice = try XCTUnwrap(refused.candidates.first)
        XCTAssertTrue(choice.isAllowed && choice.coversAllLetters, "\(choice)")
        start = Date()
        let matched = try await document.plan(original, text: "Invoice sum 120", options: EditOptions(match: choice.face))
        let second = -start.timeIntervalSinceNow
        XCTAssertEqual(matched.step, .matched, matched.message)
        _ = try await document.apply(matched)
        let saved = folder.appendingPathComponent("matched.pdf")
        try await document.save(to: saved)
        let reopened = try await QuireEngine(fonts: library).openDocument(saved)
        let text = try await texts(reopened)
        XCTAssertTrue(text.contains("Invoice sum 120"), "\(text)")
        print(String(format: "MEASURED plan with %d installed fonts to choose from: %.0f ms the first time, then %.0f ms; best: %@",
                     refused.candidates.count, first * 1000, second * 1000, choice.face.postScriptName))
    }
    #endif
}
