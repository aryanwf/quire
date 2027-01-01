import SwiftUI
import UIKit

/// Settings › Updates: version, last check, "Check for updates", auto-check, the GitHub token (Keychain),
/// LiveContainer status and the update log.
struct UpdateSettingsSection: View {
    @State private var tokenDraft = ""
    @State private var isEditingToken = false
    @State private var isTesting = false
    @State private var tokenMessage: String?
    @State private var tokenMessageIsError = false
    @State private var isUpdateSheetPresented = false
    @FocusState private var tokenFieldFocused: Bool

    var body: some View {
        let updater = UpdateManager.shared

        Section {
            ValueRow("Current version", LocalVersion.display)
            ValueRow("Last successful check", updater.lastCheckText)
            statusRow(updater)

            if let running = updater.runningNotes, running.hasNotes {
                NavigationLink {
                    WhatsNewView(title: "\(AppInfo.name) \(running.display)", markdown: running.notes)
                        .navigationBarTitleDisplayMode(.inline)
                } label: {
                    Text("What's new in \(running.version)")
                }
            }

            if updater.isUpdateAvailable, let manifest = updater.manifest {
                Button {
                    Haptics.selection()
                    isUpdateSheetPresented = true
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Update to \(manifest.displayVersion)")
                                .foregroundStyle(AppColor.accent)
                            if let preview = manifest.notesPreview {
                                Text(preview)
                                    .font(AppFont.footnote)
                                    .foregroundStyle(AppColor.inkSoft)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        Text(manifest.sizeText)
                            .font(AppFont.footnote)
                            .foregroundStyle(AppColor.inkSoft)
                    }
                }
            } else if updater.installState == .installed {
                Button {
                    isUpdateSheetPresented = true
                } label: {
                    Text("Installed. Restart LiveContainer to finish.")
                        .foregroundStyle(AppColor.accent)
                }
            }

            Button {
                Task { await updater.checkForUpdates(userInitiated: true) }
            } label: {
                HStack {
                    Text("Check for updates")
                    Spacer()
                    if updater.isChecking {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(updater.isChecking || updater.installState.isRunning)

            Toggle("Check automatically", isOn: Binding(
                get: { updater.autoCheckEnabled },
                set: { updater.setAutoCheck($0) }
            ))
        } header: {
            SettingsHead("This version")
        } footer: {
            Text(UpdateConfig.feed.isPublic
                ? "\(AppInfo.name) checks \(UpdateConfig.feed.slug) at launch, at most every \(Int(UpdateConfig.autoCheckInterval / 3600)) hours. No account needed."
                : "\(AppInfo.name) checks \(UpdateConfig.feed.slug) at launch, at most every \(Int(UpdateConfig.autoCheckInterval / 3600)) hours. That repository is still private, so checks only work with a GitHub token that can read it.")
            .foregroundStyle(AppColor.inkSoft)
        }
        .sheet(isPresented: $isUpdateSheetPresented, onDismiss: { updater.sheetDidDismiss() }) {
            UpdateSheet()
        }

        Section {
            tokenRows(updater)
        } header: {
            SettingsHead("GitHub token")
        } footer: {
            Text(UpdateConfig.feed.isPublic
                ? "Not needed. A token only sends checks through the GitHub API, which has a higher rate limit. It's kept in the Keychain and only sent to api.github.com. Inside LiveContainer, other apps may be able to read it."
                : "Create a fine-grained token for \(UpdateConfig.feed.slug) only, with read-only access to Contents. It's kept in the Keychain and only sent to api.github.com. Inside LiveContainer, other apps may be able to read it.")
            .foregroundStyle(AppColor.inkSoft)
        }

        Section {
            ValueRow("LiveContainer", updater.environment.status.title)
            if updater.environment.status != .notDetected {
                ValueRow("App folder", updater.environment.location == .sharedApps ? "Shared" : (updater.environment.location == .privateApps ? "Private" : "Unknown"))
            }
            NavigationLink("Update log") { UpdateLogView() }
        } header: {
            SettingsHead("Installing")
        } footer: {
            Text(environmentFooter(updater.environment.status))
            .foregroundStyle(AppColor.inkSoft)
        }
    }

    // MARK: Rows

    private func statusRow(_ updater: UpdateManager) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(updater.statusText)
            if case .failed(let error) = updater.checkStatus {
                Text(error.message)
                    .font(AppFont.footnote)
                    .foregroundStyle(AppColor.inkSoft)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func tokenRows(_ updater: UpdateManager) -> some View {
        if updater.hasToken && !isEditingToken {
            ValueRow("Token", updater.maskedToken ?? "Saved")
            Button {
                Task { await runTest(updater) }
            } label: {
                HStack {
                    Text("Test connection")
                    Spacer()
                    if isTesting { ProgressView().controlSize(.small) }
                }
            }
            .disabled(isTesting)
            Button("Replace token") {
                tokenDraft = ""
                tokenMessage = nil
                isEditingToken = true
                tokenFieldFocused = true
            }
            Button("Remove token", role: .destructive) {
                updater.clearToken()
                tokenMessage = nil
                Haptics.warning()
            }
        } else if !isEditingToken {
            ValueRow("Token", UpdateConfig.feed.isPublic ? "None (not needed)" : "None")
            Button("Add a token") {
                tokenDraft = ""
                tokenMessage = nil
                isEditingToken = true
                tokenFieldFocused = true
            }
            if let url = UpdateConfig.tokenCreationURL {
                Link("Create a token on GitHub", destination: url)
            }
        } else {
            SecureField("github_pat_…", text: $tokenDraft)
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($tokenFieldFocused)
                .submitLabel(.done)
                .onSubmit { Task { await saveAndTest(updater) } }
            Button {
                Task { await saveAndTest(updater) }
            } label: {
                HStack {
                    Text("Save and test")
                    Spacer()
                    if isTesting { ProgressView().controlSize(.small) }
                }
            }
            .disabled(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isTesting)
            if UIPasteboard.general.hasStrings {
                Button("Paste from clipboard") {
                    if let value = UIPasteboard.general.string {
                        tokenDraft = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
            Button("Cancel") {
                isEditingToken = false
                tokenDraft = ""
                tokenFieldFocused = false
            }
        }
        if let tokenMessage {
            Text(tokenMessage)
                .font(AppFont.footnote)
                .foregroundStyle(tokenMessageIsError ? AppColor.accent : AppColor.inkSoft)
        }
    }

    // MARK: Actions

    private func saveAndTest(_ updater: UpdateManager) async {
        let draft = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty else { return }
        if let error = updater.saveToken(draft) {
            tokenMessage = error
            tokenMessageIsError = true
            Haptics.error()
            return
        }
        tokenDraft = ""
        isEditingToken = false
        tokenFieldFocused = false
        await runTest(updater)
    }

    private func runTest(_ updater: UpdateManager) async {
        isTesting = true
        let (ok, message) = await updater.testConnection()
        isTesting = false
        tokenMessage = message
        tokenMessageIsError = !ok
        if ok { Haptics.success() } else { Haptics.error() }
    }

    private func environmentFooter(_ status: LiveContainerStatus) -> String {
        switch status {
        case .detected:
            return "Updates install in place. LiveContainer re-signs \(AppInfo.name) the next time you open it from its app list."
        case .multitask:
            return "\(AppInfo.name) is in a multitask window. Open it full screen from LiveContainer to install updates."
        case .notDetected:
            return "\(AppInfo.name) isn't running inside LiveContainer, so updates can be found but not installed in place."
        }
    }
}
