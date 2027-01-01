import Foundation

enum LineSize {
    /// The next size up (1) or down (-1): half points for text, whole points for titles.
    static func step(from size: Double, by direction: Double) -> Double {
        let step = (direction > 0 ? size >= 16 : size > 16) ? 1.0 : 0.5
        let steps = size / step
        // From 10.9 to 11, not to 11.4.
        let next = direction > 0 ? (steps + 0.02).rounded(.down) + 1 : (steps - 0.02).rounded(.up) - 1
        return min(max(next * step, 2), 400)
    }
}

enum LineColors {
    private static let usual: [UInt32] = [0x000000, 0x5F5B51, 0x6E1F2A, 0xB3261E, 0x1F4E79, 0x2E6B3E, 0xFFFFFF]

    /// The line's own colour first, then the others of the page, then a few usual ones. All 0xRRGGBB.
    static func choices(original: UInt32, page: [UInt32]) -> [UInt32] {
        ([original] + page.prefix(5) + usual).reduce(into: []) { found, color in
            if !found.contains(where: { isAlike($0, color) }) { found.append(color) }
        }
    }

    private static func isAlike(_ first: UInt32, _ second: UInt32) -> Bool {
        parts(first).enumerated().allSatisfy { abs($0.element - parts(second)[$0.offset]) < 0.12 }
    }

    private static func parts(_ color: UInt32) -> [Double] { [16, 8, 0].map { Double(color >> UInt32($0) & 0xFF) / 255 } }

    /// For VoiceOver: "Dark red".
    static func name(_ color: UInt32) -> String {
        let parts = parts(color), high = parts.max() ?? 0, low = parts.min() ?? 0, range = high - low
        let light = (high + low) / 2
        if range < 0.1 {
            switch light {
            case ..<0.12: return "Black"
            case ..<0.45: return "Dark grey"
            case ..<0.75: return "Grey"
            case ..<0.97: return "Light grey"
            default: return "White"
            }
        }
        let hue: Double
        switch high {
        case parts[0]: hue = ((parts[1] - parts[2]) / range + 6).truncatingRemainder(dividingBy: 6) * 60
        case parts[1]: hue = ((parts[2] - parts[0]) / range + 2) * 60
        default: hue = ((parts[0] - parts[1]) / range + 4) * 60
        }
        let names: [(Double, String)] = [(15, "red"), (45, "orange"), (70, "yellow"), (165, "green"), (200, "turquoise"), (255, "blue"), (290, "purple"), (335, "pink"), (361, "red")]
        let name = names.first { hue < $0.0 }?.1 ?? "red"
        let full = light < 0.35 ? "dark " + name : light > 0.7 ? "light " + name : name
        return full.prefix(1).uppercased() + full.dropFirst()
    }
}
