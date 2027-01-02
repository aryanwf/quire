import Foundation

/// Lets one change at a time through for each document. Whoever reads a document's file first waits for the changes
/// before it, so nobody opens, exports or copies a state that is about to be replaced.
@MainActor
final class WriteGate {
    private var last: [UUID: Task<Void, Never>] = [:]

    func run<T: Sendable>(_ id: UUID, _ work: @escaping @MainActor () async throws -> T) async throws -> T { try await start(id, work).value }

    /// Takes its place in the row at once, so that whoever comes next waits for it. For the moment in which a document is closed.
    @discardableResult
    func start<T: Sendable>(_ id: UUID, _ work: @escaping @MainActor () async throws -> T) -> Task<T, any Error> {
        let before = last[id]
        let task = Task {
            await before?.value
            return try await work()
        }
        last[id] = Task { _ = try? await task.value }
        return task
    }

    func wait(for id: UUID) async {
        await last[id]?.value
    }
}
