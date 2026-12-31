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

    /// PDFKit isn't safe to use from several threads at once, so all drawing happens here.
    private let queue = DispatchQueue(label: "page-rendering", qos: .userInitiated)
    private let document: PDFDocument

    init(_ document: PDFDocument) {
        self.document = document
        pageSizes = (0..<document.pageCount).map { index in
            guard let page = document.page(at: index) else { return CGSize(width: 612, height: 792) }
            let size = page.bounds(for: .cropBox).size
            guard size.width > 0, size.height > 0 else { return CGSize(width: 612, height: 792) }
            return page.rotation % 180 == 0 ? size : CGSize(width: size.height, height: size.width)
        }
    }

    func renderPage(_ index: Int, pixelWidth: Int) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                let image: CGImage? = autoreleasepool {
                    guard pageSizes.indices.contains(index), let page = document.page(at: index) else { return nil }
                    let size = pageSizes[index]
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
                if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: DocumentError.unreadable("page \(index + 1) couldn't be drawn"))
                }
            }
        }
    }
}
