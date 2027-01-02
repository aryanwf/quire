import SwiftUI

enum ReaderMetrics {
    static let topBar: CGFloat = 52
    static let dock: CGFloat = 104
}

struct ReaderView: View {
    let session: ReaderSession
    let library: LibraryModel
    @State private var isContentsPresented = false
    @State private var isHistoryPresented = false
    @State private var isUnlockPresented = false
    @State private var isFontPickerPresented = false
    /// Where the bar above the keyboard begins, from the top of the screen.
    @State private var lineBarTop: CGFloat?
    @State private var dockHeight: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var title: String { library.record(session.id)?.title ?? "" }
    private var editing: LineEditing { session.editing }
    private var marking: Marking { session.marking }
    private var filling: Filling { session.filling }
    /// The keyboard is up, and takes the place of the controls.
    private var holdsKeyboard: Bool { editing.holdsKeyboard || marking.isWriting || filling.holdsKeyboard }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                PageCanvas(
                    session: session, insets: insets(proxy), coveredFrom: editing.holdsKeyboard || filling.holdsKeyboard ? lineBarTop : nil, isNight: session.isNight,
                    bookmarks: session.bookmarks, highlights: session.search.highlights
                )
                    .ignoresSafeArea()
                    .accessibilityHidden(session.mode == .pages || session.search.phase == .list)
                if session.mode == .pages {
                    PagesView(session: session, library: library, leave: leave, dockHeight: dockHeight)
                        .transition(.opacity)
                }
                if session.mode == .read {
                    PageTab(session: session)
                        .opacity(isPageTabVisible ? 1 : 0)
                        .allowsHitTesting(isPageTabVisible)
                        .accessibilityHidden(!isPageTabVisible)
                }
                if let callout = editing.callout {
                    CalloutView(callout: callout, insets: insets(proxy), isRestricted: editing.isRestricted, unlock: showUnlock) { editing.dismissCallout() }
                        .ignoresSafeArea()
                        .transition(.opacity)
                }
                if let callout = filling.callout {
                    CalloutView(callout: callout, insets: insets(proxy), isRestricted: filling.isRestricted, unlock: showUnlock) { filling.dismissCallout() }
                        .ignoresSafeArea()
                        .transition(.opacity)
                }
                if let note = marking.note {
                    NoteView(marking: marking, note: note, insets: insets(proxy))
                        .id(note.mark.id)
                        .ignoresSafeArea()
                        .transition(.opacity)
                }
                controls(width: proxy.size.width)
                if session.search.phase == .list {
                    ReaderSearchList(session: session)
                        .transition(.opacity)
                }
            }
        }
        .paperBackground()
        .statusBarHidden(!areControlsVisible || holdsKeyboard || editing.isComparing)
        .persistentSystemOverlays(areControlsVisible ? .automatic : .hidden)
        .accessibilityAction(.escape) { if editing.holdsKeyboard { editing.finish() } else if filling.holdsKeyboard { filling.finish() } else if marking.note != nil { marking.closeNote() } else { leave { session.close() } } }
        .task { await session.prepare() }
        .sheet(isPresented: $isContentsPresented) { ContentsView(session: session) }
        .sheet(isPresented: Binding(get: { session.isExportPresented }, set: { session.isExportPresented = $0 })) { ExportView(library: library, id: session.id) }
        .sheet(isPresented: $isHistoryPresented) {
            VersionHistoryView(copy: session.copy, currentPage: session.currentPage, isBusy: editing.isStoring) { version in
                isHistoryPresented = false
                editing.restore(version)
            }
        }
        .sheet(isPresented: $isUnlockPresented) {
            // The document is opened again. Whoever unlocks it wants to go on editing.
            OwnerPasswordView(library: library, id: session.id) { [library, mode = session.mode] in library.reader?.mode = mode == .pages ? .edit : mode }
        }
        .sheet(isPresented: $isFontPickerPresented, onDismiss: {
            editing.wantsKeyboard = true
            filling.wantsKeyboard = filling.holdsKeyboard
        }) {
            FilePicker(types: FilePicker.fonts) { url in
                if editing.holdsKeyboard { editing.importFont(copyAt: url) } else { filling.importFont(copyAt: url) }
            } onFinish: {
                isFontPickerPresented = false
            }
            .ignoresSafeArea()
        }
        .modifier(PicturePicker(marking: session.marking))
        .modifier(SigningHost(signing: session.signing))
        .onChange(of: scenePhase) { _, phase in
            // The app may not come back.
            if phase == .background { session.pages.store(in: library) }
        }
        .alert("Open this link?", isPresented: Binding(get: { session.pendingLink != nil }, set: { if !$0 { session.pendingLink = nil } }), presenting: session.pendingLink) { url in
            Button("Open") { UIApplication.shared.open(url) }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text("\(url.absoluteString)\n\nIt leads out of \(AppInfo.name).")
        }
        #if targetEnvironment(simulator)
        .onAppear {
            isContentsPresented = ScreenshotScenario.current == "contents"
            session.isExportPresented = ScreenshotScenario.current == "export"
            isHistoryPresented = ScreenshotScenario.current == "history"
        }
        #endif
    }

    /// Changes of the pages are stored before anything else happens.
    private func leave(_ go: @escaping () -> Void) {
        // An undo from Edit can be about to change the pages.
        guard !editing.isStoring else { return }
        session.afterUnfinishedLine { session.pages.store(in: library, then: go) }
    }

    /// The same for what needs all marks in the file.
    private func leaveWithMarks(_ go: @escaping () -> Void) {
        filling.storeFirst { marking.storeFirst { leave(go) } }
    }

    /// A question brings them back.
    private var areControlsVisible: Bool { session.areControlsVisible || session.mode != .read || marking.needsAttention || filling.needsAttention }

    private func showUnlock() {
        editing.dismissCallout()
        filling.dismissCallout()
        // Unlocking replaces the file.
        filling.storeFirst { isUnlockPresented = true }
    }

    private func insets(_ proxy: GeometryProxy) -> EdgeInsets {
        var insets = proxy.safeAreaInsets
        if !holdsKeyboard {
            insets.top += ReaderMetrics.topBar
            insets.bottom += ReaderMetrics.dock
        }
        return insets
    }
    private var isPageTabVisible: Bool { session.pageCount > 1 && (session.areControlsVisible || session.isScrolling) && session.search.phase == .closed && !holdsKeyboard }

    private func controls(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            if holdsKeyboard {
                EmptyView()
            } else if areControlsVisible {
                topBar.appTransition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer(minLength: 0)
            if let line = editing.session, editing.holdsKeyboard {
                LineBar(editing: editing, session: line) { isFontPickerPresented = true }
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { lineBarTop = $0 }
                    .appTransition(.opacity)
            } else if let open = filling.open {
                FieldBar(filling: filling, open: open) { isFontPickerPresented = true }
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { lineBarTop = $0 }
                    .appTransition(.opacity)
            } else if editing.isComparing {
                HStack {
                    Text("Before your edits").foregroundStyle(AppColor.ink)
                    Spacer()
                    Button("Back to now") { editing.compare(false) }
                        .buttonStyle(.word(size: 15, weight: .semibold, color: AppColor.accent))
                }
                .font(AppFont.ui(15, relativeTo: .subheadline))
                .padding(.horizontal, Spacing.md)
                .frame(maxWidth: 480, minHeight: 52)
                .floatingSurface(in: RoundedRectangle(cornerRadius: Radius.floating, style: .continuous), isSolid: true)
                .padding(.horizontal, Spacing.md)
                .padding(.bottom, Spacing.xxs)
                .appTransition(.opacity)
            } else if session.search.phase == .page, !marking.needsAttention, !filling.needsAttention {
                SearchHitBar(session: session)
                    .appTransition(.move(edge: .bottom).combined(with: .opacity))
            } else if areControlsVisible, !marking.isWriting {
                // On the narrowest phones the words need the room beside it.
                dock(margin: width < 390 ? Spacing.xs : Spacing.md)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        dockHeight = $0
                        session.signing.dockHeight = $0
                    }
                    .appTransition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private var topBar: some View {
        ViewThatFits(in: .horizontal) {
            if hasSteps {
                topWords
                // The largest type leaves no room for four words.
                topWords.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            } else {
                topWords
            }
        }
        .frame(maxWidth: .infinity, minHeight: ReaderMetrics.topBar)
        .background { AppColor.paper.ignoresSafeArea(edges: .top) }
        .overlay(alignment: .bottom) { Hairline() }
    }

    private var hasSteps: Bool {
        (session.mode == .read && filling.hasFilled) || ((session.mode == .mark || session.mode == .sign) && (marking.steps != HistorySteps() || filling.hasFilled))
    }

    private var topWords: some View {
        HStack(spacing: Spacing.sm) {
            Button("Library") { leave { session.close() } }
                .buttonStyle(.word)
                .accessibilityHint("Closes this document")
                .disabled(session.pages.isBusy || editing.isStoring)
            if hasSteps {
                HStack(spacing: Spacing.sm) {
                    Button("Undo") { marking.undo() }.disabled(!marking.steps.canUndo && !filling.hasWaiting)
                    Button("Redo") { marking.redo() }.disabled(!marking.steps.canRedo)
                }
                .buttonStyle(.word)
                .fixedSize()
                .frame(maxWidth: .infinity)
            } else if let hint = session.signing.hint, !session.signing.hintBelongsInDock(typeSize) {
                Text(hint)
                    .font(AppFont.ui(15, relativeTo: .subheadline))
                    .foregroundStyle(AppColor.inkSoft)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity)
            } else {
                Text(title)
                    .font(AppFont.display(20, relativeTo: .headline))
                    .foregroundStyle(AppColor.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)
            }
            Button("Export") { leaveWithMarks { [library] in library.reader?.isExportPresented = true } }
                .buttonStyle(.word)
                .disabled(session.pages.isBusy || editing.isStoring)
        }
        .padding(.horizontal, Spacing.screen)
    }

    private func dock(margin: CGFloat) -> some View {
        // On its side the phone is short, so everything goes in one row.
        let isShort = verticalSizeClass == .compact
        let layout = isShort ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return layout {
            // Fields wait for the marks, so a question about those comes first.
            if filling.needsAttention, marking.question == nil {
                FieldDock(filling: filling) { isFontPickerPresented = true }
                if !isShort { Hairline().padding(.horizontal, Spacing.md) }
            } else if session.mode == .sign {
                SignDock(signing: session.signing, unlock: showUnlock)
                if !isShort { Hairline().padding(.horizontal, Spacing.md) }
            } else if session.mode == .mark || marking.hasSentence {
                MarkDock(marking: marking, unlock: showUnlock)
                if !isShort { Hairline().padding(.horizontal, Spacing.md) }
            } else if session.mode == .read {
                ReaderTools(session: session, isContentsPresented: $isContentsPresented)
                if !isShort { Hairline().padding(.horizontal, Spacing.md) }
            } else if session.mode == .edit {
                EditDock(editing: editing, showHistory: { isHistoryPresented = true }, unlock: showUnlock)
                if !isShort { Hairline().padding(.horizontal, Spacing.md) }
            } else if session.mode == .pages {
                PagesDock(session: session, library: library, leave: leave)
                if !isShort { Hairline().padding(.horizontal, Spacing.md) }
            }
            HStack(spacing: 0) {
                ForEach(session.modes) { mode in
                    ModeButton(mode: mode, isSelected: session.mode == mode) {
                        guard mode != session.mode else { return }
                        // A selected page is the one to go on with.
                        let page = session.mode == .pages ? session.pages.selectedPlace : nil
                        let go: () -> Void = { [library] in
                            guard let reader = library.reader else { return }
                            withAppAnimation {
                                if let page { reader.go(to: page) }
                                reader.mode = mode
                            }
                        }
                        // The light table takes the pages from the file. The other modes go on while marks are stored, but lines
                        // and marks are made on a page that has its fields.
                        switch mode {
                        case .pages: leaveWithMarks(go)
                        case .read, .sign: leave(go)
                        case .edit, .mark: filling.storeFirst { leave(go) }
                        }
                    }
                }
            }
            // Five words have to fit beside each other on the narrowest phone.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Modes")
            .frame(maxWidth: isShort ? CGFloat(session.modes.count) * 78 : .infinity)
        }
        .frame(maxWidth: isShort ? 720 : 480)
        .floatingSurface()
        .padding(.horizontal, margin)
        .padding(.bottom, Spacing.xxs)
    }
}

