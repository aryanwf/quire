import CQuireCore
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Pen, highlights, notes, shapes and stamps of an open document. They are standard annotations in the file.
///
/// Every call can throw `CancellationError` (only before anything has changed), `EngineError` or `MarkRefusal`.
protocol DocumentMarker: AnyObject, Sendable {
    func markPermissions() async throws -> MarkPermissions
    /// From the lowest to the topmost, without links and form fields.
    func marks(onPage index: Int) async throws -> [PageMark]
    /// Makes all changes, reads the result back and checks it, or leaves the document exactly as it was. It is one change for
    /// the editor's `undo`. Nothing reaches the disk, see `MarkSaver`.
    func apply(_ changes: [MarkChange], accepting consent: EditConsent) async throws -> MarkReceipt
    /// Draws the page without these marks from now on, until the next call for the page or the next change.
    func hide(_ ids: Set<String>, onPage index: Int) async throws
    /// One mark alone on a transparent ground. Its bounds fill the picture.
    func picture(ofMark id: String, onPage index: Int, width: Int, height: Int) async throws -> CGImage
}

struct MarkPermissions: Equatable, Sendable {
    enum Signature: Sendable {
        /// Or its signatures are broken already.
        case unsigned
        /// Marks are written behind the signed part, which its signatures allow.
        case keeps
        /// Ask, then pass `.breakSignature`.
        case breaks
    }

    /// Can be true for files whose text can't be edited.
    let canMark: Bool
    let signature: Signature
    /// Why not, or what breaks, as a sentence. Can be empty.
    let message: String
}

struct MarkReceipt: Equatable, Sendable {
    let message: String
    let signature: MarkPermissions.Signature
    let marksChecked: Int
    let pagesCompared: Int
    /// Answers by others that went with their mark.
    let repliesRemoved: Int
    let state: EditingState
}

/// Nothing was changed, and it is known which changes are the reason: their places in the list.
struct MarkRefusal: Error, Equatable, LocalizedError {
    let changes: Set<Int>
    let reason: EngineError

    var errorDescription: String? { reason.errorDescription }
}

extension QuireDocument: DocumentMarker {
    func markPermissions() async throws -> MarkPermissions {
        try await EngineQueue.shared.run(.editing) { [self] _ in
            var found = qc_marks_permissions()
            try check(qc_marks_examine(document, &found))
            return MarkPermissions(canMark: found.can_mark != 0, signature: .init(found.signature), message: String(fixed: found.message))
        }
    }

    func marks(onPage index: Int) async throws -> [PageMark] {
        try await EngineQueue.shared.run(.editing) { [self] _ in try readMarks(onPage: index) }
    }

    func apply(_ changes: [MarkChange], accepting consent: EditConsent = []) async throws -> MarkReceipt {
        try await EngineQueue.shared.run(.editing) { [self] _ in try perform(changes, accepting: consent) }
    }

    func hide(_ ids: Set<String>, onPage index: Int) async throws {
        try await EngineQueue.shared.run(.editing) { [self] _ in
            guard pageSizes.indices.contains(index) else { throw EngineError.outOfDate }
            let memory = MarkMemory(), names = ids.sorted().map { memory.text($0) }
            try withExtendedLifetime(memory) { try check(qc_marks_hide(document, Int32(index), names, Int32(names.count))) }
        }
    }

    func picture(ofMark id: String, onPage index: Int, width: Int, height: Int) async throws -> CGImage {
        try await EngineQueue.shared.run(.drawing) { [self] _ in
            guard pageSizes.indices.contains(index), width > 0, height > 0, width * height <= DrawingLimits.regionPixels else {
                throw EngineError.internalError("no such picture")
            }
            let pixels = try PixelBuffer(width: width, height: height, isOpaque: false)
            try check(qc_mark_draw(document, Int32(index), id, pixels.bytes, Int32(width), Int32(height), Int32(pixels.bytesPerRow)))
            guard let image = pixels.makeImage() else { throw EngineError.internalError("no picture") }
            return image
        }
    }

