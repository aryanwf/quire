import CQuireCore
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A signature while it is being drawn. Every picture of it has the outline that is stored in the end, so nothing jumps when the
/// finger leaves or Done is touched.
struct InkDrawing {
    /// The usual width of the line, in the unit of the points.
    let nib: Double
    private(set) var strokes: [[InkPoint]] = []
    /// The outline of the strokes that are finished.
    private(set) var done: [MarkShape.Step] = []
    /// The outline of the one below the finger.
    private(set) var live: [MarkShape.Step] = []
    private var current: [InkPoint] = []

    init(nib: Double) {
        self.nib = nib
    }

    var isEmpty: Bool { strokes.isEmpty && current.isEmpty }
    /// Of the points, without the width of the line.
    private(set) var box = CGRect.null
    /// A dot or a slip of the finger isn't a signature.
    var isSignature: Bool { !box.isNull && max(box.width, box.height) >= 5 * nib }

    /// The whole stroke so far.
    mutating func follow(_ points: [InkPoint]) {
        current = points
        live = Self.outline(points, nib: nib)
    }

    /// The finger left.
    mutating func finish() {
        guard !current.isEmpty else { return }
        strokes.append(current)
        box = box.union(CGRect(around: current.map { CGPoint(x: $0.x, y: $0.y) }))
        done += live
        drop()
    }

    mutating func drop() {
        current = []
        live = []
    }

    mutating func clear() { self = InkDrawing(nib: nib) }

    func shape() throws -> SignatureShape { try InkMaker.drawn(strokes, nib: nib).shape }

    private static func outline(_ points: [InkPoint], nib: Double) -> [MarkShape.Step] {
        guard let drawn = try? InkMaker.drawn([points], nib: nib) else { return [] }
        func moved(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x + drawn.origin.x, y: point.y + drawn.origin.y) }
        return MarkShape(drawn.shape).steps.map { step in
            switch step {
            case .move(let end): return .move(moved(end))
            case .line(let end): return .line(moved(end))
            case .curve(let first, let second, let end): return .curve(moved(first), moved(second), moved(end))
            case .close: return .close
            }
        }
    }
}

extension InkMaker {
    /// The shape of strokes, and where its box begins among their points. Runs at once on any thread: strokes need no document
    /// and no font, and a picture on the way mustn't hold up the finger.
    static func drawn(_ strokes: [[InkPoint]], nib: Double) throws -> (shape: SignatureShape, origin: CGPoint) {
        let strokes = strokes.filter { !$0.isEmpty }
        guard !strokes.isEmpty else { throw InkError.nothingDrawn }
        let points = strokes.joined().map { qc_ink_point(x: $0.x, y: $0.y, time: $0.time, force: $0.force ?? -1) }
        guard let count = Int32(exactly: strokes.count), points.count <= Int(Int32.max) else { throw InkError.internalError }
        var ink: OpaquePointer?
        let status = qc_ink_from_strokes(points, strokes.map { Int32($0.count) }, count, nib, &ink)
        defer { qc_ink_free(ink) }
        guard status != QC_INK_NOTHING else { throw InkError.nothingDrawn }
        guard status == QC_INK_OK, let ink else { throw InkError.internalError }
        var x = 0.0, y = 0.0
        qc_ink_get_origin(ink, &x, &y)
        return (try shape(of: ink), CGPoint(x: x, y: y))
    }

    /// The first of the texts that the font can draw whole.
    static func shape(firstOf texts: [String], font: Data) async throws -> (text: String, shape: SignatureShape) {
        var problem: any Error = InkError.nothingTyped
        for text in texts {
            do {
                return (text, try await shape(text: text, font: font))
            } catch InkError.missingLetter(let letter) {
                problem = InkError.missingLetter(letter)
            }
        }
        throw problem
    }
}
