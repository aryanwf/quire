import SwiftUI

@main
struct QuireApp: App {
    private static let launch = Date()

    init() {
        _ = Self.launch
        #if targetEnvironment(simulator)
        ScreenshotScenario.clearIfAsked()
        #endif
        Appearance.useAppFonts()
    }

    @State private var library = LibraryModel()

    var body: some Scene {
        WindowGroup {
            RootView(library: library)
                .task(priority: .utility) { await Self.removeLeftovers() }
        }
    }

    /// Unfinished copies, some of them unlocked, that a crash left behind.
    private static func removeLeftovers() async {
        let launch = launch
        await Task.detached(priority: .utility) {
            for folder in [LibraryStore.standard.root, FileManager.default.temporaryDirectory] {
                PDFUnlocker.removeLeftovers(in: folder, from: launch)
            }
        }.value
    }
}

struct RootView: View {
    @Bindable var library: LibraryModel
    @State private var isSettingsPresented = false

    var body: some View {
        ZStack {
            LibraryView(library: library, isSettingsPresented: $isSettingsPresented)
                .accessibilityHidden(isDocumentOpen)
            if let reader = library.reader {
                ReaderView(session: reader, library: library)
                    .id(ObjectIdentifier(reader))
                    .transition(.opacity)
            } else if let id = library.blocked, let record = library.record(id) {
                BlockedDocumentView(library: library, record: record)
                    .transition(.opacity)
            }
        }
        .tint(AppColor.accent)
        .onChange(of: library.reader?.isNight == true, initial: true) { _, isNight in Appearance.setNight(isNight) }
        .sheet(isPresented: $isSettingsPresented) { SettingsView(library: library) }
        .alert("That didn't work", isPresented: Binding(get: { library.message != nil }, set: { if !$0 { library.message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(library.message ?? "")
        }
        .alert(library.notice ?? "", isPresented: Binding(get: { library.notice != nil }, set: { if !$0 { library.notice = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .modifier(UpdateHost())
        .onOpenURL { url in
            guard url.isFileURL else { return }
            isSettingsPresented = false
            Task { await library.open(url) }
        }
        .task {
            #if targetEnvironment(simulator)
            if await ScreenshotScenario.run(library: library, isSettingsPresented: $isSettingsPresented) { return }
            #endif
            await library.restoreLastDocument()
        }
    }

    private var isDocumentOpen: Bool { library.reader != nil || library.blocked != nil }
}
