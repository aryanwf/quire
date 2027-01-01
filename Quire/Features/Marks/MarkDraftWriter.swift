import Foundation

/// Keeps the draft on the disk up to date, off the main thread and in the order of the changes. It has a draft of its own, to
/// which every change is made once more.
final class MarkDraftWriter: @unchecked Sendable {
    /// Called after every attempt, with the reason if it failed.
    var onResult: ((String?) -> Void)?
    private let store: MarkDraftStore
    private let queue = DispatchQueue(label: "marks.draft", qos: .userInitiated)
    // Used only on the queue.
    private var draft: MarkDraft?

    init(store: MarkDraftStore) {
        self.store = store
    }

    /// A draft that was just begun or read from the disk.
    func begin(with draft: MarkDraft) {
        queue.async { self.draft = draft }
    }

    func change(_ change: @escaping @Sendable (inout MarkDraft) -> Void) {
        queue.async {
            guard self.draft != nil else { return }
            change(&self.draft!)
            do {
                try self.store.save(&self.draft!)
                self.onResult?(nil)
            } catch {
                self.onResult?(error.localizedDescription)
            }
        }
    }

    func flush() {
        queue.async { if self.draft?.isEmpty == false { self.store.flush() } }
    }

    /// Returns when everything so far is on the disk.
    func wait() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
}
