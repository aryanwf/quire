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

struct PageLink: Equatable, Sendable {
    enum Target: Equatable, Sendable {
        case page(Int)
        case web(URL)
    }

    let area: CGRect
    let target: Target
}
