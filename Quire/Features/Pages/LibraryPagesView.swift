import SwiftUI

/// Chooses the document in the library whose pages are added.
struct LibraryPagesView: View {
    let model: PagesModel
    let library: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    private var documents: [DocumentRecord] { library.shelf.filter { $0.id != model.document && ($0.status == .ready || $0.status == .new) } }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Add pages", close: "Cancel") { dismiss() }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(documents) { record in
                        Button { add(record) } label: {
                            ListRow(title: record.title, detail: record.pageCount.map { $0 == 1 ? "1 page" : "\($0.formatted()) pages" })
                        }
                        .buttonStyle(.plain)
                    }
                    if documents.isEmpty {
                        Text("There is no other document in your library.").font(AppFont.body).foregroundStyle(AppColor.inkSoft).padding(.top, Spacing.md)
                    }
                }
                .padding(.horizontal, Spacing.screen)
                .padding(.bottom, Spacing.xl)
            }
        }
        .paperBackground()
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func add(_ record: DocumentRecord) {
        do {
            model.insert(try library.store.copy(of: record).working, at: model.insertionPlace) { [library] in
                try? await library.withAllMarks(of: record) { _ in }.note
            }
        } catch {
            library.message = error.localizedDescription
        }
        dismiss()
    }
}

/// A serif line with something small at its end, above a hairline.
struct ListRow: View {
    let title: String
    var detail: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
                Text(title)
                    .font(AppFont.display(21, relativeTo: .body))
                    .foregroundStyle(AppColor.ink)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let detail { Text(detail).font(AppFont.footnote).foregroundStyle(AppColor.inkSoft) }
            }
            .padding(.vertical, 10)
            .frame(minHeight: minimumTarget)
            Hairline()
        }
        .contentShape(Rectangle())
    }
}
