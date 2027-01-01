import SwiftUI

/// Takes a document apart into new ones. The document itself stays as it is.
struct SplitView: View {
    let model: PagesModel
    let library: LibraryModel
    let title: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var isByRange = false
    @State private var count: Int
    @State private var ranges = ""
    private static let mostParts = 200

    init(model: PagesModel, library: LibraryModel, title: String) {
        self.model = model
        self.library = library
        self.title = title
        _count = State(initialValue: min(max(model.items.count / 2, 1), 10))
    }

    private var parts: [[Int]]? {
        isByRange ? PagePlan.parts(ranges, pageCount: model.items.count) : PagePlan.parts(every: count, pageCount: model.items.count)
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Split", close: "Cancel") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.md) {
                    Picker("How", selection: $isByRange) {
                        Text("Every few pages").tag(false)
                        Text("By page numbers").tag(true)
                    }
                    .pickerStyle(.segmented)
                    if isByRange {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("Pages of each document").labelStyle().accessibilityHidden(true)
                            TextField("Pages of each document", text: $ranges, prompt: Text("1-3, 4-\(max(model.items.count, 5))").foregroundStyle(AppColor.inkSoft))
                                .font(AppFont.display(26, relativeTo: .title2))
                                .foregroundStyle(AppColor.ink)
                                .keyboardType(.numbersAndPunctuation)
                                .autocorrectionDisabled()
                                .submitLabel(.done)
                                .frame(minHeight: minimumTarget)
                            Hairline()
                        }
                    } else {
                        Stepper(value: $count, in: 1...max(model.items.count - 1, 1)) {
                            Text(count == 1 ? "Every page" : "Every \(count) pages")
                                .font(AppFont.display(26, relativeTo: .title2).monospacedDigit())
                                .foregroundStyle(AppColor.ink)
                        }
                        .frame(minHeight: minimumTarget)
                    }
                    Text(outcome).font(AppFont.footnote).foregroundStyle(AppColor.inkSoft)
                }
                .padding(.horizontal, Spacing.screen)
                .padding(.top, Spacing.md)
            }
            .scrollDismissesKeyboard(.interactively)
            Button("Split") {
                split()
                dismiss()
            }
            .buttonStyle(.appPrimary)
            .disabled(parts.map { $0.isEmpty || $0.count > Self.mostParts } ?? true)
            .padding(.horizontal, Spacing.screen)
            .padding(.bottom, Spacing.sm)
        }
        .paperBackground()
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var outcome: String {
        guard let parts else { return ranges.isEmpty ? "Separate the documents with commas. This one has \(model.items.count) pages." : "That doesn't name pages between 1 and \(model.items.count)." }
        if parts.count > Self.mostParts { return "That would make \(parts.count) documents. At most \(Self.mostParts) at once." }
        return "Makes \(parts.count == 1 ? "1 new document" : "\(parts.count) new documents") in your library. This one stays as it is."
    }

    private func split() {
        guard let parts else { return }
        let items = model.items
        model.makeDocuments(parts.map { pages in
            (pages.map { items[$0] }, "\(title), \(pages.count == 1 ? "page" : "pages") \(PagePlan.description(of: pages))")
        }, in: library)
    }
}
