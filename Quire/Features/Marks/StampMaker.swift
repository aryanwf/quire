import CoreText
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Makes stamps: a word in the app's own type with a frame around it, or a picture.
enum StampMaker {
    static let words = ["Approved", "Draft", "Paid", "Confidential"]

    /// Its outlines, so that the stamp looks the same everywhere.
    static func shape(_ word: String) -> MarkShape {
        let size: CGFloat = 40, line: CGFloat = 2, across: CGFloat = 20, down: CGFloat = 12
        let font = CTFontCreateWithName(AppFont.Weight.semibold.fontName as CFString, size, nil)
        let text = NSAttributedString(string: word, attributes: [.font: font, .kern: 0.6])
        let typeset = CTLineCreateWithAttributedString(text as CFAttributedString), letters = CGMutablePath()
        for run in CTLineGetGlyphRuns(typeset) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count), places = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &places)
            for (glyph, place) in zip(glyphs, places) {
                // Letters are drawn upwards, pages downwards.
                var turned = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: place.x, ty: -place.y)
                if let outline = CTFontCreatePathForGlyph(font, glyph, &turned) { letters.addPath(outline) }
            }
        }
        let box = letters.boundingBoxOfPath, high = CTFontGetCapHeight(font)
        let whole = CGSize(width: box.width + 2 * (across + line), height: high + 2 * (down + line))
        var steps = frame(CGRect(origin: .zero, size: whole), radius: 9, isInner: false)
            + frame(CGRect(origin: .zero, size: whole).insetBy(dx: line, dy: line), radius: 9 - line, isInner: true)
        steps += self.steps(of: letters, movedBy: CGPoint(x: across + line - box.minX, y: down + line + high))
        return MarkShape(steps: steps, size: whole)
    }

    /// The inner one goes the other way round, which leaves the middle free.
    private static func frame(_ box: CGRect, radius: CGFloat, isInner: Bool) -> [MarkShape.Step] {
        let path = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil), steps = steps(of: path, movedBy: .zero)
        guard isInner else { return steps }
        return steps.map { step in
            func flipped(_ point: CGPoint) -> CGPoint { CGPoint(x: box.minX + box.maxX - point.x, y: point.y) }
            switch step {
            case .move(let point): return .move(flipped(point))
            case .line(let point): return .line(flipped(point))
            case .curve(let first, let second, let end): return .curve(flipped(first), flipped(second), flipped(end))
            case .close: return .close
            }
        }
    }

    private static func steps(of path: CGPath, movedBy way: CGPoint) -> [MarkShape.Step] {
        var steps: [MarkShape.Step] = [], last = CGPoint.zero
        func moved(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x + way.x, y: point.y + way.y) }
        path.applyWithBlock { pointer in
            let element = pointer.pointee, points = element.points
            switch element.type {
            case .moveToPoint:
                last = moved(points[0])
                steps.append(.move(last))
            case .addLineToPoint:
                last = moved(points[0])
                steps.append(.line(last))
            case .addQuadCurveToPoint:
                let middle = moved(points[0]), end = moved(points[1])
                let first = CGPoint(x: last.x + (middle.x - last.x) * 2 / 3, y: last.y + (middle.y - last.y) * 2 / 3)
                let second = CGPoint(x: end.x + (middle.x - end.x) * 2 / 3, y: end.y + (middle.y - end.y) * 2 / 3)
                steps.append(.curve(first, second, end))
                last = end
            case .addCurveToPoint:
                last = moved(points[2])
                steps.append(.curve(moved(points[0]), moved(points[1]), last))
            case .closeSubpath: steps.append(.close)
            @unknown default: break
            }
        }
        return steps
    }

    // MARK: Pictures

    private static let longestSide = 1600
    /// Pictures with transparent parts can't be packed as well.
    private static let longestClearSide = 1000

    /// Upright, and not larger than a page needs. nil if it can't be read. Takes a moment, so not on the main thread.
    static func picture(from data: Data) -> MarkPicture? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        func image(_ side: Int) -> CGImage? {
            CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: side
            ] as CFDictionary)
        }
        guard let found = image(longestSide), found.width > 0, found.height > 0 else { return nil }
        if isClear(found), let small = image(longestClearSide) { return clear(small) }
        return packed(found)
    }

    private static func context(_ image: CGImage, _ alpha: CGImageAlphaInfo) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space, bitmapInfo: alpha.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context
    }

    private static func bytes(of context: CGContext) -> [UInt8] {
        guard let data = context.data else { return [] }
        return [UInt8](UnsafeRawBufferPointer(start: data, count: context.bytesPerRow * context.height))
    }

    private static func isClear(_ image: CGImage) -> Bool {
        if [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) { return false }
        guard let context = context(image, .premultipliedLast) else { return false }
        let bytes = bytes(of: context)
        return stride(from: 3, to: bytes.count, by: 4).contains { bytes[$0] < 250 }
    }

    private static func clear(_ image: CGImage) -> MarkPicture? {
        guard let context = context(image, .premultipliedLast) else { return nil }
        var bytes = bytes(of: context)
        for start in stride(from: 0, to: bytes.count - 3, by: 4) {
            let alpha = Int(bytes[start + 3])
            guard alpha > 0, alpha < 255 else { continue }
            for place in start..<start + 3 { bytes[place] = UInt8(min((Int(bytes[place]) * 255 + alpha / 2) / alpha, 255)) }
        }
        return MarkPicture(data: Data(bytes), width: image.width, height: image.height)
    }

    private static func packed(_ image: CGImage) -> MarkPicture? {
        // In plain sRGB, whatever the camera used.
        guard let plain = context(image, .noneSkipLast)?.makeImage() else { return nil }
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, plain, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(target) else { return nil }
        return MarkPicture(data: data as Data, width: plain.width, height: plain.height)
    }
}

