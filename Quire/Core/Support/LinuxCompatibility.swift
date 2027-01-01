#if !canImport(ObjectiveC)
func autoreleasepool<Result>(invoking body: () throws -> Result) rethrows -> Result {
    try body()
}
#endif

#if !canImport(CoreGraphics)
import Foundation

/// Just enough for the engine's tests.
struct CGImage: Sendable {
    let width: Int, height: Int
    let bytes: [UInt8]

    func cropping(to region: CGRect) -> CGImage? {
        let part = region.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !part.isEmpty else { return nil }
        let rows = Int(part.minY)..<Int(part.maxY), columns = Int(part.minX)..<Int(part.maxX)
        return CGImage(width: columns.count, height: rows.count, bytes: rows.flatMap { row in
            bytes[(row * width + columns.lowerBound) * 4..<(row * width + columns.upperBound) * 4]
        })
    }
}
#endif
