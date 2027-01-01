import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// What the app needs from a PDF engine. The interface knows only these protocols, so the engine behind them
/// can be replaced by changing `DocumentEngines.current`.
protocol DocumentEngine: Sendable {
    func open(_ url: URL) async throws -> any OpenDocument
}

protocol OpenDocument: AnyObject, Sendable {
    /// Page sizes in points, with the page's rotation applied.
    var pageSizes: [CGSize] { get }
    /// nil when the engine can't change text. The interface then says so.
    var textEditor: (any TextEditor)? { get }

    /// Draws a page `pixelWidth` pixels wide.
    /// The image can be smaller than asked for, because a page isn't drawn with more pixels than `DrawingLimits` allows.
    func renderPage(_ index: Int, pixelWidth: Int) async throws -> CGImage

    /// Draws only `region` of a page that is `pixelWidth` pixels wide, for zooming in. The region is in those
    /// pixels, from the top left, and is cut at the edges of the page.
    func renderRegion(_ region: CGRect, ofPage index: Int, pixelWidth: Int) async throws -> CGImage
}

extension OpenDocument {
    func renderRegion(_ region: CGRect, ofPage index: Int, pixelWidth: Int) async throws -> CGImage {
        let page = try await renderPage(index, pixelWidth: pixelWidth)
        guard page.width == pixelWidth, let part = page.cropping(to: region.integral) else {
            throw DocumentError.unreadable("this part of page \(index + 1) couldn't be drawn")
        }
        return part
    }

    /// The full editing model, for engines that have one.
    var lineEditor: (any LineEditor)? { textEditor as? any LineEditor }
}

enum DrawingLimits {
    /// A whole page, 4 bytes each. Zooming further needs regions.
    static let pagePixels = 16_000_000
    /// One region. About two iPhone screens.
    static let regionPixels = 8_000_000
    /// The widest a page can be while drawing regions of it.
    static let pageSide = 60_000
}

protocol TextEditor: AnyObject, Sendable {
    func lines(onPage index: Int) async throws -> [TextLine]
    /// Changes nothing unless the result is `.replaced`, which is returned only after the saved text was read back.
    func replace(_ line: TextLine, with text: String) async throws -> TextEditResult
    func save(to url: URL) async throws
}

struct TextLine: Identifiable, Hashable, Sendable {
    let id: Int
    let page: Int
    let text: String
    /// In points, from the top left of the page as displayed.
    let bounds: CGRect
}

enum TextEditResult: Equatable, Sendable {
    enum FontSource: Equatable, Sendable {
        case original
        case completed(from: String)
        case matched(chosen: String)
    }

    case replaced(font: String, source: FontSource)
    case refused(reason: String)
}

enum DocumentEngines {
    static let current: any DocumentEngine = QuireEngine()
}
