import Foundation

/// Set from any thread, read by the engine while it works.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// The engine takes one call at a time, so one thread makes all of them and nothing else ever waits for its lock.
/// Waiting work is dropped as soon as its task is cancelled; edits go ahead of drawing.
final class EngineQueue: @unchecked Sendable {
    static let shared = EngineQueue()

    enum Priority: Int {
        case drawing, editing, cleanup
    }

    private struct Job {
        let priority: Priority
        let flag: CancelFlag?
        let run: () -> Void
        let abandon: () -> Void
    }

    private let condition = NSCondition()
    private var waiting: [Job] = []

    private init() {
        Thread.startEngineThread(named: "engine") { [self] in
            while true {
                autoreleasepool { next().run() }
            }
        }
    }

    /// Throws `CancellationError` if the task is cancelled before the work starts. Work that has started always
    /// reports its own result, so a finished edit is never mistaken for a cancelled one.
    func run<T: Sendable>(_ priority: Priority, _ work: @escaping @Sendable (CancelFlag) throws -> T) async throws -> T {
        let flag = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                add(Job(
                    priority: priority,
                    flag: flag,
                    run: {
                        if flag.isCancelled { return continuation.resume(throwing: CancellationError()) }
                        continuation.resume(with: Result { try work(flag) })
                    },
                    abandon: { continuation.resume(throwing: CancellationError()) }
                ))
            }
        } onCancel: {
            flag.cancel()
            drop(flag)
        }
    }

    /// For freeing handles: an object can be released on any thread, which must not wait for the engine.
    func cleanUp(_ work: @escaping @Sendable () -> Void) {
        add(Job(priority: .cleanup, flag: nil, run: work, abandon: {}))
    }

    private func add(_ job: Job) {
        condition.lock()
        waiting.append(job)
        condition.signal()
        condition.unlock()
        if let flag = job.flag, flag.isCancelled { drop(flag) }
    }

    private func drop(_ flag: CancelFlag) {
        condition.lock()
        let index = waiting.firstIndex { $0.flag === flag }
        let job = index.map { waiting.remove(at: $0) }
        condition.unlock()
        job?.abandon()
    }

    private func next() -> Job {
        condition.lock()
        defer { condition.unlock() }
        while waiting.isEmpty { condition.wait() }
        var best = 0
        for index in waiting.indices where waiting[index].priority.rawValue > waiting[best].priority.rawValue { best = index }
        return waiting.remove(at: best)
    }
}

extension Thread {
    /// Secondary threads get 512 KB of stack on iOS. PDF files nest, and the engine is tested with the 8 MB that
    /// a main thread has.
    static func startEngineThread(named name: String, _ body: @escaping @Sendable () -> Void) {
        let thread = Thread(block: body)
        thread.name = name
        thread.stackSize = 8 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }
}

/// Work that takes long and gives way to drawing after every page gets a thread of its own.
func onEngineThread<T: Sendable>(named name: String, _ work: @escaping @Sendable (CancelFlag) throws -> T) async throws -> T {
    let flag = CancelFlag()
    return try await withTaskCancellationHandler {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            Thread.startEngineThread(named: name) { continuation.resume(with: Result { try work(flag) }) }
        }
    } onCancel: {
        flag.cancel()
    }
}

/// Passed through C to report how far such work is, and to stop it.
final class ProgressWatcher {
    private let flag: CancelFlag
    private let progress: @Sendable (Int, Int) -> Void

    init(flag: CancelFlag, progress: @escaping @Sendable (Int, Int) -> Void) {
        self.flag = flag
        self.progress = progress
    }

    static let callback: @convention(c) (UnsafeMutableRawPointer?, Int32, Int32) -> Int32 = { context, done, count in
        guard let context else { return 0 }
        let watcher = Unmanaged<ProgressWatcher>.fromOpaque(context).takeUnretainedValue()
        if watcher.flag.isCancelled { return 1 }
        watcher.progress(Int(done), Int(count))
        return 0
    }
}
