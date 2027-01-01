import UIKit

@MainActor
enum Appearance {
    /// Set on the window, because SwiftUI's preferred colour scheme isn't taken back from sheets once it was dark.
    static func setNight(_ isNight: Bool) {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { window.overrideUserInterfaceStyle = isNight ? .dark : .unspecified }
        }
    }

    /// Navigation bars draw their own text.
    static func useAppFonts() {
        if let title = UIFont(name: "InstrumentSerif-Regular", size: 21) {
            UINavigationBar.appearance().titleTextAttributes = [.font: UIFontMetrics(forTextStyle: .headline).scaledFont(for: title, maximumPointSize: 30)]
        }
        if let button = UIFont(name: "InstrumentSans-Medium", size: 17) {
            UIBarButtonItem.appearance().setTitleTextAttributes([.font: button], for: .normal)
            UIBarButtonItem.appearance().setTitleTextAttributes([.font: button], for: .highlighted)
        }
    }
}
