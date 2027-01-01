import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A part of a page, in the pixels of the page at the size it is shown, from the top left.
struct PagePart: Equatable, Sendable {
    let pageWidth: Int, pageHeight: Int
    let left: Int, top: Int, width: Int, height: Int

    /// `area` is in fractions of the page. The part is drawn smaller than asked for if it would have too many pixels.
    init?(area: CGRect, of pageSize: CGSize, pageWidth wanted: CGFloat, maxPixels: CGFloat = 7_500_000) {
        let area = area.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !area.isNull, area.width > 0, area.height > 0, pageSize.width > 0, pageSize.height > 0, wanted.isFinite, wanted >= 1 else { return nil }
        let aspect = pageSize.height / pageSize.width
        let most = (maxPixels / (area.width * area.height * aspect)).squareRoot()
        let side = CGFloat(DrawingLimits.pageSide)
        let pageWidth = Int(min(wanted, most, side, side / aspect).rounded(.down))
        guard pageWidth >= 1 else { return nil }
        self.pageWidth = pageWidth
        pageHeight = Self.pageHeight(for: pageSize, width: pageWidth)
        left = min(Int(area.minX * CGFloat(pageWidth)), pageWidth - 1)
        top = min(Int(area.minY * CGFloat(pageHeight)), pageHeight - 1)
        width = min(Int((area.maxX * CGFloat(pageWidth)).rounded(.up)), pageWidth) - left
        height = min(Int((area.maxY * CGFloat(pageHeight)).rounded(.up)), pageHeight) - top
        guard width > 0, height > 0 else { return nil }
    }

    /// What it covers, in fractions of the page.
    var area: CGRect {
        CGRect(
            x: CGFloat(left) / CGFloat(pageWidth), y: CGFloat(top) / CGFloat(pageHeight),
            width: CGFloat(width) / CGFloat(pageWidth), height: CGFloat(height) / CGFloat(pageHeight)
        )
    }

    static func pageHeight(for size: CGSize, width: Int) -> Int {
        Int(min(max(Double(width) * size.height / size.width, 1), Double(DrawingLimits.pageSide)).rounded())
    }
}

/// The page around a line that is being typed. Never drawn into again.
final class LineBackdrop: @unchecked Sendable {
    let part: PagePart
    let pixels: PixelBuffer

    init(part: PagePart, pixels: PixelBuffer) {
        self.part = part
        self.pixels = pixels
    }
}
