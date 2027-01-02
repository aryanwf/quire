import CQuireCore
import Foundation

enum InkError: Error, Equatable, LocalizedError {
    case nothingDrawn
    case nothingTyped
    case nothingOnPhoto
    /// Too dark, blurred or full of other things.
    case unclearPhoto
    case missingLetter(String)
    case tooDetailed
    case internalError

    var errorDescription: String? {
        switch self {
        case .nothingDrawn: return "Nothing was drawn yet."
        case .nothingTyped: return "Nothing was typed yet."
        case .nothingOnPhoto: return "There's no signature to be found on this photo."
        case .unclearPhoto: return "The signature isn't clear on this photo. Use dark ink on white paper, in good light, with nothing else in the picture."
        case .missingLetter(let letter):
            return letter.isEmpty ? "This font doesn't have all of these letters. Choose another one." : "This font has no “\(letter)”. Choose another one."
        case .tooDetailed: return "This has too many details for a signature."
        case .internalError: return "Something went wrong, and no signature was made."
        }
    }
}

struct InkPoint: Equatable, Sendable {
    /// Any unit, y pointing down.
    var x: Double, y: Double
    /// Seconds from the start of the stroke.
    var time: Double
    /// 0 to 1, or nil if it isn't known.
    var force: Double?
}

/// Makes the shape of a signature from what was drawn, typed or photographed. Works on the engine's thread.
enum InkMaker {
    /// `nib` is the usual width of the line. A stroke with a single point is a dot.
    static func shape(strokes: [[InkPoint]], nib: Double) async throws -> SignatureShape {
        let strokes = strokes.filter { !$0.isEmpty }
        guard !strokes.isEmpty else { throw InkError.nothingDrawn }
        return try await make(ifNothing: .nothingDrawn) { ink, _ in
            let points = strokes.joined().map { qc_ink_point(x: $0.x, y: $0.y, time: $0.time, force: $0.force ?? -1) }
            guard let count = Int32(exactly: strokes.count), points.count <= Int(Int32.max) else { return QC_INK_ARGUMENT }
            return qc_ink_from_strokes(points, strokes.map { Int32($0.count) }, count, nib, &ink)
        }
    }

    /// One line of text. `font` is a TrueType or OpenType file.
    static func shape(text: String, font: Data, faceIndex: Int = 0) async throws -> SignatureShape {
        // C would stop reading there and leave out the rest.
        guard !text.utf8.contains(0) else { throw InkError.missingLetter("") }
        return try await make(ifNothing: .nothingTyped) { ink, missing in
            guard let face = Int32(exactly: faceIndex) else { return QC_INK_ARGUMENT }
            return font.withUnsafeBytes { bytes in
                qc_ink_from_text(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, face, text, &ink, &missing)
            }
        }
    }

    /// Dark ink on light paper, as rows of 8-bit grey.
    static func shape(photo rows: Data, width: Int, height: Int, bytesPerRow: Int) async throws -> SignatureShape {
        try await make(ifNothing: .nothingOnPhoto) { ink, _ in
            guard let columns = Int32(exactly: width), let lines = Int32(exactly: height), let stride = Int32(exactly: bytesPerRow),
                  columns > 0, lines > 0, stride >= columns, rows.count >= bytesPerRow * (height - 1) + width else { return QC_INK_ARGUMENT }
            return rows.withUnsafeBytes { bytes in
                qc_ink_from_photo(bytes.bindMemory(to: UInt8.self).baseAddress, columns, lines, stride, &ink)
            }
        }
    }

    private static func make(
        ifNothing nothing: InkError, _ work: @escaping @Sendable (inout OpaquePointer?, inout [CChar]) -> qc_ink_status
    ) async throws -> SignatureShape {
        try await EngineQueue.shared.run(.editing) { _ in
            var ink: OpaquePointer?
            var missing = [CChar](repeating: 0, count: 16)
            let status = work(&ink, &missing)
            defer { qc_ink_free(ink) }
            switch status {
            case QC_INK_OK: break
            case QC_INK_NOTHING: throw nothing
            case QC_INK_UNCLEAR: throw InkError.unclearPhoto
            case QC_INK_MISSING_LETTER: throw InkError.missingLetter(missing.withUnsafeBufferPointer { String(engine: $0.baseAddress) })
            default: throw InkError.internalError
            }
            guard let ink else { throw InkError.internalError }
            return try shape(of: ink)
        }
    }

    private static func shape(of ink: OpaquePointer) throws -> SignatureShape {
        let count = Int(qc_ink_step_count(ink))
        guard count > 0 else { throw InkError.internalError }
        guard count <= SignatureShape.maxSteps else { throw InkError.tooDetailed }
        var steps = [qc_ink_step](repeating: qc_ink_step(), count: count)
        qc_ink_get_steps(ink, &steps)
        var width = 0.0, height = 0.0
        qc_ink_get_size(ink, &width, &height)
        do {
            return try SignatureShape(width: width, height: height, steps: steps.map { step in
                let first = CGPoint(x: step.x.0, y: step.y.0)
                switch step.verb {
                case QC_INK_MOVE: return .move(first)
                case QC_INK_LINE: return .line(first)
                case QC_INK_CURVE: return .curve(first, CGPoint(x: step.x.1, y: step.y.1), CGPoint(x: step.x.2, y: step.y.2))
                case QC_INK_CLOSE: return .close
                default: throw InkError.internalError
                }
            })
        } catch {
            throw InkError.internalError
        }
    }
}
