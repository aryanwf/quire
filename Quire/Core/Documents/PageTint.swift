/// The colours of a page below a felt marker, made from its picture on the screen. Every pixel is darkened as the engine
/// darkens it when the mark is in the file.
enum PageTint {
    /// Rows for red, green and blue, as in `NightColors.matrix`: three factors and a constant, for values from 0 to 1. Results
    /// below 0 and above 1 have to be cut off.
    ///
    /// By day, paper times marker. A picture for the night was made from one for the day, and what was grey there can be
    /// traced back exactly: between the light letters and the dark paper lies each step of grey, and the marker only moves
    /// the end at the paper.
    static func rows(for color: UInt32, isNight: Bool) -> [[Double]] {
        let marker = (0..<3).map { Double(color >> UInt32(16 - 8 * $0) & 0xFF) / 255 }
        return (0..<3).map { channel in
            var factor = marker[channel], constant = 0.0
            if isNight {
                // Not cut off yet, so that the steps between stay in proportion.
                let row = NightColors.matrix[channel], letters = row[3], paper = row[0] + row[1] + row[2] + row[3]
                let marked = row[0] * marker[0] + row[1] * marker[1] + row[2] * marker[2] + row[3]
                factor = (letters - marked) / (letters - paper)
                constant = letters * (1 - factor)
            }
            return (0..<3).map { $0 == channel ? factor : 0 } + [constant]
        }
    }
}
