import SwiftUI

private struct Bookmark: Identifiable {
    let page: Int
    var id: String { "bookmark \(page)" }
}

/// The document's own outline, and the reader's bookmarks.
struct ContentsView: View {
    let session: ReaderSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Contents") { dismiss() }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !session.bookmarks.isEmpty {
                            head("Bookmarks")
                            // Ids of both lists share one space here, so a page number can't be one.
                            ForEach(session.bookmarks.map { Bookmark(page: $0) }) { bookmark in
                                row("Page \(bookmark.page + 1)", page: bookmark.page, level: 0, isCurrent: false)
                            }
                            if !session.outline.isEmpty { head("Chapters").padding(.top, Spacing.lg) }
                        }
                        ForEach(session.outline) { item in
                            row(item.title, page: item.page, level: item.level, isCurrent: item.id == currentItem)
                                .id(item.id)
                        }
                        if session.outline.isEmpty {
                            Text(session.bookmarks.isEmpty
                                ? "This document has no table of contents. Pages you bookmark are listed here."
                                : "This document has no table of contents.")
                                .font(AppFont.body)
                                .foregroundStyle(AppColor.inkSoft)
                                .padding(.top, Spacing.md)
                        }
                    }
                    .padding(.horizontal, Spacing.screen)
                    .padding(.bottom, Spacing.xl)
                }
                .onAppear {
                    if session.bookmarks.isEmpty, let currentItem { proxy.scrollTo(currentItem, anchor: .center) }
                }
            }
        }
        .paperBackground()
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }

    /// The last entry at or before the page being read.
    private var currentItem: Int? {
        session.outline.last { ($0.page ?? .max) <= session.currentPage }?.id
    }

    private func head(_ title: String) -> some View {
        Text(title)
            .labelStyle()
            .frame(minHeight: 32, alignment: .bottomLeading)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ title: String, page: Int?, level: Int, isCurrent: Bool) -> some View {
        Button {
            guard let page else { return }
            session.go(to: page)
            dismiss()
        } label: {
            VStack(spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
                    Text(title)
                        .font(level == 0 ? AppFont.display(21, relativeTo: .body) : AppFont.callout)
                        .foregroundStyle(isCurrent ? AppColor.accent : AppColor.ink)
                        .multilineTextAlignment(.leading)
                        .padding(.leading, CGFloat(min(level, 4)) * Spacing.md)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let page {
                        Text("\(page + 1)")
                            .font(AppFont.ui(15, relativeTo: .subheadline).monospacedDigit())
                            .foregroundStyle(AppColor.inkSoft)
                    }
                }
                .padding(.vertical, 10)
                .frame(minHeight: minimumTarget)
                Hairline()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(page == nil)
        .accessibilityLabel(page.map { "\(title), page \($0 + 1)" } ?? title)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}
