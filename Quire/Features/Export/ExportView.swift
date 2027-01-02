import SwiftUI

/// Name, size, Save.
struct ExportView: View {
    let library: LibraryModel
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var name = ""
    @State private var size: Int64?
    @State private var saving: SharedFile?
    @State private var shared: SharedFile?
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Export", close: "Cancel") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Name").labelStyle().accessibilityHidden(true)
                        TextField("Name", text: $name, axis: .vertical)
                            .font(AppFont.display(26, relativeTo: .title2))
                            .foregroundStyle(AppColor.ink)
                            .lineLimit(1...4)
                            .submitLabel(.done)
                            .accessibilityLabel("Name")
                            .frame(minHeight: minimumTarget)
                            .onChange(of: name) { _, text in
                                if text.contains(where: \.isNewline) { name = text.filter { !$0.isNewline } }
                            }
                    }
                    .padding(.bottom, Spacing.xs)
                    Hairline()
                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        Text("Size").labelStyle()
                        Text(details).font(AppFont.body).foregroundStyle(AppColor.ink)
                    }
                    .padding(.vertical, Spacing.md)
                    .accessibilityElement(children: .combine)
                    if LCRuntime.isFilePickerUnfixed {
                        FilePickerHint(problem: "If nothing happens when you save")
                    }
                    if let problem {
                        Text(problem).font(AppFont.footnote).foregroundStyle(AppColor.accent)
                    }
                }
                .padding(.horizontal, Spacing.screen)
                .padding(.top, Spacing.md)
            }
            VStack(spacing: 0) {
                Button("Save") { Task { saving = await file() } }
                    .buttonStyle(.appPrimary)
                    .accessibilityHint("Chooses a folder in Files")
                Button("Share") { Task { shared = await file() } }
                    .buttonStyle(.word)
            }
            .padding(.horizontal, Spacing.screen)
            .padding(.bottom, Spacing.xs)
        }
        .paperBackground()
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
        .task {
            guard size == nil, let record = library.record(id) else { return }
            name = record.title
            size = library.store.workingSize(of: record)
            // Said before the file goes anywhere.
            if let copy = try? library.store.copy(of: record), await Task.detached(operation: { MarkDraftStore(copy: copy).hasLeftover }).value {
                problem = "Some marks couldn't be stored, so they are missing in this file."
            } else if let copy = try? library.store.copy(of: record), await Task.detached(operation: { FormDraftStore(copy: copy).hasLeftover }).value {
                problem = FillWords.incomplete
            }
        }
        .sheet(item: $saving) { file in
            SaveSheet(url: file.url) { saved in
                saving = nil
                if saved {
                    Haptics.success()
                    dismiss()
                }
            }
            .ignoresSafeArea()
        }
        .sheet(item: $shared) { ShareSheet(url: $0.url).presentationDetents([.medium, .large]) }
    }

    private var details: String {
        let pages = library.record(id)?.pageCount.map { $0 == 1 ? ", 1 page" : ", \($0) pages" } ?? ""
        return (size?.formatted(.byteCount(style: .file)) ?? "") + pages
    }

    private func file() async -> SharedFile? {
        let file = await library.exportCopy(of: id, named: name)
        problem = file == nil ? library.message ?? "The file couldn't be prepared." : file?.note
        if file == nil { library.message = nil }
        return file
    }
}
