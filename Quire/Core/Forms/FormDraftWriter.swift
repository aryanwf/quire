import Foundation

/// Keeps every letter on the disk, off the main thread and in the order in which they were typed.
final class FormDraftWriter: @unchecked Sendable {
    let store: FormDraftStore
    /// Called on the queue after every letter, with the reason if it couldn't be kept.
    var onResult: (@Sendable (String?) -> Void)?
    private let queue = DispatchQueue(label: "forms.draft", qos: .userInitiated)
    private let lock = NSLock()
    /// How many letters were typed. Only the last of those that wait has to be written.
    private var typed = 0

    init(store: FormDraftStore) { self.store = store }

    /// For every letter. Returns at once.
    func type(_ value: FieldValue, in field: FormField, match: String?) {
        let number = lock.withLock {
            typed += 1
            return typed
        }
        queue.async { [self] in
            guard lock.withLock({ typed == number }) else { return }
            do {
                try store.keep(value, for: field, match: match, isTyping: true)
                onResult?(nil)
            } catch {
                onResult?(error.localizedDescription)
            }
        }
    }

    /// The field was left. Comes after all letters, and the order is that of the calls.
    func keep(_ value: FieldValue, in field: FormField, match: String?) -> Task<FieldDraft, any Error> {
        lock.withLock { typed += 1 }
        let result = Result()
        queue.async { [self] in result.set(Swift.Result { try store.keep(value, for: field, match: match) }) }
        return Task { try await result.value() }
    }

    /// Gives a value up.
    func remove(_ draft: FieldDraft) { queue.async { [self] in try? store.remove(draft) } }

    /// Returns when everything so far is on the disk.
    func wait() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }

    /// The same for the moment in which the app is left. It takes a few milliseconds.
    func flush() { queue.sync {} }

    private final class Result: @unchecked Sendable {
        private let lock = NSLock()
        private var found: Swift.Result<FieldDraft, any Error>?
        private var waiting: CheckedContinuation<FieldDraft, any Error>?

        func set(_ result: Swift.Result<FieldDraft, any Error>) {
            let waiting = lock.withLock { () -> CheckedContinuation<FieldDraft, any Error>? in
                found = result
                defer { self.waiting = nil }
                return self.waiting
            }
            waiting?.resume(with: result)
        }

        func value() async throws -> FieldDraft {
            try await withCheckedThrowingContinuation { continuation in
                let result = lock.withLock { () -> Swift.Result<FieldDraft, any Error>? in
                    if found == nil { waiting = continuation }
                    return found
                }
                if let result { continuation.resume(with: result) }
            }
        }
    }
}
