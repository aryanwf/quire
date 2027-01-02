import AVFoundation
import PhotosUI
import SwiftUI

/// The sheet and the question of Sign. They belong to the reader, which stays on the screen while the dock changes.
struct SigningHost: ViewModifier {
    @Bindable var signing: Signing

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $signing.isSheetPresented, onDismiss: { signing.sheetClosed() }) { SigningSheet(signing: signing) }
            .alert(signing.question, isPresented: $signing.isAsked) {
                Button("Use") { signing.answer(true) }
                Button("Cancel", role: .cancel) { signing.answer(false) }
            }
    }
}

/// The pad or the saved signatures. Everything that comes up over them hangs on this view, which stays while they change.
struct SigningSheet: View {
    let signing: Signing
    @State private var isPickingPicture = false
    @State private var picked: PhotosPickerItem?
    @State private var isCameraPresented = false
    @State private var removing: UUID?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ZStack {
            if signing.page == .saved {
                SavedSignaturesView(signing: signing) { removing = $0 }
            } else if let pad = signing.pad {
                PadView(signing: signing, pad: pad, choosePicture: { isPickingPicture = true }, takePhoto: takePhoto)
                    .id(ObjectIdentifier(pad))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .paperBackground()
        .presentationDetents(detents)
        .presentationDragIndicator(.hidden)
        .interactiveDismissDisabled(signing.page == .pad)
        .photosPicker(isPresented: $isPickingPicture, selection: $picked, matching: .images)
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            // Only ever in memory.
            signing.pad?.read { (try? await item.loadTransferable(type: Data.self)).flatMap { PhotoRows($0) } }
        }
        .fullScreenCover(isPresented: $isCameraPresented) {
            CameraPicker { image in
                isCameraPresented = false
                if let image { signing.pad?.read { PhotoRows(image) } }
            }
            .ignoresSafeArea()
        }
        .confirmationDialog(
            "Remove this signature?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing
        ) { id in
            Button("Remove", role: .destructive) { signing.remove(id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Documents that you signed with it stay as they are.")
        }
    }

    /// One height for the pad, so that the paper never moves below the finger.
    private var detents: Set<PresentationDetent> {
        if typeSize.isAccessibilitySize { return [.large] }
        return signing.page == .pad ? [.height(540)] : [.medium, .large]
    }

    private func takePhoto() {
        guard let pad = signing.pad else { return }
        Task {
            if await Camera.isAllowed() {
                isCameraPresented = true
            } else {
                pad.say("The camera isn't allowed here. Allow it in the iPhone's Settings, or choose a picture.")
            }
        }
    }
}

// MARK: The pad

private struct PadView: View {
    @Bindable var signing: Signing
    @Bindable var pad: PadModel
    let choosePicture: () -> Void
    let takePhoto: () -> Void
    @FocusState private var isNameFocused: Bool
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ScaledMetric(relativeTo: .body) private var sampleHeight: CGFloat = 76

    private var isNight: Bool { signing.marking.isNight }
    private var isShort: Bool { verticalSizeClass == .compact }
    private var ink: Color { Color(cgColor: MarkLayers.color(signing.ink, isNight: isNight)) }

    var body: some View {
        VStack(spacing: Spacing.sm) {
            head
            switch pad.way {
            case .draw: drawing
            case .type: typing
            case .photo: photo
            }
        }
        .padding(.horizontal, Spacing.md)
        .padding(.top, Spacing.sm)
        .padding(.bottom, Spacing.xs)
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .accessibilityAction(.escape) { signing.isSheetPresented = false }
    }

    // MARK: Head

    private var head: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                cancel
                Spacer(minLength: Spacing.xs)
                ways
                Spacer(minLength: Spacing.xs)
                done
            }
            VStack(spacing: 0) {
                HStack {
                    cancel
                    Spacer()
                    done
                }
                ways
            }
        }
    }

    private var cancel: some View { Button("Cancel") { signing.isSheetPresented = false }.buttonStyle(.word(size: 15)).fixedSize() }

    private var done: some View {
        Button(pad.isFinishing ? "Saving…" : "Done") { signing.finishPad() }
            .buttonStyle(.word(size: 15, weight: .semibold, color: AppColor.accent))
            .fixedSize()
            .disabled(!pad.canFinish)
            .accessibilityIdentifier("pad Done")
    }

    private var ways: some View {
        HStack(spacing: 0) {
            ForEach(PadModel.Way.allCases) { way in
                MarkWord(way.title, isOn: pad.way == way) { pad.way = way }
            }
        }
        .environment(\.markRow, MarkRowStyle(size: 15, margin: 9))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(pad.kind == .initials ? "Ways to make your initials" : "Ways to make your signature")
    }

    // MARK: Draw

    private var drawing: some View {
        // No scrolling around the paper: every movement on it is ink.
        VStack(spacing: Spacing.sm) {
            SignaturePaper(isNight: isNight) { SignaturePad(pad: pad, ink: signing.ink, isNight: isNight, isCovered: signing.isCovered) }
                .frame(minHeight: isShort ? 110 : 150)
            ViewThatFits(in: .vertical) {
                controls(hasClear: true)
                ScrollView { controls(hasClear: true) }
            }
        }
    }

    // MARK: Type

    private var typing: some View {
        ScrollView {
            VStack(spacing: Spacing.sm) {
                WordField(prompt: pad.kind == .initials ? "Your initials" : "Your name", text: $pad.name)
                    .textInputAutocapitalization(pad.kind == .initials ? .characters : .words)
                    .textContentType(pad.kind == .initials ? nil : .name)
                    .submitLabel(.done)
                    .focused($isNameFocused)
                    .onSubmit { isNameFocused = false }
                    .onAppear { isNameFocused = pad.name.isEmpty }
                    .accessibilityIdentifier("signature name")
                Hairline()
                ForEach(pad.samples) { sample in self.sample(sample) }
                controls(hasClear: false)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollIndicators(.hidden)
    }

    private func sample(_ sample: PadModel.Sample) -> some View {
        let isChosen = pad.chosen == sample.id, number = (PadModel.fonts.firstIndex(of: sample.id) ?? 0) + 1
        return VStack(alignment: .leading, spacing: Spacing.xxs) {
            Button { pad.choose(sample.id) } label: {
                SignaturePaper(isNight: isNight, isChosen: isChosen) {
                    if let shape = sample.shape, !signing.isCovered { InkPath(shape).fill(ink) } else { Color.clear }
                }
                .frame(height: min(sampleHeight, 110))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sample.shape == nil)
            .accessibilityLabel("Handwriting \(number)")
            .accessibilityAddTraits(isChosen ? .isSelected : [])
            if let problem = sample.problem {
                Text(problem).font(AppFont.footnote).foregroundStyle(AppColor.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Photo

    private var photo: some View {
        ScrollView {
            VStack(spacing: Spacing.sm) {
                if let shape = pad.photo {
                    SignaturePaper(isNight: isNight) { if !signing.isCovered { InkPath(shape).fill(ink) } else { Color.clear } }
                        .frame(height: isShort ? 130 : 200)
                        .accessibilityElement()
                        .accessibilityLabel("Your signature, cut out of the photo")
                        .accessibilityIdentifier("signature from photo")
                    Button("Another picture") { pad.anotherPhoto() }.buttonStyle(.word(size: 15))
                } else if pad.isReading {
                    ProgressView("Looking for the signature…")
                        .font(AppFont.subheadline)
                        .foregroundStyle(AppColor.inkSoft)
                        .frame(maxWidth: .infinity, minHeight: 156)
                    // A picture from iCloud can take long.
                    Button("Stop") { pad.anotherPhoto() }.buttonStyle(.word(size: 15))
                } else {
                    Text(pad.photoProblem ?? "Sign on white paper with a dark pen, and photograph it in good light with nothing else in the picture.")
                        .font(AppFont.subheadline)
                        .foregroundStyle(pad.photoProblem == nil ? AppColor.inkSoft : AppColor.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, Spacing.sm)
                    if Camera.exists {
                        Button("Take a photo", action: takePhoto).buttonStyle(.appSecondary)
                    }
                    Button("Choose a picture", action: choosePicture).buttonStyle(.appSecondary)
                }
                controls(hasClear: false)
            }
        }
        .scrollIndicators(.hidden)
    }

    // MARK: Below

    private func controls(hasClear: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                if hasClear {
                    // Its place stays free, so that nothing moves with the first stroke.
                    Button("Clear") { pad.clear() }
                        .buttonStyle(.word(size: 15))
                        .opacity(pad.drawing.isEmpty ? 0 : 1)
                        .disabled(pad.drawing.isEmpty)
                        .accessibilityHidden(pad.drawing.isEmpty)
                }
                Spacer()
                ForEach(Signing.inks, id: \.self) { color in
                    MarkDot(color: color, isOn: signing.ink == color) { signing.ink = color }
                        .fixedSize()
                        .accessibilityLabel(MarkColors.name(color).capitalizedFirst)
                        .accessibilityAddTraits(signing.ink == color ? .isSelected : [])
                }
            }
            if let keeping = pad.keeping {
                Toggle("Keep for next time", isOn: $pad.keeps)
                    .font(AppFont.subheadline)
                    .foregroundStyle(AppColor.ink)
                    .tint(AppColor.accent)
                    .frame(minHeight: minimumTarget)
                    // The switch is a little wider than it says, and a scrolled sheet would cut it.
                    .padding(.trailing, 4)
                    .disabled(!keeping.isPossible)
                // Its place stays free as well: the paper mustn't shrink below a drawing.
                let isSaid = pad.keeps || !keeping.isPossible
                Text(keeping.sentence)
                    .font(AppFont.footnote)
                    .foregroundStyle(AppColor.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(isSaid ? 1 : 0)
                    .accessibilityHidden(!isSaid)
            }
        }
    }
}

// MARK: Saved ones

private struct SavedSignaturesView: View {
    let signing: Signing
    let remove: (UUID) -> Void

    private var isNight: Bool { signing.marking.isNight }
    private var isInitials: Bool { signing.hand.item == .initials }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Signatures") { signing.isSheetPresented = false }
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.md) {
                    if let problem = signing.listProblem {
                        Text(problem).font(AppFont.footnote).foregroundStyle(AppColor.accent)
                    }
                    if let offer = signing.lockOffer {
                        HStack(spacing: Spacing.md) {
                            Text(offer.sentence)
                                .font(AppFont.subheadline)
                                .foregroundStyle(AppColor.inkSoft)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if offer.canLock {
                                Button("Lock them") { signing.lockSaved() }
                                    .buttonStyle(.word(size: 15, weight: .semibold, color: AppColor.accent))
                                    .fixedSize()
                                    .disabled(signing.isLocking)
                            }
                        }
                    }
                    ForEach(signing.hand.held.reversed()) { held in row(held) }
                    ForEach(signing.hand.unreadable) { lost in
                        HStack(spacing: Spacing.md) {
                            Text(lost.message)
                                .font(AppFont.subheadline)
                                .foregroundStyle(AppColor.inkSoft)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            // The others may open another time.
                            if lost.isLost { removeWord(lost.id) }
                        }
                    }
                }
                .padding(.horizontal, Spacing.screen)
                .padding(.vertical, Spacing.sm)
            }
            Button(isInitials ? "New initials" : "New signature") { signing.draw() }
                .buttonStyle(.appPrimary)
                .padding(.horizontal, Spacing.screen)
                .padding(.top, Spacing.sm)
                .padding(.bottom, Spacing.xs)
        }
    }

    private func row(_ held: SignatureHand.Held) -> some View {
        let isChosen = signing.hand.current(held.kind)?.id == held.id, name = held.kind == .initials ? "Initials" : "Signature"
        return VStack(alignment: .leading, spacing: 0) {
            Button { signing.use(held.id) } label: {
                SignaturePaper(isNight: isNight, isChosen: isChosen) {
                    if signing.isCovered { Color.clear } else { InkPath(held.shape).fill(Color(cgColor: MarkLayers.color(signing.ink, isNight: isNight))) }
                }
                .frame(height: 96)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(held.isSaved ? name : "\(name), not saved")
            .accessibilityHint("Uses it from now on")
            .accessibilityAddTraits(isChosen ? .isSelected : [])
            HStack {
                Text(held.isSaved ? name : "\(name), until you close this document")
                    .labelStyle()
                    .lineLimit(held.isSaved ? 1 : 2)
                    .minimumScaleFactor(0.7)
                    .accessibilityHidden(true)
                Spacer(minLength: Spacing.xs)
                removeWord(held.id)
            }
        }
    }

    private func removeWord(_ id: UUID) -> some View {
        Button("Remove") { remove(id) }.buttonStyle(.word(size: 15, color: AppColor.inkSoft)).fixedSize()
    }
}

// MARK: The camera

@MainActor
enum Camera {
    /// Asking without the declaration would end the app, and inside LiveContainer the declaration is another app's.
    static var exists: Bool { HostPermissions.canAskForCamera && UIImagePickerController.isSourceTypeAvailable(.camera) }

    /// Asks the person the first time.
    static func isAllowed() async -> Bool {
        guard exists else { return false }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }
}

/// The system's camera. The photo comes back in memory and is saved nowhere.
private struct CameraPicker: UIViewControllerRepresentable {
    /// nil if it was cancelled.
    let onFinish: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let onFinish: (UIImage?) -> Void

        init(onFinish: @escaping (UIImage?) -> Void) { self.onFinish = onFinish }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            onFinish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { onFinish(nil) }
    }
}
