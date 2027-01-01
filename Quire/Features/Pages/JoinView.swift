import SwiftUI

/// Puts documents from the library together into a new one. The documents themselves stay as they are.
struct JoinView: View {
    let library: LibraryModel
    let first: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: [UUID]
    @State private var isAlternating = false
    @State private var isReversed = true
    @State private var work: PagesModel.Work?
    @State private var task: Task<Void, Never>?
    @State private var problem: String?

    init(library: LibraryModel, first: UUID) {
        self.library = library
        self.first = first
        _chosen = State(initialValue: [first])
    }

    private var documents: [DocumentRecord] { library.shelf.filter { $0.status == .ready || $0.status == .new } }
    /// Alternating only makes sense for two stacks.
    private var canAlternate: Bool { chosen.count == 2 }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Join", close: "Cancel") {
                task?.cancel()
                dismiss()
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    Text("Tap the documents in the order you want them.")
                        .font(AppFont.subheadline)
                        .foregroundStyle(AppColor.inkSoft)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, Spacing.xs)
                    ForEach(documents) { record in
                        Button { toggle(record.id) } label: { row(record) }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, Spacing.screen)
            }
            .disabled(work != nil)
            footer
        }
        .paperBackground()
        // The list needs the room more than the words do.
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(work != nil)
        .onDisappear { task?.cancel() }
        #if targetEnvironment(simulator)
        .onAppear { if ScreenshotScenario.current == "join", let other = documents.first(where: { $0.id != first }) { chosen = [first, other.id] } }
        #endif
    }

    private var footer: some View {
        VStack(spacing: Spacing.xs) {
            Hairline()
            if canAlternate {
                Toggle("Alternate their pages", isOn: $isAlternating)
                    .accessibilityHint("For two stacks from a scanner that reads one side")
                if isAlternating {
                    Toggle("The second one is in reverse", isOn: $isReversed)
                    Text("For paper printed on both sides and scanned one side at a time.")
                        .font(AppFont.footnote)
                        .foregroundStyle(AppColor.inkSoft)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let problem {
                Text(problem).font(AppFont.footnote).foregroundStyle(AppColor.accent).frame(maxWidth: .infinity, alignment: .leading)
            }
            Button(work?.text ?? "Join") { join() }
                .buttonStyle(.appPrimary)
                .monospacedDigit()
                .disabled(chosen.count < 2 || work != nil)
                .padding(.vertical, Spacing.xs)
        }
        .font(AppFont.body)
        .foregroundStyle(AppColor.ink)
        .tint(AppColor.accent)
        .padding(.horizontal, Spacing.screen)
        .appAnimation(value: canAlternate)
        .appAnimation(value: isAlternating)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private func row(_ record: DocumentRecord) -> some View {
        let place = chosen.firstIndex(of: record.id)
        return HStack(spacing: Spacing.sm) {
            Text(place.map { "\($0 + 1)" } ?? "")
                .font(AppFont.ui(13, weight: .semibold, relativeTo: .footnote).monospacedDigit())
                .foregroundStyle(AppColor.onButton)
                .frame(minWidth: 26, minHeight: 26)
                .background {
                    let shape = RoundedRectangle(cornerRadius: Radius.sm, style: .continuous)
                    if place == nil { shape.strokeBorder(AppColor.hairline, lineWidth: 1) } else { shape.fill(AppColor.button) }
                }
                .accessibilityHidden(true)
            ListRow(title: record.title, detail: record.pageCount.map { $0 == 1 ? "1 page" : "\($0.formatted()) pages" })
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(place.map { "Number \($0 + 1)" } ?? "Not chosen")
        .accessibilityAddTraits(place == nil ? [] : .isSelected)
    }

    private func toggle(_ id: UUID) {
        problem = nil
        if let index = chosen.firstIndex(of: id) { chosen.remove(at: index) } else { chosen.append(id) }
        Haptics.selection()
    }

    private func join() {
        let records = chosen.compactMap(library.record)
        guard records.count > 1 else { return }
        problem = nil
        work = .init(title: "Checking page")
        task = Task {
            do {
                let (made, message) = try await library.join(records, alternating: canAlternate && isAlternating, isSecondReversed: isReversed) { done, count in
                    guard work != nil else { return }
                    work?.done = done
                    work?.count = count
                }
                Haptics.success()
                if !message.isEmpty { library.notice = message }
                dismiss()
                UIAccessibility.post(notification: .announcement, argument: "“\(made.title)” is in your library.")
            } catch is CancellationError {
            } catch {
                let culprit = (error as? PagesError)?.source.flatMap { records.indices.contains($0) ? records[$0].title : nil }
                problem = (culprit.map { "“\($0)”: " } ?? "") + error.localizedDescription
                Haptics.error()
            }
            work = nil
        }
    }
}

extension LibraryModel {
    /// A new document with all pages of these, one after the other or by turns, and what there is to tell about it.
    func join(
        _ records: [DocumentRecord], alternating: Bool, isSecondReversed: Bool, progress: @escaping Progress
    ) async throws -> (DocumentRecord, String) {
        var files: [URL] = [], counts: [Int] = [], notes: [String] = []
        for (index, record) in records.enumerated() {
            do {
                let (count, note) = try await withAllMarks(of: record) { try await PageWriter.permissions(of: $0.working).pageCount }
                counts.append(count)
                if let note { notes.append(note) }
            } catch let error as PagesError {
                throw error.moved(to: index)
            }
            files.append(try store.copy(of: record).working)
        }
        let origins: [PageItem.Origin] = alternating && counts.count == 2
            ? PagePlan.interleaved(fronts: counts[0], backs: counts[1], areBacksReversed: isSecondReversed)
            : counts.enumerated().flatMap { source, count in (0..<count).map { .page(source: source, number: $0) } }
        let others = records.count - 1
        let title = records[0].title + (others == 1 ? " and \(records[1].title)" : " and \(others) more")
        let (made, receipt) = try await makeDocument(origins.enumerated().map { PageItem(id: $0, origin: $1) }, from: files, titled: title, progress: progress)
        return (made, ([receipt.message] + notes).filter { !$0.isEmpty }.joined(separator: " "))
    }
}

private extension PagesError {
    func moved(to source: Int) -> PagesError {
        switch self {
        case .needsPassword(_, let message): return .needsPassword(source: source, message)
        case .notAllowed(_, let message): return .notAllowed(source: source, message)
        case .damaged(_, let message): return .damaged(source: source, message)
        default: return self
        }
    }
}
