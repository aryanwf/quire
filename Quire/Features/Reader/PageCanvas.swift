import SwiftUI
import UIKit

struct PageCanvas: UIViewRepresentable {
    let session: ReaderSession
    let insets: EdgeInsets
    let isNight: Bool
    let bookmarks: [Int]
    let highlights: PageHighlights?

    func makeUIView(context: Context) -> PageCanvasView {
        let canvas = PageCanvasView(document: session.document, position: session.position, isNight: isNight)
        canvas.text = { [weak session] page in await session?.navigator?.text(onPage: page) }
        canvas.onFirstPicture = { [weak session] in session?.firstPageDrawn() }
        canvas.onTap = { [weak session] page, point in session?.tapped(page: page, at: point) }
        canvas.onPageChange = { [weak session] page in session?.pageChanged(page) }
        canvas.onScroll = { [weak session] in session?.scrolled() }
        canvas.onSettle = { [weak session] position in session?.settled(at: position) }
        canvas.onSwipeBack = { [weak session] in session?.close() }
        session.canvas = canvas
        return canvas
    }

    func updateUIView(_ canvas: PageCanvasView, context: Context) {
        canvas.pageInsets = UIEdgeInsets(
            top: insets.top + ReaderMetrics.topBar + Spacing.xs, left: insets.leading,
            bottom: insets.bottom + ReaderMetrics.dock + Spacing.md, right: insets.trailing
        )
        canvas.isNight = isNight
        canvas.bookmarks = Set(bookmarks)
        canvas.highlights = highlights
    }
}

/// The pages, in one continuous column. Only the pages near the screen exist; the others are just numbers in `PageLayout`.
final class PageCanvasView: UIView, UIScrollViewDelegate {
    /// nil while the text can't be read yet.
    var text: ((Int) async -> String?)?
    var onFirstPicture: (() -> Void)?
    /// The point is in fractions of the page.
    var onTap: ((Int, CGPoint) -> Void)?
    var onPageChange: ((Int) -> Void)?
    var onScroll: (() -> Void)?
    var onSettle: ((ReadingPosition) -> Void)?
    var onSwipeBack: (() -> Void)?

    var pageInsets = UIEdgeInsets.zero {
        didSet {
            guard pageInsets != oldValue else { return }
            if pageInsets.left == oldValue.left, pageInsets.right == oldValue.right, laidOut != nil {
                // The keyboard or the status bar came or went. Zoom and place stay.
                centre()
                updateTiles()
            } else {
                setNeedsLayout()
            }
        }
    }
    var isNight: Bool {
        didSet { if isNight != oldValue { redraw() } }
    }
    var bookmarks: Set<Int> = [] {
        didSet { if bookmarks != oldValue { decorate() } }
    }
    var highlights: PageHighlights? {
        didSet { if highlights != oldValue { decorate() } }
    }

    private let document: any OpenDocument
    private let pictures: PagePictures
    private let scroll = UIScrollView()
    private let content = UIView()
    private var tiles: [Int: PageTile] = [:]
    private var layout: PageLayout
    private var position: ReadingPosition
    private var laidOut: (size: CGSize, left: CGFloat, right: CGFloat)?
    /// The page someone asked for. It counts as the current one until they scroll, even if more of the next one shows.
    private var requestedPage: Int?
    private var currentPage = -1
    private var isScrubbing = false
    private var isArranging = false

    private static let gap: CGFloat = 10
    private static let maxZoom: CGFloat = 8

    init(document: any OpenDocument, position: ReadingPosition, isNight: Bool) {
        self.document = document
        self.position = position
        self.isNight = isNight
        pictures = PagePictures(document: document)
        layout = PageLayout(pageSizes: [], width: 0, gap: Self.gap)
        super.init(frame: .zero)

        scroll.delegate = self
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = Self.maxZoom
        scroll.bouncesZoom = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.scrollsToTop = true
        scroll.addSubview(content)
        addSubview(scroll)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        doubleTap.numberOfTapsRequired = 2
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.require(toFail: doubleTap)
        let back = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(swipedBack))
        back.edges = .left
        scroll.panGestureRecognizer.require(toFail: back)
        [doubleTap, tap, back].forEach(addGestureRecognizer)

