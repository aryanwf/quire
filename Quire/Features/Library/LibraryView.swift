import SwiftUI

struct LibraryView: View {
    @Bindable var library: LibraryModel
    @Binding var isSettingsPresented: Bool
    @State private var query = ""
    @State private var isPickerPresented = false
    @State private var isDeletedPresented = false
    @State private var renaming: DocumentRecord?
    @State private var newTitle = ""
    @State private var deleting: DocumentRecord?
    @State private var shared: SharedFile?
    /// A file that lacks some marks, before it is shared.
    @State private var incomplete: SharedFile?
    @State private var joining: DocumentRecord?
    @FocusState private var isSearchFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        let shelf = library.shelf
        let found = shelf.matching(query)

        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                if !found.isEmpty {
                    books(found)
                } else if !shelf.isEmpty {
                    Text("Nothing called “\(query.trimmingCharacters(in: .whitespaces))”.")
                        .font(AppFont.body)
                        .foregroundStyle(AppColor.inkSoft)
                        .padding(.top, Spacing.xl)
                }
                if library.isLoaded, query.isEmpty, !library.records.isEmpty { footer(shelf) }
            }
            .padding(.horizontal, Spacing.screen)
            .padding(.bottom, Spacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .overlay(alignment: .bottomLeading) {
            if library.isLoaded, shelf.isEmpty { EmptyLibrary() }
        }
        .safeAreaInset(edge: .top, spacing: 0) { UpdateNotices() }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar(hasBooks: !shelf.isEmpty) }
        .paperBackground()
        .sheet(isPresented: $isPickerPresented) {
            FilePicker { url in
                Task { await library.open(copy: url) }
            } onFinish: {
                isPickerPresented = false
            }
            .ignoresSafeArea()
        }
        .alert("Rename", isPresented: isPresent($renaming), presenting: renaming) { record in
            TextField("Title", text: $newTitle)
            Button("Rename") { library.rename(record.id, to: newTitle) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete “\(deleting?.title ?? "")”?", isPresented: isPresent($deleting), presenting: deleting) { record in
            Button("Delete", role: .destructive) { library.delete(record.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It stays in Recently deleted for 30 days.")
        }
        .alert("Some marks are missing", isPresented: isPresent($incomplete), presenting: incomplete) { file in
            Button("Share anyway") { shared = file }
            Button("Cancel", role: .cancel) {}
        } message: { file in
            Text(file.note ?? "")
        }
        .sheet(item: $shared) { ShareSheet(url: $0.url).presentationDetents([.medium, .large]) }
        .sheet(item: $joining) { JoinView(library: library, first: $0.id) }
        .sheet(isPresented: $isDeletedPresented) { RecentlyDeletedView(library: library) }
        #if targetEnvironment(simulator)
        .onAppear {
            query = UserDefaults.standard.string(forKey: "query") ?? ""
            isDeletedPresented = ScreenshotScenario.current == "recently-deleted"
        }
        .task {
            guard ScreenshotScenario.current == "join" else { return }
            await library.load()
            joining = library.shelf.first { $0.status == .ready }
        }
        #endif
    }

    private var header: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Spacing.md))
        return layout {
            Text("Library")
                .displayStyle(44)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            Button("Settings") { isSettingsPresented = true }
                .buttonStyle(.word)
        }
        .padding(.top, Spacing.sm)
        .padding(.bottom, Spacing.lg)
    }

    // MARK: Books

    @ViewBuilder
    private func books(_ found: [DocumentRecord]) -> some View {
        let isSearching = !query.isEmpty
        VStack(alignment: .leading, spacing: Spacing.xl) {
            if !isSearching, let lead = found.first {
                BookView(record: lead, isLead: true, library: library, open: open, menu: actions)
            }
            let rest = isSearching ? found : Array(found.dropFirst())
            LazyVGrid(columns: columns, alignment: .leading, spacing: Spacing.xl) {
                ForEach(rest) { record in
                    BookView(record: record, isLead: false, library: library, open: open, menu: actions)
                }
            }
        }
    }

    private var columns: [GridItem] {
        let count = typeSize.isAccessibilitySize ? 1 : (verticalSizeClass == .compact ? 4 : 2)
        return Array(repeating: GridItem(.flexible(), spacing: 20, alignment: .top), count: count)
    }

    private func open(_ record: DocumentRecord) {
        isSearchFocused = false
        Task { await library.open(record.id) }
    }

    private func actions(_ record: DocumentRecord) -> [BookAction] {
        let canJoin = record.status == .ready || record.status == .new
        return [
            BookAction(title: "Rename") {
                newTitle = record.title
                renaming = record
            },
            BookAction(title: "Duplicate") { Task { await library.duplicate(record.id) } },
        ] + (canJoin ? [BookAction(title: "Join with others") { joining = record }] : []) + [
            BookAction(title: "Share") {
                Task {
                    let file = await library.exportCopy(of: record.id, named: record.title)
                    if file?.note == nil { shared = file } else { incomplete = file }
                }
            },
            BookAction(title: "Delete", isDestructive: true) { deleting = record }
        ]
    }

    private func footer(_ shelf: [DocumentRecord]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Hairline()
            Text("\(shelf.count == 1 ? "1 document" : "\(shelf.count) documents"), \(library.storageUsed.formatted(.byteCount(style: .file))) on this iPhone")
                .font(AppFont.footnote)
                .foregroundStyle(AppColor.inkSoft)
                .padding(.top, Spacing.md)
            if !library.recentlyDeleted.isEmpty {
                Button("Recently deleted") { isDeletedPresented = true }
                    .buttonStyle(.word(size: 15))
            }
        }
        .padding(.top, Spacing.xl)
    }

    // MARK: Bottom

    private func bottomBar(hasBooks: Bool) -> some View {
        VStack(spacing: Spacing.xs) {
            if let title = library.busyWith {
                notice { Text("Opening \(title)…").frame(maxWidth: .infinity, alignment: .leading) }
            } else if let deleted = library.justDeleted {
                notice {
                    Text("Deleted “\(deleted.title)”").lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Undo") { library.putBack(deleted.id) }.buttonStyle(.accentWord)
                }
            }
            HStack(spacing: Spacing.sm) {
                if hasBooks {
                    WordField(prompt: "Search", text: $query)
                        .focused($isSearchFocused)
                        .submitLabel(.search)
                        .padding(.horizontal, Spacing.md)
                        .frame(minHeight: 52)
                        .floatingSurface()
                }
                if !isSearchFocused {
                    Button("Open") { isPickerPresented = true }
                        .buttonStyle(.appPrimary)
                        .frame(maxWidth: hasBooks ? 132 : .infinity)
                        .accessibilityHint("Chooses a PDF from Files")
                }
            }
        }
        // At the largest sizes the books need the room more than the two controls do.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.xs)
        .appAnimation(value: library.busyWith)
        .appAnimation(value: isSearchFocused)
    }

    private func notice<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: Spacing.sm, content: content)
            .font(AppFont.subheadline)
            .foregroundStyle(AppColor.ink)
            .padding(.horizontal, Spacing.md)
            .frame(minHeight: 48)
            .floatingSurface()
            .appTransition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func isPresent<Item>(_ record: Binding<Item?>) -> Binding<Bool> {
        Binding(get: { record.wrappedValue != nil }, set: { if !$0 { record.wrappedValue = nil } })
    }
}

