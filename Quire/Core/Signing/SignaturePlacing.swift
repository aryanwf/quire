import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Where a signature goes when a page is tapped: around the finger, upright for whoever looks at the page, about as large
/// as it would be by hand, and whole on the page.
enum SignaturePlacing {
    /// Points on a page of ordinary size.
    private static func room(for item: SignatureHand.Item) -> CGSize {
        switch item {
        case .signature: return CGSize(width: 160, height: 60)
        case .initials: return CGSize(width: 64, height: 40)
        case .date: return CGSize(width: 160, height: 9.5)
        }
    }

    /// `seenWidth` is how much of the page's width is on the screen, in its points. Close up, a signature gets smaller, because
    /// that is where a small line is being signed.
    static func frame(of shape: CGSize, as item: SignatureHand.Item, at point: CGPoint, pageSize: CGSize, seenWidth: Double) -> Placement {
        let page = CGSize(width: max(pageSize.width, 1), height: max(pageSize.height, 1)), room = room(for: item)
        // Posters get larger ones. On a narrow receipt it isn't made as small as the paper is.
        let size = max(min(page.width, page.height) / 612, 0.75), closeUp = min(1, max(seenWidth, 1) * 0.45 / (160 * size))
        let width = max(Double(shape.width), 1e-6), height = max(Double(shape.height), 1e-6)
        let scale = min(
            room.width * size * closeUp / width, room.height * size * closeUp / height, page.width * 0.9 / width, page.height * 0.9 / height
        )
        let own = CGSize(width: width * scale, height: height * scale)
        let x = min(max(point.x, own.width / 2), page.width - own.width / 2), y = min(max(point.y, own.height / 2), page.height - own.height / 2)
        return Placement(CGRect(x: x - own.width / 2, y: y - own.height / 2, width: own.width, height: own.height))
    }

    /// Into a signature field: as large as it fits, standing on the same side as the field's own text would. `turn` is clockwise.
    static func frame(of shape: CGSize, as item: SignatureHand.Item, in field: CGRect, turn: Int, pageSize: CGSize) -> Placement {
        let isSideways = turn % 180 != 0, width = max(Double(shape.width), 1e-6), height = max(Double(shape.height), 1e-6)
        let box = isSideways ? CGSize(width: field.height, height: field.width) : field.size
        let edge = min(2, Double(min(box.width, box.height)) * 0.08)
        var scale = min((Double(box.width) - 2 * edge) / width, (Double(box.height) - 2 * edge) / height)
        // A date isn't blown up to the height of a signature.
        if item == .date { scale = min(scale, room(for: .date).height * max(min(pageSize.width, pageSize.height) / 612, 0.75) * 1.3 / height) }
        let own = CGSize(width: width * scale, height: height * scale)
        return Placement(
            CGRect(x: field.midX - own.width / 2, y: field.midY - own.height / 2, width: own.width, height: own.height), angle: Double(turn) * .pi / 180
        )
    }

    static func mark(_ shape: SignatureShape, text: String, color: UInt32, at place: Placement, date: Date) -> Mark {
        Mark(id: Mark.newID(), kind: .stamp, points: place.corners, color: color, text: text, modified: date, shape: MarkShape(shape))
    }

    /// How far beside the page a tap still counts as one on its edge, in points.
    static func isOnPage(_ point: CGPoint, pageSize: CGSize, slack: Double) -> Bool {
        CGRect(origin: .zero, size: pageSize).insetBy(dx: -slack, dy: -slack).contains(point)
    }
}

extension MarkShape {
    init(_ shape: SignatureShape) {
        self.init(steps: shape.steps.map { step in
            switch step {
            case .move(let end): return .move(end)
            case .line(let end): return .line(end)
            case .curve(let first, let second, let end): return .curve(first, second, end)
            case .close: return .close
            }
        }, size: CGSize(width: shape.width, height: shape.height))
    }
}
