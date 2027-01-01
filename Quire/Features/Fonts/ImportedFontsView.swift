import SwiftUI

/// The user's own font files: a page in Settings, or a sheet with its own head.
struct ImportedFontsView: View {
    var isSheet = false
    @State private var isPickerPresented = false
    @State private var removing: FontFamily.File?
    /// What came of the last import.
    @State private var outcome: Outcome?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    private struct Outcome {
        let text: String
        let isProblem: Bool
    }

    private var fonts: FontImporter { .shared }

    var body: some View {
        if isSheet {
            VStack(spacing: 0) {
                SheetHeader(title: "Your fonts") { dismiss() }
                content
            }
            .paperBackground()
            .presentationDragIndicator(.visible)
        } else {
            content
                .paperBackground()
                .navigationTitle("Your fonts")
                .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if fonts.isLoaded {
                        if fonts.families.isEmpty { empty } else { list }
                    }
                }
                .padding(.horizontal, Spacing.screen)
                .padding(.bottom, Spacing.lg)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: Spacing.sm) {
                if let outcome {
                    Text(outcome.text)
                        .font(AppFont.callout)
                        .foregroundStyle(outcome.isProblem ? AppColor.accent : AppColor.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if LCRuntime.isFilePickerUnfixed {
                    FilePickerHint(problem: "If nothing happens when you choose a file")
                }
                Button(fonts.isImporting ? "Importing…" : "Import a font") { isPickerPresented = true }
                    .buttonStyle(.appPrimary)
                    .disabled(fonts.isImporting)
                    .accessibilityHint("Chooses a font file from Files")
            }
            // At the largest sizes the list needs the room more.
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            .padding(.horizontal, Spacing.screen)
            .padding(.vertical, Spacing.xs)
        }
        .appAnimation(value: fonts.families)
        .task { await fonts.load() }
        .sheet(isPresented: $isPickerPresented) {
            FilePicker(types: FilePicker.fonts) { url in
                take(url)
            } onFinish: {
                isPickerPresented = false
            }
            .ignoresSafeArea()
        }
        .alert(removing?.removalQuestion ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { file in
            Button("Remove", role: .destructive) { remove(file) }
            Button("Cancel", role: .cancel) {}
        } message: { file in
            Text(file.removalNote)
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text("None yet")
                .displayStyle(32)
                .accessibilityAddTraits(.isHeader)
            Group {
                Text("Most documents carry only the letters they already use. If you type another one, \(AppInfo.name) needs the full font to draw it. Import that font here, and your words are completed in it.")
                    .foregroundStyle(AppColor.ink)
                Text("Import complete font files (.ttf, .otf, .ttc or .otc) that you have the right to use. They stay on this iPhone.")
                    .foregroundStyle(AppColor.inkSoft)
            }
            .font(AppFont.body)
        }
        .padding(.top, Spacing.lg)
    }

    @ViewBuilder
    private var list: some View {
        Text("\(AppInfo.name) completes words in these fonts when a document lacks a letter. They stay on this iPhone. Import only complete fonts that you have the right to use.")
            .font(AppFont.body)
            .foregroundStyle(AppColor.inkSoft)
            .padding(.vertical, Spacing.md)
        ForEach(fonts.families) { family in
            Text(family.name)
                .font(AppFont.display(24, relativeTo: .title3))
                .foregroundStyle(AppColor.ink)
                .padding(.top, Spacing.md)
                .padding(.bottom, Spacing.xxs)
                .accessibilityAddTraits(.isHeader)
            ForEach(family.files) { file in
                row(file, in: family)
                Hairline()
            }
        }
    }

    private func row(_ file: FontFamily.File, in family: FontFamily) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: Spacing.md))
        return layout {
            Text(file.styles)
                .font(AppFont.body)
                .foregroundStyle(AppColor.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Remove") { removing = file }
                .buttonStyle(.word(size: 15, color: AppColor.inkSoft))
                .accessibilityLabel("Remove \(family.name) \(file.styles)")
        }
        .padding(.vertical, Spacing.xxs)
    }

    private func take(_ url: URL) {
        outcome = nil
        Task {
            switch await fonts.import(copyAt: url) {
            case .added(let faces, let note):
                let names = faces.map { "\($0.familyName) \($0.styleName)" }
                let list = names.count > 3 ? "\(names.count) fonts" : names.formatted(.list(type: .and))
                Haptics.success()
                say(["Added \(list).", note].compactMap { $0 }.joined(separator: " "), isProblem: false)
            case .failed(let reason):
                Haptics.error()
                say(reason, isProblem: true)
            }
        }
    }

    private func remove(_ file: FontFamily.File) {
        outcome = nil
        Task {
            if let problem = await fonts.remove(file) { say(problem, isProblem: true) }
        }
    }

    private func say(_ text: String, isProblem: Bool) {
        withAppAnimation { outcome = Outcome(text: text, isProblem: isProblem) }
        UIAccessibility.post(notification: .announcement, argument: text)
    }
}
