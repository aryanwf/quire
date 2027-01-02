import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Highlights, underlines and strikethroughs for selected text.
enum TextMarks {
    struct Style: Equatable, Sendable {
        var kind: Mark.Kind = .highlight
        /// 0xRRGGBB
        var color: UInt32
        var opacity = 1.0
    }

    struct Offer: Equatable, Sendable {
        /// The words are marked like this already, so the change takes that away.
        let isRemoval: Bool
        let change: MarkChange
    }

    /// What marking a selection does, as one step for undo. nil if nothing is selected.
    ///
    /// Words that are marked already don't get a second layer, which would show as a darker band: marks of the same kind give
    /// way where the selection is, and keep the rest of their words. In the same colour old and new become one.
    /// `turn` is how far the text is turned clockwise on the page as displayed: 0, 90, 180 or 270.
    static func offer(
        _ style: Style, for selection: PageSelection, pageSize: CGSize, turn: Int = 0, marks: [PageMark], author: String? = nil, now: Date = Date()
    ) -> Offer? {
        let frame = Frame(turn: turn), pieces = pieces(of: selection, pageSize: pageSize, frame: frame)
        guard !pieces.isEmpty else { return nil }
        let words = selection.text.isEmpty ? nil : selection.text, date = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded())
        let same = marks.filter { $0.mark.kind == style.kind && $0.abilities.contains(.delete) }
        let isRemoval = isMarked(style, pieces: pieces, frame: frame, marks: same)

