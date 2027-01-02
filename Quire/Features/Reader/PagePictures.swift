import Accelerate
import CoreGraphics
import UIKit

/// A document that can draw part of a page. Needed to stay sharp at high zoom on very large pages, where a picture
/// of the whole page wouldn't fit in memory.
protocol PageRegionRendering: AnyObject {
    /// Draws `region` of a page that is `pixelWidth` pixels wide. The region is in those pixels, from the top left.
    func renderRegion(_ region: CGRect, ofPage index: Int, pixelWidth: Int) async throws -> CGImage
}

extension QuireDocument: PageRegionRendering {}

/// Draws pages for the screen, off the main thread, and remembers the recent ones.
final class PagePictures: @unchecked Sendable {
    /// 64 MB for a whole page, so zooming far into one can't exhaust the memory. Beyond it pages get softer, not blank.
    static let maxPixels: CGFloat = 16_000_000
    static let maxRegionPixels: CGFloat = 7_500_000
    /// The longest side of a page while drawing a part of it.
    static let maxPageSide: CGFloat = 60_000

    private let document: any OpenDocument
    private let recent = NSCache<NSString, CGImage>()
    private let lock = NSLock()
    /// How often a page looked different. Pictures from before have another name.
    private var changes: [Int: Int] = [:]

    init(document: any OpenDocument) {
        self.document = document
        recent.totalCostLimit = 120_000_000
    }

    func recentPage(_ index: Int, pixelWidth: Int, isNight: Bool) -> CGImage? {
        recent.object(forKey: key(index, pixelWidth, isNight))
    }

    func page(_ index: Int, pixelWidth: Int, isNight: Bool) async throws -> CGImage {
        let name = key(index, pixelWidth, isNight)
        if let image = recent.object(forKey: name) { return image }
        var image = try await document.renderPage(index, pixelWidth: pixelWidth)
        if isNight { image = await Self.night(image) }
        try Task.checkCancellation()
        recent.setObject(image, forKey: name, cost: image.bytesPerRow * image.height)
        return image
    }

    /// A sharper picture of what is on screen: the region itself when the engine can draw one, else the whole page
    /// as large as memory allows. Returns the part of the page that the picture covers.
    func detail(_ index: Int, region: CGRect, pageWidth: CGFloat, scale: CGFloat, maxPixels: CGFloat, isNight: Bool) async throws -> (CGImage, CGRect)? {
        let size = document.pageSizes[index]
        var image: CGImage
        var area = CGRect(x: 0, y: 0, width: 1, height: 1)
        if let regions = document as? any PageRegionRendering {
            area = region.insetBy(dx: -region.width / 4, dy: -region.height / 4).intersection(area)
            guard !area.isEmpty else { return nil }
            let shape = CGSize(width: area.width, height: area.height * PageLayout.aspect(size))
            let part = PageLayout.pixelWidth(for: shape, width: pageWidth * area.width, scale: scale, maxPixels: min(maxPixels, Self.maxRegionPixels))
            let width = min(CGFloat(part) / area.width, Self.maxPageSide / max(1, PageLayout.aspect(size))).rounded(.down)
            let height = width * PageLayout.aspect(size)
            let pixels = CGRect(x: area.minX * width, y: area.minY * height, width: area.width * width, height: area.height * height)
                .integral.intersection(CGRect(x: 0, y: 0, width: width, height: height.rounded(.up)))
            image = try await regions.renderRegion(pixels, ofPage: index, pixelWidth: Int(width))
            area = CGRect(x: pixels.minX / width, y: pixels.minY / height, width: pixels.width / width, height: pixels.height / height)
        } else {
            let width = PageLayout.pixelWidth(for: size, width: pageWidth, scale: scale, maxPixels: maxPixels)
            image = try await document.renderPage(index, pixelWidth: width)
        }
        if isNight { image = await Self.night(image) }
        try Task.checkCancellation()
        return (image, area)
    }

    func forget(_ index: Int) { lock.withLock { changes[index, default: 0] += 1 } }

    func forgetAll() {
        recent.removeAllObjects()
    }

    private func key(_ index: Int, _ pixelWidth: Int, _ isNight: Bool) -> NSString {
        "\(index)/\(lock.withLock { changes[index] ?? 0 })/\(pixelWidth)/\(isNight)" as NSString
    }

    static func night(_ image: CGImage) async -> CGImage { await recolored(image, by: NightColors.matrix) ?? image }

    /// `rows` are as in `NightColors.matrix`.
    static func recolored(_ image: CGImage, by rows: [[Double]]) async -> CGImage? {
        await Task.detached(priority: .userInitiated) { apply(rows, to: image) }.value
    }

    private static func apply(_ rows: [[Double]], to image: CGImage) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let data = context.data else { return nil }
        var source = vImage_Buffer(data: data, height: vImagePixelCount(image.height), width: vImagePixelCount(image.width), rowBytes: context.bytesPerRow)
        var target = source
        let divisor = 4096.0
        // vImage wants one row per source channel; the matrix has one per result channel.
        var factors = [Int16](repeating: 0, count: 16)
        var constants = [Int32](repeating: 0, count: 4)
        for result in 0..<3 {
            for channel in 0..<3 {
                factors[channel * 4 + result] = Int16((rows[result][channel] * divisor).rounded())
            }
            constants[result] = Int32((rows[result][3] * 255 * divisor + divisor / 2).rounded())
        }
        factors[15] = Int16(divisor)
        let status = vImageMatrixMultiply_ARGB8888(&source, &target, factors, Int32(divisor), nil, constants, vImage_Flags(kvImageNoFlags))
        return status == kvImageNoError ? context.makeImage() : nil
    }
}