private struct ModeButton: View {
    let mode: ReaderMode
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(mode.title)
                .font(AppFont.display(21, relativeTo: .body))
                .foregroundStyle(isSelected ? AppColor.ink : AppColor.inkSoft)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.bottom, 2)
                .overlay(alignment: .bottom) {
                    if isSelected { AppColor.accent.frame(height: 1.5) }
                }
                .frame(maxWidth: .infinity, minHeight: 50)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The tools of Read. Tools that this document can't support are left out.
private struct ReaderTools: View {
    let session: ReaderSession
    @Binding var isContentsPresented: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) { tools }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 0) { tools }
        }
        .padding(.horizontal, Spacing.xs)
    }

    @ViewBuilder
    private var tools: some View {
        tool("Contents") { isContentsPresented = true }
        if session.navigator != nil {
            tool("Search") { session.search.open() }
        }
        tool(session.isBookmarked ? "Bookmarked" : "Bookmark", isOn: session.isBookmarked) { session.toggleBookmark() }
            .accessibilityLabel("Bookmark")
            .accessibilityValue(session.isBookmarked ? "On" : "Off")
        tool("Night", isOn: session.isNight) { withAppAnimation { session.isNight.toggle() } }
            .accessibilityLabel("Night reading")
            .accessibilityValue(session.isNight ? "On" : "Off")
    }

    private func tool(_ title: String, isOn: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .lineLimit(1)
                .fixedSize()
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.word(size: 15, weight: isOn ? .semibold : .medium, color: isOn ? AppColor.accent : AppColor.ink))
    }
}

