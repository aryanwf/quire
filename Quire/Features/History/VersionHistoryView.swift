import SwiftUI

/// The earlier states of a document. Choosing one shows its pages, and from there it can be restored.
///
/// `onRestore` gets the chosen version, or nil for the original. Whoever presents this sheet restores it, sets
/// `isBusy` meanwhile, and closes the sheet afterwards.
struct VersionHistoryView: View {
    let copy: WorkingCopy
    let currentPage: Int
    let isBusy: Bool
    let onRestore: (DocumentVersion?) -> Void
    @State private var history: VersionHistory?
    @State private var chosen: VersionHistory.Item?
    /// Runs of filled-in fields that show each of their states.
    @State private var unfolded: Set<String> = []
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "History") { dismiss() }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let history {
                        if history.isUnchanged {
                            Text("Nothing has been changed yet. When you change something, the document as it was before is kept here.")
                                .font(AppFont.body)
                                .foregroundStyle(AppColor.inkSoft)
                                .padding(.vertical, Spacing.md)
                        } else {
                            states(history)
                        }
                    }
                }
                .padding(.horizontal, Spacing.screen)
                .padding(.bottom, Spacing.xl)
            }
        }
        .paperBackground()
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
        .task(id: isBusy) {
            guard !isBusy else { return }
            let store = VersionStore(copy: copy)
            let found = await Task.detached(priority: .userInitiated) { VersionHistory(of: store) }.value
            if !Task.isCancelled { history = found }
        }
        .sheet(item: $chosen) { item in
            VersionPreview(copy: copy, item: item, currentPage: currentPage, isBusy: isBusy) { onRestore(item.version) }
        }
    }

    private func unfold(_ id: String) {
        withAppAnimation { if unfolded.remove(id) == nil { unfolded.insert(id) } }
    }

    private func state(_ item: VersionHistory.Item) -> some View {
        Button { chosen = item } label: { VersionRow(item: item) }
            .buttonStyle(.plain)
            .disabled(isBusy)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.title)
            .accessibilityValue([item.spokenChange, item.version?.createdAt.inHistory].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint("Shows its pages")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if !isBusy { chosen = item } }
    }

    @ViewBuilder
    private func states(_ history: VersionHistory) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            Text("Now")
                .font(AppFont.display(21, relativeTo: .body))
                .foregroundStyle(AppColor.accent)
            Text("The document as you see it")
                .font(AppFont.footnote)
                .foregroundStyle(AppColor.inkSoft)
        }
        .frame(maxWidth: .infinity, minHeight: minimumTarget, alignment: .leading)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        Hairline()
        ForEach(VersionHistory.rows(history.items)) { row in
            switch row {
            case .item(let item): state(item)
            case .filling(let items):
                let isOpen = unfolded.contains(row.id)
                Button { unfold(row.id) } label: { FillingRow(items: items, isOpen: isOpen) }
                    .buttonStyle(.plain)
                    .accessibilityValue(isOpen ? "Open" : "Closed")
                    .accessibilityHint(isOpen ? "Hides the single fields" : "Shows the state before each field")
                if isOpen { ForEach(items) { state($0).padding(.leading, Spacing.md) } }
            }
        }
        Text("Up to \(VersionLimits().count) states are kept. They take up \(history.size.formatted(.byteCount(style: .file))) on this iPhone.")
            .font(AppFont.footnote)
            .foregroundStyle(AppColor.inkSoft)
            .padding(.top, Spacing.md)
    }
}

/// Many fields, filled in one after the other.
private struct FillingRow: View {
    let items: [VersionHistory.Item]
    let isOpen: Bool

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(VersionHistory.title(of: items))
                    .font(AppFont.display(21, relativeTo: .body))
                    .foregroundStyle(AppColor.ink)
                Text(isOpen ? "Hide the \(items.count) fields" : "Show all \(items.count) fields")
                    .font(AppFont.subheadline)
                    .foregroundStyle(AppColor.accent)
                if let last = items.first?.version {
                    Text(last.createdAt.inHistory)
                        .font(AppFont.footnote)
                        .foregroundStyle(AppColor.inkSoft)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: minimumTarget, alignment: .leading)
            .padding(.vertical, 10)
            Hairline()
        }
        .contentShape(Rectangle())
    }
}

private struct VersionRow: View {
    let item: VersionHistory.Item

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(item.title)
                    .font(AppFont.display(21, relativeTo: .body))
                    .foregroundStyle(AppColor.ink)
                if let change = item.change {
                    Text(change)
                        .font(AppFont.subheadline)
                        .foregroundStyle(AppColor.ink)
                }
                if let version = item.version {
                    Text(version.createdAt.inHistory)
                        .font(AppFont.footnote)
                        .foregroundStyle(AppColor.inkSoft)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: minimumTarget, alignment: .leading)
            .padding(.vertical, 10)
            Hairline()
        }
        .contentShape(Rectangle())
    }
}

/// The pages of one version, to look at before restoring it.
private struct VersionPreview: View {
    let copy: WorkingCopy
    let item: VersionHistory.Item
    let currentPage: Int
    let isBusy: Bool
    let onRestore: () -> Void

    private enum Phase {
        case opening
        case open(any OpenDocument, PagePictures)
        case failed(String)
    }

