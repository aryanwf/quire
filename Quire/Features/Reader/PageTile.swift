import SwiftUI
import UIKit

/// The pictures that a page shows.
struct PageLook {
    let picture: CGImage
    let isNight: Bool
    /// Sharper, for a part of the page, in fractions of it.
    var detail: (image: CGImage, area: CGRect)?
}

/// One page on the canvas: its picture, a sharper picture of the part being looked at, search hits and the ribbon.
final class PageTile: UIView {
    let page: Int
    /// Drawn, or known not to be drawable.
    var onPicture: (() -> Void)?
    /// Shows what the document says now, at the sharpness asked for.
    var isCurrent: Bool { !isDrawing && !isSharpening }
    /// Called once, as soon as that is so, or when the page goes away.
    var onCurrent: (() -> Void)?
    /// Called before a picture is shown, and waited for: what lies on the page gets ready for it. The flag is true for a
    /// sharper picture of a part.
    var beforeLook: ((CGImage, _ isDetail: Bool, _ isNight: Bool) async -> Void)?
    /// Called at once when the page shows something else.
    var onLook: (() -> Void)?
    private(set) var look: PageLook? { didSet { onLook?() } }
    private var isDrawing = false
    private var isSharpening = false
    private let detail = CALayer()
    private let marks = CALayer()
    private let ribbon = CAShapeLayer()
    private var failure: UILabel?
    private var drawing: Task<Void, Never>?
    private var sharpening: Task<Void, Never>?
    private var reading: Task<Void, Never>?
    private var highlights: PageHighlights?
    /// Follows the page, which can be white while the rest of the screen is dark.
    private var ink = AppColor.ribbon {
        didSet {
            ribbon.fillColor = ink.cgColor
            drawMarks()
        }
    }

    init(page: Int, pageCount: Int) {
        self.page = page
        super.init(frame: .zero)
        clipsToBounds = true
        layer.contentsGravity = .resize
        detail.contentsGravity = .resize
        ribbon.isHidden = true
        ribbon.fillColor = ink.cgColor
        for sublayer in [detail, marks, ribbon] {
            // Nothing on a page fades or slides by itself.
            sublayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "sublayers": NSNull(), "hidden": NSNull()]
            layer.addSublayer(sublayer)
        }
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        accessibilityLabel = "Page \(page + 1) of \(pageCount)"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    func cancel() {
        drawing?.cancel()
        sharpening?.cancel()
        reading?.cancel()
        isDrawing = false
        isSharpening = false
        tellIfCurrent()
    }

    func tellIfCurrent() {
        guard isCurrent, let tell = onCurrent else { return }
        onCurrent = nil
        tell()
    }

    /// With `keepsDetail`, the sharp picture stays until the next one, because only a little has changed.
    func draw(with pictures: PagePictures, pixelWidth: Int, isNight: Bool, after delay: Duration?, keepsDetail: Bool = false) {
        drawing?.cancel()
        sharpening?.cancel()
        backgroundColor = isNight ? AppColor.nightPage : .white
        ink = isNight ? AppColor.ribbonAtNight : AppColor.ribbon
        if let image = pictures.recentPage(page, pixelWidth: pixelWidth, isNight: isNight) {
            show(image, isNight: isNight)
            isDrawing = false
            return
        }
        isDrawing = true
        // The old picture stays until the new one is ready, so nothing flashes.
        if keepsDetail { isSharpening = false } else { removeDetail() }
        drawing = Task { [weak self, page] in
            do {
                if let delay { try await Task.sleep(for: delay) }
                let image = try await pictures.page(page, pixelWidth: pixelWidth, isNight: isNight)
                await self?.beforeLook?(image, false, isNight)
                if !Task.isCancelled { self?.show(image, isNight: isNight) }
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { self?.showFailure(isNight: isNight) }
            }
            guard !Task.isCancelled, let self else { return }
            self.isDrawing = false
            self.tellIfCurrent()
        }
    }

