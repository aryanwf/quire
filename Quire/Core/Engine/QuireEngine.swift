import CQuireCore
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The app's own engine: PDFium draws, and text is changed in the file itself. See docs/ENGINE.md.
struct QuireEngine: DocumentEngine {
    var fonts = FontLibrary.standard

    /// Files that need a password throw `DocumentError.needsPassword`. Make an unlocked copy with `PDFUnlocker`.
    func open(_ url: URL) async throws -> any OpenDocument {
        try await openDocument(url)
    }

    func openDocument(_ url: URL) async throws -> QuireDocument {
        let fonts = fonts
        return try await EngineQueue.shared.run(.editing) { _ in try QuireDocument(url, fonts: fonts) }
    }

    /// Only to look at: the file stays on the disk.
    func openToRead(_ url: URL) async throws -> QuireDocument {
        let fonts = fonts
        return try await EngineQueue.shared.run(.editing) { _ in try QuireDocument(url, fonts: fonts, largestEditable: 0) }
    }
}

/// An open file with its undo history, both in memory. Nothing reaches the disk before `save(to:)`.
final class QuireDocument: OpenDocument, LineEditor, @unchecked Sendable {
    let pageSizes: [CGSize]
    /// nil if the file is too damaged to be changed, or so large that changing it could use up the memory.
    var textEditor: (any TextEditor)? { canEdit ? self : nil }
    /// An edit needs about six times the size of the file.
    static let largestEditable = 150 << 20

    let readOnlyReason: String?
    private let canEdit: Bool

    let id = UUID()
    let handle: DocumentHandle
    let fonts: FontLibrary
    var document: OpaquePointer { handle.pointer }

    // Used only on the engine's thread.
    private var openPages: [(index: Int, page: PageHandle)] = []
    /// By the engine's number for them.
    private(set) var suppliedFonts: [FontFace] = []
    private var suppliedVersion = 0
    /// The form as it was last read, see `FormFilling.swift`.
    var openForm: FormHandle?

    /// On the engine's thread.
    init(_ url: URL, fonts: FontLibrary, largestEditable: Int = QuireDocument.largestEditable) throws {
        var pointer: OpaquePointer?
        // Too large to edit is also too large to hold in memory just for reading.
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let status = url.withUnsafeFileSystemRepresentation { path in
            path.map { qc_doc_open_to_view($0, nil, size > largestEditable ? 1 : 0, &pointer) } ?? QC_ERR_FILE
        }
        guard status == QC_OK, let pointer else {
            switch status {
            case QC_ERR_PASSWORD: throw DocumentError.needsPassword
            case QC_ERR_FILE: throw DocumentError.unreadable("the file is damaged or incomplete")
            default: throw DocumentError.unreadable(String(engine: qc_status_text(status)))
            }
        }
        handle = DocumentHandle(pointer)
        self.fonts = fonts
        var info = qc_doc_info()
        guard qc_doc_get_info(pointer, &info) == QC_OK, info.page_count > 0 else {
            throw DocumentError.unreadable("it has no pages")
        }
        canEdit = info.view_only == 0
        readOnlyReason = canEdit ? nil : size > largestEditable
            ? "This file is too large to be changed on an iPhone. Up to \(largestEditable >> 20) MB is possible."
            : "This file is damaged. It can be read, but a change could lose parts of it, so it stays as it is."
        pageSizes = (0..<info.page_count).map { index in
            var width = 0.0, height = 0.0
            let sizes = 0.01...1_000_000.0, shapes = 0.0001...10_000.0
            guard qc_page_size(pointer, index, &width, &height, nil) == QC_OK, sizes.contains(width), sizes.contains(height),
                  shapes.contains(width / height) else { return CGSize(width: 612, height: 792) }
            return CGSize(width: width, height: height)
        }
    }

    // MARK: Drawing

    func renderPage(_ index: Int, pixelWidth: Int) async throws -> CGImage {
        let size = try pageSize(index)
        let most = (Double(DrawingLimits.pagePixels) * size.width / size.height).squareRoot()
        let longest = 16_384.0
        let width = min(Double(max(pixelWidth, 1)), most, longest, longest * size.width / size.height)
        let page = pixelSize(of: size, width: Int(max(width, 1)))
        return try await draw(index, page: page, left: 0, top: 0, width: page.width, height: page.height)
    }

