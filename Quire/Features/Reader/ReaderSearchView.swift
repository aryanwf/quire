import SwiftUI

/// Every place the words occur, as sentences. The field stays at the thumb.
struct ReaderSearchList: View {
    let session: ReaderSession
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        @Bindable var search = session.search

        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Text(summary)
                        .font(AppFont.display(32))
                        .foregroundStyle(AppColor.ink)
                        .padding(.bottom, Spacing.md)
                        .accessibilityAddTraits([.isHeader, .updatesFrequently])
                    ForEach(search.hits.indices, id: \.self) { index in
                        HitRow(hit: search.hits[index], isSelected: search.selected == index) {
                            isFieldFocused = false
                            session.showHit(index)
                        }
                        .id(index)
                    }
                    if search.isCutShort {
                        Text("Only the first \(search.hits.count) places are listed.")
                            .font(AppFont.footnote)
                            .foregroundStyle(AppColor.inkSoft)
                            .padding(.vertical, Spacing.md)
                    }
                }
                .padding(.horizontal, Spacing.screen)
                .padding(.top, Spacing.lg)
            }
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                if let selected = search.selected { proxy.scrollTo(selected, anchor: .center) }
                isFieldFocused = search.selected == nil
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: Spacing.md) {
                WordField(prompt: "Search this document", text: $search.query)
                    .focused($isFieldFocused)
                    .submitLabel(.search)
                Button("Done") { search.close() }
                    .buttonStyle(.word)
                    .layoutPriority(1)
            }
            .padding(.horizontal, Spacing.screen)
            .padding(.vertical, Spacing.xxs)
            .background { AppColor.paper.ignoresSafeArea() }
            .overlay(alignment: .top) { Hairline() }
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
        .paperBackground()
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { search.close() }
    }

    private var summary: String {
        let search = session.search
        if !search.hasQuery { return "Search" }
        if search.isRunning {
            return search.hits.isEmpty ? "Searching…" : "\(search.hits.count) so far…"
        }
        if search.hits.isEmpty {
            return search.foundText ? "Not in this document" : "No readable text here. The pages may be scans."
        }
        return search.hits.count == 1 ? "One place" : "\(search.hits.count) places"
    }
}

private struct HitRow: View {
    let hit: SearchHit
    let isSelected: Bool
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            VStack(spacing: 0) {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.xxs))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Spacing.md))
                layout {
                    (Text(hit.excerpt.before) + Text(hit.excerpt.match).foregroundStyle(AppColor.accent).font(AppFont.ui(16, weight: .semibold, relativeTo: .callout)) + Text(hit.excerpt.after))
                        .font(AppFont.callout)
                        .foregroundStyle(AppColor.ink)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(hit.page + 1)")
                        .font(AppFont.ui(15, weight: isSelected ? .semibold : .regular, relativeTo: .subheadline).monospacedDigit())
                        .foregroundStyle(isSelected ? AppColor.accent : AppColor.inkSoft)
                }
                .padding(.vertical, Spacing.sm)
                .frame(minHeight: minimumTarget)
                Hairline()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(hit.page + 1). \(hit.excerpt.before)\(hit.excerpt.match)\(hit.excerpt.after)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

/// Takes the dock's place while the hits are shown on the page.
struct SearchHitBar: View {
    let session: ReaderSession
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let search = session.search
        let index = search.selected ?? 0

        VStack(spacing: 0) {
            if typeSize.isAccessibilitySize {
                count(index).frame(minHeight: minimumTarget)
            }
            HStack(spacing: Spacing.md) {
                if typeSize.isAccessibilitySize { Spacer() } else { count(index) }
                Button("Previous") { session.showHit(index - 1) }
                    .disabled(index == 0)
                Button("Next") { session.showHit(index + 1) }
                    .disabled(index + 1 >= search.hits.count)
            }
            .buttonStyle(.word)
            Hairline()
            HStack {
                Button("All places") { search.open() }
                Spacer()
                Button("Done") { search.close() }
            }
            .buttonStyle(.word)
        }
        .padding(.horizontal, Spacing.md)
        .frame(maxWidth: 480)
        .floatingSurface()
        .padding(.horizontal, Spacing.md)
        .padding(.bottom, Spacing.xxs)
    }

    private func count(_ index: Int) -> some View {
        Text("\(index + 1) of \(session.search.hits.count)")
            .font(AppFont.ui(15, relativeTo: .subheadline).monospacedDigit())
            .foregroundStyle(AppColor.inkSoft)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
