import ImageIO
import SwiftUI
import UIKit

/// One visit to the signature pad. Nothing of it is ever written anywhere.
@MainActor
@Observable
final class PadModel {
    enum Way: String, CaseIterable, Identifiable {
        case draw, type, photo

        var id: String { rawValue }
        var title: String { rawValue.capitalized }
    }

    /// The typed name in one of the fonts.
    struct Sample: Identifiable {
        let id: String
        var shape: SignatureShape?
        var problem: String?
    }

    static let fonts = ["Whisper-Regular", "Allison-Regular"]

    let kind: SavedSignature.Kind
    /// Without seeing the paper, typing is the better way.
    var way: Way = UIAccessibility.isVoiceOverRunning ? .type : .draw
    var drawing = InkDrawing(nib: PadSpace.nib)

    var name = "" { didSet { if name != oldValue { retype() } } }
    private(set) var samples = PadModel.fonts.map { Sample(id: $0) }
    /// What the samples say. They take a moment.
    private var written = ""
    private var chosenFont = PadModel.fonts[0]

    private(set) var photo: SignatureShape?
    private(set) var photoProblem: String?
    private(set) var isReading = false

    var keeps = false
    var keeping: SavedSignatures.Keeping?
    var isFinishing = false

    @ObservationIgnored private var typing: Task<Void, Never>?
    @ObservationIgnored private var photos = 0

    init(kind: SavedSignature.Kind) {
        self.kind = kind
    }

    var canFinish: Bool {
        guard !isFinishing else { return false }
        switch way {
        case .draw: return drawing.isSignature
        case .type: return written == TypedName.cleaned(name) && sample?.shape != nil
        case .photo: return photo != nil && !isReading
        }
    }

    func finishedShape() -> SignatureShape? {
        guard canFinish else { return nil }
        switch way {
        case .draw: return try? drawing.shape()
        case .type: return sample?.shape
        case .photo: return photo
        }
    }

    func clear() {
        drawing.clear()
        UIAccessibility.post(notification: .announcement, argument: "Cleared")
    }

    // MARK: Typing

    /// The chosen one, or the other if the chosen font lacks a letter.
    private var sample: Sample? { samples.first { $0.id == chosenFont && $0.shape != nil } ?? samples.first { $0.shape != nil } }
    var chosen: String? { sample?.id }

    func choose(_ font: String) {
        chosenFont = font
        Haptics.selection()
    }

    private func retype() {
        typing?.cancel()
        let text = TypedName.cleaned(name)
        typing = Task {
            try? await Task.sleep(for: .milliseconds(80))
            var made: [Sample] = []
            for font in Self.fonts {
                guard !Task.isCancelled else { return }
                var sample = Sample(id: font)
                if !text.isEmpty {
                    do {
                        guard let data = BundledFont.data(font) else { throw InkError.internalError }
                        sample.shape = try await InkMaker.shape(text: text, font: data)
                    } catch let error as InkError {
                        sample.problem = Self.sentence(about: error)
                    } catch {
                        return
                    }
                }
                made.append(sample)
            }
            guard !Task.isCancelled else { return }
            samples = made
            written = text
        }
    }

    private static func sentence(about error: InkError) -> String {
        if case .missingLetter(let letter) = error, !letter.isEmpty { return "This handwriting has no “\(letter)”." }
        return error.localizedDescription
    }

    // MARK: A photo

    func read(_ load: @escaping @Sendable () async -> PhotoRows?) {
        photos += 1
        let number = photos
        photo = nil
        photoProblem = nil
        isReading = true
        Task {
            var shape: SignatureShape?, problem: String?
            if let rows = await Task.detached(priority: .userInitiated, operation: load).value {
                do {
                    shape = try await InkMaker.shape(photo: rows.gray, width: rows.width, height: rows.height, bytesPerRow: rows.width)
                } catch {
                    problem = error.localizedDescription
                }
            } else {
                problem = "This picture can't be read."
            }
            guard number == photos else { return }
            isReading = false
            photo = shape
            photoProblem = problem
            UIAccessibility.post(notification: .announcement, argument: problem ?? "Signature found")
        }
    }

    func say(_ problem: String) {
        photoProblem = problem
        UIAccessibility.post(notification: .announcement, argument: problem)
    }

    func anotherPhoto() {
        photos += 1
        photo = nil
        photoProblem = nil
        isReading = false
    }
}

/// A picture as the engine reads it: upright, in grey, one byte for every pixel.
struct PhotoRows: Sendable {
    let gray: Data
    let width: Int, height: Int
    /// That of a photo with 12 megapixels. More would only take time.
    private static let longestSide = 4032

    /// From the camera. Only in memory, like everything that follows.
    init?(_ image: UIImage) {
        let size = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        self.init(size: size) { image.draw(in: $0) }
    }

    /// From a file's contents.
    init?(_ data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: Self.longestSide
              ] as CFDictionary) else { return nil }
        self.init(UIImage(cgImage: image))
    }

    private init?(size: CGSize, draw: (CGRect) -> Void) {
        let fit = min(1, CGFloat(Self.longestSide) / max(size.width, size.height, 1)), width = Int((size.width * fit).rounded()), height = Int((size.height * fit).rounded())
        guard width > 0, height > 0, let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        let whole = CGRect(x: 0, y: 0, width: width, height: height)
        // What is transparent counts as paper.
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(whole)
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .high
        UIGraphicsPushContext(context)
        draw(whole)
        UIGraphicsPopContext()
        guard let data = context.data else { return nil }
        gray = Data(bytes: data, count: width * height)
        self.width = width
        self.height = height
    }
}
