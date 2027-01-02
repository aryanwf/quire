import Foundation

struct InvalidShape: Error, Equatable, LocalizedError {
    var errorDescription: String? { "This signature is damaged." }
}

/// A signature as one filled shape of lines and curves, as in core/include/quire_path.h: from 0, 0 to its size, y
/// pointing down, non-zero winding. Its colour is chosen where it is used.
struct SignatureShape: Equatable, Sendable {
    enum Step: Equatable, Sendable {
        case move(CGPoint)
        case line(CGPoint)
        case curve(CGPoint, CGPoint, CGPoint)
        case close
    }

    static let maxSteps = 100_000
    static let maxSide = 1e6

    let width: Double
    let height: Double
    let steps: [Step]

    /// Numbers are rounded to the 32 bits they are stored with, so a stored shape equals the one it was made from.
    init(width: Double, height: Double, steps: [Step]) throws {
        self.width = Self.rounded(width)
        self.height = Self.rounded(height)
        guard (1...Self.maxSteps).contains(steps.count) else { throw InvalidShape() }
        self.steps = steps.map { step in
            switch step {
            case .move(let end): return .move(Self.rounded(end))
            case .line(let end): return .line(Self.rounded(end))
            case .curve(let first, let second, let end): return .curve(Self.rounded(first), Self.rounded(second), Self.rounded(end))
            case .close: return .close
            }
        }
        try check()
    }

    private func check() throws {
        for side in [width, height] where !(side > 0 && side <= Self.maxSide) { throw InvalidShape() }
        guard case .move = steps[0] else { throw InvalidShape() }
        // The control points of a curve can lie well outside the box that the curve itself stays in.
        let slack = max(width, height) * 0.01
        for step in steps {
            switch step {
            case .move(let end), .line(let end): try require(end, within: slack)
            case .curve(let first, let second, let end):
                try require(first, within: 4 * max(width, height))
                try require(second, within: 4 * max(width, height))
                try require(end, within: slack)
            case .close: break
            }
        }
    }

    private func require(_ point: CGPoint, within slack: Double) throws {
        // Written so that a value that isn't a number fails.
        guard Double(point.x) >= -slack, Double(point.x) <= width + slack,
              Double(point.y) >= -slack, Double(point.y) <= height + slack else { throw InvalidShape() }
    }

    private static func rounded(_ value: Double) -> Double { Double(Float(value)) }
    private static func rounded(_ point: CGPoint) -> CGPoint {
        CGPoint(x: rounded(Double(point.x)), y: rounded(Double(point.y)))
    }
}

/// One byte per step and four per number, all little-endian. Whatever reads it can't trust it.
extension SignatureShape: Codable {
    private static let format: UInt8 = 1

    init(from decoder: Decoder) throws {
        try self.init(encoded: decoder.singleValueContainer().decode(Data.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(encoded())
    }

    func encoded() -> Data {
        var data = Data([Self.format])
        func number(_ value: Double) {
            withUnsafeBytes(of: Float(value).bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        func step(_ verb: UInt8, _ points: CGPoint...) {
            data.append(verb)
            for point in points {
                number(Double(point.x))
                number(Double(point.y))
            }
        }
        number(width)
        number(height)
        for next in steps {
            switch next {
            case .move(let end): step(0, end)
            case .line(let end): step(1, end)
            case .curve(let first, let second, let end): step(2, first, second, end)
            case .close: step(3)
            }
        }
        return data
    }

    init(encoded data: Data) throws {
        var rest = data[...]
        func number() throws -> Double {
            guard rest.count >= 4 else { throw InvalidShape() }
            let bits = rest.prefix(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            rest = rest.dropFirst(4)
            return Double(Float(bitPattern: bits))
        }
        func point() throws -> CGPoint { try CGPoint(x: number(), y: number()) }

        guard rest.popFirst() == Self.format else { throw InvalidShape() }
        let width = try number(), height = try number()
        var steps: [Step] = []
        while let verb = rest.popFirst() {
            guard steps.count < Self.maxSteps else { throw InvalidShape() }
            switch verb {
            case 0: steps.append(.move(try point()))
            case 1: steps.append(.line(try point()))
            case 2: steps.append(.curve(try point(), try point(), try point()))
            case 3: steps.append(.close)
            default: throw InvalidShape()
            }
        }
        try self.init(width: width, height: height, steps: steps)
    }
}

struct SavedSignature: Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case signature, initials
    }

    let id: UUID
    let date: Date
    let kind: Kind
    let shape: SignatureShape
}
