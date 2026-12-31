import SwiftUI

@main
struct QuireApp: App {
    @State private var reader = ReaderModel()

    var body: some Scene {
        WindowGroup {
            RootView(reader: reader)
        }
    }
}

struct RootView: View {
    let reader: ReaderModel
    @State private var isSettingsPresented = false

    var body: some View {
        ReaderView(model: reader, isSettingsPresented: $isSettingsPresented)
            .tint(AppColor.accent)
            .sheet(isPresented: $isSettingsPresented) { SettingsView() }
            .modifier(UpdateHost())
            .onOpenURL { url in
                guard url.isFileURL else { return }
                isSettingsPresented = false
                Task { await reader.open(url) }
            }
            .task {
                #if targetEnvironment(simulator)
                await ScreenshotScenario.run(reader: reader, isSettingsPresented: $isSettingsPresented)
                #endif
                await reader.restoreLastDocument()
            }
    }
}
