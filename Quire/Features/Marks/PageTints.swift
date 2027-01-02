import UIKit

/// The pictures of the pages on the screen in the colours of a felt marker, for marks that aren't in the file yet. Each is made
/// once, off the main thread, and kept as long as the page shows the picture it was made from.
@MainActor
final class PageTints {
    /// Something was made that could be used at once.
    var onReady: ((Int) -> Void)?

    private final class Tint {
        let page: Int
        let source: CGImage
        let isDetail: Bool
        let color: UInt32
        var image: CGImage?
        /// Its source is on the screen, or has been.
        var isShown = false
        var work: Task<Void, Never>?

        init(page: Int, source: CGImage, isDetail: Bool, color: UInt32) {
            self.page = page
            self.source = source
            self.isDetail = isDetail
            self.color = color
        }
    }

    private var tints: [Tint] = []

    /// nil if it isn't ready. Then it is on its way, and `onReady` follows.
    func image(for source: CGImage, isDetail: Bool, isNight: Bool, color: UInt32, onPage page: Int) -> CGImage? {
        let tint = tint(source, isDetail, isNight, color, page)
        tint.isShown = true
        return tint.image
    }

    /// For a picture that is about to be shown.
    func prepare(_ source: CGImage, isDetail: Bool, isNight: Bool, color: UInt32, onPage page: Int) async {
        // An earlier one that was never shown won't be any more.
        tints.removeAll { $0.page == page && $0.isDetail == isDetail && !$0.isShown && $0.source !== source }
        await tint(source, isDetail, isNight, color, page).work?.value
    }

    private func tint(_ source: CGImage, _ isDetail: Bool, _ isNight: Bool, _ color: UInt32, _ page: Int) -> Tint {
        if let known = tints.first(where: { $0.source === source && $0.color == color && $0.page == page }) { return known }
        let tint = Tint(page: page, source: source, isDetail: isDetail, color: color), rows = PageTint.rows(for: color, isNight: isNight)
        tints.append(tint)
        tint.work = Task { [weak self] in
            tint.image = await PagePictures.recolored(source, by: rows)
            tint.work = nil
            if tint.isShown { self?.onReady?(page) }
        }
        return tint
    }

    /// Lets go of what no longer belongs to the pictures of a page, and of colours that nobody needs.
    func keep(_ sources: [CGImage], colors: Set<UInt32>, onPage page: Int) {
        tints.removeAll { tint in
            guard tint.page == page else { return false }
            if sources.contains(where: { $0 === tint.source }) { tint.isShown = true }
            return tint.isShown && !(sources.contains { $0 === tint.source } && colors.contains(tint.color))
        }
    }

    func keepPages(_ pages: Set<Int>) { tints.removeAll { !pages.contains($0.page) } }
}

/// What a page looks like below a marker of one colour.
struct PageGround {
    let picture: CGImage
    /// Sharper, for a part of the page, in fractions of it.
    var detail: (image: CGImage, area: CGRect)?
}

/// A felt marker on a page, in the page's points. It shows the page itself in other colours, cut out along the line of the
/// mark, so a moving finger changes nothing but that line. Until those colours are there it is a faint stripe, which
/// doesn't hide the words either.
@MainActor
final class MarkerLayer {
    let layer = CALayer()
    private let page = CALayer(), whole = CALayer(), close = CALayer()
    private let cut = CAShapeLayer(), faint = CAShapeLayer()
    private let size: CGSize

    init(pageSize: CGSize) {
        size = pageSize
        for part in [layer, page, whole, close, cut, faint] {
            part.actions = MarkLayers.still
            part.anchorPoint = .zero
            part.position = .zero
        }
        for part in [layer, page, whole, cut, faint] { part.bounds = CGRect(origin: .zero, size: pageSize) }
        for picture in [whole, close] {
            picture.contentsGravity = .resize
            page.addSublayer(picture)
        }
        for line in [cut, faint] {
            line.lineCap = .round
            line.lineJoin = .round
        }
        page.mask = cut
        page.isHidden = true
        faint.opacity = 0.35
        layer.addSublayer(faint)
        layer.addSublayer(page)
    }

    /// Filled if it has no width.
    func draw(_ path: CGPath, width: Double, as mark: Mark, isNight: Bool) {
        let color = MarkLayers.color(mark.color, isNight: isNight), black = UIColor.black.cgColor
        cut.fillColor = width > 0 ? nil : black
        cut.strokeColor = width > 0 ? black : nil
        faint.fillColor = width > 0 ? nil : color
        faint.strokeColor = width > 0 ? color : nil
        layer.opacity = Float(mark.opacity)
        for line in [cut, faint] {
            line.lineWidth = CGFloat(width)
            line.path = path
        }
    }

    func show(_ ground: PageGround?) {
        page.isHidden = ground == nil
        faint.isHidden = ground != nil
        whole.contents = ground?.picture
        close.contents = ground?.detail?.image
        if let area = ground?.detail?.area {
            close.bounds = CGRect(x: 0, y: 0, width: area.width * size.width, height: area.height * size.height)
            close.position = CGPoint(x: area.minX * size.width, y: area.minY * size.height)
        }
    }

    /// A mask isn't among the layers below its layer.
    func sharpen(to scale: CGFloat) { for line in [cut, faint] where line.contentsScale != scale { line.contentsScale = scale } }
}
