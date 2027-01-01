import Foundation
import ObjectiveC

/// What the app that iOS sees declares in its Info.plist. Inside LiveContainer that is LiveContainer, and `Bundle.main`
/// can't tell, because it has been replaced with this app's bundle. Asking for the camera without the key ends the app.
enum HostPermissions {
    static var canAskForFaceID: Bool { declares("NSFaceIDUsageDescription") }
    static var canAskForCamera: Bool { declares("NSCameraUsageDescription") }

    private static func declares(_ key: String) -> Bool {
        let infos = hostInfos
        return !infos.isEmpty && infos.allSatisfy { ($0[key] as? String)?.isEmpty == false }
    }

    /// Empty if there is a host, but not one that can be read.
    private static var hostInfos: [[String: Any]] {
        let selector = NSSelectorFromString("lcMainBundle")
        guard let method = class_getClassMethod(UserDefaults.self, selector) else {
            let isGuest = LiveContainerEnvironment.current().status != .notDetected
            return isGuest ? [] : [Bundle.main.infoDictionary ?? [:]]
        }
        typealias Getter = @convention(c) (AnyClass, Selector) -> Bundle?
        let getter = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        guard let host = getter(UserDefaults.self, selector) else { return [] }
        var infos = [host.infoDictionary ?? [:]]
        // A multitask window runs in an extension, and iOS can hold the app around it responsible.
        if host.bundleURL.pathExtension == "appex" {
            let app = host.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            let data = try? Data(contentsOf: app.appendingPathComponent("Info.plist"))
            let info = data.flatMap { try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil) }
            infos.append(info as? [String: Any] ?? [:])
        }
        return infos
    }
}
