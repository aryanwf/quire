import Foundation

/// The answer to something that may reply once, twice or never. The first one counts, and there always is one.
final class SingleAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var waiting: CheckedContinuation<Value, Error>?

    /// Returns false if there already was an answer.
    @discardableResult
    func finish(_ answer: Result<Value, Error>) -> Bool {
        let (isFirst, continuation) = lock.withLock { () -> (Bool, CheckedContinuation<Value, Error>?) in
            guard result == nil else { return (false, nil) }
            result = answer
            defer { waiting = nil }
            return (true, waiting)
        }
        continuation?.resume(with: answer)
        return isFirst
    }

    /// Starts the work and waits for its answer, but no longer than `seconds`.
    static func wait(
        atMost seconds: Double, otherwise failure: Error, _ start: (SingleAnswer<Value>) -> Void
    ) async throws -> Value {
        let answer = SingleAnswer<Value>()
        let limit = DispatchWorkItem { answer.finish(.failure(failure)) }
        // By the clock on the wall, which goes on while the phone sleeps.
        DispatchQueue.global().asyncAfter(wallDeadline: .now() + seconds, execute: limit)
        defer { limit.cancel() }
        start(answer)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { answer.resume($0) }
        } onCancel: {
            answer.finish(.failure(CancellationError()))
        }
    }

    private func resume(_ continuation: CheckedContinuation<Value, Error>) {
        let early = lock.withLock { () -> Result<Value, Error>? in
            if result == nil { waiting = continuation }
            return result
        }
        if let early { continuation.resume(with: early) }
    }
}
