import Foundation

enum LiveContainerStatus: Equatable {
    case notDetected
    case detected
    case multitask

    var title: String {
        switch self {
        case .notDetected: return "Not detected"
        case .detected: return "Detected"
        case .multitask: return "Multitask window"
        }
    }
}

/// Which LiveContainer Applications folder the running bundle lives in.
enum BundleLocation: String {
    /// `$LC_HOME_PATH/Documents/Applications`
    case privateApps = "Private (Documents/Applications)"
    /// `<app group>/LiveContainer/Applications` (shared apps, used by multiple LiveContainers)
    case sharedApps = "Shared (app group LiveContainer/Applications)"
    case unknown = "Unknown"
}

/// A snapshot of how and where Quire is running. A guest runs inside LiveContainer's own process, `LC_HOME_PATH` is LiveContainer's real home, and
/// `Bundle.main.bundleURL` is the real `.../Applications/<folder>.app`.
struct LiveContainerEnvironment {
    let lcHomePath: String?
    let lpHomePath: String?
    let hasLCRuntime: Bool
    let isLiveProcessFlag: Bool
    let isSharedAppFlag: Bool
    let appGroupPath: String?
    let hostScheme: String
    let bundleURL: URL
    let runningBundleID: String?

    var status: LiveContainerStatus {
        guard lcHomePath != nil else { return .notDetected }
        return (lpHomePath != nil || isLiveProcessFlag) ? .multitask : .detected
    }

    var applicationsFolder: URL { bundleURL.deletingLastPathComponent() }
    /// The bundle folder name, which LiveContainer calls `bundle-name` (e.g. "com.aryanwf.quire.app").
    var bundleFolderName: String { bundleURL.lastPathComponent }
    /// Staging and backup folders sit next to the bundle and must not end in ".app", or LiveContainer lists them.
    var stagingFolder: URL { applicationsFolder.appendingPathComponent(".\(bundleFolderName).update", isDirectory: true) }
    var backupFolder: URL { applicationsFolder.appendingPathComponent(".\(bundleFolderName).previous", isDirectory: true) }
    var lcAppInfoURL: URL { bundleURL.appendingPathComponent("LCAppInfo.plist") }

    var location: BundleLocation {
        let parent = Self.normalize(applicationsFolder.path)
        if let lcHomePath, parent == Self.normalize(lcHomePath + "/Documents/Applications") {
            return .privateApps
        }
        if parent.hasSuffix("/LiveContainer/Applications") {
            if let appGroupPath, !appGroupPath.isEmpty {
                return parent == Self.normalize(appGroupPath + "/LiveContainer/Applications") ? .sharedApps : .unknown
            }
            return .sharedApps
        }
        return .unknown
    }

    var isApplicationsFolderWritable: Bool {
        FileManager.default.isWritableFile(atPath: applicationsFolder.path)
    }

    /// LiveContainer's per-app record for Quire.
    func readLCAppInfo() -> [String: Any]? {
        guard let data = try? Data(contentsOf: lcAppInfoURL) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    /// True when LiveContainer's "Use LiveContainer's bundle ID" option rewrote Quire's CFBundleIdentifier.
    func usesLCBundleID(_ info: [String: Any]?) -> Bool {
        (info?["doUseLCBundleId"] as? Bool) == true
    }

    /// Quire's own bundle ID, even when LiveContainer runs it under LiveContainer's ID.
    func originalBundleID(_ info: [String: Any]?) -> String? {
        if usesLCBundleID(info) {
            return info?["LCOrignalBundleIdentifier"] as? String
        }
        return runningBundleID
    }

    /// The system's file screens are told which app is asking, and inside LiveContainer that isn't the app the process
    /// is signed as. "Fix File Picker" corrects it, and so does running under LiveContainer's own ID. The legacy fix
    /// mostly asks for a copy, which this app does anyway.
    static func lacksFilePickerFix(_ info: [String: Any]?) -> Bool {
        guard let info else { return false }
        return !["fixFilePickerNew", "doUseLCBundleId"].contains { (info[$0] as? NSNumber)?.boolValue == true }
    }

    /// Throws unless an in-place update is possible here.
    func requireSelfUpdatable() throws {
        guard lcHomePath != nil else { throw UpdateError.notInLiveContainer }
        if status == .multitask { throw UpdateError.multitaskMode }
        guard bundleURL.pathExtension == "app" else { throw UpdateError.unexpectedLocation(bundleURL.path) }
        guard location != .unknown else { throw UpdateError.unexpectedLocation(applicationsFolder.path) }
    }

    var summary: String {
        switch status {
        case .notDetected: return "not in LiveContainer"
        case .multitask: return "LiveContainer multitask (\(location.rawValue))"
        case .detected: return "LiveContainer (\(location.rawValue))"
        }
    }

    private static func normalize(_ path: String) -> String {
        var value = (path as NSString).standardizingPath
        if value.hasPrefix("/private/") {
            value.removeFirst("/private".count)
        }
        while value.count > 1, value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }
}