    /// Draws only `region` of a page that is `pixelWidth` pixels wide, for zooming in. The region is in those
    /// pixels, from the top left, and is cut at the edges of the page.
    func renderRegion(_ region: CGRect, ofPage index: Int, pixelWidth: Int) async throws -> CGImage {
        let size = try pageSize(index)
        let failure = DocumentError.unreadable("this part of page \(index + 1) couldn't be drawn")
        guard pixelWidth > 0, pixelWidth <= DrawingLimits.pageSide,
              size.height / size.width * Double(pixelWidth) <= Double(DrawingLimits.pageSide) else { throw failure }
        let page = pixelSize(of: size, width: pixelWidth)
        let whole = CGRect(x: 0, y: 0, width: page.width, height: page.height)
        guard [region.origin.x, region.origin.y, region.size.width, region.size.height].allSatisfy({ abs($0) < 1e9 }) else { throw failure }
        let part = region.integral.intersection(whole)
        guard !part.isEmpty, part.width <= 32_000, part.height <= 32_000, part.width * part.height <= Double(DrawingLimits.regionPixels) else { throw failure }
        // A letter that is cut by the edge is smoothed differently, which would show between two regions.
        let drawn = part.insetBy(dx: -48, dy: -48).intersection(whole)
        let image = try await draw(
            index, page: page, left: Int(drawn.minX), top: Int(drawn.minY), width: Int(drawn.width), height: Int(drawn.height)
        )
        guard let cropped = image.cropping(to: part.offsetBy(dx: -drawn.minX, dy: -drawn.minY)) else { throw failure }
        return cropped
    }

    private func draw(_ index: Int, page: (width: Int, height: Int), left: Int, top: Int, width: Int, height: Int) async throws -> CGImage {
        try await EngineQueue.shared.run(.drawing) { [self] flag in
            let pixels = try PixelBuffer(width: width, height: height)
            let status = withExtendedLifetime(flag) {
                qc_page_draw(
                    document, Int32(index), Int32(page.width), Int32(page.height), Int32(left), Int32(top),
                    pixels.bytes, Int32(width), Int32(height), Int32(pixels.bytesPerRow),
                    { context in context.map { Unmanaged<CancelFlag>.fromOpaque($0).takeUnretainedValue().isCancelled ? 1 : 0 } ?? 0 },
                    Unmanaged.passUnretained(flag).toOpaque()
                )
            }
            if status == QC_ERR_CANCELLED { throw CancellationError() }
            guard status == QC_OK, let image = pixels.makeImage() else {
                throw DocumentError.unreadable("page \(index + 1) couldn't be drawn")
            }
            return image
        }
    }

    private func pixelSize(of size: CGSize, width: Int) -> (width: Int, height: Int) {
        (width, PagePart.pageHeight(for: size, width: width))
    }

    private func pageSize(_ index: Int) throws -> CGSize {
        guard pageSizes.indices.contains(index) else { throw DocumentError.unreadable("there is no such page") }
        return pageSizes[index]
    }

    // MARK: Reading lines

    func state() async throws -> EditingState {
        try await EngineQueue.shared.run(.editing) { [self] _ in try currentState() }
    }

    func page(_ index: Int) async throws -> EditablePage {
        try await EngineQueue.shared.run(.editing) { [self] _ in
            let page = try openPage(index)
            let lines = try (0..<qc_page_line_count(page.pointer)).map { try line(Int($0), of: page, index: index) }
            return EditablePage(index: index, kind: .init(qc_page_get_kind(page.pointer)), lines: lines)
        }
    }

    func line(at point: CGPoint, onPage index: Int) async throws -> EditableLine? {
        try await EngineQueue.shared.run(.editing) { [self] _ in
            let page = try openPage(index)
            var x = 0.0, y = 0.0
            guard qc_view_to_page(document, Int32(index), point.x, point.y, &x, &y) == QC_OK else { return nil }
            let found = qc_page_line_at(page.pointer, x, y)
            return found < 0 ? nil : try line(Int(found), of: page, index: index)
        }
    }

