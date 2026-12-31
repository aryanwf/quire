import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                UpdateSettingsSection()

                Section {
                    NavigationLink("Font licences") { FontLicencesView() }
                } header: {
                    Text("About")
                } footer: {
                    Text("Inside LiveContainer, other apps can read \(AppInfo.name)'s files. For sensitive documents, install \(AppInfo.name) separately with SideStore.")
                }
            }
            .font(AppFont.body)
            .scrollContentBackground(.hidden)
            .paperBackground()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(AppColor.accent)
    }
}

private struct FontLicencesView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.lg) {
                ForEach(["OFL-InstrumentSerif", "OFL-InstrumentSans"], id: \.self) { name in
                    Text(text(name))
                        .font(AppFont.footnote)
                        .foregroundStyle(AppColor.ink)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.screen)
        }
        .paperBackground()
        .navigationTitle("Font licences")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func text(_ name: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: "txt") else { return "" }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }
}
