import SwiftUI

/// Takes the reader's place when a document can't be shown. The file is safe, and the user decides what happens to it.
struct BlockedDocumentView: View {
    let library: LibraryModel
    let record: DocumentRecord
    @State private var unlocking = Unlocking()
    @State private var file: LockedFile?
    @State private var shared: SharedFile?
    @State private var isDeleting = false

    /// Once unlocked, a document counts as new until it is opened.
    private var isLocked: Bool { record.status != .unreadable }

    /// Why it can't be shown, and no password would change that.
    private var obstacle: String? {
        if let obstacle = file?.obstacle { return obstacle }
        return isLocked ? nil : record.problem ?? "The file is damaged or incomplete."
    }

    var body: some View {
        UnlockPage(close: "Library") {
            library.closeReader()
        } words: {
            if let warnings = unlocking.warnings, !warnings.isEmpty {
                UnlockedWords(title: record.title, warnings: warnings)
            } else {
                explanation
            }
        } controls: {
            if let warnings = unlocking.warnings {
                // Without a warning the document opens by itself.
                if !warnings.isEmpty {
                    Button("Open the document") { open() }
                        .buttonStyle(.appPrimary)
                        .padding(.horizontal, Spacing.screen)
                        .padding(.vertical, Spacing.xs)
                }
            } else if file != nil, obstacle == nil {
                PasswordForm(unlocking: unlocking, prompt: "Password") { password in
                    unlocking.start(password) { try await library.unlock(record.id, password: $0, progress: $1) }
                }
            } else if file != nil {
                Button("Share the file") { share() }
                    .buttonStyle(.appPrimary)
                    .padding(.horizontal, Spacing.screen)
                    .padding(.vertical, Spacing.xs)
            }
        }
        .accessibilityAction(.escape) { library.closeReader() }
        .task { file = await library.lockedFile(record.id) }
        .onChange(of: unlocking.warnings) { _, warnings in
            if warnings == [] { open() }
        }
        .onDisappear { unlocking.cancel() }
        .sheet(item: $shared) { ShareSheet(url: $0.url).presentationDetents([.medium, .large]) }
        .alert("Delete “\(record.title)”?", isPresented: $isDeleting) {
            Button("Delete", role: .destructive) { library.delete(record.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It stays in Recently deleted for 30 days.")
        }
    }

    @ViewBuilder
    private var explanation: some View {
        Text(heading)
            .displayStyle(40)
            .accessibilityAddTraits(.isHeader)
        Text(record.title).font(AppFont.headline)
        if let obstacle {
            Text(obstacle)
            Text("The file is kept exactly as it arrived. You can share it to another app, or delete it.")
                .foregroundStyle(AppColor.inkSoft)
        } else {
            Text("Enter its password to work on an unlocked copy.")
            Text("The original stays locked, and the password isn't stored.")
                .foregroundStyle(AppColor.inkSoft)
        }
        HStack(spacing: Spacing.lg) {
            if obstacle == nil {
                Button("Share") { share() }.accessibilityLabel("Share the locked file")
            } else {
                Button("Try again") { open() }
            }
            Button("Delete") { isDeleting = true }
        }
        .buttonStyle(.word(size: 15, color: AppColor.inkSoft))
        .disabled(unlocking.isChecking)
    }

    private var heading: String {
        if !isLocked, file?.protection?.state != .unsupported { return "This document can't be read" }
        return obstacle == nil ? "This document is locked" : "This document can't be unlocked"
    }

    private func open() {
        Task { await library.open(record.id) }
    }

    private func share() {
        Task { shared = await library.exportCopy(of: record.id, named: record.title).map(SharedFile.init) }
    }
}
