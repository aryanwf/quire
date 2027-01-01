import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Pixels the engine draws into: 4 bytes each, red, green, blue and one unused.
final class PixelBuffer {
    let width: Int, height: Int
    private(set) var bytes: UnsafeMutablePointer<UInt8>?

    var bytesPerRow: Int { width * 4 }

    init(width: Int, height: Int) throws {
        self.width = width
        self.height = height
        bytes = malloc(width * height * 4)?.bindMemory(to: UInt8.self, capacity: width * height * 4)
        guard bytes != nil else { throw EngineError.internalError("out of memory") }
    }

    deinit { free(bytes) }

    /// Hands the pixels over without copying them. The buffer is empty afterwards.
    func makeImage() -> CGImage? {
        guard let bytes else { return nil }
        #if canImport(CoreGraphics)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(dataInfo: nil, data: bytes, size: bytesPerRow * height, releaseData: { _, data, _ in
                  free(UnsafeMutableRawPointer(mutating: data))
              }) else { return nil }
        self.bytes = nil
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
        #else
        return CGImage(width: width, height: height, bytes: Array(UnsafeBufferPointer(start: bytes, count: bytesPerRow * height)))
        #endif
    }
}
