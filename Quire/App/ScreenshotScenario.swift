#if targetEnvironment(simulator)
import SwiftUI

/// Puts the app into a state for CI screenshots and touch tests: `simctl launch <device> <bundle id> -screenshot settings`.
/// Simulator only, so it isn't part of the released app. The states are real: documents are imported and opened the
/// normal way, and the update messages come from a real check and a real attempt.
///
/// -documents <folder>  imports every PDF in it, in the order of their paths
/// -document <title>    opens that one
/// -page <number>       goes to that page
/// -typing YES          brings up the keyboard for a password
/// -fonts <folder>      imports every font in it
/// -landscape YES       turns the phone
/// -line <words>        with "edit": the line to change. Then -text <words> types, -size <points> and -color <RRGGBB>
///                      restyle, -match YES picks the closest font, -done YES touches Done. "edited" also agrees.
/// -styling YES         opens what is behind the label. "select" holds a finger on the -line words while reading.
/// "mark" and everything that begins with it is described in MarkScenario, "sign" in SignScenario, "form" in FormScenario.
/// -night YES           turns on night reading
/// -password <word>     unlocks the document
/// -fresh YES           first forgets every document, font and setting, like a new installation
enum ScreenshotScenario {
    static var current: String? { UserDefaults.standard.string(forKey: "screenshot") }

