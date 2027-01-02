import SwiftUI
import UIKit

struct PageCanvas: UIViewRepresentable {
    let session: ReaderSession
    /// What covers the pages at the edges: the status bar, the controls, the keyboard.
    let insets: EdgeInsets
    /// What is below this height is covered, whatever the insets say.
    let coveredFrom: CGFloat?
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
        let selection = SelectionOverlay(session: session, canvas: canvas)
        canvas.onHold = { [weak session, weak selection] phase, page, point in
            guard let session, session.mode != .mark, !session.editing.isTyping, !session.filling.holdsKeyboard, !session.editing.isComparing else { return }
            selection?.held(phase, page: page, at: point)
        }
        canvas.overlays = [MarkOverlay(marking: session.marking, canvas: canvas), selection, LineOverlay(editing: session.editing, canvas: canvas)]
        canvas.overlays.append(FieldOverlay(filling: session.filling, signing: session.signing, canvas: canvas))
        canvas.overlays.append(SigningOverlay(signing: session.signing, canvas: canvas))
        canvas.isTarget = { [weak session] page, point in session?.isField(at: point, onPage: page) ?? false }
        return canvas
    }

    func updateUIView(_ canvas: PageCanvasView, context: Context) {
        let bottom = coveredFrom.map { max(canvas.bounds.height - $0, 0) } ?? insets.bottom
        canvas.pageInsets = UIEdgeInsets(
            top: insets.top + Spacing.xs, left: insets.leading, bottom: bottom + Spacing.md, right: insets.trailing
        )
        canvas.isNight = isNight
        canvas.isChoosing = [.edit, .mark, .sign].contains(session.mode)
        canvas.bookmarks = Set(bookmarks)
        canvas.highlights = highlights
    }
}

/// Something that lies on the pages and has to follow them.
@MainActor
protocol PageOverlay: UIView {
    func pagesMoved()
    /// The pages rest, at this size.
    func pagesSettled()
    /// Another part of the screen is free, because the keyboard or a bar came or went.
    func roomChanged()
}