        NotificationCenter.default.addObserver(self, selector: #selector(voiceOverChanged), name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(memoryIsLow), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    // MARK: Commands

    func show(_ position: ReadingPosition) {
        self.position = position
        requestedPage = position.page
        guard laidOut != nil else { return }
        move(toTop: layout.y(of: position))
        settle()
    }

    /// Called for every step of a drag over the page tab. Pages are drawn once the finger rests on them.
    func scrub(to page: Int) {
        isScrubbing = true
        position = ReadingPosition(page: page)
        requestedPage = page
        move(toTop: layout.y(of: position))
    }

    func endScrubbing() {
        isScrubbing = false
        settle()
    }

    /// Brings a place on a page into the upper half of the screen.
    func show(page: Int, area: CGRect?) {
        guard laidOut != nil, document.pageSizes.indices.contains(page) else { return }
        guard let area else { return show(ReadingPosition(page: page)) }
        requestedPage = page
        let frame = layout.frame(of: page)
        let zoom = scroll.zoomScale
        let free = bounds.height - scroll.contentInset.top - pageInsets.bottom
        let middle = CGPoint(x: frame.minX + area.midX * frame.width, y: frame.minY + area.midY * frame.height)
        setOffset(CGPoint(x: middle.x * zoom - bounds.width / 2, y: middle.y * zoom - scroll.contentInset.top - free / 3))
        settle()
    }

    func zoom(to scale: CGFloat, around point: CGPoint, animated: Bool) {
        let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
        let rect = CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
        scroll.zoom(to: rect, animated: animated)
        if !animated { settle() }
    }

    #if targetEnvironment(simulator)
    func zoomForScreenshot(page: Int) {
        let frame = layout.frame(of: page)
        zoom(to: 5, around: CGPoint(x: frame.width * 0.35, y: frame.minY + frame.height * 0.45), animated: false)
    }
    #endif

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if let laidOut, laidOut.size == bounds.size, laidOut.left == pageInsets.left, laidOut.right == pageInsets.right { return }
        let isFirst = laidOut == nil
        laidOut = (bounds.size, pageInsets.left, pageInsets.right)
        if isFirst { requestedPage = position.page }
        isArranging = true
        scroll.frame = bounds
        scroll.setZoomScale(1, animated: false)
        layout = PageLayout(pageSizes: document.pageSizes, width: bounds.width - pageInsets.left - pageInsets.right, gap: Self.gap)
        content.frame = CGRect(x: 0, y: 0, width: layout.width, height: layout.height)
        scroll.contentSize = content.frame.size
        centre()
        for tile in tiles.values { tile.cancel(); tile.removeFromSuperview() }
        tiles = [:]
        isArranging = false
        move(toTop: layout.y(of: position))
        if !isFirst { settle() }
    }

    /// A document shorter than the screen sits in the middle of it.
    private func centre() {
        let free = bounds.height - layout.height * scroll.zoomScale
        let top = max(pageInsets.top, min(free / 2, free - pageInsets.bottom))
        scroll.contentInset = UIEdgeInsets(top: top, left: pageInsets.left, bottom: pageInsets.bottom, right: pageInsets.right)
    }

    private func move(toTop y: CGFloat) {
        setOffset(CGPoint(x: scroll.contentOffset.x, y: y * scroll.zoomScale - scroll.contentInset.top))
    }

    private func setOffset(_ offset: CGPoint) {
        let inset = scroll.contentInset
        let size = CGSize(width: layout.width * scroll.zoomScale, height: layout.height * scroll.zoomScale)
        let x = min(max(offset.x, -inset.left), max(size.width + inset.right - bounds.width, -inset.left))
        let y = min(max(offset.y, -inset.top), max(size.height + inset.bottom - bounds.height, -inset.top))
        scroll.setContentOffset(CGPoint(x: x, y: y), animated: false)
        updateTiles()
    }

    private var visibleRect: CGRect {
        let zoom = scroll.zoomScale
        return CGRect(x: scroll.contentOffset.x / zoom, y: scroll.contentOffset.y / zoom, width: bounds.width / zoom, height: bounds.height / zoom)
    }

    // MARK: Pages

    private func updateTiles() {
        guard laidOut != nil, !isArranging else { return }
        let visible = visibleRect
        let near = layout.pages(from: visible.minY - visible.height, to: visible.maxY + visible.height)
        var changed = false
        for (page, tile) in tiles where !near.contains(page) {
            tile.cancel()
            tile.removeFromSuperview()
            tiles[page] = nil
            changed = true
        }
        // What is on the screen is drawn before what is next to it.
        let middle = layout.page(at: visible.midY)
        for page in near.sorted(by: { abs($0 - middle) < abs($1 - middle) }) where tiles[page] == nil {
            let tile = PageTile(page: page, pageCount: document.pageSizes.count)
            tile.frame = layout.frame(of: page)
            tile.decorate(isBookmarked: bookmarks.contains(page), highlights: highlights)
            tiles[page] = tile
            content.addSubview(tile)
            draw(tile)
            if UIAccessibility.isVoiceOverRunning, let text { tile.readText(text) }
            changed = true
        }
        if changed {
            content.accessibilityElements = tiles.keys.sorted().compactMap { tiles[$0] }
        }
        let page = requestedPage ?? pageBeingRead
        if page != currentPage, layout.pageCount > 0 {
            currentPage = page
            onPageChange?(page)
        }
    }

