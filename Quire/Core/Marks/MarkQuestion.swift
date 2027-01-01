import Foundation

/// Whether the document's signature may become invalid, and which changes wait for the answer. Nothing else is given up when
/// the answer is no.
struct MarkQuestion: Equatable, Sendable {
    /// Numbers in the draft. Empty while the draft is being prepared.
    var entries: Set<Int> = []

    /// What there is to ask after a change. `before` is what is being asked now. With `breaks`, every mark would make the
    /// signature invalid; otherwise only storing has shown that, for the ones in `before`. `early` counts the changes that
    /// aren't in the draft yet.
    static func now(
        for draft: MarkDraft?, early: Int = 0, before: MarkQuestion?, breaks: Bool, isAllowed: Bool
    ) -> MarkQuestion? {
        guard !isAllowed else { return nil }
        // What was refused isn't tried again, whatever the answer is.
        let waiting = Set((draft?.made ?? []).filter { $0.refusal == nil }.map(\.number))
        if breaks { return waiting.isEmpty && early == 0 ? nil : MarkQuestion(entries: waiting) }
        guard let left = before?.entries.intersection(waiting), !left.isEmpty else { return nil }
        return MarkQuestion(entries: left)
    }
}