        var actions: [MarkAction] = [], all = pieces
        for old in same {
            let quads = old.mark.quads, left = quads.map { Self.rest(of: $0, without: pieces, frame: frame) }
            guard left.contains(where: { $0 != nil }) else { continue }
            let rest = zip(quads, left).flatMap { quad, left in left ?? [quad] }
            // A comment stays with the words it is about.
            let isPlain = old.mark.text == nil && old.replyCount == 0
            if rest.isEmpty {
                actions.append(.remove(old.id))
            } else if !isRemoval, isPlain, old.mark.color == style.color, old.mark.opacity == style.opacity, let more = rects(rest, in: frame) {
                actions.append(.remove(old.id))
                all += more
            } else {
                actions.append(.change(old.id, MarkEdit(points: rest.flatMap { $0 }, modified: date)))
            }
        }
        if isRemoval {
            return Offer(isRemoval: true, change: MarkChange(
                page: selection.page, actions: actions, summary: MarkSummary(kind: style.kind, verb: .removed, words: words)
            ))
        }
        let mark = Mark(
            id: Mark.newID(), kind: style.kind, points: joined(all, gap: 0.1).flatMap(frame.corners), color: style.color, opacity: style.opacity,
            multiplies: style.kind == .highlight, author: author, modified: date
        )
        actions.append(.add(mark))
        return Offer(isRemoval: false, change: MarkChange(
            page: selection.page, actions: actions, summary: MarkSummary(kind: style.kind, verb: .made, words: words)
        ))
    }

    /// Whether all the words are marked in this way already, so that marking them again takes it away.
    static func isMarked(_ style: Style, _ selection: PageSelection, pageSize: CGSize, turn: Int = 0, marks: [PageMark]) -> Bool {
        let frame = Frame(turn: turn), pieces = pieces(of: selection, pageSize: pageSize, frame: frame)
        return isMarked(style, pieces: pieces, frame: frame, marks: marks.filter { $0.mark.kind == style.kind && $0.abilities.contains(.delete) })
    }

    /// The corners for a mark on the selection, four for every piece of a line.
    static func corners(of selection: PageSelection, pageSize: CGSize, turn: Int = 0) -> [CGPoint] {
        let frame = Frame(turn: turn)
        return pieces(of: selection, pageSize: pageSize, frame: frame).flatMap(frame.corners)
    }

    // MARK: Lines

    /// The page turned so that the text is level.
    private struct Frame {
        let along: CGPoint, down: CGPoint

        init(turn: Int) {
            switch (turn % 360 + 360) % 360 {
            case 90: (along, down) = (CGPoint(x: 0, y: 1), CGPoint(x: -1, y: 0))
            case 180: (along, down) = (CGPoint(x: -1, y: 0), CGPoint(x: 0, y: -1))
            case 270: (along, down) = (CGPoint(x: 0, y: -1), CGPoint(x: 1, y: 0))
            default: (along, down) = (CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1))
            }
        }

        func level(_ points: [CGPoint]) -> CGRect {
            CGRect(around: points.map { CGPoint(x: $0.x * along.x + $0.y * along.y, y: $0.x * down.x + $0.y * down.y) })
        }

        func corners(_ rect: CGRect) -> [CGPoint] {
            rect.corners.map { CGPoint(x: $0.x * along.x + $0.y * down.x, y: $0.x * along.y + $0.y * down.y) }
        }
    }

    private static func pieces(of selection: PageSelection, pageSize: CGSize, frame: Frame) -> [CGRect] {
        let page = CGRect(x: 0, y: 0, width: 1, height: 1)
        return joined(selection.areas.map { $0.intersection(page) }.filter { !$0.isNull && $0.width > 0 && $0.height > 0 }.map { area in
            frame.level(CGRect(
                x: area.minX * pageSize.width, y: area.minY * pageSize.height, width: area.width * pageSize.width, height: area.height * pageSize.height
            ).corners)
        })
    }

    private static func areOnOneLine(_ first: CGRect, _ second: CGRect) -> Bool {
        min(first.maxY, second.maxY) - max(first.minY, second.minY) >= min(first.height, second.height) / 2
    }

    /// Words of a line in one piece, lines of a paragraph equally high, and nothing twice.
    /// `gap` is the longest one between two words, in heights of a line. Further apart than that, it is the next column. Old
    /// and new marks only join where they touch: there can be another mark in between.
    private static func joined(_ areas: [CGRect], gap: Double = 1.2) -> [CGRect] {
        var pieces: [CGRect] = []
        for area in areas.sorted(by: { ($0.minX, $0.minY) < ($1.minX, $1.minY) }) {
            let neighbour = pieces.indices.filter { areOnOneLine(pieces[$0], area) && area.minX - pieces[$0].maxX <= gap * max(pieces[$0].height, area.height) }
                .max { pieces[$0].maxX < pieces[$1].maxX }
            if let neighbour { pieces[neighbour] = pieces[neighbour].union(area) } else { pieces.append(area) }
        }
        pieces.sort { ($0.midY, $0.minX) < ($1.midY, $1.minX) }

        // A line with a tall letter has a higher box than its neighbours.
        let heights = pieces.map(\.height)
        pieces = pieces.map { piece in
            let alike = heights.filter { $0 > piece.height * 0.65 && $0 < piece.height / 0.65 }.sorted(), height = alike[alike.count / 2]
            return CGRect(x: piece.minX, y: piece.midY - height / 2, width: piece.width, height: height)
        }
        // Tight lines overlap, and would be twice as dark there.
        for upper in pieces.indices {
            for lower in pieces.indices.dropFirst(upper + 1) {
                let first = pieces[upper], second = pieces[lower]
                guard first.maxY > second.minY, first.minX < second.maxX, second.minX < first.maxX, second.midY > first.midY else { continue }
                let border = min(max((first.maxY + second.minY) / 2, first.midY), second.midY)
                pieces[upper].size.height = border - first.minY
                pieces[lower] = CGRect(x: second.minX, y: border, width: second.width, height: second.maxY - border)
            }
        }
        return pieces.filter { $0.height > 0.01 }
    }

    // MARK: Marks that are there

    private static func isMarked(_ style: Style, pieces: [CGRect], frame: Frame, marks: [PageMark]) -> Bool {
        let areas = marks.filter { $0.mark.color == style.color }.flatMap(\.mark.quads).map(frame.level)
        let all = pieces.reduce(0) { $0 + $1.width }
        let missing = pieces.reduce(0) { sum, piece in
            sum + areas.filter { areOnOneLine($0, piece) }.reduce([piece.minX...piece.maxX]) { cut($0, $1) }.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        }
        return all > 0 && missing <= all * 0.05
    }

    /// What is left of a piece of an old mark. nil if the selection doesn't touch it.
    private static func rest(of quad: [CGPoint], without pieces: [CGRect], frame: Frame) -> [[CGPoint]]? {
        let area = frame.level(quad), over = pieces.filter { areOnOneLine($0, area) && $0.minX < area.maxX - 0.5 && $0.maxX > area.minX + 0.5 }
        guard !over.isEmpty, area.width > 0 else { return nil }
        // Nobody sees what is thinner than an i.
        let spans = over.reduce([area.minX...area.maxX]) { cut($0, $1) }.filter { $0.upperBound - $0.lowerBound > area.height * 0.15 }
        // Along its own edges, in case it is at a slant.
        let isReversed = frame.level([quad[0]]).minX > frame.level([quad[1]]).minX
        func between(_ from: CGPoint, _ to: CGPoint, _ x: Double) -> CGPoint {
            let part = (x - area.minX) / area.width, along = isReversed ? 1 - part : part
            return CGPoint(x: from.x + (to.x - from.x) * along, y: from.y + (to.y - from.y) * along)
        }
        return spans.map { span in
            let (from, to) = isReversed ? (span.upperBound, span.lowerBound) : (span.lowerBound, span.upperBound)
            return [
                between(quad[0], quad[1], from), between(quad[0], quad[1], to),
                between(quad[3], quad[2], to), between(quad[3], quad[2], from)
            ]
        }
    }

    /// nil if one of them isn't level in the frame, and can't be joined with others.
    private static func rects(_ quads: [[CGPoint]], in frame: Frame) -> [CGRect]? {
        let rects = quads.map(frame.level)
        let areLevel = zip(quads, rects).allSatisfy { quad, rect in
            quad.allSatisfy { point in frame.corners(rect).contains { MarkGeometry.distance($0, point) < 0.5 } }
        }
        return areLevel ? rects : nil
    }

    private static func cut(_ spans: [ClosedRange<CGFloat>], _ area: CGRect) -> [ClosedRange<CGFloat>] {
        spans.flatMap { span -> [ClosedRange<CGFloat>] in
            guard area.minX < span.upperBound, area.maxX > span.lowerBound else { return [span] }
            return (area.minX > span.lowerBound ? [span.lowerBound...area.minX] : []) + (area.maxX < span.upperBound ? [area.maxX...span.upperBound] : [])
        }
    }
}
