import SwiftUI

/// The light table: all pages at once. Drag one to move it, tap it to select it, tap it twice to read it.
struct PagesView: View {
    let session: ReaderSession
    let library: LibraryModel
    /// Goes elsewhere in the app, once changes are stored.
    let leave: (@escaping () -> Void) -> Void
    /// What the dock covers at the bottom.
    let dockHeight: CGFloat

    private var model: PagesModel { session.pages }

    var body: some View {
        PageGrid(
            model: model, isNight: session.isNight, bookmarks: Set(session.bookmarks), currentPage: session.currentPage, insets: insets, open: open,
            arrangement: model.arrangement, selection: model.selection, columns: model.columns, isEnabled: !model.isBusy && model.canChange
        )
        .ignoresSafeArea()
        .paperBackground()
        .task { await model.prepare() }
    }

    private var insets: EdgeInsets {
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.safeAreaInsets ?? .zero
        return EdgeInsets(top: window.top + ReaderMetrics.topBar, leading: 0, bottom: window.bottom + max(dockHeight, ReaderMetrics.dock) + Spacing.sm, trailing: 0)
    }

    private func open(_ item: PageItem) {
        guard let place = model.arrangement.index(of: item.id) else { return }
        leave { [library] in
            guard let reader = library.reader else { return }
            withAppAnimation { reader.go(to: place) }
        }
    }
}

/// One row in the dock: how it works, and once pages are selected, what can be done with them.
struct PagesDock: View {
    let session: ReaderSession
    let library: LibraryModel
    /// As in `PagesView`.
    let leave: (@escaping () -> Void) -> Void
    @State private var sheet: Sheet?
    @State private var isMoving = false
    @State private var place = ""

    private enum Sheet: String, Identifiable {
        case library, split, crop, file
        var id: String { rawValue }
    }