extension Marking {
    /// In the middle of what is seen.
    func placeStamp(_ word: String) {
        let shape = StampMaker.shape(word)
        place(shape.size, part: 0.36) { Mark(id: Mark.newID(), kind: .stamp, points: $0, color: self.settings[.stamp].color, text: word, modified: .wholeSecond, shape: shape) }
    }

    func placePicture(from data: Data) async {
        guard let picture = await Task.detached(priority: .userInitiated, operation: { StampMaker.picture(from: data) }).value else {
            problem = "This picture can't be read."
            return announce("This picture can't be read.")
        }
        let id = Mark.newID()
        if var image = await MarkImage.decoded(picture) {
            if isNight { await image.darken() }
            images[id] = image
        }
        place(CGSize(width: picture.width, height: picture.height), part: 0.45) {
            Mark(id: id, kind: .stamp, points: $0, text: "Picture", modified: .wholeSecond, picture: picture)
        }
    }

    /// `part` of the screen's width, as far as the page has room for it.
    private func place(_ shape: CGSize, part: CGFloat, make: ([CGPoint]) -> Mark) {
        guard let canvas, let page = canvas.pageInSight else { return }
        let size = canvas.pageSize(page), free = canvas.freeArea, scale = canvas.pointSize(onPage: page)
        let first = canvas.place(.zero, onPage: page), last = canvas.place(CGPoint(x: size.width, y: size.height), onPage: page)
        let seen = free.intersection(CGRect(x: first.x, y: first.y, width: last.x - first.x, height: last.y - first.y))
        let middle = canvas.pagePoint(seen.isNull ? CGPoint(x: free.midX, y: free.midY) : CGPoint(x: seen.midX, y: seen.midY), onPage: page)
        let width = min(free.width * part / max(scale, 0.0001), size.width * 0.8, size.height * 0.8 * shape.width / max(shape.height, 1))
        let height = width * shape.height / max(shape.width, 1)
        let x = min(max(middle.x - width / 2, 0), size.width - width), y = min(max(middle.y - height / 2, 0), size.height - height)
        place(make(CGRect(x: x, y: y, width: width, height: height).corners), onPage: page)
    }
}
