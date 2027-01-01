import SwiftUI

/// Edit mode for one open document: the line being changed, and what there is to say about the last tap.
@MainActor
@Observable
final class LineEditing {
    static let hint = "Tap a line to change it"

    let editor: any LineEditor
    var line: EditableLine?
    private(set) var note = LineEditing.hint
    private(set) var canUndo = false
    private(set) var isStoring = false
    /// The edit is on the disk. The page and everything that reads the file have to be loaded again.
    @ObservationIgnored var onStored: (() async -> Void)?
    @ObservationIgnored private let saver: EditSaver
    @ObservationIgnored private var finding: Task<Void, Never>?

    init(editor: any LineEditor, copy: WorkingCopy) {
        self.editor = editor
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
        try await change { try await self.saver.apply(plan, accepting: consent).state }
    }

    func undo() {
        guard !isStoring else { return }
        Task {
            do {
                try await change { try await self.saver.undo() }
                note = "Undone"
            } catch {
                note = error.localizedDescription
            }
        }
    }

    private func change(_ work: () async throws -> EditingState) async throws {
        isStoring = true
        defer { isStoring = false }
        canUndo = try await work().canUndo
        note = Self.hint
        await onStored?()
    }
}

/// Takes the place of the reading tools in the dock.
struct LineEditingBar: View {
    let editing: LineEditing

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Text(editing.isStoring ? "Saving…" : editing.note)
                .font(AppFont.ui(15, relativeTo: .subheadline))
                .foregroundStyle(AppColor.inkSoft)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.updatesFrequently)
            if editing.canUndo {
                Button("Undo") { editing.undo() }
                    .buttonStyle(.word(size: 15))
                    .disabled(editing.isStoring)
            }
        }
        .padding(.horizontal, Spacing.md)
        .frame(minHeight: minimumTarget)
    }
}
