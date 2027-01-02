import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The paper of the signature pad. What is drawn is measured from the middle of the line to sign on, so it stays there when the
/// phone is turned. If the paper gets too small for it, it is shown smaller.
struct PadSpace: Equatable, Sendable {
    let size: CGSize
    /// The line, as a part of the height.
    static let line = 0.7
    static let margin = 14.0
    /// Around the line, for a pen on paper of this size.
    static let nib = 3.0

    private(set) var scale = 1.0

    /// `ink` is the box of what was drawn so far, measured from the middle of the line.
    init(size: CGSize, ink: CGRect? = nil) {
        self.size = size
        guard let ink, !ink.isNull, size.width > 4 * Self.margin, size.height > 4 * Self.margin else { return }
        let side = size.width / 2 - Self.margin, above = size.height * Self.line - Self.margin, below = size.height * (1 - Self.line) - Self.margin
        func fit(_ room: Double, _ need: Double) -> Double { need > room ? max(room, 1) / need : 1 }
        scale = min(fit(side, -ink.minX), fit(side, ink.maxX), fit(above, -ink.minY), fit(below, ink.maxY))
    }

    var origin: CGPoint { CGPoint(x: size.width / 2, y: size.height * Self.line) }

    /// From the paper to what is stored.
    func ink(at place: CGPoint) -> CGPoint { CGPoint(x: (place.x - origin.x) / scale, y: (place.y - origin.y) / scale) }
    func place(of ink: CGPoint) -> CGPoint { CGPoint(x: origin.x + ink.x * scale, y: origin.y + ink.y * scale) }

    /// Where a typed or photographed signature goes on the paper: standing near the line, as large as there is room for.
    func box(for shape: CGSize) -> CGRect {
        let width = max(Double(shape.width), 1e-6), height = max(Double(shape.height), 1e-6)
        let room = CGSize(width: max(size.width - 2 * Self.margin, 1), height: max(size.height - 2 * Self.margin, 1))
        let fit = min(room.width * 0.8 / width, room.height * 0.7 / height), own = CGSize(width: width * fit, height: height * fit)
        let bottom = min(origin.y + own.height * 0.2, size.height - Self.margin)
        return CGRect(x: (size.width - own.width) / 2, y: max(bottom - own.height, Self.margin), width: own.width, height: own.height)
    }
}
