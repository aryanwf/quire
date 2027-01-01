import SwiftUI

@main
struct QuireApp: App {
    @State private var library = LibraryModel()

    var body: some Scene {
        WindowGroup {
            RootView(library: library)
        }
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
                    .id(reader.id)
                    .transition(.opacity)
            } else if let id = library.blocked, let record = library.record(id) {
                BlockedDocumentView(library: library, record: record)
                    .transition(.opacity)
            }
        }
        .tint(AppColor.accent)
        .preferredColorScheme(library.reader?.isNight == true ? .dark : nil)
        .sheet(isPresented: $isSettingsPresented) { SettingsView(library: library) }
        .alert("That didn't work", isPresented: Binding(get: { library.message != nil }, set: { if !$0 { library.message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(library.message ?? "")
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
