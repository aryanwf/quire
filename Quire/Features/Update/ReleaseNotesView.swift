import SwiftUI

/// Renders release notes markdown block by block: headings as section headers, list items as bulleted
/// rows with a hanging indent, blank lines as spacing and everything else as paragraphs. Each line's inline
/// markdown (bold, italic, `code`, links, #PR refs) is styled with explicit Quire fonts, because SwiftUI can't
/// derive bold or italic faces from the bundled custom fonts on its own. Links open in the browser.
struct ReleaseNotesView: View {
    let notes: ReleaseNotes

    init(markdown: String?) {
        notes = ReleaseNotes(markdown: markdown)
    }

    init(notes: ReleaseNotes) {
        self.notes = notes
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ForEach(Array(notes.blocks.enumerated()), id: \.offset) { index, block in
                row(block, isFirst: index == 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tint(AppColor.accent)
    }

    @ViewBuilder
    private func row(_ block: ReleaseNotes.Block, isFirst: Bool) -> some View {
        switch block {
        case .heading(let level, let text):
            heading(level: level, text: text)
                .padding(.top, isFirst ? 0 : Spacing.xxs)
        case .bullet(let depth, let text):
            listRow(depth: depth, text: text) {
                Text("\u{2022}")
                    .font(AppFont.ui(16, weight: .bold, relativeTo: .callout))
                    .foregroundStyle(depth == 0 ? AppColor.accent : AppColor.inkSoft)
            }
        case .numbered(let depth, let number, let text):
            listRow(depth: depth, text: text) {
                Text(number)
                    .font(AppFont.ui(15, weight: .semibold, relativeTo: .callout).monospacedDigit())
                    .foregroundStyle(AppColor.accent)
            }
        case .paragraph(let text):
            Text(Self.attributed(text, size: 16, relativeTo: .callout))
                .font(AppFont.callout)
                .foregroundStyle(AppColor.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .spacer:
            Color.clear.frame(height: Spacing.xxs)
        case .rule:
            Rectangle()
                .fill(AppColor.hairline)
                .frame(height: 1)
                .padding(.vertical, Spacing.xxs)
        }
    }

    @ViewBuilder
    private func heading(level: Int, text: String) -> some View {
        if level <= 2 {
            Text(Self.attributed(text, size: 26, weight: .semibold, relativeTo: .title2, serif: true))
                .font(AppFont.display(26, relativeTo: .title2))
                .foregroundStyle(AppColor.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        } else {
            Text(Self.attributed(text, size: 17, weight: .semibold, relativeTo: .headline))
                .font(AppFont.headline)
                .foregroundStyle(AppColor.accent)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func listRow<Marker: View>(depth: Int, text: String, @ViewBuilder marker: () -> Marker) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            marker()
                .frame(minWidth: 10, alignment: .leading)
            Text(Self.attributed(text, size: 16, relativeTo: .callout))
                .font(AppFont.callout)
                .foregroundStyle(AppColor.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(depth) * Spacing.md)
        .accessibilityElement(children: .combine)
    }

    // MARK: Inline styling

    /// The line's inline markdown with an explicit font per run: Instrument Sans SemiBold/Bold for **bold**,
    /// Instrument Serif Italic for *italic*, monospaced for `code`, underlined links.
    static func attributed(
        _ text: String,
        size: CGFloat,
        weight: AppFont.Weight = .regular,
        relativeTo style: Font.TextStyle,
        serif: Bool = false
    ) -> AttributedString {
        var result = ReleaseNotes.inline(text)
        for run in result.runs {
            let range = run.range
            if let intent = run.inlinePresentationIntent {
                var font: Font?
                if intent.contains(.code) {
                    font = .system(size: size * 0.88, weight: .medium, design: .monospaced)
                    result[range][AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = AppColor.hairline
                } else if intent.contains(.emphasized) {
                    font = AppFont.display(size + 1, italic: true, relativeTo: style)
                } else if intent.contains(.stronglyEmphasized) {
                    font = serif ? AppFont.display(size, relativeTo: style).bold() : AppFont.ui(size, weight: bolder(weight), relativeTo: style)
                }
                if let font {
                    result[range][AttributeScopes.SwiftUIAttributes.FontAttribute.self] = font
                }
                if intent.contains(.strikethrough) {
                    result[range][AttributeScopes.SwiftUIAttributes.StrikethroughStyleAttribute.self] = .single
                }
            }
            if run.link != nil {
                result[range][AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = AppColor.accent
                result[range][AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] = .single
            }
        }
        return result
    }

    private static func bolder(_ weight: AppFont.Weight) -> AppFont.Weight {
        switch weight {
        case .regular, .medium: return .semibold
        case .semibold, .bold: return .bold
        }
    }
}

/// "What's new in X": the release notes of one version on their own screen. Used for the post-update toast
/// and Settings.
struct WhatsNewView: View {
    let title: String
    let markdown: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.lg) {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text("What's new")
                        .font(AppFont.label)
                        .foregroundStyle(AppColor.accent)
                    Text(title)
                        .displayStyle(40)
                }
                Panel {
                    let notes = ReleaseNotes(markdown: markdown)
                    if notes.isEmpty {
                        Text("No release notes for this build.")
                            .font(AppFont.callout)
                            .foregroundStyle(AppColor.inkSoft)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ReleaseNotesView(notes: notes)
                    }
                }
            }
            .padding(.horizontal, Spacing.screen)
            .padding(.top, Spacing.md)
            .padding(.bottom, Spacing.xl)
        }
        .scrollIndicators(.hidden)
        .paperBackground()
    }
}

/// `WhatsNewView` in a sheet with a Close button.
struct WhatsNewSheet: View {
    let title: String
    let markdown: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            WhatsNewView(title: title, markdown: markdown)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Close") { dismiss() }
                            .foregroundStyle(AppColor.ink)
                    }
                }
        }
        .presentationDragIndicator(.visible)
        .tint(AppColor.accent)
    }
}