    private func readMarks(onPage index: Int) throws -> [PageMark] {
        guard pageSizes.indices.contains(index) else { throw EngineError.outOfDate }
        var pointer: OpaquePointer?
        try check(qc_marks_open(document, Int32(index), &pointer))
        guard let pointer else { throw EngineError.internalError("no marks") }
        defer { qc_marks_free(pointer) }
        return try (0..<qc_marks_count(pointer)).map { place in
            var info = qc_mark_info()
            try check(qc_marks_get(pointer, place, &info))
            return PageMark(info)
        }
    }

    private func perform(_ changes: [MarkChange], accepting consent: EditConsent) throws -> MarkReceipt {
        guard changes.allSatisfy({ pageSizes.indices.contains($0.page) }) else {
            let bad = changes.indices.filter { !pageSizes.indices.contains(changes[$0].page) }
            throw MarkRefusal(changes: Set(bad), reason: .refused("Its page isn't there any more."))
        }
        var pages: [Int: [Mark]] = [:]
        func stored(_ page: Int) throws -> [Mark] {
            if let known = pages[page] { return known }
            let found = try readMarks(onPage: page).map(\.mark)
            pages[page] = found
            return found
        }
        let plan = try MarkPlan(changes, stored: stored)
        guard plan.impossible.isEmpty else {
            throw MarkRefusal(changes: plan.impossible, reason: .refused("The mark that it belongs to isn't there any more."))
        }
        // A mark that was made and erased again leaves nothing to do.
        guard !plan.operations.isEmpty else {
            return MarkReceipt(message: "", signature: .unsigned, marksChecked: 0, pagesCompared: 0, repliesRemoved: 0, state: try currentState())
        }
        let memory = MarkMemory()
        let list = try plan.operations.map { operation -> qc_mark_change in
            var change = qc_mark_change()
            change.page = Int32(operation.page)
            switch operation.kind {
            case .add(let mark):
                change.action = QC_MARK_ADD
                change.mark = memory.mark(mark)
            case .remove(let id):
                change.action = QC_MARK_REMOVE
                change.mark.id = memory.text(id)
            case .change(let id, let edit):
                change.action = QC_MARK_CHANGE
                var mark = Mark(id: id, kind: .other)
                // The engine takes both together.
                if (edit.color == nil) != (edit.opacity == nil), let old = try stored(operation.page).first(where: { $0.id == id }) {
                    (mark.color, mark.opacity) = (old.color, old.opacity)
                }
                change.mark = memory.mark(edit.made(to: mark))
                if edit.text != nil { change.mark.text = memory.text(edit.text ?? "") }
                change.fields = (edit.changesShape ? UInt32(QC_MARK_SHAPE) : 0) | (edit.color != nil || edit.opacity != nil ? UInt32(QC_MARK_COLOR) : 0)
                    | (edit.width != nil ? UInt32(QC_MARK_WIDTH) : 0) | (edit.text != nil ? UInt32(QC_MARK_TEXT) : 0)
            }
            return change
        }
        var result = qc_marks_result()
        let status = withExtendedLifetime(memory) { qc_marks_apply(document, list, Int32(list.count), consent.rawValue & EditConsent.breakSignature.rawValue, &result) }
        let message = String(fixed: result.message)
        guard status == QC_OK else {
            let reason: EngineError
            switch status {
            case QC_ERR_REFUSED, QC_ERR_ARGUMENT: reason = .refused(message.isEmpty ? "This mark can't be made." : message)
            case QC_ERR_NEEDS_CONSENT: reason = .needsConsent(.breakSignature, message)
            case QC_ERR_VERIFY: reason = .failedCheck(message)
            case QC_ERR_STALE: reason = .outOfDate
            case QC_ERR_PERMISSION: reason = .notAllowed
            default: reason = .internalError(message)
            }
            let place = Int(result.failed_change)
            guard plan.operations.indices.contains(place) else { throw reason }
            throw MarkRefusal(changes: plan.operations[place].changes, reason: reason)
        }
        closePages()
        return MarkReceipt(
            message: message, signature: .init(result.signature), marksChecked: Int(result.marks_checked), pagesCompared: Int(result.pages_compared),
            repliesRemoved: Int(result.replies_removed), state: try currentState()
        )
    }
}

