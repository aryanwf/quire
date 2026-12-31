import Foundation

enum AppInfo {
    /// The display name from Config/App.xcconfig.
    static let name = Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String ?? "The app"
}
