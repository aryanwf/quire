import CoreGraphics
import Foundation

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
    func renderPage(_ index: Int, pixelWidth: Int) async throws -> CGImage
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
    static let current: any DocumentEngine = PDFKitStandInEngine()
}
