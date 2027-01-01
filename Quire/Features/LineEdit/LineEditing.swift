import SwiftUI

/// Edit mode for one open document: the line being changed, and what there is to say about the last tap.
@MainActor
@Observable
final class LineEditing {
    static let hint = "Tap a line to change it"

    let editor: any LineEditor
    var line: EditableLine?
    private(set) var note = LineEditing.hint {
        didSet { if note != Self.hint { UIAccessibility.post(notification: .announcement, argument: note) } }
    }
    private(set) var canUndo = false
    private(set) var isStoring = false
    /// The page and everything else that reads the file have to be loaded again.
    @ObservationIgnored var onChange: (() async -> Void)?
    @ObservationIgnored private let saver: EditSaver
    @ObservationIgnored private let gate: WriteGate
    /// Called once the change is on the disk, also if the reader was closed in the meantime.
    @ObservationIgnored private let onStored: () -> Void
    @ObservationIgnored private var finding: Task<Void, Never>?

    init(editor: any LineEditor, copy: WorkingCopy, gate: WriteGate, onStored: @escaping () -> Void) {
        self.editor = editor
        self.gate = gate
        self.onStored = onStored
        saver = EditSaver(editor: editor, copy: copy)
    }

    func tapped(page: Int, at point: CGPoint) {
        guard !isStoring else { return }
        finding?.cancel()
        finding = Task {
            do {
                let found = try await editor.line(at: point, onPage: page)
                let kind = found == nil ? try await editor.page(page).kind : .text
                try Task.checkCancellation()
                line = found
                switch kind {
                case .scan: note = "This page is a picture. Its text can't be changed yet."
                case .artwork: note = "The words on this page are drawn, so they can't be changed."
                case .text, .empty: note = found == nil ? "There is no text there" : Self.hint
                }
            } catch is CancellationError {
            } catch {
                note = error.localizedDescription
            }
        }
    }

    func apply(_ plan: EditPlan, accepting consent: EditConsent) async throws {
        try await change { [saver] in try await saver.apply(plan, accepting: consent).state }
    }

    func undo() {
        guard !isStoring else { return }
        Task {
            do {
                try await change { [saver] in try await saver.undo() }
                note = "Undone"
            } catch {
                note = error.localizedDescription
            }
        }
    }

    private func change(_ work: @escaping @MainActor () async throws -> EditingState) async throws {
        isStoring = true
        defer { isStoring = false }
        canUndo = try await gate.run(saver.copy.id) { [onStored] in
            let state = try await work()
            onStored()
            return state
        }.canUndo
        note = Self.hint
        await onChange?()
    }

    func lines(onPage page: Int) async -> [EditableLine] {
        (try? await editor.page(page).lines) ?? []
    }
}

/// Takes the place of the reading tools in the dock.
struct LineEditingBar: View {
    let editing: LineEditing
    let page: Int
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @State private var lines: [EditableLine] = []

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Text(editing.isStoring ? "Saving…" : editing.note)
                .font(AppFont.ui(15, relativeTo: .subheadline))
                .foregroundStyle(AppColor.inkSoft)
                .lineLimit(3)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.updatesFrequently)
            if isVoiceOverOn, !lines.isEmpty {
                // A line can't be found by touch without seeing the page.
                Menu("Lines") {
                    ForEach(lines) { line in Button(line.text) { editing.line = line } }
                }
                .font(AppFont.ui(15, weight: .medium, relativeTo: .subheadline))
                .frame(minHeight: minimumTarget)
            }
            if editing.canUndo {
                Button("Undo") { editing.undo() }
                    .buttonStyle(.word(size: 15))
                    .disabled(editing.isStoring)
            }
        }
        .padding(.horizontal, Spacing.md)
        .frame(minHeight: minimumTarget)
        .task(id: [page, editing.isStoring ? 1 : 0, isVoiceOverOn ? 1 : 0]) {
            guard isVoiceOverOn, !editing.isStoring else { return }
            let found = await editing.lines(onPage: page)
            if !Task.isCancelled { lines = found }
        }
    }
}
