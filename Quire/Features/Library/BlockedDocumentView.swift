import SwiftUI

/// Takes the reader's place when a document can't be shown. The file is safe, and the user decides what happens to it.
struct BlockedDocumentView: View {
    let library: LibraryModel
    let record: DocumentRecord
    @State private var shared: SharedFile?
    @State private var isDeleting = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var isLocked: Bool { record.status == .locked }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button("Library") { library.closeReader() }
                .buttonStyle(.word)
                .padding(.horizontal, Spacing.screen)
                .frame(minHeight: ReaderMetrics.topBar)
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.md) {
                    Text(isLocked ? "This document is locked" : "This document can't be read")
                        .displayStyle(40)
                        .accessibilityAddTraits(.isHeader)
                    Text(record.title)
                        .font(AppFont.headline)
                        .foregroundStyle(AppColor.ink)
                    if isLocked {
                        LockedNote(library: library, id: record.id)
                    } else {
                        Text(record.problem ?? "The file is damaged or incomplete.")
                            .font(AppFont.body)
                            .foregroundStyle(AppColor.ink)
                    }
                    Text("The file is kept exactly as it arrived. You can share it to another app, or delete it.")
                        .font(AppFont.body)
                        .foregroundStyle(AppColor.inkSoft)
                    // Large text needs the whole screen, so the buttons scroll with it.
                    if typeSize.isAccessibilitySize { buttons }
                }
                .padding(.horizontal, Spacing.screen)
                .padding(.top, Spacing.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !typeSize.isAccessibilitySize { buttons.padding(.horizontal, Spacing.screen) }
        }
        .paperBackground()
        .accessibilityAction(.escape) { library.closeReader() }
        .sheet(item: $shared) { ShareSheet(url: $0.url).presentationDetents([.medium, .large]) }
        .alert("Delete “\(record.title)”?", isPresented: $isDeleting) {
            Button("Delete", role: .destructive) { library.delete(record.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It stays in Recently deleted for 30 days.")
        }
    }

    private var buttons: some View {
        VStack(spacing: 0) {
            Button("Share the file") {
                Task { shared = await library.exportCopy(of: record.id, named: record.title).map(SharedFile.init) }
            }
            .buttonStyle(.appPrimary)
            HStack {
                Button("Try again") { Task { await library.open(record.id) } }
                Spacer()
                Button("Delete") { isDeleting = true }
            }
            .buttonStyle(.word)
        }
        .padding(.vertical, Spacing.xs)
    }
}

/// Plain for now: the password, and what came of it.
private struct LockedNote: View {
    let library: LibraryModel
    let id: UUID
    @State private var password = ""
    @State private var problem: String?
    @State private var isUnlocking = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text("Enter its password to work on an unlocked copy. The original stays locked, and the password isn't stored.")
                .font(AppFont.body)
                .foregroundStyle(AppColor.ink)
            SecureField("Password", text: $password)
                .font(AppFont.body)
                .textContentType(.password)
                .submitLabel(.go)
                .onSubmit(unlock)
                .frame(minHeight: minimumTarget)
            Hairline()
            if let problem {
                Text(problem).font(AppFont.callout).foregroundStyle(AppColor.accent)
            }
            Button(isUnlocking ? "Unlocking…" : "Unlock", action: unlock)
                .buttonStyle(.accentWord)
                .disabled(password.isEmpty || isUnlocking)
        }
        #if targetEnvironment(simulator)
        .task {
            guard let word = UserDefaults.standard.string(forKey: "password") else { return }
            password = word
            unlock()
        }
        #endif
    }

    private func unlock() {
        guard !password.isEmpty, !isUnlocking else { return }
        let buffer = PasswordBuffer(password)
        password = ""
        problem = nil
        isUnlocking = true
        Task {
            defer { isUnlocking = false }
            do {
                try await library.unlock(id, password: buffer)
            } catch {
                problem = error.localizedDescription
                UIAccessibility.post(notification: .announcement, argument: error.localizedDescription)
            }
        }
    }
}
