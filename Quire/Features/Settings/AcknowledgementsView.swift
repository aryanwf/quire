import SwiftUI

/// Every licence text in the app bundle. A new dependency only has to bring its file: `OFL-Name.txt` or `LICENSE-Name.txt`.
struct AcknowledgementsView: View {
    private let licences = Licence.bundled

    var body: some View {
        List {
            Section {
                Text("\(AppInfo.name) is made with the work of others. These are their licences.")
                    .foregroundStyle(AppColor.inkSoft)
                    .listRowSeparator(.hidden, edges: .top)
                ForEach(licences) { licence in
                    NavigationLink {
                        LicenceView(licence: licence)
                    } label: {
                        ValueRow(licence.name, licence.kind)
                    }
                }
            }
            .plainRow()
        }
        .settingsList()
        .navigationTitle("Acknowledgements")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct LicenceView: View {
    let licence: Licence

    var body: some View {
        ScrollView {
            Text((try? String(contentsOf: licence.file, encoding: .utf8)) ?? "This licence couldn't be read.")
                .font(AppFont.footnote)
                .foregroundStyle(AppColor.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Spacing.screen)
        }
        .paperBackground()
        .navigationTitle(licence.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct Licence: Identifiable {
    let name: String
    let kind: String
    let file: URL
    var id: URL { file }

    static var bundled: [Licence] {
        let files = Bundle.main.urls(forResourcesWithExtension: "txt", subdirectory: nil) ?? []
        return files.compactMap { file in
            let parts = file.deletingPathExtension().lastPathComponent.split(separator: "-", maxSplits: 1).map(String.init)
            guard parts.count == 2, ["OFL", "LICENSE"].contains(parts[0]) else { return nil }
            return Licence(name: spaced(parts[1]), kind: parts[0] == "OFL" ? "SIL Open Font License" : "", file: file)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// "InstrumentSerif" becomes "Instrument Serif"; "PDFium" stays.
    private static func spaced(_ name: String) -> String {
        name.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
    }
}
