/// Turns a page drawn for daylight into one for the dark: light becomes dark and dark becomes light, but a colour
/// stays the same colour. White paper becomes Ink, black text becomes a soft Paper.
enum NightColors {
    static let paper: UInt32 = Palette.ink
    static let text: UInt32 = 0xDCD6C8

    /// Rows for red, green and blue: three factors and a constant, for values from 0 to 1.
    static let matrix: [[Double]] = {
        let weights = [0.299, 0.587, 0.114]
        return (0..<3).map { channel in
            let light = component(text, channel)
            let dark = component(paper, channel)
            return (0..<3).map { ($0 == channel ? 1 : 0) - weights[$0] - (light - dark) * weights[$0] } + [light]
        }
    }()

    static func apply(red: Double, green: Double, blue: Double) -> (red: Double, green: Double, blue: Double) {
        let values = matrix.map { row in min(max(row[0] * red + row[1] * green + row[2] * blue + row[3], 0), 1) }
        return (values[0], values[1], values[2])
    }

    private static func component(_ hex: UInt32, _ channel: Int) -> Double {
        Double((hex >> UInt32(16 - 8 * channel)) & 0xFF) / 255
    }
}