    private var model: PagesModel { session.pages }
    private var title: String { library.record(session.id)?.title ?? "Document" }
    private var canCrop: Bool { model.permissions?.canCrop == true && model.selectedItems.contains(where: \.isFromDocument) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.md) { row }
            VStack(alignment: .leading, spacing: 0) {
                if let text { label(text).padding(.top, Spacing.sm) }
                HStack(spacing: Spacing.sm) { buttons }.frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, Spacing.md)
        .frame(minHeight: minimumTarget)
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .library: LibraryPagesView(model: model, library: library)
            case .split: SplitView(model: model, library: library, title: title)
            case .crop: CropView(model: model, isNight: session.isNight)
            case .file:
                FilePicker { url in
                    model.insert(url, at: model.insertionPlace, removingFile: true)
                } onFinish: {
                    self.sheet = nil
                }
                .ignoresSafeArea()
            }
        }
        .alert("Move to which place?", isPresented: $isMoving) {
            TextField("1 to \(model.items.count)", text: $place).keyboardType(.numberPad)
            Button("Move") { if let number = Int(place.trimmingCharacters(in: .whitespaces)) { move(to: number) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            model.consent ?? "", isPresented: Binding(get: { model.consent != nil }, set: { if !$0 { model.consent = nil } }), titleVisibility: .visible
        ) {
            Button("Change the pages anyway") {
                model.consent = nil
                model.store(in: library, breakingSignature: true, then: model.afterConsent)
            }
            Button("Take the changes back", role: .destructive) {
                let go = model.afterConsent
                model.consentDeclined()
                model.discard()
                go?()
            }
            Button("Cancel", role: .cancel) { model.consentDeclined() }
        }
        #if targetEnvironment(simulator)
        .onAppear { sheet = ScreenshotScenario.current.flatMap { $0.hasPrefix("pages-") ? Sheet(rawValue: String($0.dropFirst(6))) : nil } }
        #endif
    }

    // MARK: The row

    @ViewBuilder
    private var row: some View {
        if let text { label(text).lineLimit(2).frame(minWidth: 120) }
        if text == nil { spread } else { HStack(spacing: Spacing.lg) { buttons }.fixedSize() }
    }

    /// Words only when there is nothing better to show.
    private var text: String? {
        if let work = model.work { return work.text }
        if let note = model.note { return note.text }
        if let obstacle = model.obstacle { return obstacle }
        return model.selection.isEmpty && !model.canUndo ? "Drag pages, or tap them" : nil
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(AppFont.ui(15, relativeTo: .subheadline).monospacedDigit())
            .foregroundStyle(model.note?.isProblem == true && !model.isBusy ? AppColor.accent : AppColor.inkSoft)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.updatesFrequently)
    }

    private var spread: some View { HStack(spacing: Spacing.sm) { buttons }.frame(maxWidth: .infinity) }

    @ViewBuilder
    private var buttons: some View {
        if let work = model.work {
            if work.canCancel { tool("Cancel") { model.cancel() } }
        } else if let id = model.note?.document {
            Button("Open") { leave { [library] in Task { await library.open(id) } } }.buttonStyle(.word(size: 15, weight: .semibold, color: AppColor.accent))
        } else if model.note?.isProblem == true, model.hasChanges {
            // The way out if the changes can't be stored.
            tool("Undo") { model.undoStep(in: library) }
            tool("Undo all") { model.discard() }
        } else if model.canChange {
            if model.canUndo { tool("Undo") { model.undoStep(in: library) } }
            if model.selection.isEmpty {
                Menu { adding } label: { Text("Add").toolLabel() }.menuStyle(.button).buttonStyle(.word(size: 15))
            } else {
                tool("Rotate") { model.turn(model.selection) }.accessibilityHint("Turns to the right")
                tool("Delete") { model.delete(model.selection) }
            }
            Menu { more } label: { Text("More").toolLabel() }.menuStyle(.button).buttonStyle(.word(size: 15))
        } else if model.canCopy {
            Menu { more } label: { Text("More").toolLabel() }.menuStyle(.button).buttonStyle(.word(size: 15))
        }
    }

    private func tool(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).toolLabel() }.buttonStyle(.word(size: 15))
    }

    // MARK: Menus

    @ViewBuilder
    private var adding: some View {
        Button("Blank page") { model.insertBlank(at: model.insertionPlace) }
        Button("PDF from Files") { sheet = .file }
        Button("PDF from the library") { sheet = .library }
    }

    @ViewBuilder
    private var more: some View {
        if model.selection.isEmpty {
            Button("Select all") { model.selectAll() }
            if model.canCopy, model.items.count > 1 { Button("Split into documents") { sheet = .split } }
            if model.canRedo { Button("Redo") { model.redoStep(in: library) } }
        } else {
            if model.canChange {
                Button("Duplicate") { model.duplicate(model.selection) }
                if canCrop { Button("Crop") { sheet = .crop } }
                Button("Move to…") {
                    place = ""
                    isMoving = true
                }
                Menu("Add after this") { adding }
            }
            if model.canCopy { Button("Extract as a new document") { extract() } }
            Divider()
            if !model.isAllSelected { Button("Select all") { model.selectAll() } }
            Button("Select none") { model.selectNone() }
        }
    }

    private func extract() {
        let places = model.items.indices.filter { model.selection.contains(model.items[$0].id) }
        let name = places.count == 1 ? "page" : "pages"
        model.extract(model.selectedItems, in: library, titled: "\(title), \(name) \(PagePlan.description(of: places))")
    }

    /// Afterwards the first of the pages has this number.
    private func move(to number: Int) {
        let rest = model.items.filter { !model.selection.contains($0.id) }
        let index = min(max(number, 1) - 1, rest.count)
        model.move(model.selection, before: index < rest.count ? model.arrangement.index(of: rest[index].id) ?? 0 : model.items.count)
    }
}

private extension Text {
    func toolLabel() -> some View { lineLimit(1).frame(maxWidth: .infinity) }
}
