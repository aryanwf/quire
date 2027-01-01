import CoreImage
import ImageIO
import UIKit

/// The look of a mark that only the file knows, or that has a picture of its own.
struct MarkImage {
    let day: CGImage
    /// Made when it is first needed.
    private(set) var night: CGImage?
    /// Top left, top right and bottom left, in the page's points.
    let corners: [CGPoint]
    /// Where the mark was then. nil if `corners` are those of the mark itself.
    let frame: Placement?

    /// From a square of one point to the page.
    func transform(for mark: PageMark) -> CGAffineTransform? {
        var places = corners
        if let frame {
            guard let now = mark.frame else { return nil }
            places = corners.map { frame.map($0, to: now) }
        } else {
            guard mark.mark.points.count == 4 else { return nil }
            places = [mark.mark.points[0], mark.mark.points[1], mark.mark.points[3]]
        }
        return CGAffineTransform(
            a: places[1].x - places[0].x, b: places[1].y - places[0].y, c: places[2].x - places[0].x, d: places[2].y - places[0].y, tx: places[0].x, ty: places[0].y
        )
    }

    init(day: CGImage, corners: [CGPoint] = [], frame: Placement? = nil) {
        self.day = day
        self.corners = corners
        self.frame = frame
    }

    func isReady(atNight isNight: Bool) -> Bool { !isNight || night != nil }

    mutating func darken() async {
        guard night == nil else { return }
        let day = day
        night = await Task.detached(priority: .userInitiated) { Self.atNight(day) ?? day }.value
    }

    /// Of a stamp that isn't in the file yet.
    static func decoded(_ picture: MarkPicture) async -> MarkImage? {
        await Task.detached(priority: .userInitiated) { image(of: picture) }.value.map { MarkImage(day: $0) }
    }

    private static func image(of picture: MarkPicture) -> CGImage? {
        if let source = CGImageSourceCreateWithData(picture.data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) { return image }
        guard picture.data.count == picture.width * picture.height * 4, let provider = CGDataProvider(data: picture.data as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(
            width: picture.width, height: picture.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: picture.width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    private static let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])

    /// As the pages are turned dark, but with what is transparent left so.
    private static func atNight(_ image: CGImage) -> CGImage? {
        guard let filter = CIFilter(name: "CIColorMatrix"), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let rows = NightColors.matrix, input = CIImage(cgImage: image)
        filter.setValue(input, forKey: kCIInputImageKey)
        for (row, key) in zip(rows, ["inputRVector", "inputGVector", "inputBVector"]) {
            filter.setValue(CIVector(x: CGFloat(row[0]), y: CGFloat(row[1]), z: CGFloat(row[2]), w: 0), forKey: key)
        }
        filter.setValue(CIVector(x: CGFloat(rows[0][3]), y: CGFloat(rows[1][3]), z: CGFloat(rows[2][3]), w: 0), forKey: "inputBiasVector")
        guard let output = filter.outputImage else { return nil }
        return context.createCGImage(output, from: input.extent, format: .RGBA8, colorSpace: space)
    }
}

/// Draws marks as the stored page will show them.
enum MarkLayers {
    static let still: [String: any CAAction] = [
        "contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(),
        "sublayers": NSNull(), "hidden": NSNull(), "opacity": NSNull(), "transform": NSNull(), "affineTransform": NSNull(), "onOrderIn": NSNull(), "onOrderOut": NSNull()
    ]

    /// In the page's points. nil if there is nothing to draw it with.
    static func layer(for mark: PageMark, image: MarkImage?, isNight: Bool) -> CALayer? {
        if let image, mark.mark.shape == nil {
            guard let transform = image.transform(for: mark) else { return nil }
            let layer = CALayer()
            layer.actions = still
            layer.contentsGravity = .resize
            layer.anchorPoint = .zero
            layer.bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
            layer.position = .zero
            layer.setAffineTransform(transform)
            layer.contents = isNight ? image.night ?? image.day : image.day
            return layer
        }
        guard let path = mark.mark.path else { return nil }
        if mark.mark.kind == .note { return note(path, mark.mark, isNight: isNight) }
        let layer = CAShapeLayer()
        layer.actions = still
        style(layer, as: mark.mark, width: path.width, isNight: isNight)
        layer.path = outline(path.steps)
        return layer
    }

    static func style(_ layer: CAShapeLayer, as mark: Mark, width: Double, isNight: Bool) {
        let color = color(mark.color, isNight: isNight)
        layer.fillColor = width > 0 ? nil : color
        layer.strokeColor = width > 0 ? color : nil
        layer.lineWidth = CGFloat(width)
        layer.lineCap = .round
        layer.lineJoin = .round
        layer.opacity = Float(mark.opacity)
        blend(layer, withPage: mark.multiplies || mark.kind == .highlight, isNight: isNight)
    }

