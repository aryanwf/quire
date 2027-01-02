import SwiftUI

/// Above the keyboard while a form is filled in: which field it is, the way to the ones before and after it, and Done. Below that
/// stands only what has to be said or asked.
struct FieldBar: View {
    let filling: Filling
    let open: Filling.Open
    let importFont: () -> Void
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.md) {
                    // The name may be cut. The field itself has a frame.
                    name.frame(minWidth: 84, idealWidth: 84, maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: Spacing.sm) { words }.fixedSize()
                }
                VStack(spacing: 0) {
                    name.frame(idealWidth: 84, maxWidth: .infinity, alignment: .leading).padding(.top, Spacing.xs)
                    HStack(spacing: 0) {
                        word("Previous", isOn: filling.canGoBack) { filling.go(forward: false) }
                        Spacer(minLength: Spacing.xs)
                        word("Next", isOn: filling.canGoOn) { filling.go(forward: true) }
                        Spacer(minLength: Spacing.xs)
                        done
                    }
                }
            }
            // The field has to stay in sight above all this.
            AtMost(height: verticalSizeClass == .compact ? 60 : 200) {
                ViewThatFits(in: .vertical) {
                    below
                    ScrollView { below }
                }
            }
        }
        .padding(.horizontal, Spacing.md)
        .frame(maxWidth: 560)
        .floatingSurface(in: RoundedRectangle(cornerRadius: Radius.floating, style: .continuous), isSolid: true)
        .padding(.horizontal, Spacing.xs)
        .padding(.bottom, Spacing.xs)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private var name: some View {
        Text(filling.name(of: open.field))
            .font(AppFont.ui(15, relativeTo: .subheadline))
            .foregroundStyle(AppColor.ink)
            .lineLimit(1)
            .accessibilityIdentifier("field name")
    }

    @ViewBuilder
    private var words: some View {
        word("Previous", isOn: filling.canGoBack) { filling.go(forward: false) }
        word("Next", isOn: filling.canGoOn) { filling.go(forward: true) }
        done
    }

    private func word(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        // The keyboard has a key with the same name.
        Button(title, action: action).buttonStyle(.word(size: 15)).fixedSize().disabled(!isOn).accessibilityIdentifier("bar \(title)")
    }

    private var done: some View {
        Button("Done") { filling.finish() }.buttonStyle(.word(size: 17, weight: .semibold, color: AppColor.accent)).fixedSize().accessibilityIdentifier("bar Done")
    }

    // MARK: Only when needed

    @ViewBuilder
    private var below: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let obstacle = filling.obstacle {
                Hairline()
                FieldSentence(obstacle.text, color: AppColor.accent)
                if obstacle.needsFont { FieldFontRow(filling: filling, candidates: obstacle.candidates, importFont: importFont) }
                Button("Put it back") { filling.putBack() }.buttonStyle(.word(size: 15)).fixedSize()
            } else if let note = filling.note {
                Hairline()
                FieldSentence(note)
            }
            if let problem = filling.problem {
                Hairline()
                FieldProblemView(filling: filling, problem: problem, importFont: importFont)
            }
        }
    }
}

/// In the dock while no field is open, in every mode: something to ask or to tell, one at a time.
struct FieldDock: View {
    let filling: Filling
    let importFont: () -> Void

    var body: some View {
        Group {
            if let problem = filling.problem {
                FieldProblemView(filling: filling, problem: problem, importFont: importFont)
            } else {
                FieldSentence("Saving…")
            }
        }
        .padding(.horizontal, Spacing.md)
        .frame(minHeight: minimumTarget)
    }
}

/// A sentence with its words to touch.
private struct FieldProblemView: View {
    let filling: Filling
    let problem: Filling.Problem
    let importFont: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.md) {
                    FieldSentence(problem.text)
                    HStack(spacing: Spacing.sm) { words }.fixedSize()
                }
                VStack(alignment: .leading, spacing: 0) {
                    FieldSentence(problem.text)
                    HStack(spacing: Spacing.lg) { words }.fixedSize()
                }
                // The largest type on the narrowest phone.
                VStack(alignment: .leading, spacing: 0) {
                    FieldSentence(problem.text)
                    words
                }
            }
            if case .letters(let candidates) = problem.kind { FieldFontRow(filling: filling, candidates: candidates, importFont: importFont) }
        }
    }

    @ViewBuilder
    private var words: some View {
        switch problem.kind {
        case .signature:
            word("Fill in anyway", isMain: true) { filling.answer(true) }
            word("Cancel") { filling.answer(false) }
        case .letters, .refused:
            if isText { word("Go to it", isMain: true) { filling.goToField(of: problem) } }
            word("Leave it as it was") { filling.takeBack(problem) }
        case .failed:
            word("Try again", isMain: true) { filling.tryAgain() }
            word("Leave it as it was") { filling.takeBack(problem) }
        case .lost:
            word("Copy", isMain: true) { filling.copyLost(problem) }
            word("OK") { filling.dismissLost(problem) }
        case .told:
            word("OK") { filling.close(problem) }
        }
    }

    private var isText: Bool { problem.item.flatMap(filling.waiting.item).map { !$0.field.kind.isSwitch } ?? false }

    private func word(_ title: String, isMain: Bool = false, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.word(size: 15, weight: isMain ? .semibold : .medium, color: isMain ? AppColor.accent : AppColor.ink))
            .fixedSize()
    }
}

/// The closest fonts for missing letters, best first. The choice holds for the whole form.
private struct FieldFontRow: View {
    let filling: Filling
    let candidates: [FontCandidate]
    let importFont: () -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Spacing.lg) {
                ForEach(candidates.prefix(5)) { candidate in
                    Button { filling.choose(candidate.face) } label: {
                        Text(candidate.face.fullName)
                            .foregroundStyle(candidate.coversAllLetters ? AppColor.ink : AppColor.inkSoft)
                            .fixedSize()
                            .frame(minWidth: minimumTarget, minHeight: minimumTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(candidate.coversAllLetters ? "Writes the missing letters in this font" : "Lacks some of the letters")
                }
                Button("Import font", action: importFont).buttonStyle(.word(size: 15, color: AppColor.accent)).fixedSize()
            }
            .font(AppFont.ui(15, relativeTo: .subheadline))
        }
        .scrollIndicators(.hidden)
    }
}

private struct FieldSentence: View {
    let text: String
    let color: Color

    init(_ text: String, color: Color = AppColor.inkSoft) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(AppFont.ui(15, relativeTo: .subheadline))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            // Otherwise it would count as wide as on a single line, and no row would ever fit.
            .frame(idealWidth: 170, maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Spacing.xs)
            .accessibilityAddTraits(.updatesFrequently)
    }
}
