import Foundation

/// Taps on Undo and Redo. A step can take a second, and someone who taps three times means three steps.
@MainActor
final class StepQueue {
    /// true for Undo.
    private(set) var waiting: [Bool] = []
    private(set) var isRunning = false

    /// `run` makes one step and returns whether the next one still makes sense.
    func add(_ steps: [Bool], run: @escaping @MainActor (Bool) async -> Bool) {
        waiting += steps
        guard !isRunning, !waiting.isEmpty else { return }
        isRunning = true
        Task {
            while !waiting.isEmpty {
                let isBack = waiting.removeFirst()
                if await !run(isBack) { waiting = [] }
            }
            isRunning = false
        }
    }

    /// For another queue, when the document was opened again in the middle of this.
    func take() -> [Bool] {
        defer { waiting = [] }
        return waiting
    }
}
