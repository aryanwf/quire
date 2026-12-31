import SwiftUI

/// Instrument Serif for titles, Instrument Sans for the interface. Every size scales with Dynamic Type.
enum AppFont {
    enum Weight {
        case regular, medium, semibold, bold

        var fontName: String {
            switch self {
            case .regular: return "InstrumentSans-Regular"
            case .medium: return "InstrumentSans-Medium"
            case .semibold: return "InstrumentSans-SemiBold"
            case .bold: return "InstrumentSans-Bold"
            }
        }
    }

    static func display(_ size: CGFloat, italic: Bool = false, relativeTo style: Font.TextStyle = .largeTitle) -> Font {
        .custom(italic ? "InstrumentSerif-Italic" : "InstrumentSerif-Regular", size: size, relativeTo: style)
    }

    static func ui(_ size: CGFloat, weight: Weight = .regular, relativeTo style: Font.TextStyle = .body) -> Font {
        .custom(weight.fontName, size: size, relativeTo: style)
    }

    static var headline: Font { ui(17, weight: .semibold, relativeTo: .headline) }
    static var body: Font { ui(17, relativeTo: .body) }
    static var callout: Font { ui(16, relativeTo: .callout) }
    static var subheadline: Font { ui(15, relativeTo: .subheadline) }
    static var footnote: Font { ui(13, relativeTo: .footnote) }
    static var caption: Font { ui(12, weight: .medium, relativeTo: .caption) }
    static var label: Font { ui(13, weight: .semibold, relativeTo: .footnote) }
    static var button: Font { ui(17, weight: .semibold, relativeTo: .headline) }
}

extension View {
    func displayStyle(_ size: CGFloat = 40) -> some View {
        font(AppFont.display(size)).foregroundStyle(AppColor.ink)
    }

    func labelStyle() -> some View {
        font(AppFont.label).foregroundStyle(AppColor.inkSoft)
    }
}