    func currentState() throws -> EditingState {
        var info = qc_doc_info()
        try check(qc_doc_get_info(document, &info))
        return EditingState(
            revision: Int(info.revision), canUndo: info.can_undo != 0, canRedo: info.can_redo != 0,
            isSigned: info.is_signed != 0, isEditingAllowed: info.can_edit != 0
        )
    }

    /// After a change. Lines and plans from before are out of date.
    func closePages() { openPages = [] }

    /// The last few pages stay open until the next change.
    private func openPage(_ index: Int) throws -> PageHandle {
        _ = try pageSize(index)
        if let found = openPages.firstIndex(where: { $0.index == index }) {
            let entry = openPages.remove(at: found)
            openPages.append(entry)
            return entry.page
        }
        var pointer: OpaquePointer?
        try check(qc_page_open(document, Int32(index), &pointer))
        guard let pointer else { throw EngineError.internalError("no page") }
        let page = PageHandle(pointer, of: handle)
        openPages.append((index, page))
        if openPages.count > 4 { openPages.removeFirst() }
        return page
    }

    private func line(_ number: Int, of page: PageHandle, index: Int) throws -> EditableLine {
        var info = qc_line_info()
        try check(qc_page_get_line(page.pointer, Int32(number), &info))
        let quad = withUnsafeBytes(of: info.quad) { Array($0.bindMemory(to: Double.self)) }
        let corners = stride(from: 0, to: 8, by: 2).map { shown(quad[$0], quad[$0 + 1], onPage: index) }
        let refusal = info.editable != 0 ? nil : EditableLine.Refusal(
            reason: LineRefusalReason(info.reason), explanation: String(engine: info.detail)
        )
        return EditableLine(
            id: number, document: id, page: index, revision: try currentState().revision, text: String(engine: info.text),
            bounds: shown(info.bounds, onPage: index), corners: corners,
            baselineStart: shown(info.baseline_x, info.baseline_y, onPage: index),
            angle: atan2(corners[1].y - corners[0].y, corners[1].x - corners[0].x) * 180 / .pi,
            fontName: String(engine: info.font_name), fontSize: info.font_size, color: info.color_rgba,
            styleCount: Int(info.run_count), refusal: refusal
        )
    }

    private func shown(_ x: Double, _ y: Double, onPage index: Int) -> CGPoint {
        var shownX = 0.0, shownY = 0.0
        guard qc_page_to_view(document, Int32(index), x, y, &shownX, &shownY) == QC_OK else { return .zero }
        return CGPoint(x: shownX, y: shownY)
    }

    private func shown(_ rect: qc_rect, onPage index: Int) -> CGRect {
        let first = shown(rect.x0, rect.y0, onPage: index), second = shown(rect.x1, rect.y1, onPage: index)
        return CGRect(
            x: min(first.x, second.x), y: min(first.y, second.y), width: abs(first.x - second.x), height: abs(first.y - second.y)
        )
    }

    // MARK: Editing

    func plan(_ line: EditableLine, text: String, options: EditOptions = EditOptions()) async throws -> EditPlan {
        try await EngineQueue.shared.run(.editing) { [self] flag in
            try makePlan(line, text: text, options: options, cancelled: { flag.isCancelled })
        }
    }

    func apply(_ plan: EditPlan, accepting consent: EditConsent = []) async throws -> EditReceipt {
        try await EngineQueue.shared.run(.editing) { [self] _ in try perform(plan, accepting: consent) }
    }

    // MARK: Showing an edit

    func backdrop(for line: EditableLine, part: PagePart) async throws -> LineBackdrop {
        try await EngineQueue.shared.run(.editing) { [self] _ in
            guard line.document == id, line.revision == (try currentState().revision) else { throw EngineError.outOfDate }
            let page = try openPage(line.page), pixels = try PixelBuffer(width: part.width, height: part.height)
            let status = qc_page_draw_without_line(
                page.pointer, Int32(line.id), Int32(part.pageWidth), Int32(part.pageHeight), Int32(part.left), Int32(part.top),
                pixels.bytes, Int32(part.width), Int32(part.height), Int32(pixels.bytesPerRow)
            )
            if status == QC_ERR_REFUSED { throw EngineError.refused("This line can't be shown while it is typed.") }
            try check(status)
            return LineBackdrop(part: part, pixels: pixels)
        }
    }

