import SwiftUI

/// The plain way to change a line: type, look at the font step, apply. The designed editor will take its place.
struct LineEditView: View {
    let editing: LineEditing
    @State var line: EditableLine

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var text = ""
    @State private var options = EditOptions()
    @State private var plan: EditPlan?
    /// What the plan was made for.
    @State private var planned: Draft?
    /// Why there is no plan.
    @State private var problem: String?
    /// Why the last change wasn't stored.
    @State private var failure: String?
    @State private var isAskingConsent = false
    @FocusState private var isFocused: Bool

    private struct Draft: Equatable {
        let line: EditableLine
        let text: String
        let anchor: LineAnchor
        let match: FontFace?
    }

    private var draft: Draft { Draft(line: line, text: text, anchor: options.anchor, match: options.match) }
    private var canApply: Bool { plan?.canApply == true && planned == draft && text != line.text && !editing.isStoring }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: line.isEditable ? "Edit line" : "This line stays") { dismiss() }
                .disabled(editing.isStoring)
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.md) {
                    if let refusal = line.refusal {
                        Text(line.text).font(AppFont.headline).foregroundStyle(AppColor.ink)
                        Text(refusal.explanation).font(AppFont.body).foregroundStyle(AppColor.ink)
                    } else {
                        editor
                    }
                    if let problem = failure ?? problem {
                        Text(problem).font(AppFont.callout).foregroundStyle(AppColor.accent)
                    }
                }
                .padding(.horizontal, Spacing.screen)
                .padding(.bottom, Spacing.lg)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(editing.isStoring)
        }
        .paperBackground()
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        // A change that fails to be stored has to say so here.
        .interactiveDismissDisabled(editing.isStoring)
        .confirmationDialog("Apply anyway?", isPresented: $isAskingConsent, titleVisibility: .visible) {
            Button("Apply") { apply(plan?.requiredConsent ?? []) }
        } message: {
            Text(consequences.joined(separator: " "))
        }
        .onAppear {
            text = line.text
            #if targetEnvironment(simulator)
            text = UserDefaults.standard.string(forKey: "text") ?? text
            #endif
            isFocused = line.isEditable
        }
        .onChange(of: text) { failure = nil }
        .task(id: draft) { await makePlan() }
    }

    @ViewBuilder
    private var editor: some View {
        WordField(prompt: "Text", text: $text).focused($isFocused)
        Hairline()
        LabeledContent(plan?.fontName ?? line.fontName, value: plan?.step.name ?? "")
            .font(AppFont.callout)
        if let plan, !plan.canApply {
            Text(plan.message).font(AppFont.callout).foregroundStyle(AppColor.accent)
        }
        ForEach(consequences, id: \.self) { Text($0).font(AppFont.footnote).foregroundStyle(AppColor.inkSoft) }
        if let candidates = plan?.candidates.filter(\.isAllowed), !candidates.isEmpty {
            Text("Choose a match").labelStyle()
            ForEach(candidates.prefix(5)) { candidate in
                Button(candidate.face.fullName + (candidate.coversAllLetters ? "" : ", not every letter")) { options.match = candidate.face }
                    .buttonStyle(.word)
            }
        }
        LabeledContent("Stays in place") {
            Picker("Stays in place", selection: $options.anchor) {
                Text("Automatic").tag(LineAnchor.automatic)
                Text("Left edge").tag(LineAnchor.left)
                Text("Centre").tag(LineAnchor.center)
                Text("Right edge").tag(LineAnchor.right)
            }
            .labelsHidden()
        }
        .font(AppFont.callout)
        Button(editing.isStoring ? "Saving…" : "Apply") {
            if plan?.requiredConsent.isEmpty == false { isAskingConsent = true } else { apply([]) }
        }
        .buttonStyle(.appPrimary)
        .disabled(!canApply)
    }

    private var consequences: [String] {
        guard let flags = plan?.consequences else { return [] }
        let sentences: [(EditConsequences, String)] = [
            (.runsOverContent, "The new text runs over other content."),
            (.breaksSignature, "This invalidates the digital signature."),
            (.widerThanColumn, "The new text is wider than the lines around it."),
            (.fontNotInFile, "The font isn't in the file, so other apps may show another one."),
            (.decorationStays, "The underline won't change its length."),
            (.unconfirmedLetter, "Only the file itself says which letter a new shape is. Check it after applying.")
        ]
        return sentences.filter { flags.contains($0.0) }.map(\.1)
    }

    private func makePlan() async {
        let draft = draft
        guard line.isEditable, !text.isEmpty else { return }
        do {
            // Waits for a pause in typing.
            try await Task.sleep(for: .milliseconds(200))
            let result = try await editing.editor.plan(line, text: text, options: options)
            try Task.checkCancellation()
            plan = result
            planned = draft
            problem = nil
        } catch is CancellationError {
        } catch {
            plan = nil
            problem = error.localizedDescription
        }
    }

    private func apply(_ consent: EditConsent) {
        guard let plan, canApply else { return }
        failure = nil
        Task {
            do {
                try await editing.apply(plan, accepting: consent)
                Haptics.impact()
                dismiss()
            } catch {
                failure = error.localizedDescription
                // The edit may have been made and taken back, which makes the line out of date.
                if let fresh = try? await editing.editor.page(line.page).lines.first(where: { $0.id == line.id && $0.text == line.text }) { line = fresh }
            }
        }
    }
}

private extension FontStep {
    var name: String {
        switch self {
        case .kept: return "Unchanged"
        case .original: return "Original"
        case .completed: return "Completed from your fonts"
        case .matched: return "Matched"
        case .refused: return "Missing letters"
        }
    }
}
