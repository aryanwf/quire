import SwiftUI

/// Takes the reader's place when a document can't be shown. The file is safe, and the user decides what happens to it.
struct BlockedDocumentView: View {
    let library: LibraryModel
    let record: DocumentRecord
    @State private var shared: SharedFile?
    @State private var isDeleting = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var isLocked: Bool { record.status == .locked }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button("Library") { library.closeReader() }
                .buttonStyle(.word)
                .padding(.horizontal, Spacing.screen)
                .frame(minHeight: ReaderMetrics.topBar)
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.md) {
                    Text(isLocked ? "This document is locked" : "This document can't be read")
                        .displayStyle(40)
                        .accessibilityAddTraits(.isHeader)
                    Text(record.title)
                        .font(AppFont.headline)
                        .foregroundStyle(AppColor.ink)
                    if isLocked {
                        LockedNote()
                    } else {
                        Text(record.problem ?? "The file is damaged or incomplete.")
                            .font(AppFont.body)
                            .foregroundStyle(AppColor.ink)
                    }
                    Text("The file is kept exactly as it arrived. You can share it to another app, or delete it.")
                        .font(AppFont.body)
                        .foregroundStyle(AppColor.inkSoft)
                    // Large text needs the whole screen, so the buttons scroll with it.
                    if typeSize.isAccessibilitySize { buttons }
                }
                .padding(.horizontal, Spacing.screen)
                .padding(.top, Spacing.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !typeSize.isAccessibilitySize { buttons.padding(.horizontal, Spacing.screen) }
        }
        .paperBackground()
        .accessibilityAction(.escape) { library.closeReader() }
        .sheet(item: $shared) { ShareSheet(url: $0.url).presentationDetents([.medium, .large]) }
        .alert("Delete “\(record.title)”?", isPresented: $isDeleting) {
            Button("Delete", role: .destructive) { library.delete(record.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It stays in Recently deleted for 30 days.")
        }
    }

    private var buttons: some View {
        VStack(spacing: 0) {
            Button("Share the file") {
                Task { shared = await library.exportCopy(of: record.id, named: record.title).map(SharedFile.init) }
            }
            .buttonStyle(.appPrimary)
            HStack {
                Button("Try again") { Task { await library.open(record.id) } }
                Spacer()
                Button("Delete") { isDeleting = true }
            }
            .buttonStyle(.word)
        }
        .padding(.vertical, Spacing.xs)
    }
}

/// The place for the password field. Until the engine can open locked files, it says so.
private struct LockedNote: View {
    var body: some View {
        Text("It opens only with its password. This version of \(AppInfo.name) can't ask for one yet.")
            .font(AppFont.body)
            .foregroundStyle(AppColor.ink)
    }
}