    func sharpen(with pictures: PagePictures, region: CGRect, scale: CGFloat, maxPixels: CGFloat, isNight: Bool) {
        sharpening?.cancel()
        let width = bounds.width
        isSharpening = true
        sharpening = Task { [weak self, page] in
            defer {
                if !Task.isCancelled {
                    self?.isSharpening = false
                    self?.tellIfCurrent()
                }
            }
            guard let (image, area) = try? await pictures.detail(page, region: region, pageWidth: width, scale: scale, maxPixels: maxPixels, isNight: isNight),
                  !Task.isCancelled else { return }
            await self?.beforeLook?(image, true, isNight)
            guard !Task.isCancelled, let self else { return }
            self.detail.frame = CGRect(
                x: area.minX * self.bounds.width, y: area.minY * self.bounds.height,
                width: area.width * self.bounds.width, height: area.height * self.bounds.height
            )
            self.detail.contents = image
            self.look?.detail = (image, area)
        }
    }

    func removeDetail() {
        sharpening?.cancel()
        isSharpening = false
        detail.contents = nil
        if look?.detail != nil { look?.detail = nil }
    }

    func decorate(isBookmarked: Bool, highlights: PageHighlights?) {
        ribbon.isHidden = !isBookmarked
        accessibilityHint = isBookmarked ? "Bookmarked" : nil
        self.highlights = highlights
        drawMarks()
    }

    func readText(_ text: @escaping (Int) async -> String?) {
        reading?.cancel()
        reading = Task { [weak self, page] in
            guard let value = await text(page) else { return }
            if !Task.isCancelled { self?.accessibilityValue = value.isEmpty ? "No readable text" : value }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        marks.frame = bounds
        let width: CGFloat = 14, height: CGFloat = 34
        let path = UIBezierPath()
        path.move(to: .zero)
        path.addLine(to: CGPoint(x: width, y: 0))
        path.addLine(to: CGPoint(x: width, y: height))
        path.addLine(to: CGPoint(x: width / 2, y: height - 6))
        path.addLine(to: CGPoint(x: 0, y: height))
        path.close()
        ribbon.path = path.cgPath
        ribbon.frame = CGRect(x: bounds.width - 24 - width, y: 0, width: width, height: height)
        failure?.frame = bounds.insetBy(dx: Spacing.lg, dy: Spacing.lg)
        drawMarks()
    }

    private func show(_ image: CGImage, isNight: Bool) {
        failure?.removeFromSuperview()
        failure = nil
        layer.contents = image
        // A sharper part that stays a moment longer still lies on top.
        look = PageLook(picture: image, isNight: isNight, detail: look?.detail)
        onPicture?()
    }

    private func showFailure(isNight: Bool) {
        let label = failure ?? UILabel()
        label.text = "This page couldn't be drawn."
        label.font = UIFont(name: "InstrumentSans-Regular", size: 15)
        label.textColor = isNight ? .white : .black
        label.textAlignment = .center
        label.numberOfLines = 0
        label.frame = bounds.insetBy(dx: Spacing.lg, dy: Spacing.lg)
        if failure == nil { addSubview(label) }
        failure = label
        accessibilityValue = label.text
        // After an edit, the picture from before it would be wrong.
        layer.contents = nil
        look = nil
        onPicture?()
    }

    private func drawMarks() {
        marks.sublayers = nil
        guard let highlights, bounds.width > 0 else { return }
        func add(_ area: CGRect, strong: Bool) {
            let mark = CALayer()
            mark.frame = CGRect(x: area.minX * bounds.width, y: area.minY * bounds.height, width: area.width * bounds.width, height: area.height * bounds.height)
                .insetBy(dx: -1.5, dy: -1)
            mark.backgroundColor = ink.withAlphaComponent(strong ? 0.32 : 0.14).cgColor
            if strong {
                mark.borderWidth = 1
                mark.borderColor = ink.cgColor
            }
            marks.addSublayer(mark)
        }
        let current = highlights.currentPage == page ? highlights.currentAreas : []
        for area in highlights.areas[page] ?? [] where !current.contains(area) { add(area, strong: false) }
        for area in current { add(area, strong: true) }
    }
}
