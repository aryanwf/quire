import SwiftUI

/// A note on a small sheet of paper, next to its sign. Touching the page beside it means that it is done.
struct NoteView: View {
    @Bindable var marking: Marking
    let note: Marking.OpenNote
    /// Kept free at the top and the bottom.
    let insets: EdgeInsets
    @FocusState private var isFocused: Bool
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var mostLines: Int { verticalSizeClass == .compact ? 2 : 7 }

    var body: some View {
        NextToPoint(point: marking.notePlace, insets: insets) {
            VStack(alignment: .leading, spacing: 0) {
                if let head = marking.noteHead {
                    Text(head)
                        .labelStyle()
                        .lineLimit(1)
                        .padding(.top, Spacing.sm)
                }
                words
                Hairline()
                HStack {
                    if note.canDelete, note.mark.kind == .note {
                        Button("Delete") { marking.deleteNote() }.buttonStyle(.word(size: 15, color: AppColor.inkSoft))
                    }
                    Spacer(minLength: 0)
                    Button("Done") { marking.closeNote() }
                        .buttonStyle(.word(size: 15, weight: .semibold, color: AppColor.accent))
                }
            }
            .padding(.horizontal, Spacing.md)
            .floatingSurface(in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous), isSolid: true)
            .accessibilityElement(children: .contain)
            .accessibilityAction(.escape) { marking.closeNote() }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .task { if marking.isNoteFocused { isFocused = true } }
        .onChange(of: isFocused) { _, isFocused in marking.isNoteFocused = isFocused }
        .onChange(of: marking.noteText) { marking.noteTyped() }
    }

    @ViewBuilder
    private var words: some View {
        if note.canWrite {
            TextField("Note", text: $marking.noteText, prompt: Text(note.mark.kind == .note ? "Write a note" : "Write a comment").foregroundStyle(AppColor.inkSoft), axis: .vertical)
                .font(AppFont.callout)
                .foregroundStyle(AppColor.ink)
                .lineLimit(min(mostLines, 3)...mostLines)
                .focused($isFocused)
                .padding(.vertical, Spacing.sm)
                .accessibilityLabel("Note")
                .accessibilityIdentifier("note words")
                .contentShape(Rectangle())
                // All of the paper above the buttons can be written on, not just the lines that have words.
                .simultaneousGesture(TapGesture().onEnded { isFocused = true })
        } else {
            ViewThatFits(in: .vertical) {
                text
                ScrollView { text }
            }
            .frame(maxHeight: verticalSizeClass == .compact ? 90 : 260)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var text: some View {
        Text(marking.noteText.isEmpty ? "No words" : marking.noteText)
            .font(AppFont.callout)
            .foregroundStyle(AppColor.ink)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Spacing.sm)
    }
}
