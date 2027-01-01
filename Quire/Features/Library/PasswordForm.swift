import SwiftUI

/// The password, the one thing to do with it, and what came of it. For locked and for restricted files.
struct PasswordForm: View {
    let unlocking: Unlocking
    let prompt: String
    var allowsEmpty = false
    /// Starts an attempt. Runs on the main actor and hands the password on to `Unlocking`.
    let onUnlock: (PasswordBuffer) -> Void
    @State private var input = PasswordInput()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        let isLow = verticalSizeClass == .compact
        let layout = isLow ? AnyLayout(HStackLayout(spacing: Spacing.lg)) : AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.md))
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let problem = unlocking.problem {
                Text(problem)
                    .font(AppFont.callout)
                    .foregroundStyle(AppColor.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            layout {
                field
                action.frame(maxWidth: isLow ? 220 : .infinity)
            }
        }
        // The field and the button have to fit above the keyboard. The words above them scroll and have every size.
        .dynamicTypeSize(...(isLow ? DynamicTypeSize.accessibility1 : .accessibility2))
        .padding(.horizontal, Spacing.screen)
        .padding(.vertical, Spacing.xs)
        .onChange(of: unlocking.phase) { old, new in phaseChanged(from: old, to: new) }
        .onChange(of: scenePhase) { _, phase in
            // The system photographs the screen on the way out.
            if phase != .active { input.show(false) }
            if phase == .background { input.clear() }
        }
        .onDisappear { input.clear() }
        #if targetEnvironment(simulator)
        .task {
            if UserDefaults.standard.bool(forKey: "typing") { input.focus() }
            guard let word = UserDefaults.standard.string(forKey: "password") else { return }
            onUnlock(PasswordBuffer(word))
        }
        #endif
    }

    private var field: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .leading) {
                HStack(spacing: Spacing.sm) {
                    PasswordField(input: input, prompt: prompt, allowsEmpty: allowsEmpty, isLocked: unlocking.isChecking, onSubmit: unlock)
                    Button(input.isShown ? "Hide" : "Show") { input.show(!input.isShown) }
                        .buttonStyle(.word(size: 15, color: AppColor.inkSoft))
                        .fixedSize()
                        .disabled(input.isEmpty)
                        .accessibilityLabel(input.isShown ? "Hide password" : "Show password")
                }
                // Kept in place, so the keyboard doesn't leave and return around a wrong password.
                .opacity(unlocking.isChecking ? 0 : 1)
                .allowsHitTesting(!unlocking.isChecking)
                .accessibilityHidden(unlocking.isChecking)
                if unlocking.isChecking {
                    Text(unlocking.progressText)
                        .font(AppFont.body)
                        .monospacedDigit()
                        .foregroundStyle(AppColor.ink)
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            .frame(minHeight: minimumTarget)
            Hairline()
                .overlay(alignment: .leading) {
                    AppColor.accent
                        .scaleEffect(x: unlocking.fraction, anchor: .leading)
                        .appAnimation(value: unlocking.fraction)
                        .accessibilityHidden(true)
                }
        }
    }

    @ViewBuilder
    private var action: some View {
        if unlocking.isChecking {
            Button("Cancel") { unlocking.cancel() }
                .buttonStyle(.appSecondary)
        } else {
            Button("Unlock", action: unlock)
                .buttonStyle(.appPrimary)
                .disabled(!canUnlock)
        }
    }

    private var canUnlock: Bool { allowsEmpty || !input.isEmpty }

    private func unlock() {
        guard canUnlock, !unlocking.isChecking else { return }
        onUnlock(input.take())
    }

    private func phaseChanged(from old: Unlocking.Phase, to new: Unlocking.Phase) {
        switch new {
        case .asking:
            guard let problem = unlocking.problem else { return }
            Haptics.error()
            input.focus()
            // After the focus, whose own announcement would cut this one short.
            Task {
                try? await Task.sleep(for: .milliseconds(600))
                UIAccessibility.post(notification: .announcement, argument: problem)
            }
        case .checking(let done, _):
            if case .asking = old { UIAccessibility.post(notification: .announcement, argument: "Unlocking") }
            // Pages are checked only once the password was right, so the keyboard has done its work.
            if done > 0 { input.resign() }
        case .unlocked: break
        }
    }
}

/// A way out at the top, words that scroll, and below them the controls, which stay above the keyboard.
struct UnlockPage<Words: View, Controls: View>: View {
    let close: String
    let onClose: () -> Void
    @ViewBuilder var words: Words
    @ViewBuilder var controls: Controls

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(close, action: onClose)
                .buttonStyle(.word)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .padding(.horizontal, Spacing.screen)
                .frame(minHeight: ReaderMetrics.topBar)
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.md) { words }
                    .font(AppFont.body)
                    .foregroundStyle(AppColor.ink)
                    .padding(.horizontal, Spacing.screen)
                    .padding(.vertical, Spacing.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            controls
        }
        .paperBackground()
    }
}

/// What to know about the unlocked copy, before going on.
struct UnlockedWords: View {
    let title: String
    let warnings: UnlockReceipt.Warnings

    var body: some View {
        Text("Unlocked")
            .displayStyle(40)
            .accessibilityAddTraits(.isHeader)
            .onAppear {
                Haptics.success()
                UIAccessibility.post(notification: .screenChanged, argument: nil)
            }
        Text(title).font(AppFont.headline)
        Text("You now work on an unlocked copy.")
        ForEach(warnings.sentences, id: \.self) { sentence in
            Hairline()
            Text(sentence)
        }
    }
}