private struct EmptyLibrary: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text("Nothing on the shelf yet")
                .displayStyle(32)
            Text("Open a PDF and it stays here. \(AppInfo.name) works on its own copy, so the file you pick is never changed.")
                .font(AppFont.body)
                .foregroundStyle(AppColor.inkSoft)
            if LCRuntime.isFilePickerUnfixed {
                FilePickerHint(problem: "If nothing happens when you choose a file")
            }
        }
        .padding(.horizontal, Spacing.screen)
        .padding(.bottom, Spacing.md)
        .accessibilityElement(children: .combine)
    }
}

/// The setting is read when the app starts, so changing it takes a restart.
struct FilePickerHint: View {
    let problem: String

    var body: some View {
        Text("\(problem), turn on Fix File Picker for \(AppInfo.name) in LiveContainer's app settings (not the legacy one) and start \(AppInfo.name) again.")
            .font(AppFont.footnote)
            .foregroundStyle(AppColor.inkSoft)
    }
}

struct BookAction: Identifiable {
    let title: String
    var isDestructive = false
    let perform: () -> Void
    var id: String { title }
}

private struct BookView: View {
    let record: DocumentRecord
    let isLead: Bool
    let library: LibraryModel
    let open: (DocumentRecord) -> Void
    let menu: (DocumentRecord) -> [BookAction]
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .footnote) private var metadataHeight = minimumTarget

    var body: some View {
        let actions = menu(record)
        VStack(alignment: .leading, spacing: 0) {
            Button { open(record) } label: {
                VStack(alignment: .leading, spacing: Spacing.sm) {
                    cover
                    Text(record.title)
                        .font(AppFont.display(isLead ? 32 : 21, relativeTo: isLead ? .title : .body))
                        .foregroundStyle(AppColor.ink)
                        .multilineTextAlignment(.leading)
                        .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(BookButtonStyle())
            .contextMenu { buttons(actions) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(record.title)
            .accessibilityValue(details)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open(record) }
            .accessibilityActions { buttons(actions) }

            HStack(spacing: Spacing.sm) {
                Text(details)
                    .font(AppFont.footnote)
                    .foregroundStyle(AppColor.inkSoft)
                    .frame(maxWidth: isLead ? nil : .infinity, alignment: .leading)
                    .accessibilityHidden(true)
                Menu("More") { buttons(actions) }
                    .menuStyle(.button)
                    .buttonStyle(.word(size: 13, color: AppColor.inkSoft))
                    .accessibilityLabel("More for \(record.title)")
            }
            .frame(minHeight: metadataHeight, alignment: .leading)
        }
    }

    @ViewBuilder
    private var cover: some View {
        if isLead {
            CoverView(record: record, library: library)
                .containerRelativeFrame(.horizontal) { width, _ in min((width - 2 * Spacing.screen) * 0.7, 300) }
        } else {
            // All books in a row stand on the same shelf.
            Color.clear
                .aspectRatio(1 / 1.414, contentMode: .fit)
                .overlay(alignment: .bottomLeading) { CoverView(record: record, library: library) }
        }
    }

    private func buttons(_ actions: [BookAction]) -> some View {
        ForEach(actions) { action in
            Button(action.title, role: action.isDestructive ? .destructive : nil, action: action.perform)
        }
    }

    private var details: String {
        switch record.status {
        case .locked: return "Needs its password"
        case .unreadable: return "Can't be read"
        case .new, .ready:
            guard let count = record.pageCount else { return "Not opened yet" }
            if record.position.page > 0 { return "Page \((record.position.page + 1).formatted()) of \(count.formatted())" }
            return count == 1 ? "1 page" : "\(count.formatted()) pages"
        }
    }
}

private struct BookButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}
