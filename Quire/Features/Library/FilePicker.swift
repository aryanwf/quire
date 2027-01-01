import SwiftUI
import UniformTypeIdentifiers

/// The system's file picker, asked for a copy. SwiftUI's `fileImporter` opens files where they are, and inside
/// LiveContainer iOS often refuses that without an error: the user taps a file and nothing happens.
struct FilePicker: UIViewControllerRepresentable {
    var types: [UTType] = [.pdf]
    /// The copy belongs to the app.
    let onPick: (URL) -> Void
    let onFinish: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        // One file, so a single tap opens it.
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    /// The system knows all of these, so nothing has to be declared in Info.plist.
    static let fonts: [UTType] = [.font] + FontFolder.endings.compactMap { UTType(filenameExtension: $0) }

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick, onFinish: onFinish) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: (URL) -> Void
        private let onFinish: () -> Void

        init(onPick: @escaping (URL) -> Void, onFinish: @escaping () -> Void) {
            self.onPick = onPick
            self.onFinish = onFinish
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onFinish()
            urls.forEach(onPick)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onFinish() }
    }
}
