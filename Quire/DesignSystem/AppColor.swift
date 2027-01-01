import SwiftUI
import UIKit

enum AppColor {
    static let paper = Color(light: Palette.paper, dark: Palette.ink)
    static let surface = Color(light: Palette.surfaceLight, dark: Palette.surfaceDark)
    static let ink = Color(light: Palette.ink, dark: Palette.paper)
    static let inkSoft = Color(light: Palette.stoneTextLight, dark: Palette.stoneTextDark)
    /// Large text only on Paper.
    static let stone = Color(light: Palette.stone, dark: Palette.stone)
    static let hairline = Color(light: Palette.hairline, dark: Palette.hairlineDark)
    static let accent = Color(light: Palette.oxblood, dark: Palette.oxbloodDark)
    static let onAccent = Color(light: Palette.paper, dark: Palette.ink)
    static let button = Color(light: Palette.oxblood, dark: Palette.oxbloodFillDark)
    static let onButton = Color(light: Palette.paper, dark: Palette.paper)

    /// Marks on a page follow the page, not the rest of the screen.
    static let ribbon = UIColor(hex: Palette.oxblood)
    static let ribbonAtNight = UIColor(hex: Palette.oxbloodDark)
    static let nightPage = UIColor(hex: NightColors.paper)
}

private extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) })
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}
