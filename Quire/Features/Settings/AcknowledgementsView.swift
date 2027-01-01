import SwiftUI

struct AcknowledgementsView: View {
    @State private var licences: [Licence] = []

    var body: some View {
        List {
            Section {
                Text("\(AppInfo.name) is made with the work of others. These are their licences.")
                    .foregroundStyle(AppColor.inkSoft)
                    .listRowSeparator(.hidden, edges: .top)
                ForEach(licences) { licence in
                    NavigationLink(licence.name) { LicenceView(licence: licence) }
                }
            }
            .plainRow()
        }
        .settingsList()
        .navigationTitle("Acknowledgements")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            licences = await Task.detached { LicenceList.read(Bundle.main.urls(forResourcesWithExtension: "txt", subdirectory: nil) ?? []) }.value
        }
    }
}

private struct LicenceView: View {
    let licence: Licence

    var body: some View {
        // Some of these texts are very long, so only the paragraphs on the screen are laid out.
        let paragraphs = licence.text.components(separatedBy: "\n\n")
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Spacing.sm) {
                ForEach(paragraphs.indices, id: \.self) { index in
                    Text(paragraphs[index])
                        .font(AppFont.footnote)
                        .foregroundStyle(AppColor.ink)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.screen)
        }
        .paperBackground()
        .navigationTitle(licence.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}
