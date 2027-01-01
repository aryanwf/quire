import Foundation
import Observation

/// One screen's attempts to unlock a document: what it shows, and nothing of the password.
@MainActor
@Observable
final class Unlocking {
    typealias Progress = @Sendable (_ pagesDone: Int, _ pageCount: Int) -> Void

    enum Phase: Equatable {
        case asking
        case checking(done: Int, of: Int)
        case unlocked(UnlockReceipt.Warnings)
    }

    private(set) var phase = Phase.asking
    /// Why the last attempt failed, as a sentence.
    private(set) var problem: String?
    @ObservationIgnored private var work: Task<Void, Never>?

    var isChecking: Bool {
        if case .checking = phase { return true }
        return false
    }

    var warnings: UnlockReceipt.Warnings? {
        if case .unlocked(let warnings) = phase { return warnings }
        return nil
    }

    /// 0 to 1.
    var fraction: Double {
        guard case .checking(let done, let count) = phase, count > 0 else { return 0 }
        return Double(done) / Double(count)
    }

    var progressText: String {
        guard case .checking(let done, let count) = phase, count > 0 else { return "Unlocking…" }
        return "Checking page \((min(done + 1, count)).formatted()) of \(count.formatted())"
    }

    /// The password is wiped when the attempt ends, however it ends.
    func start(_ password: PasswordBuffer, _ unlock: @escaping @MainActor (PasswordBuffer, @escaping Progress) async throws -> UnlockReceipt?) {
        guard case .asking = phase else { return password.wipe() }
        phase = .checking(done: 0, of: 0)
        problem = nil
        work = Task {
            defer { password.wipe() }
            do {
                let receipt = try await unlock(password) { done, count in
                    Task { @MainActor [weak self] in self?.checked(done, of: count) }
                }
                phase = .unlocked(receipt?.warnings ?? [])
            } catch {
                phase = .asking
                if !(error is CancellationError) { problem = error.localizedDescription }
            }
        }
    }

    func cancel() { work?.cancel() }

    /// Waits for the last attempt. A cancelled one may have been finished already.
    func isUnlockedInTheEnd() async -> Bool {
        await work?.value
        return warnings != nil
    }

    private func checked(_ done: Int, of count: Int) {
        guard case .checking(let before, _) = phase, done > before else { return }
        phase = .checking(done: done, of: count)
    }
}

extension WriteGate {
    /// Replaces a document's working copy with an unlocked one. nil if an earlier attempt did so already.
    func unlock(_ copy: WorkingCopy, password: PasswordBuffer, progress: @escaping Unlocking.Progress = { _, _ in }) async throws -> UnlockReceipt? {
        defer { password.wipe() }
        // Cancelling doesn't reach work behind the gate, so the unlocking is a task of its own that waits for its turn.
        let (turn, start) = AsyncStream<Void>.makeStream()
        let work = Task { () -> UnlockReceipt? in
            for await _ in turn {}
            try Task.checkCancellation()
            do { return try await PDFUnlocker.unlock(copy, password: password, progress: progress) } catch UnlockError.notEncrypted { return nil }
        }
        return try await withTaskCancellationHandler {
            try await run(copy.id) {
                start.finish()
                return try await work.value
            }
        } onCancel: {
            work.cancel()
        }
    }
}

extension PDFUnlocker {
    /// Why no password would help with this file, or nil if the right one does.
    static func obstacle(_ protection: PDFProtection, size: Int) -> String? {
        switch protection.state {
        case .unsupported, .damaged: return protection.message
        case .none, .password, .restricted:
            guard size > QuireDocument.largestEditable else { return nil }
            return "This file is larger than \(QuireDocument.largestEditable >> 20) MB. Unlocking it would take more memory than an iPhone has."
        }
    }
}

extension PDFProtection {
    /// What the author forbids, apart from changes: "Printing and copying are forbidden too."
    var otherRestrictions: String? {
        var words: [String] = []
        if restrictions.contains(.printing) { words.append("printing") } else if restrictions.contains(.printingWell) { words.append("printing in full quality") }
        if restrictions.contains(.copying) { words.append("copying text") }
        if restrictions.contains(.comments) { words.append("adding comments") }
        if restrictions.contains(.forms) { words.append("filling in forms") }
        guard let last = words.popLast() else { return nil }
        let list = words.isEmpty ? last : words.joined(separator: ", ") + " and " + last
        return list.prefix(1).uppercased() + list.dropFirst() + (words.isEmpty ? " is" : " are") + " forbidden too."
    }

    /// What unlocking would cost, as far as it's known before.
    var knownWarnings: [String] {
        var sentences: [String] = []
        if isSigned == true { sentences.append("This document is digitally signed. The signature won't be valid in the unlocked copy.") }
        if neededRepair { sentences.append("This file is damaged and had to be repaired to read it. Parts may be missing, in the unlocked copy too.") }
        return sentences
    }
}

extension UnlockReceipt.Warnings {
    var sentences: [String] {
        var sentences: [String] = []
        if contains(.signed) { sentences.append("The digital signature isn't valid in this copy. The locked original still has it.") }
        if contains(.damaged) { sentences.append("The original is damaged or had to be repaired, so this copy may have the same faults.") }
        if contains(.attachments) { sentences.append("Some parts, such as attached files, couldn't be checked twice. Open them to make sure they are complete.") }
        return sentences
    }
}
