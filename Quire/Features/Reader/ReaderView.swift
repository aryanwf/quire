import SwiftUI
import UniformTypeIdentifiers

/// The one plain screen: open a PDF, read it, export it.
struct ReaderView: View {
    @Bindable var model: ReaderModel
    @Binding var isSettingsPresented: Bool
    @State private var isPickerPresented = false

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .top, spacing: 0) { UpdateNotices() }
                .paperBackground()
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Settings") { isSettingsPresented = true }
                    }
                    if let loaded = model.loaded {
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            Button("Open") { isPickerPresented = true }
                            ShareLink("Export", item: loaded.copy.working)
                                .labelStyle(.titleOnly)
                        }
                    }
                }
        }
        .fileImporter(isPresented: $isPickerPresented, allowedContentTypes: [.pdf]) { result in
            switch result {
            case .success(let url): Task { await model.open(url) }
            case .failure(let error): model.errorMessage = error.localizedDescription
            }
        }
        .alert("Couldn't open the file", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    @ViewBuilder
    private var content: some View {
        if let loaded = model.loaded {
            PageList(title: loaded.copy.fileName, document: loaded.document)
                .id(loaded.copy.id)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if loaded.document.textEditor == nil { EditingUnavailableNote() }
                }
        } else if model.isOpening {
            ProgressView("Opening…")
        } else {
            EmptyReader { isPickerPresented = true }
        }
    }
}

private struct EmptyReader: View {
    let onOpen: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.lg) {
                Text("Open a PDF")
                    .displayStyle(44)
                    .accessibilityAddTraits(.isHeader)
                Text("\(AppInfo.name) works on its own copy. The file you pick is never changed.")
                    .font(AppFont.body)
                    .foregroundStyle(AppColor.inkSoft)
                Button("Open", action: onOpen)
                    .buttonStyle(.appPrimary)
            }
            .padding(.horizontal, Spacing.screen)
            .padding(.top, Spacing.xxl)
        }
    }
}

private struct EditingUnavailableNote: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Editing isn't available yet")
                .font(AppFont.ui(15, weight: .semibold, relativeTo: .subheadline))
                .foregroundStyle(AppColor.ink)
            Text("This version can only show and export the file.")
                .font(AppFont.footnote)
                .foregroundStyle(AppColor.inkSoft)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.screen)
        .padding(.vertical, Spacing.sm)
        .background(AppColor.paper)
        .overlay(alignment: .top) { AppColor.hairline.frame(height: 1) }
        .accessibilityElement(children: .combine)
    }
}

private struct PageList: View {
    let title: String
    let document: any OpenDocument

    var body: some View {
        ScrollView {
            LazyVStack(spacing: Spacing.md) {
                Text(title)
                    .labelStyle()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                ForEach(document.pageSizes.indices, id: \.self) { index in
                    PageView(document: document, index: index)
                }
            }
            .padding(Spacing.md)
        }
    }
}

private struct PageView: View {
    let document: any OpenDocument
    let index: Int

    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        let size = document.pageSizes[index]
        GeometryReader { proxy in
            ZStack {
                Color.white
                if let image {
                    Image(decorative: image, scale: displayScale).resizable()
                } else if failed {
                    Text("This page couldn't be drawn.")
                        .font(AppFont.footnote)
                        .foregroundStyle(.black)
                }
            }
            .task(id: proxy.size.width) {
                let width = Int((proxy.size.width * displayScale).rounded())
                guard width > 0 else { return }
                do {
                    let rendered = try await document.renderPage(index, pixelWidth: width)
                    if !Task.isCancelled { image = rendered }
                } catch {
                    failed = !Task.isCancelled && image == nil
                }
            }
            .onDisappear { image = nil }
        }
        .aspectRatio(size.width / size.height, contentMode: .fit)
        .overlay { Rectangle().strokeBorder(AppColor.hairline, lineWidth: 1) }
        .accessibilityElement()
        .accessibilityLabel("Page \(index + 1) of \(document.pageSizes.count)")
    }
}
