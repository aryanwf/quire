import SwiftUI

/// The row above the modes while signing: what the next tap places. Once something is selected, it is the row of Mark.
struct SignDock: View {
    let signing: Signing
    let unlock: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    private var marking: Marking { signing.marking }
    private var isMarking: Bool { marking.hasSentence || marking.obstacle != nil || marking.selection != nil }

    var body: some View {
        VStack(spacing: 0) {
            if let problem = signing.problem {
                line(problem.text) {
                    if problem.isLocked {
                        Button("Try again") { signing.tryAgain() }.buttonStyle(.word(size: 15, weight: .semibold, color: AppColor.accent))
                        Button("Draw new") { signing.draw() }.buttonStyle(.word(size: 15))
                    } else {
                        Button("OK") { signing.closeProblem() }.buttonStyle(.word(size: 15))
                    }
                }
            } else if let notice = signing.noticeText {
                line(notice) {}
            } else if let hint = signing.hint, signing.hintBelongsInDock(typeSize) {
                line(hint) {}
            }
            if signing.hasFields, marking.obstacle != nil, !marking.hasSentence {
                line("Tap a field to fill it in. The author doesn't allow signatures.") {
                    if marking.isRestricted { Button("Unlock", action: unlock).buttonStyle(.word(size: 15, weight: .semibold, color: AppColor.accent)) }
                }
            } else if isMarking {
                MarkDock(marking: marking, unlock: unlock)
            } else {
                row
            }
        }
    }

    private var row: some View {
        ViewThatFits(in: .horizontal) {
            words(MarkRowStyle(size: 15, margin: 6)).padding(.horizontal, Spacing.xxs)
            words(MarkRowStyle(size: 15, margin: 4)).padding(.horizontal, Spacing.xxs)
            words(MarkRowStyle(size: 14, margin: 4))
            ScrollView(.horizontal) { words(MarkRowStyle(size: 15, margin: 12)) }.scrollIndicators(.hidden)
        }
        .frame(minHeight: minimumTarget)
    }

    private func words(_ style: MarkRowStyle) -> some View {
        SpreadRow {
            ForEach(SignatureHand.Item.allCases) { item in
                MarkWord(item.title, isOn: signing.hand.item == item) { signing.choose(item) }
                    .accessibilityHint("Then tap the page where it goes, or use the actions of the page")
            }
            if signing.canChange {
                MarkWord("Change", isOn: false, isSoft: true) { signing.change() }
                    .accessibilityHint("Shows your signatures")
            }
        }
        .environment(\.markRow, style)
    }

    private func line<Words: View>(_ text: String, @ViewBuilder words: () -> Words) -> some View {
        let label = Text(text)
            .font(AppFont.ui(15, relativeTo: .subheadline))
            .foregroundStyle(AppColor.inkSoft)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        let choices = words()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.md) {
                label.frame(minWidth: 170)
                HStack(spacing: Spacing.md) { choices }.fixedSize()
            }
            VStack(alignment: .leading, spacing: 0) {
                label
                HStack(spacing: Spacing.lg) { choices }
            }
        }
        .padding(.horizontal, Spacing.md)
        .padding(.top, Spacing.sm)
    }
}
