#if targetEnvironment(simulator)
import SwiftUI

/// Marks on a page, as if made by hand, for screenshots. They go the normal way: into the draft and then into the file.
///
/// mark            the tools                     mark-shapes, mark-stamps, mark-look   the other rows
/// mark-all        every kind on one page        mark-stored                           the same, from the file
/// mark-shape, mark-line, mark-stamp, mark-text  one of them selected
/// mark-note       an open note                  mark-typing                           one that is being written
/// mark-erased     what the eraser leaves        mark-marker                           the felt marker
/// mark-reading    the tools of Read, with marks on the page
/// mark-unsaved    as mark-all, and never stored
/// mark-blend      highlighted words that are never stored, to see whether they stay readable
/// mark-live, mark-live-marker                   the same words and the line below them, as if a finger was still on the page
@MainActor
enum MarkScenario {
    static func show(_ name: String, in reader: ReaderSession) async {
        let marking = reader.marking, page = reader.currentPage, size = reader.document.pageSizes[page]
        marking.settings = MarkSettings()
        // Pictures of what isn't stored yet take their time.
        marking.storesByItself = !["mark-unsaved", "mark-blend"].contains(name)
        reader.mode = name == "mark-reading" ? .read : .mark
        func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: size.width * x, y: size.height * y) }
        func add(_ mark: Mark) { marking.add(.add(mark, page: page)) }
        func shape(_ kind: Mark.Kind, _ from: CGPoint, _ to: CGPoint, _ color: UInt32) -> Mark {
            Mark(id: Mark.newID(), kind: kind, points: [from, to], color: color, width: 2)
        }
        func wave(_ y: Double) -> Stroke { Stroke(points: (0...24).map { at(0.15 + Double($0) * 0.014, y + sin(Double($0) * 0.9) * 0.012) }) }
        func pen(_ strokes: [Stroke]) -> Mark { Mark(id: Mark.newID(), kind: .ink, strokes: strokes, color: MarkColors.inks[3], width: 2) }
        func note(_ text: String?) -> Mark { Mark(id: Mark.newID(), kind: .note, points: [at(0.72, 0.3)], color: MarkColors.markers[0], text: text) }
        func select(_ mark: Mark) {
            add(mark)
            marking.select(Marking.Selected(page: page, id: mark.id))
        }

        switch name {
        case "mark-shapes": marking.choose(.line)
        case "mark-stamps": marking.choose(.stamp)
        case "mark-look": marking.row = .look
        case "mark-all", "mark-unsaved", "mark-stored", "mark-reading":
            for (words, kind) in [("autumn meeting", Mark.Kind.highlight), ("kind regards", .underline), ("your letters", .strikeout)] {
                guard let found = await text(words, in: reader) else { continue }
                marking.mark(found, as: kind)
            }
            add(pen([wave(0.72), wave(0.76)]))
            add(shape(.rectangle, at(0.6, 0.68), at(0.85, 0.78), MarkColors.inks[1]))
            add(shape(.ellipse, at(0.6, 0.8), at(0.85, 0.88), MarkColors.inks[4]))
            add(shape(.arrow, at(0.2, 0.9), at(0.5, 0.84), MarkColors.inks[2]))
            add(shape(.line, at(0.12, 0.94), at(0.5, 0.94), MarkColors.inks[0]))
            add(note("Ask Maren about the date"))
            let stamp = StampMaker.shape("Approved"), width = size.width * 0.28, height = width * stamp.size.height / stamp.size.width
            let box = CGRect(x: size.width * 0.62, y: size.height * 0.05, width: width, height: height)
            add(Mark(id: Mark.newID(), kind: .stamp, points: box.corners, color: MarkColors.inks[1], text: "Approved", shape: stamp))
            if name == "mark-stored" { await marking.flush() }
        case "mark-shape": select(shape(.rectangle, at(0.25, 0.4), at(0.7, 0.55), MarkColors.inks[1]))
        case "mark-line": select(shape(.arrow, at(0.2, 0.55), at(0.7, 0.4), MarkColors.inks[2]))
        case "mark-stamp": marking.placeStamp("Confidential")
        case "mark-text":
            guard let found = await text("autumn meeting", in: reader) else { return }
            marking.mark(found, as: .highlight)
            if let mark = marking.marks(onPage: page).last { marking.select(Marking.Selected(page: page, id: mark.id)) }
        case "mark-blend":
            if let found = await text("autumn meeting", in: reader) { marking.mark(found, as: .highlight) }
        case "mark-live":
            guard let found = await text("autumn meeting", in: reader) else { return }
            let corners = TextMarks.corners(of: found, pageSize: size)
            let mark = Mark(id: "", kind: .highlight, points: corners, color: MarkColors.markers[0], multiplies: true)
            marking.overlay?.showLive(mark.path.map { MarkLayers.outline($0.steps) }, as: mark, onPage: page)
            marking.choose(.highlight)
        case "mark-live-marker":
            guard let words = await text("your letters", in: reader)?.areas.first else { return }
            let stripe = [CGPoint(x: size.width * words.minX, y: size.height * words.midY), CGPoint(x: size.width * words.maxX, y: size.height * words.midY)]
            let mark = Mark(id: "", kind: .ink, strokes: [Stroke(points: stripe)], color: MarkColors.markers[0], width: MarkerStripe.width, multiplies: true)
            if let path = mark.path { marking.overlay?.showLive(MarkLayers.outline(path.steps), as: mark, width: path.width, onPage: page) }
            marking.choose(.highlight)
        case "mark-note", "mark-typing":
            marking.choose(.note)
            if name == "mark-typing" {
                marking.addNote(at: at(0.6, 0.35), onPage: page)
                marking.noteText = "Ask Maren whether the mill is free on that evening"
            } else if let found = marking.marks(onPage: page).first(where: { $0.mark.kind == .note }) {
                marking.open(found, onPage: page)
            }
        case "mark-erased":
            add(pen([wave(0.5), wave(0.56), wave(0.62)]))
            var eraser = StrokeEraser()
            let marks = marking.erasable(onPage: page)
            marking.choose(.erase)
            eraser.move(from: at(0.3, 0.55), to: at(0.3, 0.57), radius: 6, over: marks)
            if let change = eraser.change(of: marks, page: page) { marking.add(change) }
        case "mark-marker":
            marking.choose(.highlight)
            let stripe = [at(0.15, 0.24), at(0.5, 0.24)]
            add(Mark(id: Mark.newID(), kind: .ink, strokes: [Stroke(points: stripe)], color: MarkColors.markers[0], width: MarkerStripe.width, multiplies: true))
        default: break
        }
    }

    private static func text(_ words: String, in reader: ReaderSession) async -> PageSelection? {
        guard let search = PageTextSearch(words), let navigator = reader.navigator,
              let area = await navigator.hits(for: search, onPage: reader.currentPage).first?.areas.first else { return nil }
        return PageSelection(page: reader.currentPage, text: words, areas: [area], canCopy: true)
    }
}
#endif
