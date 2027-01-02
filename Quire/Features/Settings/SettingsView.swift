import SwiftUI

struct SettingsView: View {
    let library: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var path: [Page] = []
    @State private var isUpdatePresented = false
    @State private var signatureCount = 0
    @State private var isRemovingSignatures = false
    @State private var signatureProblem: String?

    private var fonts: FontImporter { .shared }

    enum Page: Hashable { case updates, recentlyDeleted, fonts, acknowledgements }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    Text("Your documents stay on this iPhone. There is no account and no tracking, and only the check for updates goes online.")
                    Text("Inside LiveContainer, other apps can read \(AppInfo.name)'s files. For sensitive documents, install \(AppInfo.name) separately with SideStore.")
                } header: {
                    SettingsHead("Privacy")
                }
                .plainRow()

                if signatureCount > 0 {
                    Section {
                        ValueRow("Saved signatures", "\(signatureCount)")
                        Button("Remove all") { isRemovingSignatures = true }
                            .foregroundStyle(AppColor.accent)
                        if let signatureProblem { Text(signatureProblem).foregroundStyle(AppColor.inkSoft) }
                    } header: {
                        SettingsHead("Signatures")
                    } footer: {
                        Text("Only the saved copies are encrypted: a signed document contains the signature, and so can its earlier versions.")
                            .font(AppFont.footnote)
                            .foregroundStyle(AppColor.inkSoft)
                            .listRowInsets(EdgeInsets(top: Spacing.xs, leading: Spacing.screen, bottom: Spacing.xs, trailing: Spacing.screen))
                    }
                    .plainRow()
                }

                Section {
                    ValueRow("Documents", library.storageUsed.formatted(.byteCount(style: .file)))
                    NavigationLink(value: Page.recentlyDeleted) {
                        ValueRow("Recently deleted", library.recentlyDeleted.isEmpty ? "None" : "\(library.recentlyDeleted.count)")
                    }
                } header: {
                    SettingsHead("Storage")
                }
                .plainRow()

                Section {
                    NavigationLink(value: Page.fonts) {
                        ValueRow("Your fonts", fonts.count == 0 ? "None" : "\(fonts.count)")
                    }
                } header: {
                    SettingsHead("Fonts")
                }
                .plainRow()

                Section {
                    NavigationLink(value: Page.updates) { ValueRow("Updates", updateState) }
                    NavigationLink("Acknowledgements", value: Page.acknowledgements)
                } header: {
                    SettingsHead("About")
                }
                .plainRow()
            }
            .settingsList()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .navigationDestination(for: Page.self) { page in
                switch page {
                case .updates:
                    List { UpdateSettingsSection { isUpdatePresented = true }.plainRow() }
                        .settingsList()
                        .navigationTitle("Updates")
                        .navigationBarTitleDisplayMode(.inline)
                case .recentlyDeleted:
                    RecentlyDeletedList(library: library)
                        .paperBackground()
                        .navigationTitle("Recently deleted")
                        .navigationBarTitleDisplayMode(.inline)
                case .fonts:
                    ImportedFontsView()
                case .acknowledgements:
                    AcknowledgementsView()
                }
            }
        }
        .tint(AppColor.accent)
        // Out here and not in the list: there, every row would present a sheet of its own, and they close each other.
        .sheet(isPresented: $isUpdatePresented, onDismiss: { UpdateManager.shared.sheetDidDismiss() }) { UpdateSheet() }
        .confirmationDialog("Remove all saved signatures?", isPresented: $isRemovingSignatures, titleVisibility: .visible) {
            Button("Remove all", role: .destructive) { removeSignatures() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Documents that you signed with them stay as they are.")
        }
        .task {
            signatureCount = SavedSignatures.shared.count
            await fonts.load()
        }
        #if targetEnvironment(simulator)
        .onAppear {
            switch ScreenshotScenario.current {
            case "updates", "update-check": path = [.updates]
            case "fonts": path = [.fonts]
            case "acknowledgements": path = [.acknowledgements]
            default: break
            }
        }
        #endif
    }

    private func removeSignatures() {
        Task {
            signatureProblem = nil
            do { try await SavedSignatures.shared.removeAll() } catch { signatureProblem = error.localizedDescription }
            signatureCount = SavedSignatures.shared.count
        }
    }

    private var updateState: String {
        let updater = UpdateManager.shared
        if updater.installState == .installed { return "Restart to finish" }
        if updater.isUpdateAvailable, let manifest = updater.manifest { return "\(manifest.version) is ready" }
        return LocalVersion.display
    }
}

struct SettingsHead: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(AppFont.display(24, relativeTo: .title3))
            .foregroundStyle(AppColor.ink)
            .textCase(nil)
            .padding(.top, Spacing.md)
            .listRowInsets(EdgeInsets(top: Spacing.xs, leading: Spacing.screen, bottom: Spacing.xs, trailing: Spacing.screen))
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// Rows lie on the paper, divided by hairlines.
    func plainRow() -> some View {
        listRowBackground(AppColor.paper)
            .listRowSeparatorTint(AppColor.hairline)
            .listRowInsets(EdgeInsets(top: Spacing.sm, leading: Spacing.screen, bottom: Spacing.sm, trailing: Spacing.screen))
    }

    func settingsList() -> some View {
        listStyle(.grouped)
            .listSectionSpacing(Spacing.xs)
            .font(AppFont.body)
            .foregroundStyle(AppColor.ink)
            .scrollContentBackground(.hidden)
            .paperBackground()
    }
}

struct ValueRow: View {
    let title: String
    let value: String
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ title: String, _ value: String) {
        self.title = title
        self.value = value
    }

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Spacing.md))
        layout {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(value)
                .foregroundStyle(AppColor.inkSoft)
                .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}
