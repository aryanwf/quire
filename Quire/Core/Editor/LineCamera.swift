import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// How close to go to a line, so that it can be read while it is typed, and what has to be drawn around it.
enum LineCamera {
    /// The size, on the screen, at which letters are comfortable to read.
    static let comfortable: CGFloat = 19
    private static let readable: CGFloat = 13

    /// `fontSize` is the size on the screen without zoom, `length` that of the line, `room` what is free along it.
    /// Never further away than `current`.
    static func zoom(fontSize: CGFloat, length: CGFloat, room: CGFloat, current: CGFloat, most: CGFloat) -> CGFloat {
        guard fontSize > 0, fontSize.isFinite, room > 0 else { return current }
        var zoom = comfortable / fontSize
        // The whole line, if that is still readable. Otherwise the page follows the caret.
        if length > 0, length * zoom > room { zoom = min(zoom, max(room / length, readable / fontSize)) }
        return min(max(zoom, current), most)
    }

    /// How far to move, along one axis, so that `low...high` lies between `start` and `end`. If it doesn't fit, the
    /// part around `focus` does.
    static func shift(low: CGFloat, high: CGFloat, focus: CGFloat, start: CGFloat, end: CGFloat) -> CGFloat {
        guard end > start else { return 0 }
        var low = low, high = high
        if high - low > end - start {
            // Everything that fits, with the focus inside and not at the edge.
            let margin = min((end - start) * 0.2, 60)
            low = min(max(low, focus - margin), focus)
            high = max(min(high, focus + margin), focus)
        }
        if low < start { return start - low }
        if high > end { return end - high }
        return 0
    }

    /// The part of the page that shows a line, in fractions of the page: from edge to edge for upright and sideways
    /// text, so that it stays the same while the text grows.
    static func strip(around areas: [CGRect], fontSize: CGFloat, angle: Double, page: CGSize) -> CGRect {
        let margin = max(fontSize, 2) * 0.6
        var area = areas.reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -margin, dy: -margin)
        let turns = angle / 90
        if abs(turns - turns.rounded()) < 0.01 {
            if Int(turns.rounded()) % 2 == 0 {
                area = CGRect(x: 0, y: area.minY, width: page.width, height: area.height)
            } else {
                area = CGRect(x: area.minX, y: 0, width: area.width, height: page.height)
            }
        } else {
            area = area.insetBy(dx: -4 * fontSize, dy: -4 * fontSize)
        }
        area = area.intersection(CGRect(origin: .zero, size: page))
        guard !area.isNull, page.width > 0, page.height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        return CGRect(x: area.minX / page.width, y: area.minY / page.height, width: area.width / page.width, height: area.height / page.height)
    }
}