/// The pages, in one continuous column. Only the pages near the screen exist; the others are just numbers in `PageLayout`.
final class PageCanvasView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    /// nil while the text can't be read yet.
    var text: ((Int) async -> String?)?
    var onFirstPicture: (() -> Void)?
    /// The point is in fractions of the page.
    var onTap: ((Int, CGPoint) -> Void)?
    var onPageChange: ((Int) -> Void)?
    var onScroll: (() -> Void)?
    var onSettle: ((ReadingPosition) -> Void)?
    var onSwipeBack: (() -> Void)?
    /// See `PageTile`. The number is that of the page.
    var beforeLook: ((Int, CGImage, _ isDetail: Bool, _ isNight: Bool) async -> Void)?
    var onLook: ((Int) -> Void)?
    /// A finger rests on a page, moves and leaves again. The point is in fractions of the page.
    var onHold: ((UIGestureRecognizer.State, Int, CGPoint) -> Void)?
    /// Whether a single touch there does something, so that it shouldn't wait for a second one. In fractions of the page.
    var isTarget: ((Int, CGPoint) -> Bool)?
    var overlays: [any PageOverlay] = [] {
        didSet { overlays.forEach { addSubview($0) } }
    }
    /// While a line is typed, touches belong to it: they place the caret instead of zooming.
    var isTyping = false {
        didSet {
            setGestures()
            requestedPage = isTyping ? currentPage : nil
        }
    }
    /// One finger draws, so the pages need two.
    var isDrawing = false {
        didSet {
            guard isDrawing != oldValue else { return }
            scroll.panGestureRecognizer.minimumNumberOfTouches = isDrawing ? 2 : 1
            setGestures()
        }
    }
    /// A stroke is under way, and other fingers mean nothing until it ends.
    var isHeld = false {
        didSet {
            guard isHeld != oldValue else { return }
            scroll.panGestureRecognizer.isEnabled = !isHeld
            scroll.pinchGestureRecognizer?.isEnabled = !isHeld
        }
    }
    /// For VoiceOver, what can be done with a page.
    var pageActions: ((Int) -> [UIAccessibilityCustomAction])? {
        didSet { for tile in tiles.values { tile.accessibilityCustomActions = pageActions?(tile.page) } }
    }
    /// Someone moved the pages by hand since this was last set to false.
    var wasMoved = false

    var pageInsets = UIEdgeInsets.zero {
        didSet {
            guard pageInsets != oldValue else { return }
            if pageInsets.left == oldValue.left, pageInsets.right == oldValue.right, laidOut != nil {
                // The keyboard or the status bar came or went. Zoom and place stay.
                centre()
                updateTiles()
                overlays.forEach { $0.roomChanged() }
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
    private let ownPictures: PagePictures
    private var pictures: PagePictures
    private var readingGestures: [UIGestureRecognizer] = []
    private var doubleTap: UIGestureRecognizer?
    /// In Edit a single touch opens a line, and it shouldn't have to wait for a second one.
    var isChoosing = false { didSet { if isChoosing != oldValue { setGestures() } } }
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
    private var hiders: Set<ObjectIdentifier> = []

    private static let gap: CGFloat = 10
    private static let maxZoom: CGFloat = 8

    init(document: any OpenDocument, position: ReadingPosition, isNight: Bool) {
        self.document = document
        self.position = position
        self.isNight = isNight
        ownPictures = PagePictures(document: document)
        pictures = ownPictures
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
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
        hold.minimumPressDuration = 0.35
        readingGestures = [doubleTap, tap, back, hold]
        self.doubleTap = doubleTap
        for gesture in readingGestures {
            gesture.delegate = self
            addGestureRecognizer(gesture)
        }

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

    /// Where a point of a page, in the page's own points from its top left, is on the screen.
    func place(_ point: CGPoint, onPage page: Int) -> CGPoint {
        guard laidOut != nil, document.pageSizes.indices.contains(page) else { return .zero }
        let size = document.pageSizes[page], frame = layout.frame(of: page)
        return CGPoint(
            x: (frame.minX + point.x / max(size.width, 0.01) * frame.width) * scroll.zoomScale - scroll.contentOffset.x,
            // The layout rounds heights, so this isn't quite the same scale.
            y: (frame.minY + point.y / max(size.height, 0.01) * frame.height) * scroll.zoomScale - scroll.contentOffset.y
        )
    }

    func pagePoint(_ place: CGPoint, onPage page: Int) -> CGPoint {
        guard document.pageSizes.indices.contains(page) else { return .zero }
        let size = document.pageSizes[page], first = self.place(.zero, onPage: page), last = self.place(CGPoint(x: size.width, y: size.height), onPage: page)
        return CGPoint(
            x: (place.x - first.x) / max(last.x - first.x, 0.0001) * size.width, y: (place.y - first.y) / max(last.y - first.y, 0.0001) * size.height
        )
    }

    /// How large a point of the page is on the screen.
    func pointSize(onPage page: Int) -> CGFloat {
        guard document.pageSizes.indices.contains(page) else { return 1 }
        return layout.width / max(document.pageSizes[page].width, 0.01) * scroll.zoomScale
    }

    func pageSize(_ page: Int) -> CGSize { document.pageSizes.indices.contains(page) ? document.pageSizes[page] : .zero }

    /// In pixels, at the present zoom.
    var pageWidth: CGFloat { layout.width * scroll.zoomScale * displayScale }

    /// What isn't covered by bars or the keyboard.
    var freeArea: CGRect { bounds.inset(by: pageInsets) }

    struct Camera: Equatable {
        var zoom: CGFloat
        /// The place on the pages, without zoom, that is at the top left of the screen.
        var corner: CGPoint
        /// Of the screen. After the phone was turned, the same numbers mean another place.
        var width: CGFloat
    }

    var camera: Camera {
        Camera(zoom: scroll.zoomScale, corner: CGPoint(x: scroll.contentOffset.x / scroll.zoomScale, y: scroll.contentOffset.y / scroll.zoomScale), width: layout.width)
    }

    func move(to camera: Camera, animated: Bool, completion: @escaping () -> Void = {}) {
        guard laidOut != nil else { return completion() }
        let work = { [self] in
            if abs(scroll.zoomScale - camera.zoom) > 0.001 { scroll.setZoomScale(camera.zoom, animated: false) }
            setOffset(CGPoint(x: camera.corner.x * scroll.zoomScale, y: camera.corner.y * scroll.zoomScale))
        }
        guard animated, !UIAccessibility.isReduceMotionEnabled else {
            work()
            settle()
            return completion()
        }
        UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction], animations: work) { [weak self] _ in
            self?.settle()
            completion()
        }
    }

    /// Goes close enough to a line to read it while typing, and brings it into the free part of the screen. `corners`
    /// and `focus` are in the page's points. What is in sight already stays where it is.
    func show(line corners: [CGPoint], fontSize: CGFloat, focus: CGPoint, onPage page: Int, mayZoom: Bool, completion: @escaping () -> Void) {
        guard laidOut != nil, corners.count == 4, document.pageSizes.indices.contains(page) else { return completion() }
        let free = freeArea.insetBy(dx: Spacing.lg, dy: Spacing.md)
        guard free.width > 1, free.height > 1 else { return completion() }
        let scale = layout.width / max(document.pageSizes[page].width, 0.01), frame = layout.frame(of: page)
        let length = CGPoint(x: abs(corners[1].x - corners[0].x), y: abs(corners[1].y - corners[0].y))
        var target = camera
        if mayZoom {
            target.zoom = LineCamera.zoom(
                fontSize: fontSize * scale, length: hypot(length.x, length.y) * scale, room: length.x >= length.y ? free.width : free.height,
                current: max(scroll.zoomScale, 1), most: Self.maxZoom
            )
        }
        func onScreen(_ point: CGPoint) -> CGPoint {
            CGPoint(x: (frame.minX + point.x * scale - target.corner.x) * target.zoom, y: (frame.minY + point.y * scale - target.corner.y) * target.zoom)
        }
        if target.zoom != camera.zoom {
            // Around the finger, and then to the middle of the free part.
            let middle = CGPoint(x: frame.minX + focus.x * scale, y: frame.minY + focus.y * scale)
            target.corner = CGPoint(x: middle.x - free.midX / target.zoom, y: middle.y - free.midY / target.zoom)
        }
        let places = corners.map(onScreen), middle = onScreen(focus)
        let xs = places.map(\.x), ys = places.map(\.y)
        target.corner.x -= LineCamera.shift(low: xs.min() ?? 0, high: xs.max() ?? 0, focus: middle.x, start: free.minX, end: free.maxX) / target.zoom
        target.corner.y -= LineCamera.shift(low: ys.min() ?? 0, high: ys.max() ?? 0, focus: middle.y, start: free.minY, end: free.maxY) / target.zoom
        guard target != camera else { return completion() }
        // Following the caret has to keep up with the typing.
        move(to: target, animated: mayZoom, completion: completion)
    }

    /// Shows the same pages of another document in place of these, for comparing. nil goes back.
    func compare(with other: PagePictures?) {
        pictures = other ?? ownPictures
        redraw()
    }

    /// Goes to the page before (-1) or after (1). Returns whether there is one.
    func turnPage(by step: Int) -> Bool {
        let page = currentPage + step
        guard document.pageSizes.indices.contains(page) else { return false }
        show(ReadingPosition(page: page))
        return true
    }

    /// Waits until a page shows what the document says now, but not for ever.
    func redrawn(page: Int) async {
        for _ in 0..<400 {
            guard let tile = tiles[page], !tile.isCurrent else { return }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    /// Draws one page again. What is on the screen stays until the new picture is there, and then `done` is called, before
    /// anyone sees it. Also if the page has gone in the meantime.
    func redraw(page: Int, done: @escaping () -> Void) {
        ownPictures.forget(page)
        guard let tile = tiles[page] else { return done() }
        // Several can wait for the same page.
        let before = tile.onCurrent
        tile.onCurrent = {
            before?()
            done()
        }
        draw(tile, keepsDetail: true)
        sharpen(page)
        tile.tellIfCurrent()
    }

    /// A few colours from a part of a page as it is shown, 0xRRGGBB. The part is in fractions of the page. nil before it was drawn.
    func pixels(of part: CGRect, onPage page: Int) -> [UInt32]? {
        guard let picture = tiles[page]?.look?.picture else { return nil }
        let area = CGRect(
            x: part.minX * CGFloat(picture.width), y: part.minY * CGFloat(picture.height), width: part.width * CGFloat(picture.width), height: part.height * CGFloat(picture.height)
        ).integral
        let width = 48, height = 16
        guard let cut = picture.cropping(to: area), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ), let data = context.data else { return nil }
        // Mixed colours would be ones that aren't there.
        context.interpolationQuality = .none
        context.draw(cut, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = UnsafeRawBufferPointer(start: data, count: width * height * 4)
        return stride(from: 0, to: bytes.count, by: 4).map { UInt32(bytes[$0]) << 16 | UInt32(bytes[$0 + 1]) << 8 | UInt32(bytes[$0 + 2]) }
    }

    /// On the screen or next to it.
    var shownPages: [Int] { tiles.keys.sorted() }

    var pagesInSight: [Int] { laidOut == nil ? [] : Array(layout.pages(from: visibleRect.minY, to: visibleRect.maxY)) }

    /// nil while a page has no picture yet.
    func look(ofPage page: Int) -> PageLook? { tiles[page]?.look }

    /// The one that takes up the middle of what isn't covered.
    var pageInSight: Int? { layout.pageCount == 0 || laidOut == nil ? nil : page(at: CGPoint(x: freeArea.midX, y: freeArea.midY)) }

    func page(at place: CGPoint) -> Int { layout.page(at: (place.y + scroll.contentOffset.y) / scroll.zoomScale) }

    /// Of a page, as it is on the screen now.
    func frame(ofPage page: Int) -> CGRect {
        let size = pageSize(page), first = place(.zero, onPage: page), last = place(CGPoint(x: size.width, y: size.height), onPage: page)
        return CGRect(x: first.x, y: first.y, width: last.x - first.x, height: last.y - first.y)
    }

    /// Returns whether the pages were still moving.
    func stopGliding() -> Bool {
        guard scroll.isDecelerating else { return false }
        scroll.setContentOffset(scroll.contentOffset, animated: false)
        settle()
        return true
    }

    /// A gesture on something that lies on the pages goes before scrolling.
    func givesWay(to gesture: UIGestureRecognizer) { scroll.panGestureRecognizer.require(toFail: gesture) }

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
        overlays.forEach { $0.frame = bounds }
        if !isFirst {
            settle()
            overlays.forEach { $0.roomChanged() }
        }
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
            tile.beforeLook = { [weak self] image, isDetail, isNight in await self?.beforeLook?(page, image, isDetail, isNight) }
            tile.onLook = { [weak self] in self?.onLook?(page) }
            UIView.performWithoutAnimation {
                tile.frame = layout.frame(of: page)
                tile.decorate(isBookmarked: bookmarks.contains(page), highlights: highlights)
                content.addSubview(tile)
                tile.layoutIfNeeded()
            }
            tiles[page] = tile
            tile.accessibilityCustomActions = pageActions?(page)
            draw(tile)
            if UIAccessibility.isVoiceOverRunning, let text { tile.readText(text) }
            changed = true
        }
        overlays.forEach { $0.pagesMoved() }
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

    private func draw(_ tile: PageTile, keepsDetail: Bool = false) {
        let size = document.pageSizes[tile.page]
        let width = PageLayout.pixelWidth(for: size, width: layout.width, scale: displayScale, maxPixels: PagePictures.maxPixels / 2)
        tile.onPicture = { [weak self] in
            self?.onFirstPicture?()
            self?.onFirstPicture = nil
        }
        tile.draw(with: pictures, pixelWidth: width, isNight: isNight, after: isScrubbing ? .milliseconds(90) : nil, keepsDetail: keepsDetail)
    }

    /// The document has changed.
    func reload() {
        pictures = ownPictures
        pictures.forgetAll()
        redraw(keepsDetail: true)
        readText()
    }

    private func redraw(keepsDetail: Bool = false) {
        for tile in tiles.values { draw(tile, keepsDetail: keepsDetail) }
        sharpen()
    }

    private func decorate() {
        for tile in tiles.values { tile.decorate(isBookmarked: bookmarks.contains(tile.page), highlights: highlights) }
    }

    /// Once the page rests, what is on the screen is drawn again at the size it is shown.
    private func sharpen(_ only: Int? = nil) {
        let visible = visibleRect
        let pages = layout.pages(from: visible.minY, to: visible.maxY)
        for (page, tile) in tiles where !pages.contains(page) || scroll.zoomScale < 1.02 { tile.removeDetail() }
        guard scroll.zoomScale >= 1.02 else { return }
        for page in pages where only == nil || only == page {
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
        overlays.forEach { $0.pagesSettled() }
        onSettle?(position)
    }

    private var displayScale: CGFloat { max(traitCollection.displayScale, 1) }

    // MARK: Scrolling

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { movedByHand() }
    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) { movedByHand() }

    private func movedByHand() {
        if !isTyping { requestedPage = nil }
        wasMoved = true
    }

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

    private func setGestures() {
        readingGestures.forEach { $0.isEnabled = !isTyping && !isDrawing && !(isChoosing && $0 === doubleTap) }
    }

    /// What lies on the pages, such as the handles of a selection, has gestures of its own.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard touch.view === self || touch.view?.isDescendant(of: scroll) == true else { return false }
        guard gesture === doubleTap, let isTarget, layout.pageCount > 0 else { return true }
        let (page, point) = place(touch.location(in: content))
        return !isTarget(page, point)
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        guard layout.pageCount > 0 else { return }
        let (page, point) = place(of: gesture)
        onTap?(page, point)
    }

    /// The page under a finger, and where on it, in fractions of the page.
    func place(of gesture: UIGestureRecognizer) -> (page: Int, point: CGPoint) {
        guard layout.pageCount > 0 else { return (0, .zero) }
        return place(gesture.location(in: content))
    }

    private func place(_ point: CGPoint) -> (page: Int, point: CGPoint) {
        let page = layout.page(at: point.y), frame = layout.frame(of: page)
        return (page, CGPoint(x: point.x / frame.width, y: (point.y - frame.minY) / frame.height))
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

    @objc private func held(_ gesture: UILongPressGestureRecognizer) {
        let (page, point) = place(of: gesture)
        if layout.pageCount > 0 { onHold?(gesture.state, page, point) }
    }

    @objc private func voiceOverChanged() {
        readText()
        overlays.forEach { $0.pagesSettled() }
    }

    /// VoiceOver finds the pages, or the lines on them while they can be edited.
    func setPagesHidden(_ isHidden: Bool, by overlay: UIView) {
        if isHidden { hiders.insert(ObjectIdentifier(overlay)) } else { hiders.remove(ObjectIdentifier(overlay)) }
        scroll.accessibilityElementsHidden = !hiders.isEmpty
    }

    @objc private func memoryIsLow() {
        ownPictures.forgetAll()
        for tile in tiles.values { tile.removeDetail() }
    }
}

struct PageHighlights: Equatable {
    /// Areas by page, in fractions of the page.
    var areas: [Int: [CGRect]]
    var currentPage: Int?
    var currentAreas: [CGRect]
}