    @State private var phase = Phase.opening
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: item.version == nil ? "The original" : "Earlier version", close: "Back") { dismiss() }
            if !typeSize.isAccessibilitySize { description.padding(.horizontal, Spacing.screen).padding(.bottom, Spacing.md) }
            Hairline()
            switch phase {
            case .opening:
                Text("Opening…")
                    .font(AppFont.body)
                    .foregroundStyle(AppColor.inkSoft)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let problem):
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.md) {
                        if typeSize.isAccessibilitySize { description }
                        Text(problem)
                            .font(AppFont.body)
                            .foregroundStyle(AppColor.ink)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spacing.screen)
                }
            case .open(let document, let pictures):
                VersionPages(document: document, pictures: pictures, start: item.version?.page ?? currentPage) {
                    // Large text needs the whole screen, so it scrolls with the pages.
                    if typeSize.isAccessibilitySize {
                        description
                        note
                    }
                }
                restoreButton
            }
        }
        .paperBackground()
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(isBusy)
        .task { await open() }
    }

    private var description: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            if let version = item.version {
                Text(item.title)
                    .font(AppFont.body)
                    .foregroundStyle(AppColor.ink)
                if let change = item.change {
                    Text(change)
                        .font(AppFont.subheadline)
                        .foregroundStyle(AppColor.ink)
                        .accessibilityLabel(item.spokenChange ?? change)
                }
                Text(version.createdAt.inHistory)
                    .font(AppFont.footnote)
                    .foregroundStyle(AppColor.inkSoft)
            } else {
                Text("As you opened it, before any change.")
                    .font(AppFont.body)
                    .foregroundStyle(AppColor.inkSoft)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var note: some View {
        Text("The document as it is now is kept in the history, so you can undo this.")
            .font(AppFont.footnote)
            .foregroundStyle(AppColor.inkSoft)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var restoreButton: some View {
        VStack(spacing: Spacing.sm) {
            if !typeSize.isAccessibilitySize { note }
            Button(isBusy ? "Restoring…" : "Restore this version", action: onRestore)
                .buttonStyle(.appPrimary)
                .disabled(isBusy)
        }
        .padding(.horizontal, Spacing.screen)
        .padding(.vertical, Spacing.sm)
        .background { AppColor.paper.ignoresSafeArea(edges: .bottom) }
        .overlay(alignment: .top) { Hairline() }
    }

    private func open() async {
        guard case .opening = phase else { return }
        let file = item.version.map { VersionStore(copy: copy).file(of: $0) } ?? copy.original
        do {
            let document = try await DocumentEngines.current.open(file)
            guard !document.pageSizes.isEmpty else { throw DocumentError.unreadable("it has no pages") }
            phase = .open(document, PagePictures(document: document))
        } catch is CancellationError {
        } catch DocumentError.needsPassword {
            fail("This version is from before the document was unlocked. It needs its password, so it can't be shown or restored here.")
        } catch {
            fail("This version can't be shown or restored. \(error.localizedDescription)")
        }
    }

    private func fail(_ problem: String) {
        phase = .failed(problem)
        UIAccessibility.post(notification: .announcement, argument: problem)
    }
}

/// All pages in one column, drawn as they come into view.
private struct VersionPages<Head: View>: View {
    let document: any OpenDocument
    let pictures: PagePictures
    let start: Int
    @ViewBuilder let head: Head

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - 2 * Spacing.screen)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Spacing.md) {
                        head
                        ForEach(0..<document.pageSizes.count, id: \.self) { page in
                            VersionPage(pictures: pictures, page: page, count: document.pageSizes.count, size: document.pageSizes[page], width: width)
                                .id(page)
                        }
                    }
                    .padding(.horizontal, Spacing.screen)
                    .padding(.vertical, Spacing.md)
                }
                .onAppear {
                    let first = min(max(start, 0), document.pageSizes.count - 1)
                    if first > 0 { proxy.scrollTo(first, anchor: .top) }
                }
            }
        }
    }
}

private struct VersionPage: View {
    let pictures: PagePictures
    let page: Int
    let count: Int
    let size: CGSize
    let width: CGFloat
    /// The same setting as in the reader.
    @AppStorage("reader.night") private var isNight = false
    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?
    @State private var isMissing = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            (isNight ? Color(uiColor: AppColor.nightPage) : .white)
                .overlay { if let image { Image(decorative: image, scale: 1).resizable() } }
                .overlay { Rectangle().strokeBorder(AppColor.hairline, lineWidth: 1) }
                .frame(width: width, height: width * PageLayout.aspect(size))
            Text(isMissing ? "Page \(page + 1) couldn't be drawn" : "Page \(page + 1) of \(count)")
                .font(AppFont.footnote.monospacedDigit())
                .foregroundStyle(AppColor.inkSoft)
        }
        .task(id: width) {
            let pixels = PageLayout.pixelWidth(for: size, width: width, scale: displayScale, maxPixels: PagePictures.maxPixels)
            do {
                image = try await pictures.page(page, pixelWidth: pixels, isNight: isNight)
                isMissing = false
            } catch is CancellationError {
            } catch {
                isMissing = true
            }
        }
        // Pages out of view are drawn again when they come back. Together they wouldn't fit in memory.
        .onDisappear { image = nil }
        .accessibilityElement(children: .combine)
    }
}

private extension Date {
    /// "Today at 14:32", in the system's language and format.
    var inHistory: String { Self.historyFormat.string(from: self) }

    private static let historyFormat: DateFormatter = {
        let format = DateFormatter()
        format.dateStyle = .medium
        format.timeStyle = .short
        format.doesRelativeDateFormatting = true
        return format
    }()
}