    func sketch(_ plan: EditPlan, on backdrop: LineBackdrop) async throws -> CGImage {
        let part = backdrop.part
        return try await EngineQueue.shared.run(.editing) { [self] _ in
            try picture(part, startingWith: backdrop.pixels) { pixels in
                qc_plan_draw_letters(
                    plan.handle.pointer, Int32(part.pageWidth), Int32(part.pageHeight), Int32(part.left), Int32(part.top),
                    pixels.bytes, Int32(part.width), Int32(part.height), Int32(pixels.bytesPerRow)
                )
            }
        }
    }

    func check(_ plan: EditPlan) async throws -> EditPlan {
        try await EngineQueue.shared.run(.editing) { [self] _ in
            guard plan.handle.document === handle else { throw EngineError.internalError("the plan belongs to another document") }
            let status = qc_plan_check(plan.handle.pointer)
            if status != QC_ERR_VERIFY, status != QC_ERR_REFUSED { try check(status) }
            var info = qc_plan_info()
            try check(qc_plan_get_info(plan.handle.pointer, &info))
            var checked = plan
            checked.canApply = status == QC_OK && info.can_apply != 0
            checked.message = String(engine: info.message)
            return checked
        }
    }

    func picture(of plan: EditPlan, part: PagePart) async throws -> CGImage {
        try await EngineQueue.shared.run(.editing) { [self] _ in
            try picture(part) { pixels in
                qc_plan_draw(
                    plan.handle.pointer, Int32(part.pageWidth), Int32(part.pageHeight), Int32(part.left), Int32(part.top),
                    pixels.bytes, Int32(part.width), Int32(part.height), Int32(pixels.bytesPerRow)
                )
            }
        }
    }

    private func picture(_ part: PagePart, startingWith start: PixelBuffer? = nil, _ draw: (PixelBuffer) -> qc_status) throws -> CGImage {
        let pixels = try PixelBuffer(width: part.width, height: part.height)
        if let start, let from = start.bytes, let to = pixels.bytes, start.bytesPerRow == pixels.bytesPerRow {
            to.update(from: from, count: pixels.bytesPerRow * part.height)
        }
        try check(draw(pixels))
        guard let image = pixels.makeImage() else { throw EngineError.internalError("no picture") }
        return image
    }

    func undo() async throws -> EditingState {
        try await EngineQueue.shared.run(.editing) { [self] _ in try step(qc_doc_undo) }
    }

    func redo() async throws -> EditingState {
        try await EngineQueue.shared.run(.editing) { [self] _ in try step(qc_doc_redo) }
    }

    func replace(with url: URL) async throws -> EditingState {
        try await EngineQueue.shared.run(.editing) { [self] _ in
            let status = url.withUnsafeFileSystemRepresentation { path in
                path.map { qc_doc_replace(document, $0) } ?? QC_ERR_FILE
            }
            switch status {
            case QC_ERR_REFUSED: throw EngineError.needsReopening
            case QC_ERR_PASSWORD: throw DocumentError.needsPassword
            case QC_ERR_FILE: throw DocumentError.unreadable("the file is damaged or incomplete")
            default: try check(status)
            }
            openPages = []
            return try currentState()
        }
    }

    func save(to url: URL) async throws {
        try await EngineQueue.shared.run(.editing) { [self] _ in
            let status = url.withUnsafeFileSystemRepresentation { path in
                path.map { qc_doc_save_file(document, $0) } ?? QC_ERR_FILE
            }
            guard status == QC_OK else { throw EngineError.cannotSave(String(engine: qc_doc_last_error(document))) }
        }
    }

