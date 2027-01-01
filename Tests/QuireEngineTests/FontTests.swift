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

    func testReadsCollections() throws {
        let fonts = try ["InstrumentSans-Regular.ttf", "InstrumentSerif-Regular.ttf"].map { try Data(contentsOf: appFontFile($0)) }
        func number(_ value: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) } }
        var collection = Data("ttcf".utf8) + Data(number(0x10000) + number(2)), at = 20
        for font in fonts { collection += number(at); at += font.count }
        at = 20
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
        let found = try FontFile.all(in: collection)
        XCTAssertEqual(try found.map { try $0.face(origin: .imported).postScriptName }, ["InstrumentSans-Regular", "InstrumentSerif-Regular"])

        let file = folder.appendingPathComponent("Both.ttc"), library = try appFonts()
        try collection.write(to: file)
        _ = try library.imported.add(file)
        _ = try library.imported.add(appFontFile("InstrumentSans-Regular.ttf"))
        XCTAssertEqual(library.faces().map(\.postScriptName).sorted(), ["InstrumentSans-Regular", "InstrumentSerif-Regular"])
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
