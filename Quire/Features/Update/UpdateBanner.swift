import SwiftUI

/// Floating "update available" card: version and a preview of the notes.
/// Tap to open the update sheet; swipe up or tap × to dismiss it for this build.
struct UpdateBanner: View {
    let manifest: UpdateManifest
    var onOpen: () -> Void
    var onDismiss: () -> Void

    @State private var dragOffset: CGFloat = 0

    var body: some View {
        HStack(alignment: .center, spacing: Spacing.sm) {
            ZStack {
                Circle().fill(AppColor.accent)
                Image(systemName: "arrow.down")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(AppColor.onAccent)
            }
            .frame(width: 38, height: 38)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("Update available")
                    .font(AppFont.label)
                    .foregroundStyle(AppColor.accent)
                Text("\(AppInfo.name) \(manifest.displayVersion)")
                    .font(AppFont.headline)
                    .foregroundStyle(AppColor.ink)
                if let preview = manifest.notesPreview {
                    Text(preview)
                        .font(AppFont.footnote)
                        .foregroundStyle(AppColor.inkSoft)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                Haptics.selection()
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(AppColor.inkSoft)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss update")
        }
        .padding(.vertical, Spacing.sm)
        .padding(.horizontal, Spacing.md)
        .panelBackground(cornerRadius: Radius.md)
        .contentShape(RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
        .offset(y: min(dragOffset, 0))
        .onTapGesture {
            Haptics.selection()
            onOpen()
        }
        .gesture(
            DragGesture(minimumDistance: 12)
                .onChanged { value in dragOffset = value.translation.height }
                .onEnded { value in
                    if value.translation.height < -40 {
                        onDismiss()
                    }
                    withAppAnimation(Motion.settle) { dragOffset = 0 }
                }
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens the update details")
        .accessibilityAction { onOpen() }
        .accessibilityAction(named: "Dismiss", onDismiss)
    }
}

/// "Updated to X" capsule shown once after an update. With notes, tapping it opens "What's new".
struct UpdateToast: View {
    let message: String
    var hasNotes = false
    var onTap: () -> Void = {}

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(AppColor.accent)
            Text(message)
                .font(AppFont.subheadline)
                .foregroundStyle(AppColor.ink)
            if hasNotes {
                Text("What's new")
                    .font(AppFont.ui(15, weight: .semibold, relativeTo: .subheadline))
                    .foregroundStyle(AppColor.accent)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(AppColor.accent)
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, Spacing.md)
        .hairlineCapsule()
        .onTapGesture(perform: onTap)
        .accessibilityElement(children: .combine)
    }
}

/// The update banner and the "Updated" toast.
struct UpdateNotices: View {
    var body: some View {
        let updater = UpdateManager.shared

        VStack(spacing: Spacing.xs) {
            if let message = updater.toastMessage {
                UpdateToast(message: message, hasNotes: updater.runningNotes?.hasNotes == true) { updater.toastTapped() }
                    .appTransition(.move(edge: .top).combined(with: .opacity))
            }
            if updater.shouldShowBanner, let manifest = updater.manifest {
                UpdateBanner(
                    manifest: manifest,
                    onOpen: { updater.presentSheet() },
                    onDismiss: { withAppAnimation { updater.dismissBanner() } }
                )
                .appTransition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.horizontal, Spacing.screen)
        .frame(maxWidth: .infinity)
        .appAnimation(value: updater.shouldShowBanner)
        .appAnimation(value: updater.toastMessage)
    }
}

/// Runs the launch check and presents the update sheets. Attached to the root view, because a host that is
/// rebuilt while its sheet is open counts as a dismissal.
struct UpdateHost: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        @Bindable var updater = UpdateManager.shared

        content
            .sheet(isPresented: $updater.isSheetPresented, onDismiss: { updater.sheetDidDismiss() }) {
                UpdateSheet()
            }
            .sheet(isPresented: $updater.isWhatsNewPresented) {
                WhatsNewSheet(
                    title: "\(AppInfo.name) \(updater.runningNotes?.display ?? LocalVersion.display)",
                    markdown: updater.runningNotes?.notes
                )
            }
            .task {
                await updater.onLaunch()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await updater.autoCheckIfDue() }
                }
            }
    }
}