    private func makePlan(_ line: EditableLine, text: String, options: EditOptions, cancelled: () -> Bool) throws -> EditPlan {
        guard line.document == id, line.revision == (try currentState().revision) else { throw EngineError.outOfDate }
        if let refusal = line.refusal { throw EngineError.refused(refusal.explanation) }
        // C text ends at the first NUL, which would silently cut the line short.
        guard !text.unicodeScalars.contains("\0") else { throw EngineError.refused("The new text contains an unknown letter.") }
        let page = try openPage(line.page)

        try renewFonts()
        supply(fonts.fullVersions(of: line.fontName))
        if let match = options.match, supply([match]) == 0, !suppliedFonts.contains(match) {
            throw EngineError.unusableFont("\(match.fullName) can't be used.")
        }
        func attempt() throws -> EditPlan {
            if cancelled() { throw CancellationError() }
            return try planOnce(line, of: page, text: text, options: options)
        }
        var plan = try attempt()
        // A line can mix fonts, and only the letters say which one is short of something.
        let others = Set(plan.refusedLetters.map(\.fontName)).subtracting([line.fontName])
        if supply(others.sorted().flatMap(fonts.fullVersions)) > 0 { plan = try attempt() }
        // Nothing but the file vouches for a letter: give the engine other fonts to compare it with.
        if plan.consequences.contains(.unconfirmedLetter), supply(fonts.suggestions(for: line.fontName, limit: 2)) > 0 {
            plan = try attempt()
        }
        if let missing = plan.refusedLetters.first, supply(fonts.suggestions(for: missing.fontName)) > 0 {
            plan = try attempt()
        }
        return plan
    }

    /// After an import or removal, starts again with what is there now.
    func renewFonts() throws {
        guard suppliedVersion != fonts.version else { return }
        try check(qc_doc_clear_fonts(document))
        suppliedFonts = []
        suppliedVersion = fonts.version
    }

    /// Hands fonts to the engine and returns how many were new to it. Ones that can't be read are left out.
    @discardableResult
    func supply(_ faces: [FontFace]) -> Int {
        var added = 0
        for face in faces where !suppliedFonts.contains(face) {
            guard let data = try? fonts.data(for: face) else { continue }
            let id = data.withUnsafeBytes { bytes in
                bytes.bindMemory(to: UInt8.self).baseAddress.map { qc_doc_add_font(document, $0, bytes.count, 0) } ?? -1
            }
            guard id == Int32(suppliedFonts.count) else { continue }
            suppliedFonts.append(face)
            added += 1
        }
        return added
    }

    private func planOnce(_ line: EditableLine, of page: PageHandle, text: String, options: EditOptions) throws -> EditPlan {
        let match = options.match.flatMap { suppliedFonts.firstIndex(of: $0) } ?? -1
        var choices = qc_edit_options(
            anchor: options.anchor.core, match_font_id: Int32(match), size: options.size ?? 0, has_color: options.color == nil ? 0 : 1,
            color: (options.color ?? 0) << 8, is_draft: options.isDraft ? 1 : 0
        )
        var pointer: OpaquePointer?
        try check(qc_plan_edit(page.pointer, Int32(line.id), text, &choices, &pointer))
        guard let pointer else { throw EngineError.internalError("no plan") }
        let plan = PlanHandle(pointer, of: handle)
        var info = qc_plan_info()
        try check(qc_plan_get_info(pointer, &info))

        let letters = try (0..<info.letter_count).map { index -> PlannedLetter in
            var letter = qc_letter()
            try check(qc_plan_get_letter(pointer, index, &letter))
            return PlannedLetter(
                text: String(engine: letter.text), step: FontStep(letter.step), fontName: String(engine: letter.font_name),
                explanation: String(engine: letter.detail), isUnsupported: letter.unsupported != 0
            )
        }
        let places = (0..<info.letter_count).compactMap { index -> LetterPlace? in
            var place = qc_place()
            guard qc_plan_get_place(pointer, index, &place) == QC_OK else { return nil }
            return LetterPlace(start: CGPoint(x: place.x0, y: place.y0), end: CGPoint(x: place.x1, y: place.y1), up: CGPoint(x: place.up_x, y: place.up_y))
        }
        let candidates = try (0..<info.candidate_count).compactMap { index -> FontCandidate? in
            var candidate = qc_candidate()
            try check(qc_plan_get_candidate(pointer, index, &candidate))
            guard suppliedFonts.indices.contains(Int(candidate.font_id)) else { return nil }
            return FontCandidate(
                face: suppliedFonts[Int(candidate.font_id)], score: candidate.score, shape: candidate.shape, width: candidate.width,
                weight: candidate.weight, slant: candidate.slant, xHeight: candidate.x_height,
                coversAllLetters: candidate.covers_all != 0, isAllowed: candidate.allowed != 0, explanation: String(engine: candidate.detail)
            )
        }
        return EditPlan(
            line: line, text: text, canApply: info.can_apply != 0, message: String(engine: info.message), letters: letters,
            places: places.count == letters.count ? places : [], consequences: EditConsequences(rawValue: info.flags), requiredConsent: EditConsent(rawValue: UInt32(bitPattern: info.needs_consent)),
            anchor: LineAnchor(info.anchor), oldBounds: shown(info.old_bounds, onPage: line.page),
            newBounds: shown(info.new_bounds, onPage: line.page), widthChange: info.width_change, candidates: candidates, handle: plan
        )
    }

