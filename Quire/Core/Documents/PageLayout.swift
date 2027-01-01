import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Pages stacked in one column, each as wide as the screen. Frames are computed once; finding the visible pages is
/// a binary search, so a document with thousands of pages scrolls like a short one.
struct PageLayout: Equatable, Sendable {
    let width: CGFloat
    let gap: CGFloat
    private let tops: [CGFloat]
    private let heights: [CGFloat]

    init(pageSizes: [CGSize], width: CGFloat, gap: CGFloat) {
        self.width = width
        self.gap = gap
        var tops: [CGFloat] = []
        var heights: [CGFloat] = []
        tops.reserveCapacity(pageSizes.count)
        heights.reserveCapacity(pageSizes.count)
        var top: CGFloat = 0
        for size in pageSizes {
            let height = (width * Self.aspect(size)).rounded()
            tops.append(top)
            heights.append(height)
            top += height + gap
        }
        self.tops = tops
        self.heights = heights
    }

    var pageCount: Int { tops.count }
    var height: CGFloat { pageCount == 0 ? 0 : tops[pageCount - 1] + heights[pageCount - 1] }

    func frame(of page: Int) -> CGRect {
        CGRect(x: 0, y: tops[page], width: width, height: heights[page])
    }

    /// The page at a height, or the one before it when that is a gap.
    func page(at y: CGFloat) -> Int {
        var low = 0
        var high = pageCount
        while low < high {
            let middle = (low + high) / 2
            if tops[middle] <= y { low = middle + 1 } else { high = middle }
        }
        return max(0, low - 1)
    }

    func pages(from top: CGFloat, to bottom: CGFloat) -> Range<Int> {
        guard pageCount > 0, bottom >= top, bottom >= 0, top <= height else { return 0..<0 }
        return page(at: top)..<(page(at: bottom) + 1)
    }

    func position(at y: CGFloat) -> ReadingPosition {
        guard pageCount > 0 else { return ReadingPosition() }
        let index = page(at: y)
        return ReadingPosition(page: index, offset: Double(min(max((y - tops[index]) / heights[index], 0), 1)))
    }

    /// Positions come from storage, so the page may no longer exist.
    func y(of position: ReadingPosition) -> CGFloat {
        guard pageCount > 0 else { return 0 }
        let index = min(max(position.page, 0), pageCount - 1)
        let offset = position.offset.isFinite ? min(max(position.offset, 0), 1) : 0
        return tops[index] + heights[index] * CGFloat(offset)
    }

    /// Height divided by width. Broken sizes count as A4, and extreme ones stay tall enough to see.
    static func aspect(_ size: CGSize) -> CGFloat {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return 1.414 }
        return min(max(size.height / size.width, 0.02), 50)
    }

    /// How many pixels wide to draw a page, without going over the memory one picture may take.
    static func pixelWidth(for size: CGSize, width: CGFloat, scale: CGFloat, maxPixels: CGFloat) -> Int {
        let wanted = width * scale
        let limit = (maxPixels / aspect(size)).squareRoot()
        return max(1, Int(min(wanted, limit).rounded(.down)))
    }
}

enum PageGeometry {
    /// The way back for a point: from fractions of the page as displayed to the page's own space.
    static func own(_ point: CGPoint, cropBox: CGRect, rotation: Int) -> CGPoint {
        let x = point.x, y = point.y, u: CGFloat, v: CGFloat
        switch ((rotation % 360) + 360) % 360 {
        case 90: (u, v) = (y, x)
        case 180: (u, v) = (1 - x, y)
        case 270: (u, v) = (1 - y, 1 - x)
        default: (u, v) = (x, 1 - y)
        }
        return CGPoint(x: cropBox.minX + u * cropBox.width, y: cropBox.minY + v * cropBox.height)
    }

    /// Converts a rectangle from a page's own space (origin bottom left, before rotation) to points from the top left
    /// of the page as displayed.
    static func displayed(_ rect: CGRect, cropBox: CGRect, rotation: Int) -> CGRect {
        let x = rect.minX - cropBox.minX
        let y = rect.minY - cropBox.minY
        switch ((rotation % 360) + 360) % 360 {
        case 90: return CGRect(x: y, y: x, width: rect.height, height: rect.width)
        case 180: return CGRect(x: cropBox.width - x - rect.width, y: y, width: rect.width, height: rect.height)
        case 270: return CGRect(x: cropBox.height - y - rect.height, y: cropBox.width - x - rect.width, width: rect.height, height: rect.width)
        default: return CGRect(x: x, y: cropBox.height - y - rect.height, width: rect.width, height: rect.height)
        }
    }
}
