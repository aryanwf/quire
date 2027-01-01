import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// What finding one's way around a document needs beyond drawing its pages. Separate from `OpenDocument`, so an
/// engine without text search still works: the reader then leaves those controls out.
protocol DocumentNavigator: Sendable {
    func outline() async -> [OutlineItem]
    /// A page's text in reading order. Empty for scans.
    func text(onPage page: Int) async -> String
    func hits(for search: PageTextSearch, onPage page: Int) async -> [SearchHit]
    func links(onPage page: Int) async -> [PageLink]
    /// The word at a point, or nil if there is none. Points are in fractions of the page as displayed.
    func word(at point: CGPoint, onPage page: Int) async -> PageSelection?
    /// Everything between two points, in reading order.
    func selection(from start: CGPoint, to end: CGPoint, onPage page: Int) async -> PageSelection?
}

struct OutlineItem: Identifiable, Equatable, Sendable {
    let id: Int
    let title: String
    let level: Int
    /// nil when the entry leads nowhere in this document.
    let page: Int?
}

/// Rectangles are in fractions of the page as displayed, from its top left.
struct SearchHit: Equatable, Sendable {
    let page: Int
    let excerpt: PageTextSearch.Excerpt
    /// One per line. Empty when the place on the page isn't known for certain.
    let areas: [CGRect]
}

/// Selected text on one page.
struct PageSelection: Equatable, Sendable {
    let page: Int
    let text: String
    /// One per line, in fractions of the page as displayed.
    let areas: [CGRect]
    /// The author of the document allows it.
    let canCopy: Bool

    /// Just inside the first and the last letter. Selecting from one to the other gives the same again.
    var start: CGPoint { areas.first.map { CGPoint(x: $0.minX + min($0.width, $0.height) * 0.05, y: $0.midY) } ?? .zero }
    var end: CGPoint { areas.last.map { CGPoint(x: $0.maxX - min($0.width, $0.height) * 0.05, y: $0.midY) } ?? .zero }
}

struct PageLink: Equatable, Sendable {
    enum Target: Equatable, Sendable {
        case page(Int)
        case web(URL)
    }

    let area: CGRect
    let target: Target
}
