import PDFKit
import UIKit

/// TEMPORARY. Shows pages until the app's own engine is connected. PDFKit can't change existing text, so this
/// engine offers no text editor.
struct PDFKitStandInEngine: DocumentEngine {
    func open(_ url: URL) async throws -> any OpenDocument {
        guard let document = PDFDocument(url: url) else {
            throw DocumentError.unreadable("the file is damaged or incomplete")
        }
        guard !document.isLocked else { throw DocumentError.needsPassword }
        guard document.pageCount > 0 else { throw DocumentError.unreadable("it has no pages") }
        return PDFKitStandInDocument(document)
    }
}

private final class PDFKitStandInDocument: OpenDocument, @unchecked Sendable {
    let pageSizes: [CGSize]
    var textEditor: (any TextEditor)? { nil }
    private let renderer: PageRenderer

    init(_ document: PDFDocument) {
        pageSizes = (0..<document.pageCount).map { index in
            guard let page = document.page(at: index) else { return CGSize(width: 612, height: 792) }
            let size = page.bounds(for: .cropBox).size
            guard size.width > 0, size.height > 0 else { return CGSize(width: 612, height: 792) }
            return page.rotation % 180 == 0 ? size : CGSize(width: size.height, height: size.width)
        }
        renderer = PageRenderer(document)
    }

    func renderPage(_ index: Int, pixelWidth: Int) async throws -> CGImage {
        guard pageSizes.indices.contains(index) else { throw DocumentError.unreadable("page \(index + 1) doesn't exist") }
        return try await renderer.render(index, size: pageSizes[index], pixelWidth: pixelWidth)
    }
}

/// PDFKit isn't safe to use from several threads at once, so one actor does all the drawing.
private actor PageRenderer {
    private let document: PDFDocument

    init(_ document: PDFDocument) {
        self.document = document
    }

    func render(_ index: Int, size: CGSize, pixelWidth: Int) throws -> CGImage {
        // Pages that were scrolled past while waiting are skipped.
        try Task.checkCancellation()
        let image: CGImage? = autoreleasepool {
            guard let page = document.page(at: index) else { return nil }
            let scale = CGFloat(pixelWidth) / size.width
            let target = CGSize(width: CGFloat(pixelWidth), height: (size.height * scale).rounded())
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            return UIGraphicsImageRenderer(size: target, format: format).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: target))
                context.cgContext.translateBy(x: 0, y: target.height)
                context.cgContext.scaleBy(x: scale, y: -scale)
                page.draw(with: .cropBox, to: context.cgContext)
            }.cgImage
        }
        guard let image else { throw DocumentError.unreadable("page \(index + 1) couldn't be drawn") }
        return image
    }
}
