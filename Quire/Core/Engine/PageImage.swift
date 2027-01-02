import Foundation
#if canImport(CoreGraphics)
import CoreGraphics

/// Pixels the engine draws into. They belong to a Core Graphics context in the screen's own format: from any other
/// one, Core Animation makes a converted copy of every picture it shows, and keeps it as long as the picture.
final class PixelBuffer {
    let width: Int, height: Int
    private let context: CGContext

    var bytes: UnsafeMutablePointer<UInt8>? { context.data?.assumingMemoryBound(to: UInt8.self) }
    var bytesPerRow: Int { context.bytesPerRow }

    init(width: Int, height: Int, isOpaque: Bool = true) throws {
        self.width = width
        self.height = height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                  bitmapInfo: (isOpaque ? CGImageAlphaInfo.noneSkipFirst : .premultipliedFirst).rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ), context.data != nil else { throw EngineError.internalError("out of memory") }
        self.context = context
    }

    /// Shares the pixels. Don't draw into the buffer afterwards.
    func makeImage() -> CGImage? { context.makeImage() }
}
#else
final class PixelBuffer {
    let width: Int, height: Int
    let bytes: UnsafeMutablePointer<UInt8>?

    var bytesPerRow: Int { width * 4 }

    init(width: Int, height: Int, isOpaque: Bool = true) throws {
        self.width = width
        self.height = height
        bytes = malloc(width * height * 4)?.bindMemory(to: UInt8.self, capacity: width * height * 4)
        guard bytes != nil else { throw EngineError.internalError("out of memory") }
    }

    deinit { free(bytes) }

    func makeImage() -> CGImage? {
        CGImage(width: width, height: height, bytes: Array(UnsafeBufferPointer(start: bytes, count: bytesPerRow * height)))
    }
}
#endif