    static func clearIfAsked() {
        guard UserDefaults.standard.bool(forKey: "fresh") else { return }
        for folder in [LibraryStore.standard.root, FontLibrary.standard.imported.folder, URL.documentsDirectory.appendingPathComponent("Inbox"), URL.cachesDirectory.appendingPathComponent("Covers"), SignatureVault.standardFolder] {
            try? FileManager.default.removeItem(at: folder)
        }
        if let domain = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: domain) }
        // A new version in the feed would change what is on the screen.
        UserDefaults.standard.set(false, forKey: UpdateConfig.Key.autoCheck)
    }

    /// Returns whether the scenario decides what is on the screen.
    @MainActor
    static func run(library: LibraryModel, isSettingsPresented: Binding<Bool>) async -> Bool {
        let defaults = UserDefaults.standard
        await library.load()
        if current != nil {
            // What an earlier picture left unfinished would be stored or opened now: pages, marks, a line, fields.
            for record in library.records {
                guard let copy = try? library.store.copy(of: record) else { continue }
                PageDraftStore(copy: copy).forget()
                MarkDraftStore(copy: copy).forget()
                LineDraftStore(copy: copy).clear()
                try? FileManager.default.removeItem(at: copy.folder.appendingPathComponent("Fields.json"))
                // And every picture of marks, signatures and forms begins with a clean page.
                if ["mark", "sign", "form"].contains(where: { current?.hasPrefix($0) == true }), record.title == defaults.string(forKey: "document"), VersionStore(copy: copy).pageOrder() == nil {
                    try? VersionStore(copy: copy).restoreOriginal()
                }
            }
        }
        if defaults.bool(forKey: "landscape"), let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
            try? await Task.sleep(for: .seconds(1))
        }
        if let folder = defaults.string(forKey: "documents") {
            let paths = (try? FileManager.default.subpathsOfDirectory(atPath: folder)) ?? []
            for path in paths.filter({ $0.hasSuffix(".pdf") }).sorted() {
                await library.open(URL(fileURLWithPath: folder).appendingPathComponent(path))
                // Long documents look as if someone is reading them.
                if let reader = library.reader, reader.pageCount > 20 {
                    try? await Task.sleep(for: .milliseconds(500))
                    reader.go(to: reader.pageCount / 7)
                }
            }
            library.closeReader()
        }
        if let folder = defaults.string(forKey: "fonts") {
            for name in ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted() {
                // The importer deletes what it's given.
                let copy = URL.temporaryDirectory.appendingPathComponent(name)
                try? FileManager.default.copyItem(at: URL(fileURLWithPath: folder).appendingPathComponent(name), to: copy)
                _ = await FontImporter.shared.import(copyAt: copy)
            }
        }
        if let title = defaults.string(forKey: "document"), let record = library.records.first(where: { $0.title == title }) {
            await library.open(record.id)
            try? await Task.sleep(for: .seconds(1))
        }
        if let reader = library.reader { await show(reader, library: library) }

        switch current {
        case "deleted":
            if let record = library.shelf.last { library.delete(record.id) }
        case "message":
            library.message = DocumentError.cannotStore("there is no space left on this iPhone").localizedDescription
        case "owner-password":
            if let reader = library.reader, let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
                let sheet = UIHostingController(rootView: OwnerPasswordView(library: library, id: reader.id))
                scene.keyWindow?.rootViewController?.present(sheet, animated: false)
            }
        case "settings", "fonts", "updates", "acknowledgements":
            isSettingsPresented.wrappedValue = true
        case "update-check":
            await UpdateManager.shared.checkForUpdates(userInitiated: true)
            isSettingsPresented.wrappedValue = true
        case "update-failed":
            UpdateManager.shared.presentSheet()
            UpdateManager.shared.startUpdate()
        default:
            break
        }
        return current != nil
    }

    @MainActor
    private static func show(_ reader: ReaderSession, library: LibraryModel) async {
        let defaults = UserDefaults.standard
        reader.isNight = current == "night" || defaults.bool(forKey: "night")
        let page = defaults.integer(forKey: "page")
        if page > 0 { reader.go(to: page - 1) }
        await reader.prepare()
        try? await Task.sleep(for: .milliseconds(300))
        if let current, current.hasPrefix("mark") { return await MarkScenario.show(current, in: reader) }
        if let current, current.hasPrefix("sign") { return await SignScenario.show(current, in: reader) }
        if let current, current.hasPrefix("form") { return await FormScenario.show(current, in: reader) }
        switch current {
        case "bare", "night":
            reader.setControls(visible: false)
        case "zoomed":
            reader.setControls(visible: false)
            reader.canvas?.zoomForScreenshot(page: reader.currentPage)
        case "bookmark":
            if !reader.isBookmarked { reader.toggleBookmark() }
        case "tour":
            // Every seventh page, long enough for each to be drawn, then far into one of them.
            for page in stride(from: 0, to: reader.pageCount, by: 7) {
                reader.go(to: page)
                try? await Task.sleep(for: .milliseconds(60))
            }
            reader.canvas?.zoomForScreenshot(page: reader.currentPage)
        case "pages":
            reader.mode = .pages
        case "pages-tour":
            reader.mode = .pages
            try? await Task.sleep(for: .seconds(1))
            for page in stride(from: 0, to: reader.pageCount, by: 9) {
                reader.pages.grid?.scrollForScreenshot(to: page)
                try? await Task.sleep(for: .milliseconds(150))
            }
        case "pages-library", "pages-split", "pages-select", "pages-crop", "pages-changed", "pages-saved", "pages-extracted", "pages-refused":
            await arrange(reader, library: library)
        case "select":
            guard let words = defaults.string(forKey: "line"), let hit = PageTextSearch(words),
                  let area = await reader.navigator?.hits(for: hit, onPage: reader.currentPage).first?.areas.first else { return }
            reader.selection?.held(.began, page: reader.currentPage, at: CGPoint(x: area.minX + 0.01, y: area.midY))
            reader.selection?.held(.ended, page: reader.currentPage, at: .zero)
        case "edit", "edited", "compare", "history":
            let editing = reader.editing
            // A line that an earlier picture left unfinished.
            editing.cancel()
            reader.mode = .edit
            guard let words = defaults.string(forKey: "line") else {
                switch current {
                case "compare": editing.compare(true)
                case "history": break
                default:
                    guard defaults.bool(forKey: "tap"), let canvas = reader.canvas else { return }
                    let size = reader.document.pageSizes[reader.currentPage], middle = CGPoint(x: size.width / 2, y: size.height / 2)
                    editing.tapped(page: reader.currentPage, at: middle, place: canvas.place(middle, onPage: reader.currentPage), reach: 4)
                }
                return
            }
            guard let editor = editing.editor, let page = try? await editor.page(reader.currentPage),
                  let line = page.lines.first(where: { $0.text == words }) else { return }
            guard line.isEditable else {
                let corner = CGPoint(x: line.bounds.midX, y: line.bounds.midY)
                return editing.tapped(page: line.page, at: corner, place: reader.canvas?.place(corner, onPage: line.page) ?? .zero, reach: 4)
            }
            editing.choose(line)
            try? await Task.sleep(for: .milliseconds(1200))
            guard let session = editing.session else { return }
            // As if it was typed and chosen.
            if let text = defaults.string(forKey: "text") { session.type(text, selection: text.utf16.count..<text.utf16.count) }
            if defaults.double(forKey: "size") > 0 { session.choose(size: defaults.double(forKey: "size")) }
            if let color = defaults.string(forKey: "color").flatMap({ UInt32($0, radix: 16) }) { session.choose(color: color) }
            await session.settle()
            if defaults.bool(forKey: "match"), let best = session.candidates.first { session.choose(best.face) }
            await session.settle()
            if defaults.bool(forKey: "done") || current == "edited" { editing.finish(accepting: current == "edited") }
        case "search", "search-hit":
            reader.search.open()
            reader.search.query = defaults.string(forKey: "words") ?? ""
            try? await Task.sleep(for: .seconds(2))
            if current == "search-hit" { reader.showHit(1) }
        default:
            break
        }
    }

    /// The light table with work on it, as if by hand.
    @MainActor
    private static func arrange(_ reader: ReaderSession, library: LibraryModel) async {
        let pages = reader.pages, first = reader.currentPage
        await pages.prepare()
        switch current {
        case "pages-select", "pages-crop":
            pages.toggle(pages.items[first].id)
            if current == "pages-select", first + 2 < pages.items.count { pages.toggle(pages.items[first + 2].id) }
        case "pages-changed", "pages-saved":
            pages.turn([pages.items[first].id])
            pages.move([pages.items[min(first + 3, pages.items.count - 1)].id], before: first)
            pages.crop([pages.items[first + 2].id], to: CGRect(x: 0.1, y: 0.05, width: 0.8, height: 0.5))
            if current == "pages-saved" { pages.store(in: library) }
        case "pages-extracted":
            pages.extract(Array(pages.items[first..<min(first + 3, pages.items.count)]), in: library, titled: "Three pages")
        case "pages-refused":
            pages.selectAll()
            pages.delete(pages.selection)
        default:
            break
        }
        reader.mode = .pages
    }
}
#endif