    private func perform(_ plan: EditPlan, accepting consent: EditConsent) throws -> EditReceipt {
        guard plan.handle.document === handle else { throw EngineError.internalError("the plan belongs to another document") }
        var result = qc_edit_result()
        let status = qc_plan_apply(plan.handle.pointer, consent.rawValue, &result)
        let message = String(engine: result.message)
        switch status {
        case QC_OK: break
        case QC_ERR_REFUSED: throw EngineError.refused(message)
        case QC_ERR_NEEDS_CONSENT: throw EngineError.needsConsent(plan.requiredConsent.subtracting(consent), message)
        case QC_ERR_VERIFY: throw EngineError.failedCheck(message)
        case QC_ERR_STALE: throw EngineError.outOfDate
        case QC_ERR_PERMISSION: throw EngineError.notAllowed
        default: throw EngineError.internalError(message)
        }
        openPages = []
        return EditReceipt(
            message: message, lettersChecked: Int(result.letters_checked), pagesCompared: Int(result.pages_compared), state: try currentState()
        )
    }

    private func step(_ change: (OpaquePointer?) -> qc_status) throws -> EditingState {
        let status = change(document)
        // Nothing to undo or redo isn't worth an error.
        if status != QC_ERR_ARGUMENT { try check(status) }
        openPages = []
        return try currentState()
    }

    func check(_ status: qc_status) throws {
        switch status {
        case QC_OK: return
        case QC_ERR_STALE: throw EngineError.outOfDate
        case QC_ERR_PERMISSION: throw EngineError.notAllowed
        case QC_ERR_INTERNAL: throw EngineError.internalError(String(engine: qc_doc_last_error(document)))
        default: throw EngineError.internalError(String(engine: qc_status_text(status)))
        }
    }

    // MARK: TextEditor

    func lines(onPage index: Int) async throws -> [TextLine] {
        try await page(index).lines.map { TextLine(id: $0.id, page: index, text: $0.text, bounds: $0.bounds) }
    }

    /// Edits only when no question is open: a different font or a consequence needs `plan` and `apply`.
    func replace(_ line: TextLine, with text: String) async throws -> TextEditResult {
        try await EngineQueue.shared.run(.editing) { [self] flag in
            do {
                let page = try openPage(line.page)
                guard line.id >= 0, line.id < qc_page_line_count(page.pointer) else { throw EngineError.outOfDate }
                let current = try self.line(line.id, of: page, index: line.page)
                guard current.text == line.text, current.bounds == line.bounds else { throw EngineError.outOfDate }
                let plan = try makePlan(current, text: text, options: EditOptions(), cancelled: { flag.isCancelled })
                guard plan.canApply else { return .refused(reason: plan.message) }
                _ = try perform(plan, accepting: [])
                guard plan.step == .completed else { return .replaced(font: current.fontName, source: .original) }
                return .replaced(font: current.fontName, source: .completed(from: plan.fontName))
            } catch let error as EngineError {
                return .refused(reason: error.localizedDescription)
            }
        }
    }
}
