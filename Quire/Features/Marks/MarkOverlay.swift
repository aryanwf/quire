import UIKit

/// Everything about marks that lies on the pages and isn't part of their pictures: marks that are new or in the hand, the line
/// that is being drawn, and the frame around what is selected.
final class MarkOverlay: UIView, PageOverlay {
    let marking: Marking
    private(set) weak var canvas: PageCanvasView?
    private(set) lazy var drawing = MarkDrawing(marking: marking, overlay: self)
    private(set) lazy var menu = MarkMenu(marking: marking, overlay: self)
    let placement = PlacementView()
    private lazy var elements = MarkElements(marking: marking, overlay: self)
    private var sheets: [Int: Sheet] = [:]
    private var lastShown: Set<Int> = []
    private let live = CAShapeLayer()
    /// The same for a felt marker.
    private var liveMarker: (marker: MarkerLayer, page: Int, color: UInt32)?
    private let tints = PageTints()
    private let ring = CAShapeLayer()

    /// The marks of one page, in the page's points. Only its transform changes when the pages move.
    private final class Sheet {
        let layer = CALayer()
        var drawn: [Drawn] = []
    }

    private struct Drawn {
        let mark: PageMark
        let isNight: Bool
        let hasImage: Bool
        let layer: CALayer
        var marker: MarkerLayer?
    }

