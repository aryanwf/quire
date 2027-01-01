import Foundation

/// Lets one change at a time through for each document. Whoever reads a document's file first waits for the changes
/// before it, so nobody opens, exports or copies a state that is about to be replaced.
@MainActor
final class WriteGate {
    private var last: [UUID: Task<Void, Never>] = [:]

    func run<T: Sendable>(_ id: UUID, _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        let before = last[id]
        let task = Task {
            await before?.value
            return try await work()
        }
        last[id] = Task { _ = try? await task.value }
        return try await task.value
    }

    func wait(for id: UUID) async {
        await last[id]?.value
    }
}
