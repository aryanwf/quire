import SwiftUI

struct RecentlyDeletedView: View {
    let library: LibraryModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Recently deleted") { dismiss() }
            RecentlyDeletedList(library: library)
        }
        .paperBackground()
        .presentationDragIndicator(.visible)
    }
}

struct RecentlyDeletedList: View {
    @Bindable var library: LibraryModel
    @State private var erasing: DocumentRecord?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text(library.recentlyDeleted.isEmpty ? "Nothing here." : "Documents are erased 30 days after you delete them.")
                    .font(AppFont.body)
                    .foregroundStyle(AppColor.inkSoft)
                    .padding(.vertical, Spacing.md)
                ForEach(library.recentlyDeleted) { record in
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: Spacing.md))
                    layout {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(record.title)
                                .font(AppFont.display(21, relativeTo: .body))
                                .foregroundStyle(AppColor.ink)
                                .lineLimit(2)
                            Text(remaining(record))
                                .font(AppFont.footnote)
                                .foregroundStyle(AppColor.inkSoft)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                        HStack(spacing: Spacing.md) {
                            Button("Erase") { erasing = record }
                                .buttonStyle(.word(size: 15, color: AppColor.inkSoft))
                                .accessibilityLabel("Erase \(record.title)")
                            Button("Put back") { library.putBack(record.id) }
                                .buttonStyle(.word(size: 15, weight: .semibold, color: AppColor.accent))
                                .accessibilityLabel("Put back \(record.title)")
                        }
                    }
                    .padding(.vertical, Spacing.sm)
                    Hairline()
                }
            }
            .padding(.horizontal, Spacing.screen)
            .padding(.bottom, Spacing.xl)
        }
        .alert("Erase “\(erasing?.title ?? "")”?", isPresented: Binding(get: { erasing != nil }, set: { if !$0 { erasing = nil } }), presenting: erasing) { record in
            Button("Erase", role: .destructive) { library.erase(record.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The document, its original and its versions are removed from this iPhone. This can't be undone.")
        }
        // The library's own alert can't appear above a sheet.
        .alert("That didn't work", isPresented: Binding(get: { library.message != nil }, set: { if !$0 { library.message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(library.message ?? "")
        }
    }

    private func remaining(_ record: DocumentRecord) -> String {
        let left = LibraryStore.deletedDocumentsAreKeptFor - Date().timeIntervalSince(record.deletedAt ?? Date())
        let days = max(1, Int((left / 86_400).rounded(.up)))
        return days == 1 ? "Erased within a day" : "Erased in \(days) days"
    }
}