    init(marking: Marking, canvas: PageCanvasView) {
        self.marking = marking
        self.canvas = canvas
        super.init(frame: canvas.bounds)
        isUserInteractionEnabled = true
        live.actions = MarkLayers.still
        ring.actions = MarkLayers.still
        ring.fillColor = nil
        ring.lineWidth = 1
        ring.isHidden = true
        layer.addSublayer(ring)
        addSubview(placement)
        placement.attach(to: canvas)
        setPlacement()
        canvas.addGestureRecognizer(drawing.capture)
        canvas.addInteraction(menu.interaction)
        canvas.givesWay(to: placement.pan)
        canvas.beforeLook = { [weak self] page, image, isDetail, isNight in await self?.prepare(image, isDetail: isDetail, isNight: isNight, onPage: page) }
        canvas.onLook = { [weak self] page in self?.updateTints(onPage: page) }
        tints.onReady = { [weak self] page in self?.updateTints(onPage: page) }
        NotificationCenter.default.addObserver(self, selector: #selector(memoryIsLow), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        marking.overlay = self
        marking.toolChanged()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    /// Touches belong to the pages. The gestures of this overlay listen there.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

    /// Three fingers turn the page, as they do while reading.
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard marking.scope == .all, let canvas else { return false }
        let step: Int
        switch direction {
        case .down, .left, .next: step = 1
        case .up, .right, .previous: step = -1
        @unknown default: return false
        }
        guard canvas.turnPage(by: step) else { return false }
        UIAccessibility.post(notification: .pageScrolled, argument: nil)
        return true
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        placement.frame = bounds
    }

    // MARK: Following the pages

    func pagesMoved() {
        guard let canvas else { return }
        let shown = Set(canvas.shownPages)
        for (page, sheet) in sheets {
            if shown.contains(page) {
                lay(sheet.layer, overPage: page)
            } else {
                sheet.layer.removeFromSuperlayer()
                sheets[page] = nil
                // Its picture is made again when it comes back, without what is hidden by then.
                marking.absent[page] = marking.hidden[page]
            }
        }
        for page in shown.subtracting(lastShown) where marking.hasPending { draw(page: page) }
        if shown != lastShown { tints.keepPages(shown) }
        lastShown = shown
        placement.follow()
        menu.pagesMoved()
        elements.follow()
        // This can happen while SwiftUI lays out the screen, and then it doesn't accept changes.
        if marking.note != nil { Task { [marking] in marking.placeNote() } }
    }

    func pagesSettled() {
        guard let canvas else { return }
        let pages = canvas.shownPages
        for page in pages where sheets[page] == nil { draw(page: page) }
        marking.look(at: pages)
        for sheet in sheets.values { sharpen(sheet) }
        prepareTints()
        elements.update()
    }

    func roomChanged() {
        pagesMoved()
        if marking.isWriting { showNote() }
    }

    /// Keeps the sign of an open note out from under the keyboard.
    func showNote() {
        guard let canvas, let note = marking.note, let box = marking.marks(onPage: note.page).first(where: { $0.id == note.mark.id })?.bounds, !box.isNull else { return }
        canvas.show(line: [box.corners[3], box.corners[2], box.corners[1], box.corners[0]], fontSize: 12, focus: CGPoint(x: box.midX, y: box.midY), onPage: note.page, mayZoom: false) {}
    }

    private func lay(_ layer: CALayer, overPage page: Int) {
        guard let canvas else { return }
        let size = canvas.pageSize(page), first = canvas.place(.zero, onPage: page), last = canvas.place(CGPoint(x: size.width, y: size.height), onPage: page)
        layer.position = first
        layer.setAffineTransform(CGAffineTransform(scaleX: (last.x - first.x) / max(size.width, 0.01), y: (last.y - first.y) / max(size.height, 0.01)))
    }

    /// Lines get as many pixels as the screen shows of them.
    private func sharpen(_ sheet: Sheet) {
        let scale = max(traitCollection.displayScale, 1) * max(sheet.layer.affineTransform().a, 1)
        func set(_ layer: CALayer) {
            if layer is CAShapeLayer, layer.contentsScale != scale { layer.contentsScale = scale }
            layer.sublayers?.forEach(set)
        }
        set(sheet.layer)
        for drawn in sheet.drawn { drawn.marker?.sharpen(to: scale) }
        if let liveMarker, sheets[liveMarker.page] === sheet { liveMarker.marker.sharpen(to: scale) }
    }

    // MARK: Felt markers

    /// The page below a marker of this colour. nil until it is made.
    private func ground(_ color: UInt32, onPage page: Int) -> PageGround? {
        guard let look = canvas?.look(ofPage: page), let picture = tints.image(for: look.picture, isDetail: false, isNight: look.isNight, color: color, onPage: page) else { return nil }
        var ground = PageGround(picture: picture)
        if let detail = look.detail, let image = tints.image(for: detail.image, isDetail: true, isNight: look.isNight, color: color, onPage: page) { ground.detail = (image, detail.area) }
        return ground
    }

    private func colors(onPage page: Int) -> Set<UInt32> {
        var colors = marking.tintColors(onPage: page)
        if let liveMarker, liveMarker.page == page { colors.insert(liveMarker.color) }
        for drawn in sheets[page]?.drawn ?? [] where drawn.marker != nil { colors.insert(drawn.mark.mark.color) }
        return colors
    }

    /// Before a page shows a new picture, so that the markers on it change in the same moment.
    private func prepare(_ image: CGImage, isDetail: Bool, isNight: Bool, onPage page: Int) async {
        for color in colors(onPage: page) { await tints.prepare(image, isDetail: isDetail, isNight: isNight, color: color, onPage: page) }
    }

    /// Ahead of the first touch of the highlighter.
    func prepareTints() {
        for page in canvas?.pagesInSight ?? [] { for color in marking.tintColors(onPage: page) { _ = ground(color, onPage: page) } }
        for page in canvas?.shownPages ?? [] { keepTints(onPage: page) }
    }

    private func keepTints(onPage page: Int) {
        let look = canvas?.look(ofPage: page)
        tints.keep([look?.picture, look?.detail?.image].compactMap { $0 }, colors: colors(onPage: page), onPage: page)
    }

    /// The page shows another picture, or one in the colour of a marker is ready.
    private func updateTints(onPage page: Int) {
        for drawn in sheets[page]?.drawn ?? [] { drawn.marker?.show(ground(drawn.mark.mark.color, onPage: page)) }
        if let liveMarker, liveMarker.page == page { liveMarker.marker.show(ground(liveMarker.color, onPage: page)) }
        keepTints(onPage: page)
    }

    @objc private func memoryIsLow() {
        for page in canvas?.shownPages ?? [] {
            let look = canvas?.look(ofPage: page)
            var used = Set((sheets[page]?.drawn ?? []).filter { $0.marker != nil }.map(\.mark.mark.color))
            if let liveMarker, liveMarker.page == page { used.insert(liveMarker.color) }
            tints.keep([look?.picture, look?.detail?.image].compactMap { $0 }, colors: used, onPage: page)
        }
    }

    /// The words on the pages can be read now.
    func textWasRead() { elements.updateSoon() }

    // MARK: Marks

    func drawAll() {
        for page in Set(canvas?.shownPages ?? []).union(sheets.keys) { draw(page: page) }
        frameSelection()
    }

    func draw(page: Int) {
        guard let canvas, canvas.shownPages.contains(page) else { return }
        let marks = marking.loose(onPage: page), isNight = marking.isNight
        elements.updateSoon()
        guard !marks.isEmpty || sheets[page] != nil else { return }
        let sheet = sheet(ofPage: page), before = sheet.drawn
        // A marker shows the page without anything that lies on it, so strokes and stamps go on top.
        sheet.drawn = (marks.filter(\.mark.isMarker) + marks.filter { !$0.mark.isMarker }).compactMap { mark -> Drawn? in
            let same = before.first { $0.mark.id == mark.id }
            if mark.mark.isMarker { return drawnMarker(mark, onPage: page, as: same) }
            let image = marking.image(of: mark, onPage: page)
            if let same, same.marker == nil, same.mark == mark, same.isNight == isNight, same.hasImage == (image != nil) { return same }
            return MarkLayers.layer(for: mark, image: image, isNight: isNight).map { Drawn(mark: mark, isNight: isNight, hasImage: image != nil, layer: $0) }
        }
        let kept = Set(sheet.drawn.map { ObjectIdentifier($0.layer) })
        for old in before where !kept.contains(ObjectIdentifier(old.layer)) { old.layer.removeFromSuperlayer() }
        for (place, new) in sheet.drawn.enumerated() where new.layer.superlayer == nil || place >= before.count || before[place].layer !== new.layer {
            sheet.layer.insertSublayer(new.layer, at: UInt32(place))
        }
        sharpen(sheet)
        keepTints(onPage: page)
    }

    private func drawnMarker(_ mark: PageMark, onPage page: Int, as same: Drawn?) -> Drawn? {
        let isNight = marking.isNight, marker = same?.marker ?? MarkerLayer(pageSize: canvas?.pageSize(page) ?? .zero)
        if let same, same.marker != nil, same.mark == mark, same.isNight == isNight { return same }
        guard let path = mark.mark.path else { return nil }
        marker.draw(MarkLayers.outline(path.steps), width: path.width, as: mark.mark, isNight: isNight)
        marker.show(ground(mark.mark.color, onPage: page))
        return Drawn(mark: mark, isNight: isNight, hasImage: false, layer: marker.layer, marker: marker)
    }

    private func sheet(ofPage page: Int) -> Sheet {
        if let sheet = sheets[page] { return sheet }
        let sheet = Sheet()
        sheet.layer.actions = MarkLayers.still
        sheet.layer.anchorPoint = .zero
        sheets[page] = sheet
        layer.insertSublayer(sheet.layer, at: 0)
        lay(sheet.layer, overPage: page)
        return sheet
    }

    // MARK: What is being drawn

    /// A line in the page's points, in the look of a mark. nil takes it away.
    func showLive(_ path: CGPath?, as mark: Mark? = nil, width: Double = 0, onPage page: Int = 0) {
        guard let path, let mark else {
            live.path = nil
            live.removeFromSuperlayer()
            liveMarker?.marker.layer.removeFromSuperlayer()
            liveMarker = nil
            return
        }
        let sheet = sheet(ofPage: page)
        if mark.isMarker { return showLiveMarker(path, as: mark, width: width, on: sheet, page: page) }
        if live.superlayer !== sheet.layer {
            sheet.layer.addSublayer(live)
            MarkLayers.style(live, as: mark, width: width, isNight: marking.isNight)
            sharpen(sheet)
        }
        live.path = path
    }

    private func showLiveMarker(_ path: CGPath, as mark: Mark, width: Double, on sheet: Sheet, page: Int) {
        if liveMarker?.page != page || liveMarker?.color != mark.color {
            liveMarker?.marker.layer.removeFromSuperlayer()
            let marker = MarkerLayer(pageSize: canvas?.pageSize(page) ?? .zero)
            liveMarker = (marker, page, mark.color)
            marker.show(ground(mark.color, onPage: page))
            sheet.layer.insertSublayer(marker.layer, at: UInt32(sheet.drawn.filter { $0.marker != nil }.count))
            sharpen(sheet)
        }
        liveMarker?.marker.draw(path, width: width, as: mark, isNight: marking.isNight)
    }

    /// Around the finger while it erases.
    func showRing(at place: CGPoint?, radius: CGFloat = 0) {
        ring.isHidden = place == nil
        guard let place else { return }
        ring.strokeColor = (marking.isNight ? UIColor.lightGray : UIColor.gray).cgColor
        ring.path = CGPath(ellipseIn: CGRect(x: place.x - radius, y: place.y - radius, width: 2 * radius, height: 2 * radius), transform: nil)
    }

    // MARK: What is selected

    private func setPlacement() {
        placement.toScreen = { [weak self] point in
            guard let self, let selected = self.marking.selected else { return .zero }
            return self.canvas?.place(point, onPage: selected.page) ?? .zero
        }
        placement.toPage = { [weak self] place in
            guard let self, let selected = self.marking.selected else { return .zero }
            return self.canvas?.pagePoint(place, onPage: selected.page) ?? .zero
        }
        placement.onBegin = { [weak self] in
            self?.marking.isHandDown = true
            self?.canvas?.isHeld = true
        }
        placement.mayTouch = { [weak self] in
            guard let capture = self?.drawing.capture, capture.isFollowing else { return true }
            // The first finger is drawing beside it.
            capture.secondFinger()
            return false
        }
        placement.onChange = { [weak self] subject in
            guard let self, let selected = self.marking.selected, let found = self.marking.selection else { return }
            self.marking.moving = found.changed(to: Self.mark(found, at: subject))
            self.draw(page: selected.page)
        }
        placement.onEnd = { [weak self] subject in self?.placed(at: subject) }
        placement.onTap = { [weak self] point in
            guard let self, let selected = self.marking.selected else { return }
            self.marking.tapped(page: selected.page, at: point)
        }
    }

    private static func mark(_ found: PageMark, at subject: PlacementView.Subject) -> Mark {
        switch subject {
        case .box(let box): return found.frame.map { found.placed(from: $0, to: box) } ?? found.mark
        case .line(let line): return found.mark.placed(line)
        }
    }

    private func placed(at subject: PlacementView.Subject) {
        defer {
            canvas?.isHeld = false
            marking.isHandDown = false
        }
        guard let selected = marking.selected, let found = marking.selection else { return }
        var old = found.mark, new = Self.mark(found, at: subject)
        new.modified = .wholeSecond
        // Of other programs' marks only the bounds are known.
        if old.kind == .other { old.points = [found.bounds.corners[0], found.bounds.corners[2]] }
        let change = MarkChange.change(old, to: new, page: selected.page)
        marking.moving = nil
        guard let change, marking.add(change) else {
            marking.show(page: selected.page)
            return resetFrame()
        }
        marking.announce(change.summary.verb == .moved ? "Moved" : "Resized")
    }

    private func resetFrame() {
        placement.subject = nil
        frameSelection()
    }

    /// Puts the frame around the selected mark, or takes it away.
    func frameSelection() {
        guard !placement.isDragging else { return }
        defer { elements.updateSoon() }
        guard let selected = marking.selected, let found = marking.selection, let canvas else { return placement.subject = nil }
        placement.ink = marking.isNight ? AppColor.ribbonAtNight : AppColor.ribbon
        placement.canMove = found.abilities.contains(.move) && !found.mark.kind.isOnText
        placement.canResize = found.abilities.contains(.resize) && !found.mark.kind.isOnText
        placement.rules = Placement.Rules(pageSize: canvas.pageSize(selected.page), keepsProportions: found.mark.kind == .stamp)
        if let line = found.mark.linePlacement {
            placement.subject = .line(line)
        } else {
            // A mark on text only gets a frame, to show which one it is.
            placement.subject = (found.frame ?? (found.bounds.isNull || found.bounds.isEmpty ? nil : Placement(found.bounds))).map { .box($0) }
        }
    }
}