    /// The page a little below the top, where the eyes are. At the very end it is the last one.
    private var pageBeingRead: Int {
        let end = layout.height * scroll.zoomScale + scroll.contentInset.bottom - bounds.height
        if scroll.contentOffset.y >= end - 1, end > -scroll.contentInset.top { return layout.pageCount - 1 }
        let free = bounds.height - scroll.contentInset.top - scroll.contentInset.bottom
        return layout.page(at: (scroll.contentOffset.y + scroll.contentInset.top + free / 4) / scroll.zoomScale)
    }

    func readText() {
        guard UIAccessibility.isVoiceOverRunning, let text else { return }
        for tile in tiles.values { tile.readText(text) }
    }

    private func draw(_ tile: PageTile) {
        let size = document.pageSizes[tile.page]
        let width = PageLayout.pixelWidth(for: size, width: layout.width, scale: displayScale, maxPixels: PagePictures.maxPixels / 2)
        tile.onPicture = { [weak self] in
            self?.onFirstPicture?()
            self?.onFirstPicture = nil
        }
        tile.draw(with: pictures, pixelWidth: width, isNight: isNight, after: isScrubbing ? .milliseconds(90) : nil)
    }

    /// The document has changed.
    func reload() {
        pictures.forgetAll()
        redraw()
        readText()
    }

    private func redraw() {
        for tile in tiles.values { draw(tile) }
        sharpen()
    }

    private func decorate() {
        for tile in tiles.values { tile.decorate(isBookmarked: bookmarks.contains(tile.page), highlights: highlights) }
    }

    /// Once the page rests, what is on the screen is drawn again at the size it is shown.
    private func sharpen() {
        let visible = visibleRect
        let pages = layout.pages(from: visible.minY, to: visible.maxY)
        for (page, tile) in tiles where !pages.contains(page) || scroll.zoomScale < 1.02 { tile.removeDetail() }
        guard scroll.zoomScale >= 1.02 else { return }
        for page in pages {
            guard let tile = tiles[page] else { continue }
            let shown = visible.intersection(tile.frame)
            guard !shown.isNull, shown.height > 1 else { continue }
            let region = CGRect(
                x: shown.minX / tile.frame.width, y: (shown.minY - tile.frame.minY) / tile.frame.height,
                width: shown.width / tile.frame.width, height: shown.height / tile.frame.height
            )
            tile.sharpen(with: pictures, region: region, scale: displayScale * scroll.zoomScale,
                         maxPixels: PagePictures.maxPixels / CGFloat(pages.count), isNight: isNight)
        }
    }

    private func settle() {
        guard laidOut != nil, !isArranging, layout.pageCount > 0 else { return }
        updateTiles()
        position = layout.position(at: (scroll.contentOffset.y + scroll.contentInset.top) / scroll.zoomScale)
        sharpen()
        onSettle?(position)
    }

    private var displayScale: CGFloat { max(traitCollection.displayScale, 1) }

    // MARK: Scrolling

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { requestedPage = nil }
    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) { requestedPage = nil }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateTiles()
        if !isArranging, scroll.isDragging || scroll.isDecelerating { onScroll?() }
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        guard !isArranging else { return }
        centre()
        updateTiles()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) { settle() }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { settle() }
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        requestedPage = nil
        return true
    }
    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { settle() }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settle() }
    }

    // MARK: Touch

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: content)
        guard layout.pageCount > 0 else { return }
        let page = layout.page(at: point.y)
        let frame = layout.frame(of: page)
        onTap?(page, CGPoint(x: point.x / frame.width, y: (point.y - frame.minY) / frame.height))
    }

    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        let animated = !UIAccessibility.isReduceMotionEnabled
        if scroll.zoomScale > 1.02 {
            scroll.setZoomScale(1, animated: animated)
            if !animated { settle() }
        } else {
            zoom(to: 2.5, around: gesture.location(in: content), animated: animated)
        }
    }

    @objc private func swipedBack(_ gesture: UIScreenEdgePanGestureRecognizer) {
        if gesture.state == .ended, gesture.translation(in: self).x > 60 || gesture.velocity(in: self).x > 400 { onSwipeBack?() }
    }

    @objc private func voiceOverChanged() { readText() }

    @objc private func memoryIsLow() {
        pictures.forgetAll()
        for tile in tiles.values { tile.removeDetail() }
    }
}

struct PageHighlights: Equatable {
    /// Areas by page, in fractions of the page.
    var areas: [Int: [CGRect]]
    var currentPage: Int?
    var currentAreas: [CGRect]
}
