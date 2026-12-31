#if targetEnvironment(simulator)
import SwiftUI

/// Puts the app into a state for CI screenshots: `simctl launch <device> <bundle id> -screenshot settings`.
/// Simulator only, so it isn't part of the released app. The states are real: the update messages come from a
/// real check and a real attempt.
enum ScreenshotScenario {
    @MainActor
    static func run(reader: ReaderModel, isSettingsPresented: Binding<Bool>) async {
        let defaults = UserDefaults.standard
        if let path = defaults.string(forKey: "document") {
            await reader.open(URL(fileURLWithPath: path))
        }
        switch defaults.string(forKey: "screenshot") {
        case "settings":
            isSettingsPresented.wrappedValue = true
        case "update-check":
            await UpdateManager.shared.checkForUpdates(userInitiated: true)
            isSettingsPresented.wrappedValue = true
        case "update-failed":
            UpdateManager.shared.presentSheet()
            UpdateManager.shared.startUpdate()
        default:
            break
        }
    }
}
#endif
