import SwiftUI

/// All pages at once, to find one by its looks.
struct PagesView: View {
    let session: ReaderSession
    @State private var columns = 3
    @State private var columnsBeforePinch: Int?
    @State private var thumbnails: PagePictures

    init(session: ReaderSession) {
        self.session = session
        _thumbnails = State(initialValue: PagePictures(document: session.document))
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Spacing.md), count: columns), spacing: Spacing.lg) {
                    ForEach(0..<session.pageCount, id: \.self) { page in
                        Button {
                            withAppAnimation { session.go(to: page) }
                        } label: {
                            Thumbnail(session: session, pictures: thumbnails, page: page)
                        }
                        .buttonStyle(.plain)
                        .id(page)
                    }
                }
                .padding(.horizontal, Spacing.screen)
                .padding(.top, ReaderMetrics.topBar + Spacing.lg)
                .padding(.bottom, ReaderMetrics.dock)
            }
            .onAppear { proxy.scrollTo(session.currentPage, anchor: .center) }
        }
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    let start = columnsBeforePinch ?? columns
                    columnsBeforePinch = start
                    let wanted = min(max(Int((CGFloat(start) / value.magnification).rounded()), 2), 5)
                    if wanted != columns {
                        withAppAnimation { columns = wanted }
                        Haptics.selection()
                    }
                }
                .onEnded { _ in columnsBeforePinch = nil }
        )
        .paperBackground()
    }
}

private struct Thumbnail: View {
    let session: ReaderSession
    let pictures: PagePictures
    let page: Int
    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?

    var body: some View {
        let size = session.document.pageSizes[page]
        let isCurrent = session.currentPage == page
        VStack(spacing: Spacing.xs) {
            // Every page stands on the same line, whatever its shape.
            Color.clear
                .aspectRatio(1 / 1.414, contentMode: .fit)
                .overlay(alignment: .bottom) {
                    (session.isNight ? Color(uiColor: AppColor.nightPage) : .white)
                        .overlay { if let image { Image(decorative: image, scale: 1).resizable() } }
                        .overlay { Rectangle().strokeBorder(isCurrent ? AppColor.accent : AppColor.hairline, lineWidth: isCurrent ? 2 : 1) }
                        .overlay(alignment: .topTrailing) {
                            if session.bookmarks.contains(page) {
                                AppColor.accent.frame(width: 6, height: 16).padding(.trailing, Spacing.xs)
                            }
                        }
                        .aspectRatio(1 / PageLayout.aspect(size), contentMode: .fit)
                }
            Text("\(page + 1)")
                .font(AppFont.ui(13, weight: isCurrent ? .semibold : .regular, relativeTo: .footnote).monospacedDigit())
                .foregroundStyle(isCurrent ? AppColor.accent : AppColor.inkSoft)
        }
        .contentShape(Rectangle())
        .task(id: session.isNight) {
            let width = PageLayout.pixelWidth(for: size, width: 120, scale: displayScale, maxPixels: 400_000)
            image = try? await pictures.page(page, pixelWidth: width, isNight: session.isNight)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(page + 1)")
        .accessibilityValue(session.bookmarks.contains(page) ? "Bookmarked" : "")
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
    }
}