/// The lines of a mark that isn't in the file yet, exactly as they will be drawn there.
struct MarkPath: Equatable, Sendable {
    let steps: [MarkShape.Step]
    /// Stroked with this width and round ends. 0 to fill it.
    let width: Double
}

extension Mark {
    /// nil for a mark without lines of its own, such as a picture. Needs no document and waits for nothing, so it can be
    /// called on the main thread for every movement of a finger.
    var path: MarkPath? {
        let memory = MarkMemory()
        return withExtendedLifetime(memory) {
            var mark = memory.mark(self, withPicture: false), width = 0.0
            var steps = [qc_ink_step](repeating: qc_ink_step(), count: 2 * Int(mark.point_count) + Int(mark.step_count) + 32)
            var count = Int(qc_mark_get_path(&mark, &steps, Int32(steps.count), &width))
            if count > steps.count {
                steps = [qc_ink_step](repeating: qc_ink_step(), count: count)
                count = min(Int(qc_mark_get_path(&mark, &steps, Int32(steps.count), &width)), count)
            }
            return count > 0 ? MarkPath(steps: steps.prefix(count).map(MarkShape.Step.init), width: width) : nil
        }
    }
}

/// Keeps what a mark in C points to.
private final class MarkMemory {
    private var blocks: [UnsafeMutableRawPointer] = []

    deinit { blocks.forEach { free($0) } }

    func text(_ text: String) -> UnsafePointer<CChar>? {
        // C text ends at the first NUL.
        guard let copy = strdup(text.replacingOccurrences(of: "\0", with: "")) else { return nil }
        blocks.append(copy)
        return UnsafePointer(copy)
    }

    private func list<T>(_ values: [T]) -> UnsafePointer<T>? {
        guard !values.isEmpty, let block = malloc(values.count * MemoryLayout<T>.stride) else { return nil }
        blocks.append(block)
        let copy = block.bindMemory(to: T.self, capacity: values.count)
        copy.initialize(from: values, count: values.count)
        return UnsafePointer(copy)
    }

    func mark(_ mark: Mark, withPicture: Bool = true) -> qc_mark {
        var out = qc_mark()
        out.kind = mark.kind.core
        out.id = text(mark.id)
        let points = (mark.strokes.isEmpty ? mark.points : mark.strokes.flatMap(\.points)).map { qc_point(x: $0.x, y: $0.y) }
        out.points = list(points)
        out.point_count = Int32(points.count)
        out.lengths = list(mark.strokes.map { Int32($0.points.count) })
        out.length_count = Int32(mark.strokes.count)
        out.color = mark.color << 8
        out.opacity = mark.opacity
        out.width = mark.width
        out.multiply = mark.multiplies ? 1 : 0
        out.text = mark.text.flatMap(text)
        out.author = mark.author.flatMap(text)
        out.modified = mark.modified?.timeIntervalSince1970.rounded() ?? 0
        if let shape = mark.shape {
            out.steps = list(shape.steps.map(qc_ink_step.init))
            out.step_count = Int32(shape.steps.count)
            out.box_width = shape.size.width
            out.box_height = shape.size.height
        }
        if withPicture, let picture = mark.picture {
            out.image = list([UInt8](picture.data))
            out.image_size = picture.data.count
            out.image_width = Int32(picture.width)
            out.image_height = Int32(picture.height)
        }
        return out
    }
}

