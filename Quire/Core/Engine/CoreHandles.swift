import CQuireCore
import Foundation

/// Owners of the engine's objects. Each keeps its document alive and is freed on the engine's thread, pages and
/// plans before the document. Use the pointers only there.
final class DocumentHandle: @unchecked Sendable {
    let pointer: OpaquePointer

    init(_ pointer: OpaquePointer) { self.pointer = pointer }

    deinit {
        nonisolated(unsafe) let pointer = pointer
        EngineQueue.shared.cleanUp { qc_doc_free(pointer) }
    }
}

final class PageHandle: @unchecked Sendable {
    let pointer: OpaquePointer
    let document: DocumentHandle

    init(_ pointer: OpaquePointer, of document: DocumentHandle) {
        self.pointer = pointer
        self.document = document
    }

    deinit {
        nonisolated(unsafe) let pointer = pointer
        let document = document
        EngineQueue.shared.cleanUp { withExtendedLifetime(document) { qc_page_free(pointer) } }
    }
}

final class PlanHandle: @unchecked Sendable {
    let pointer: OpaquePointer
    let document: DocumentHandle

    init(_ pointer: OpaquePointer, of document: DocumentHandle) {
        self.pointer = pointer
        self.document = document
    }

    deinit {
        nonisolated(unsafe) let pointer = pointer
        let document = document
        EngineQueue.shared.cleanUp { withExtendedLifetime(document) { qc_plan_free(pointer) } }
    }
}

extension String {
    init(engine text: UnsafePointer<CChar>?) {
        self = text.map { String(cString: $0) } ?? ""
    }
}

extension LineRefusalReason {
    init(_ reason: qc_reason) {
        switch reason {
        case QC_REASON_TYPE3_FONT: self = .type3Font
        case QC_REASON_INVISIBLE_TEXT: self = .invisibleText
        case QC_REASON_COMPLEX_SCRIPT: self = .complexScript
        case QC_REASON_VERTICAL_TEXT: self = .verticalText
        case QC_REASON_FONT_NOT_EMBEDDED: self = .fontNotEmbedded
        case QC_REASON_FONT_UNREADABLE: self = .fontUnreadable
        case QC_REASON_UNKNOWN_LETTERS: self = .unknownLetters
        case QC_REASON_UNSUPPORTED_ENCODING: self = .unsupportedEncoding
        case QC_REASON_READERS_DISAGREE: self = .readersDisagree
        case QC_REASON_DRAWN_TWICE: self = .drawnTwice
        case QC_REASON_CLIPPING_TEXT: self = .clippingText
        case QC_REASON_ALTERNATE_TEXT: self = .alternateText
        case QC_REASON_UNSUPPORTED_CONTENT: self = .unsupportedContent
        case QC_REASON_NO_PERMISSION: self = .noPermission
        case QC_REASON_HIDDEN_LAYER: self = .hiddenLayer
        case QC_REASON_NOT_VISIBLE: self = .notVisible
        default: self = .other
        }
    }
}

extension EditablePage.Kind {
    init(_ kind: qc_page_kind) {
        switch kind {
        case QC_PAGE_EMPTY: self = .empty
        case QC_PAGE_SCAN: self = .scan
        case QC_PAGE_ARTWORK: self = .artwork
        default: self = .text
        }
    }
}

extension FontStep {
    /// A step this code doesn't know counts as refused.
    init(_ step: qc_step) {
        switch step {
        case QC_STEP_KEPT: self = .kept
        case QC_STEP_ORIGINAL: self = .original
        case QC_STEP_COMPLETED: self = .completed
        case QC_STEP_MATCHED: self = .matched
        default: self = .refused
        }
    }
}

extension LineAnchor {
    init(_ anchor: qc_anchor) {
        switch anchor {
        case QC_ANCHOR_LEFT: self = .left
        case QC_ANCHOR_CENTER: self = .center
        case QC_ANCHOR_RIGHT: self = .right
        default: self = .automatic
        }
    }

    var core: qc_anchor {
        switch self {
        case .automatic: return QC_ANCHOR_AUTO
        case .left: return QC_ANCHOR_LEFT
        case .center: return QC_ANCHOR_CENTER
        case .right: return QC_ANCHOR_RIGHT
        }
    }
}
