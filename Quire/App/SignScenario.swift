#if targetEnvironment(simulator)
import SwiftUI

/// Signing, as if by hand, for screenshots and touch tests. The signature is made up. `-signature-keys` stands in for the
/// Keychain and Face ID, see SimulatorSignatureKeys.
///
/// sign            the row, before anything was placed   sign-pad                   the empty pad
/// sign-drawn      with a drawing                         sign-keep                  and the switch on
/// sign-type       a name in both fonts                   sign-missing               one that the fonts can't write
/// sign-photo      the ways to a photo                    sign-found, sign-unclear   what came of one
/// sign-placed     a signature, selected                  sign-turned, sign-date     turned, and a date
/// sign-saved      the saved ones                         sign-locked                they stay locked
/// sign-question   the plain question
@MainActor
enum SignScenario {
    static func show(_ name: String, in reader: ReaderSession) async {
        let signing = reader.signing, page = reader.currentPage, size = reader.document.pageSizes[page], place = CGPoint(x: size.width * 0.5, y: size.height * 0.62)
        func tap() { reader.tapped(page: page, at: CGPoint(x: place.x / size.width, y: place.y / size.height)) }
        func write(_ kind: SavedSignature.Kind) async {
            signing.choose(SignatureHand.Item(kind))
            signing.draw()
            signing.pad?.way = .draw
            signing.pad?.drawing = drawing(isShort: kind == .initials)
            signing.finishPad()
            try? await Task.sleep(for: .milliseconds(900))
        }
        // Every picture is the first one of its document.
        try? FileManager.default.removeItem(at: reader.copy.folder.appendingPathComponent("SigningNotice"))
        func keep(_ kinds: [SavedSignature.Kind]) async {
            for kind in kinds {
                if let shape = try? drawing(isShort: kind == .initials).shape() { _ = try? await SavedSignatures.shared.keep(shape, kind: kind) }
            }
        }
        // And nothing is saved yet: what an earlier one kept would be offered in the row, or be locked with other keys.
        try? await SavedSignatures.shared.removeAll()
        reader.mode = .sign
        switch name {
        case "sign-pad", "sign-drawn", "sign-keep", "sign-type", "sign-missing", "sign-photo", "sign-found", "sign-unclear":
            signing.draw()
            guard let pad = signing.pad else { return }
            pad.way = ["sign-type", "sign-missing"].contains(name) ? .type : ["sign-photo", "sign-found", "sign-unclear"].contains(name) ? .photo : .draw
            switch name {
            case "sign-drawn", "sign-keep":
                pad.drawing = drawing()
                pad.keeps = name == "sign-keep"
            case "sign-type": pad.name = "Maren Lindqvist"
            case "sign-missing": pad.name = "Мария"
            case "sign-found": if let picture = photo(isClear: true) { pad.read { PhotoRows(picture) } }
            case "sign-unclear": if let picture = photo(isClear: false) { pad.read { PhotoRows(picture) } }
            default: break
            }
        case "sign-placed", "sign-turned":
            await write(.signature)
            tap()
            guard name == "sign-turned", let selected = reader.marking.selected, let found = reader.marking.selection, let old = found.mark.placement else { return }
            let new = Turning.set(old, to: -.pi / 9, rules: Placement.Rules(pageSize: size))
            if let change = MarkChange.change(found.mark, to: found.mark.placed(from: old, to: new), page: selected.page) { reader.marking.add(change) }
        case "sign-date":
            signing.choose(.date)
            tap()
        case "sign-saved":
            await keep([.signature, .initials])
            signing.change()
        case "sign-locked", "sign-question":
            await keep([.signature])
            tap()
        default: break
        }
    }

    static func drawing(isShort: Bool = false) -> InkDrawing {
        var drawing = InkDrawing(nib: PadSpace.nib)
        let strokes: [(x: Double, y: Double, count: Int, height: Double)] = isShort ? [(-40, -10, 30, 45), (0, -4, 30, 40)] : [(-120, -8, 60, 52), (-10, -2, 62, 22), (-95, 16, 90, 3)]
        for stroke in strokes {
            drawing.follow((0..<stroke.count).map { number in
                let step = Double(number), height: Double = stroke.height * sin(step / 4.2) * exp(-step / 70)
                return InkPoint(x: stroke.x + step * 2.1, y: stroke.y - height, time: step / 90, force: nil)
            })
            drawing.finish()
        }
        return drawing
    }

    /// Of ink on paper, or of nothing that could be told apart.
    private static func photo(isClear: Bool) -> UIImage? {
        guard let shape = try? drawing().shape() else { return nil }
        let size = CGSize(width: 1200, height: 800), format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(white: isClear ? 0.88 : 0.1, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor(white: isClear ? 0.12 : 0.08, alpha: 1).setFill()
            context.cgContext.translateBy(x: 250, y: 260)
            context.cgContext.scaleBy(x: 2.6, y: 2.6)
            context.cgContext.addPath(MarkLayers.outline(MarkShape(shape).steps))
            context.cgContext.fillPath()
        }
    }
}
#endif
