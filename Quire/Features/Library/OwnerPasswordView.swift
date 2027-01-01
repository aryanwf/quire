import SwiftUI

/// A sheet for a document that opens, but whose author forbids changes. The owner password lifts that.
///
/// Once the sheet is gone, the unlocked document is opened again at the same page, in a new `ReaderSession`. Then
/// `onUnlocked` is called, for example to go back to editing in `library.reader`.
struct OwnerPasswordView: View {
    let library: LibraryModel
    let id: UUID
    let onUnlocked: () -> Void
    @State private var unlocking = Unlocking()
    @State private var file: LockedFile?
    @Environment(\.dismiss) private var dismiss

    init(library: LibraryModel, id: UUID, onUnlocked: @escaping () -> Void = {}) {
        self.library = library
        self.id = id
        self.onUnlocked = onUnlocked
    }

    private var title: String { library.record(id)?.title ?? "" }

    var body: some View {
        UnlockPage(close: "Close") {
            dismiss()
        } words: {
            if let warnings = unlocking.warnings {
                UnlockedWords(title: title, warnings: warnings)
            } else {
                question
            }
        } controls: {
            if unlocking.warnings != nil {
                Button("Continue") { dismiss() }
                    .buttonStyle(.appPrimary)
                    .padding(.horizontal, Spacing.screen)
                    .padding(.vertical, Spacing.xs)
            } else if let file, file.obstacle == nil {
                PasswordForm(unlocking: unlocking, prompt: "Owner password", allowsEmpty: file.protection?.isOwnerPasswordEmpty == true) { password in
                    unlocking.start(password) { try await library.unlock(id, password: $0, progress: $1) }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(unlocking.isChecking)
        .task { file = await library.lockedFile(id) }
        .onChange(of: unlocking.warnings) { _, warnings in
            if warnings == [] { dismiss() }
        }
        .onDisappear {
            unlocking.cancel()
            Task {
                guard await unlocking.isUnlockedInTheEnd(), library.reader?.id == id else { return }
                await library.open(id)
                onUnlocked()
            }
        }
    }

    @ViewBuilder
    private var question: some View {
        Text("Changes aren't allowed")
            .displayStyle(40)
            .accessibilityAddTraits(.isHeader)
        Text(title).font(AppFont.headline)
        if let file {
            if let obstacle = file.obstacle {
                Text(obstacle)
            } else {
                Text("The author of this document forbids changes." + (file.protection?.otherRestrictions.map { " " + $0 } ?? ""))
                if file.protection?.isOwnerPasswordEmpty == true {
                    Text("It was restricted without a password, so you can leave the field empty.")
                } else {
                    Text("Its owner password lifts that. A password that only opens the document isn't enough.")
                }
                ForEach(file.protection?.knownWarnings ?? [], id: \.self) { Text($0) }
                Text("The original stays as it is, and the password isn't stored.")
                    .foregroundStyle(AppColor.inkSoft)
            }
        }
    }
}