private extension PageMark {
    init(_ info: qc_mark_info) {
        let found = info.mark
        let points = UnsafeBufferPointer(start: found.points, count: found.points == nil ? 0 : Int(found.point_count)).map { CGPoint(x: $0.x, y: $0.y) }
        var mark = Mark(
            id: String(engine: found.id), kind: .init(found.kind), color: found.color >> 8, opacity: found.opacity, width: found.width,
            multiplies: found.multiply != 0, text: found.text.map { String(cString: $0) }, author: found.author.map { String(cString: $0) },
            modified: found.modified == 0 ? nil : Date(timeIntervalSince1970: found.modified)
        )
        if mark.text?.isEmpty == true { mark.text = nil }
        if mark.author?.isEmpty == true { mark.author = nil }
        if mark.kind == .ink {
            var start = 0
            for length in UnsafeBufferPointer(start: found.lengths, count: found.lengths == nil ? 0 : Int(found.length_count)) {
                let end = min(start + max(Int(length), 0), points.count)
                mark.strokes.append(Stroke(points: Array(points[start..<end])))
                start = end
            }
        } else {
            mark.points = points
        }
        var abilities: Abilities = []
        for (isAble, ability) in [
            (info.can_move, Abilities.move), (info.can_resize, .resize), (info.can_recolor, .recolor), (info.can_write, .write), (info.can_delete, .delete)
        ] where isAble != 0 { abilities.insert(ability) }
        let box = info.bounds
        self.init(
            mark: mark, bounds: CGRect(x: min(box.x0, box.x1), y: min(box.y0, box.y1), width: abs(box.x1 - box.x0), height: abs(box.y1 - box.y0)),
            abilities: abilities, subtype: String(engine: info.subtype), replyCount: Int(info.reply_count), isReply: info.is_reply != 0
        )
    }
}

private extension Mark.Kind {
    private static let pairs: [(Mark.Kind, qc_mark_kind)] = [
        (.highlight, QC_MARK_HIGHLIGHT), (.underline, QC_MARK_UNDERLINE), (.strikeout, QC_MARK_STRIKEOUT), (.squiggly, QC_MARK_SQUIGGLY),
        (.ink, QC_MARK_INK), (.line, QC_MARK_LINE), (.arrow, QC_MARK_ARROW), (.rectangle, QC_MARK_RECTANGLE), (.ellipse, QC_MARK_ELLIPSE),
        (.note, QC_MARK_NOTE), (.stamp, QC_MARK_STAMP)
    ]

    init(_ kind: qc_mark_kind) { self = Self.pairs.first { $0.1 == kind }?.0 ?? .other }
    var core: qc_mark_kind { Self.pairs.first { $0.0 == self }?.1 ?? QC_MARK_OTHER }
}

private extension MarkPermissions.Signature {
    init(_ signature: qc_marks_signature) {
        switch signature {
        case QC_MARKS_KEEPS_SIGNATURE: self = .keeps
        case QC_MARKS_BREAKS_SIGNATURE: self = .breaks
        default: self = .unsigned
        }
    }
}

private extension MarkShape.Step {
    init(_ step: qc_ink_step) {
        func point(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y) }
        switch step.verb {
        case QC_INK_MOVE: self = .move(point(step.x.0, step.y.0))
        case QC_INK_LINE: self = .line(point(step.x.0, step.y.0))
        case QC_INK_CURVE: self = .curve(point(step.x.0, step.y.0), point(step.x.1, step.y.1), point(step.x.2, step.y.2))
        default: self = .close
        }
    }
}

private extension qc_ink_step {
    init(_ step: MarkShape.Step) {
        self.init()
        switch step {
        case .move(let end): (verb, x.0, y.0) = (QC_INK_MOVE, end.x, end.y)
        case .line(let end): (verb, x.0, y.0) = (QC_INK_LINE, end.x, end.y)
        case .curve(let first, let second, let end):
            verb = QC_INK_CURVE
            x = (first.x, second.x, end.x)
            y = (first.y, second.y, end.y)
        case .close: verb = QC_INK_CLOSE
        }
    }
}
