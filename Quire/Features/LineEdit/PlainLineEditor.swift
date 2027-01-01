import SwiftUI

/// The plain way to change a line: tap it, type, look at the font step, apply. It proves the engine in the app and
/// makes way for the designed editor.
struct PlainLineEditing: ViewModifier {
    let document: any OpenDocument
    let page: Int
    let workingFile: URL
    /// After every change, once it is saved.
    let onChange: () -> Void

    @State private var line: EditableLine?

    func body(content: Content) -> some View {
        content
            .overlay {
                if let editor = document.lineEditor {
                    GeometryReader { proxy in
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { place in
                                let scale = document.pageSizes[page].width / max(proxy.size.width, 1)
                                let point = CGPoint(x: place.x * scale, y: place.y * scale)
                                Task { line = try? await editor.line(at: point, onPage: page) }
                            }
                    }
                }
            }
            .sheet(item: $line) { line in
                if let editor = document.lineEditor {
                    PlainLineEditor(editor: editor, line: line, workingFile: workingFile, onChange: onChange)
                        .presentationDetents([.medium, .large])
                }
            }
            #if targetEnvironment(simulator)
            // For screenshots: -edit-line "text on the first page"
            .task {
                guard page == 0, let wanted = UserDefaults.standard.string(forKey: "edit-line") else { return }
                line = try? await document.lineEditor?.page(0).lines.first { $0.text == wanted }
            }
            #endif
    }
}

private struct PlainLineEditor: View {
    let editor: any LineEditor
    let line: EditableLine
    let workingFile: URL
    let onChange: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var options = EditOptions()
    @State private var plan: EditPlan?
    /// What the plan was made for.
    @State private var planned: Draft?
    @State private var state: EditingState?
    @State private var problem: String?
    @State private var isWorking = false
    @State private var isAskingConsent = false

    var body: some View {
        NavigationStack {
            Form {
                if let refusal = line.refusal {
                    Section("This line can't be edited") { Text(refusal.explanation) }
                } else {
                    Section("Text") {
                        TextField("Text", text: $text, axis: .vertical)
                            .autocorrectionDisabled()
                        Picker("Keep in place", selection: $options.anchor) {
                            Text("Automatic").tag(LineAnchor.automatic)
                            Text("Left edge").tag(LineAnchor.left)
                            Text("Centre").tag(LineAnchor.center)
                            Text("Right edge").tag(LineAnchor.right)
                        }
                    }
                    Section("Font") { fontStep }
                    if let candidates = plan?.candidates.filter(\.isAllowed), !candidates.isEmpty { matches(candidates) }
                }
                if let problem { Section { Text(problem).foregroundStyle(AppColor.accent) } }
                if state?.canUndo == true {
                    Button("Undo the last change") { change({ _ = try await editor.undo() }, takeBack: editor.redo) }
                }
            }
            .disabled(isWorking)
            .navigationTitle("Edit line")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        if plan?.requiredConsent.isEmpty == false { isAskingConsent = true } else { apply([]) }
                    }
                    .disabled(plan?.canApply != true || planned != draft || text == line.text || isWorking)
                }
            }
            .confirmationDialog("Apply anyway?", isPresented: $isAskingConsent, titleVisibility: .visible) {
                Button("Apply") { apply(plan?.requiredConsent ?? []) }
            } message: {
                Text(consequences.joined(separator: " "))
            }
        }
        .task {
            text = line.text
            #if targetEnvironment(simulator)
            text = UserDefaults.standard.string(forKey: "edit-text") ?? text
            #endif
            state = try? await editor.state()
        }
        .task(id: draft) { await makePlan() }
    }

    private var draft: Draft { Draft(text: text, anchor: options.anchor, match: options.match) }

    private struct Draft: Equatable {
        let text: String
        let anchor: LineAnchor
        let match: FontFace?
    }

    @ViewBuilder
    private var fontStep: some View {
        if let plan {
            LabeledContent(plan.fontName, value: plan.step.name)
            if plan.step == .refused { Text(plan.message).foregroundStyle(AppColor.accent) }
            ForEach(consequences, id: \.self) { Text($0).font(AppFont.footnote) }
        } else {
            Text(line.fontName)
        }
    }

    private func matches(_ candidates: [FontCandidate]) -> some View {
        Section("Choose a match") {
            ForEach(candidates.prefix(5)) { candidate in
                Button { options.match = candidate.face } label: {
                    LabeledContent(candidate.face.fullName, value: candidate.coversAllLetters ? "" : "Some letters missing")
                }
            }
        }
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
        guard line.isEditable, !text.isEmpty else { return }
        let draft = draft
        do {
            // Waits for a pause in typing.
            try await Task.sleep(for: .milliseconds(200))
            let result = try await editor.plan(line, text: text, options: options)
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
        guard let plan, planned == draft else { return }
        change({ _ = try await editor.apply(plan, accepting: consent) }, takeBack: editor.undo)
    }

    /// Changes the document and saves it. If it can't be saved, the change is taken back, so that the screen never
    /// shows something the file doesn't contain.
    private func change(_ work: @escaping () async throws -> Void, takeBack: @escaping () async throws -> EditingState) {
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let before = try await editor.state().revision
                try await work()
                do {
                    try await editor.save(to: workingFile)
                } catch {
                    if try await editor.state().revision != before { _ = try await takeBack() }
                    throw error
                }
                onChange()
                dismiss()
            } catch {
                problem = error.localizedDescription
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
