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
/// -line <words>        with "edit": the line to change, and -text <words> what to change it to
/// -password <word>     unlocks the document
/// -fresh YES           first forgets every document and setting, like a new installation
/// -typing YES          brings up the keyboard for a password
/// -fonts <folder>      imports every font in it
enum ScreenshotScenario {
    static var current: String? { UserDefaults.standard.string(forKey: "screenshot") }

    static func clearIfAsked() {
        guard UserDefaults.standard.bool(forKey: "fresh") else { return }
        for folder in [LibraryStore.standard.root, URL.documentsDirectory.appendingPathComponent("Inbox"), URL.cachesDirectory.appendingPathComponent("Covers")] {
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
        if let reader = library.reader { await show(reader) }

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
    private static func show(_ reader: ReaderSession) async {
        let defaults = UserDefaults.standard
        reader.isNight = current == "night"
        let page = defaults.integer(forKey: "page")
        if page > 0 { reader.go(to: page - 1) }
        await reader.prepare()
        try? await Task.sleep(for: .milliseconds(300))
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
        case "edit", "edited":
            reader.mode = .edit
            guard let editing = reader.editing, let words = defaults.string(forKey: "line"), let page = try? await editing.editor.page(reader.currentPage),
                  let line = page.lines.first(where: { $0.text == words }) else { return }
            guard current == "edited" else { return editing.line = line }
            // As if the text was typed and applied.
            if let text = defaults.string(forKey: "text"), let plan = try? await editing.editor.plan(line, text: text, options: EditOptions()) {
                try? await editing.apply(plan, accepting: plan.requiredConsent)
            }
        case "search", "search-hit":
            reader.search.open()
            reader.search.query = defaults.string(forKey: "words") ?? ""
            try? await Task.sleep(for: .seconds(2))
            if current == "search-hit" { reader.showHit(1) }
        default:
            break
        }
    }
}
#endif
