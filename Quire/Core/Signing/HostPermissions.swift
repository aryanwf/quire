import Foundation
import ObjectiveC

/// What the app that iOS sees declares in its Info.plist. Inside LiveContainer that is LiveContainer, and `Bundle.main`
/// can't tell, because it has been replaced with this app's bundle. Asking for the camera without the key ends the app.
enum HostPermissions {
    static var faceID: LockCircumstances.Declaration { declaration("NSFaceIDUsageDescription") }
    static var canAskForCamera: Bool { declaration("NSCameraUsageDescription") == .declared }

    /// For `SignatureLock.sentence(inLiveContainer:)`. Another app around this one shares its space in the same way.
    static var isInsideAnotherApp: Bool {
        LiveContainerEnvironment.current().status != .notDetected || !Bundle.main.bundlePath.contains("/Bundle/Application/")
    }

    private static func declaration(_ key: String) -> LockCircumstances.Declaration {
        let selector = NSSelectorFromString("lcMainBundle")
        guard let method = class_getClassMethod(UserDefaults.self, selector) else {
            guard LiveContainerEnvironment.current().status == .notDetected else { return .unknown }
            return .init(key: key, host: Bundle.main.bundlePath, guest: nil, infos: [Bundle.main.infoDictionary])
        }
        typealias Getter = @convention(c) (AnyClass, Selector) -> Bundle?
        let getter = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        guard let host = getter(UserDefaults.self, selector) else { return .unknown }
        var infos = [host.infoDictionary]
        // A multitask window runs in an extension, and iOS can hold the app around it responsible.
        if host.bundleURL.pathExtension == "appex" {
            let app = host.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            let data = try? Data(contentsOf: app.appendingPathComponent("Info.plist"))
            let info = data.flatMap { try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil) }
            infos.append(info as? [String: Any])
        }
        return .init(key: key, host: host.bundlePath, guest: Bundle.main.bundlePath, infos: infos)
    }
}