    /// Lets the words below show through. On dark pages they are light, so there the lighter of both stays.
    ///
    /// Apple's documentation says that iOS doesn't support this property, but it has worked since iOS 9 or so. Nothing else
    /// relies on it: should it stop, unsaved highlights cover their words until they are stored. `testWordsStayReadable…` in
    /// MarkingTests looks at the pixels.
    private static func blend(_ layer: CALayer, withPage isBlended: Bool, isNight: Bool) {
        layer.compositingFilter = isBlended ? (isNight ? "lightenBlendMode" : "multiplyBlendMode") : nil
    }

    /// The sheet is the first closed part of the lines.
    private static func note(_ path: MarkPath, _ mark: Mark, isNight: Bool) -> CALayer {
        let whole = CALayer(), sheet = CAShapeLayer(), lines = CAShapeLayer()
        whole.actions = still
        whole.opacity = Float(mark.opacity)
        let end = path.steps.firstIndex(of: .close).map { $0 + 1 } ?? path.steps.count
        sheet.path = outline(Array(path.steps[..<end]))
        sheet.fillColor = color(mark.color, isNight: isNight)
        lines.path = outline(path.steps)
        lines.fillColor = nil
        lines.strokeColor = color(MarkColors.noteLines(on: mark.color), isNight: isNight)
        lines.lineWidth = CGFloat(path.width)
        lines.lineCap = .round
        lines.lineJoin = .round
        for part in [sheet, lines] {
            part.actions = still
            whole.addSublayer(part)
        }
        return whole
    }

    static func color(_ rgb: UInt32, isNight: Bool) -> CGColor {
        var parts = (red: Double(rgb >> 16 & 0xFF) / 255, green: Double(rgb >> 8 & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
        if isNight { parts = NightColors.apply(red: parts.red, green: parts.green, blue: parts.blue) }
        return UIColor(red: CGFloat(parts.red), green: CGFloat(parts.green), blue: CGFloat(parts.blue), alpha: 1).cgColor
    }

    static func outline(_ steps: some Sequence<MarkShape.Step>) -> CGPath {
        let path = CGMutablePath()
        add(steps, to: path)
        return path
    }

    static func add(_ steps: some Sequence<MarkShape.Step>, to path: CGMutablePath) {
        for step in steps {
            switch step {
            case .move(let point): path.move(to: point)
            case .line(let point): path.addLine(to: point)
            case .curve(let first, let second, let end): path.addCurve(to: end, control1: first, control2: second)
            case .close: path.closeSubpath()
            }
        }
    }
}

/// The line of a stroke that is being drawn. What lies far enough behind the pen doesn't change any more, so only the end
/// is made again, and a long stroke costs no more per movement than a short one.
struct LiveStroke {
    private var done = CGMutablePath()
    /// The point where `done` ends.
    private var count = 0
    private static let piece = 128
    /// A curve depends on a few points before and after it.
    private static let margin = 6

    /// `points` are those of before and more. `ahead` are added for this time only.
    mutating func path(through points: [CGPoint], ahead: [CGPoint] = []) -> CGPath? {
        while points.count - count > 2 * Self.piece {
            guard let steps = steps(points, from: count, to: count + Self.piece) else { return whole(points + ahead) }
            MarkLayers.add(steps, to: done)
            count += Self.piece
        }
        let all = points + ahead
        guard count > 0 else { return whole(all) }
        guard let steps = steps(all, from: count, to: all.count - 1), let path = done.mutableCopy() else { return whole(all) }
        MarkLayers.add(steps, to: path)
        return path
    }

    /// The curves between two of the points, as they are in the whole line. nil if some points were left out because they lie
    /// on top of each other.
    private func steps(_ points: [CGPoint], from start: Int, to end: Int) -> [MarkShape.Step]? {
        let first = max(start - Self.margin, 0), last = min(end + Self.margin, points.count - 1)
        guard let steps = ink(Array(points[first...last])).path?.steps else { return nil }
        var found: [MarkShape.Step] = [], at = first
        for step in steps {
            // Where the pen turns back, a new line begins at the same point.
            let isMove: Bool
            if case .move = step { isMove = true } else { isMove = false }
            if isMove {
                if at >= start && at < end { found.append(step) }
            } else {
                at += 1
                if at > start && at <= end { found.append(step) }
            }
        }
        return at == last ? found : nil
    }

    private func whole(_ points: [CGPoint]) -> CGPath? { ink(points).path.map { MarkLayers.outline($0.steps) } }

    private func ink(_ points: [CGPoint]) -> Mark { Mark(id: "", kind: .ink, strokes: [Stroke(points: points)]) }
}
