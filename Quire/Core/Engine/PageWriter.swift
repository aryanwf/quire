import CQuireCore
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// What can be done with the pages of a file.
struct PagePermissions: Equatable, Sendable {
    let pageCount: Int
    let canChange: Bool
    let canCrop: Bool
    /// Its pages can be taken into another file.
    let canCopy: Bool
    /// In any way. Its pages can't be added to another document then, because the restrictions couldn't come along.
    let isRestricted: Bool
    let isSigned: Bool
}

struct PagesReceipt: Equatable, Sendable {
    struct Warnings: OptionSet, Sendable {
        let rawValue: UInt32

        static let signatureBroken = Warnings(rawValue: 1 << 0)
        static let damaged = Warnings(rawValue: 1 << 1)
        /// Some links led to pages that were left out.
        static let linksCut = Warnings(rawValue: 1 << 2)
        static let attachmentsLeftOut = Warnings(rawValue: 1 << 3)
        static let fieldsRenamed = Warnings(rawValue: 1 << 4)
        static let adobeFormLeftOut = Warnings(rawValue: 1 << 5)
        static let tagsLost = Warnings(rawValue: 1 << 6)
        /// What a crop hides is still in the file.
        static let cropped = Warnings(rawValue: 1 << 7)
    }

    let pagesChecked: Int
    let warnings: Warnings
    /// Plain sentences about the warnings worth telling. Can be empty.
    let message: String
}

enum PagesError: Error, Equatable, LocalizedError {
    /// A digital signature would break. Ask, then pass `.breakSignature`.
    case needsConsent(String)
    case needsPassword(source: Int, String)
    case notAllowed(source: Int, String)
    case damaged(source: Int, String)
    case noPages(String)
    case diskFull(String)
    /// The result didn't match its sources, so it was dropped.
    case failedCheck(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .needsConsent(let message), .needsPassword(_, let message), .notAllowed(_, let message), .damaged(_, let message),
             .noPages(let message), .diskFull(let message), .failedCheck(let message), .failed(let message): return message
        }
    }

    /// The file that is the reason, by its place among the sources.
    var source: Int? {
        switch self {
        case .needsPassword(let source, _), .notAllowed(let source, _), .damaged(let source, _): return source
        default: return nil
        }
    }
}

/// Makes new files out of the pages of others. Everything the page tools do is one list of pages. See docs/ENGINE.md.
enum PageWriter {
    struct Options: OptionSet, Sendable {
        let rawValue: UInt32

        /// The result is a document of its own, not the next state of the first source.
        static let extract = Options(rawValue: 1 << 0)
        static let breakSignature = Options(rawValue: 1 << 1)
    }

    /// All sources together. Copying and comparing takes several times their size in memory.
    static let largestTotal = QuireDocument.largestEditable

    static func permissions(of url: URL) async throws -> PagePermissions {
        try await onEngineThread(named: "pages") { _ in
            var info = qc_pages_info()
            let status = url.withUnsafeFileSystemRepresentation { path in path.map { qc_pages_examine($0, &info) } ?? QC_ERR_FILE }
            switch status {
            case QC_OK: break
            case QC_ERR_PASSWORD: throw PagesError.needsPassword(source: 0, "This file needs its password. Unlock it first.")
            case QC_ERR_REFUSED: throw PagesError.notAllowed(source: 0, "This form builds its pages in Adobe's programs, so they can't be changed here.")
            default: throw PagesError.damaged(source: 0, "This file is damaged, so its pages can't be changed safely.")
            }
            return PagePermissions(
                pageCount: Int(info.page_count), canChange: info.can_change != 0, canCrop: info.can_crop != 0,
                canCopy: info.can_copy != 0, isRestricted: info.is_restricted != 0, isSigned: info.is_signed != 0
            )
        }
    }

    /// Writes the pages to `output`, which must not exist yet. The sources are only read.
    ///
    /// Throws `PagesError`, or `CancellationError`. In both cases nothing is left behind.
    static func write(
        _ items: [PageItem], from sources: [URL], to output: URL, options: Options = [],
        progress: @escaping @Sendable (_ pagesDone: Int, _ pageCount: Int) -> Void = { _, _ in }
    ) async throws -> PagesReceipt {
        let total = sources.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        guard total <= largestTotal else { throw PagesError.failed("That is too large to put together on an iPhone.") }
        return try await onEngineThread(named: "pages") { flag in
            let list = items.map(qc_page_item.init)
            let watcher = ProgressWatcher(flag: flag, progress: progress)
            var result = qc_pages_result()
            // Copies, because every path has to stay valid until the call ends.
            let paths = sources.map { url in url.withUnsafeFileSystemRepresentation { $0.flatMap { strdup($0) } } }
            defer { paths.forEach { free($0) } }
            guard paths.allSatisfy({ $0 != nil }) else { throw PagesError.failed("The file couldn't be read.") }
            let status = output.withUnsafeFileSystemRepresentation { outputPath in
                withExtendedLifetime(watcher) {
                    qc_pages_write(
                        paths.map { UnsafePointer($0) }, Int32(paths.count), list, Int32(list.count), outputPath, options.rawValue,
                        ProgressWatcher.callback, Unmanaged.passUnretained(watcher).toOpaque(), &result
                    )
                }
            }
            let message = String(fixed: result.message), source = Int(result.source)
            switch status {
            case QC_PAGES_OK:
                return PagesReceipt(pagesChecked: Int(result.pages_checked), warnings: .init(rawValue: result.warnings), message: message)
            case QC_PAGES_CANCELLED: throw CancellationError()
            case QC_PAGES_NEEDS_CONSENT: throw PagesError.needsConsent(message)
            case QC_PAGES_PASSWORD: throw PagesError.needsPassword(source: source, message)
            case QC_PAGES_PERMISSION, QC_PAGES_UNSUPPORTED: throw PagesError.notAllowed(source: source, message)
            case QC_PAGES_DAMAGED: throw PagesError.damaged(source: source, message)
            case QC_PAGES_NO_PAGES: throw PagesError.noPages(message)
            case QC_PAGES_DISK_FULL: throw PagesError.diskFull(message)
            case QC_PAGES_CHECK_FAILED: throw PagesError.failedCheck(message)
            default: throw PagesError.failed(message.isEmpty ? "The pages couldn't be written." : message)
            }
        }
    }
}

private extension qc_page_item {
    init(_ item: PageItem) {
        self.init()
        turn = Int32(item.turn)
        switch item.origin {
        case .blank(let size):
            source = -1  // QC_BLANK_PAGE
            width = size.width
            height = size.height
        case .page(let source, let number):
            self.source = Int32(source)
            page = Int32(number)
        }
        switch item.crop {
        case .unchanged: crop = Int32(QC_CROP_KEEP.rawValue)
        case .whole: crop = Int32(QC_CROP_NONE.rawValue)
        case .to(let area):
            crop = Int32(QC_CROP_SET.rawValue)
            left = min(max(area.minX, 0), 1)
            top = min(max(area.minY, 0), 1)
            right = min(max(area.maxX, 0), 1)
            bottom = min(max(area.maxY, 0), 1)
        }
    }
}
