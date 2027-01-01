import Foundation
import ObjectiveC

extension LiveContainerEnvironment {
    static func current() -> LiveContainerEnvironment {
        let environment = ProcessInfo.processInfo.environment
        return LiveContainerEnvironment(
            lcHomePath: environment["LC_HOME_PATH"].flatMap { $0.isEmpty ? nil : $0 },
            lpHomePath: environment["LP_HOME_PATH"].flatMap { $0.isEmpty ? nil : $0 },
            hasLCRuntime: NSClassFromString("LCSharedUtils") != nil,
            isLiveProcessFlag: LCRuntime.boolClassGetter("isLiveProcess"),
            isSharedAppFlag: LCRuntime.boolClassGetter("isSharedApp"),
            appGroupPath: LCRuntime.stringClassGetter("lcAppGroupPath"),
            hostScheme: LCRuntime.hostScheme,
            bundleURL: Bundle.main.bundleURL.resolvingSymlinksInPath(),
            runningBundleID: Bundle.main.bundleIdentifier
        )
    }
}

/// LiveContainer's ObjC helpers, reached through the runtime so nothing links against LiveContainer
/// and every call is a no-op outside it.
enum LCRuntime {
    static func stringClassGetter(_ name: String) -> String? {
        let selector = NSSelectorFromString(name)
        guard let method = class_getClassMethod(UserDefaults.self, selector) else { return nil }
        typealias Getter = @convention(c) (AnyClass, Selector) -> NSString?
        let getter = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        return getter(UserDefaults.self, selector) as String?
    }

    static func boolClassGetter(_ name: String) -> Bool {
        let selector = NSSelectorFromString(name)
        guard let method = class_getClassMethod(UserDefaults.self, selector) else { return false }
        typealias Getter = @convention(c) (AnyClass, Selector) -> Bool
        let getter = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        return getter(UserDefaults.self, selector)
    }

    /// Whether this runs in LiveContainer with neither of its file picker fixes turned on for the app.
    static var isFilePickerUnfixed: Bool {
        let selector = NSSelectorFromString("guestAppInfo")
        guard let method = class_getClassMethod(UserDefaults.self, selector) else { return false }
        typealias Getter = @convention(c) (AnyClass, Selector) -> NSDictionary?
        let getter = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        guard let info = getter(UserDefaults.self, selector) else { return false }
        return !["fixFilePickerNew", "doSymlinkInbox"].contains { (info[$0] as? NSNumber)?.boolValue == true }
    }

    /// "livecontainer", "livecontainer2", ... for the LiveContainer that is running Quire.
    static var hostScheme: String {
        if let scheme = stringClassGetter("lcAppUrlScheme"), !scheme.isEmpty, scheme != "liveprocess" {
            return scheme
        }
        return "livecontainer"
    }

    /// Quits Quire and reopens LiveContainer's app list through `+[LCSharedUtils launchToGuestAppWithURL:]`
    /// with `bundle-name=ui`. On success LiveContainer SIGKILLs this process, so the call does not return.
    /// Returns false when the helper isn't available (not in LiveContainer) or refuses.
    @MainActor
    static func launchToLiveContainerUI(scheme: String = LCRuntime.hostScheme) -> Bool {
        guard let utils: AnyClass = NSClassFromString("LCSharedUtils"),
              let url = URL(string: "\(scheme)://livecontainer-launch?bundle-name=ui") else { return false }
        let selector = NSSelectorFromString("launchToGuestAppWithURL:")
        guard let method = class_getClassMethod(utils, selector) else { return false }
        typealias Launch = @convention(c) (AnyClass, Selector, NSURL) -> Bool
        let launch = unsafeBitCast(method_getImplementation(method), to: Launch.self)
        return launch(utils, selector, url as NSURL)
    }
}