/// The page number at the right edge. It is also the way to travel: drag it, tap it, or swipe up and down in VoiceOver.
private struct PageTab: View {
    let session: ReaderSession
    @State private var isDragging = false
    @State private var isAsking = false
    @State private var draft = ""

    var body: some View {
        GeometryReader { proxy in
            let top = ReaderMetrics.topBar + Spacing.lg
            let length = max(1, proxy.size.height - top - ReaderMetrics.dock - Spacing.xl - minimumTarget)
            let fraction = CGFloat(session.currentPage) / CGFloat(max(session.pageCount - 1, 1))
            label
                .frame(maxWidth: .infinity, alignment: .trailing)
                .offset(y: top + length * fraction)
                .gesture(
                    DragGesture(minimumDistance: 4, coordinateSpace: .named("pages"))
                        .onChanged { value in
                            if !isDragging { withAppAnimation { isDragging = true } }
                            let place = (value.location.y - top - minimumTarget / 2) / length
                            session.scrub(to: Int((min(max(place, 0), 1) * CGFloat(session.pageCount - 1)).rounded()))
                        }
                        .onEnded { _ in
                            withAppAnimation { isDragging = false }
                            session.endScrubbing()
                        }
                )
        }
        .coordinateSpace(name: "pages")
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .alert("Go to page", isPresented: $isAsking) {
            TextField("1 to \(session.pageCount)", text: $draft)
                .keyboardType(.numberPad)
            Button("Go") {
                if let page = Int(draft.trimmingCharacters(in: .whitespaces)) { session.go(to: page - 1) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var label: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xxs) {
            Text("\(session.currentPage + 1)")
                .font(isDragging ? AppFont.display(44, relativeTo: .body) : AppFont.ui(15, weight: .semibold, relativeTo: .subheadline))
                .foregroundStyle(AppColor.ink)
            Text("of \(session.pageCount)")
                .font(AppFont.ui(13, relativeTo: .subheadline))
                .foregroundStyle(AppColor.inkSoft)
        }
        .monospacedDigit()
        .padding(.leading, Spacing.sm)
        .padding(.trailing, Spacing.sm)
        .frame(minHeight: isDragging ? 64 : 36)
        .floatingSurface(in: UnevenRoundedRectangle(topLeadingRadius: Radius.md, bottomLeadingRadius: Radius.md, style: .continuous), isSolid: true)
        .frame(minHeight: minimumTarget)
        .contentShape(Rectangle())
        .onTapGesture {
            draft = ""
            isAsking = true
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page")
        .accessibilityValue("\(session.currentPage + 1) of \(session.pageCount)")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Goes to a page by its number")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: session.go(to: session.currentPage + 1)
            case .decrement: session.go(to: session.currentPage - 1)
            @unknown default: break
            }
        }
        .accessibilityAction {
            draft = ""
            isAsking = true
        }
    }
}
