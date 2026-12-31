import Foundation

/// Where updates are published. The values come from Config/App.xcconfig through Info.plist, and CI publishes
/// to the same place by reading the same file.
struct UpdateFeed: Equatable {
    let owner: String
    let repo: String
    let tag: String
    let ipaAssetName: String
    /// False while the feed repo is private: its links then work only with a token or a signed-in browser.
    let isPublic: Bool

    init(owner: String, repo: String, tag: String, ipaAssetName: String, isPublic: Bool) {
        self.owner = owner
        self.repo = repo
        self.tag = tag
        self.ipaAssetName = ipaAssetName
        self.isPublic = isPublic
    }

    init(info: [String: Any]) {
        self.init(
            owner: info["UpdateFeedOwner"] as? String ?? "",
            repo: info["UpdateFeedRepo"] as? String ?? "",
            tag: info["UpdateFeedTag"] as? String ?? "",
            ipaAssetName: info["UpdateFeedIPA"] as? String ?? "",
            isPublic: info["UpdateFeedAccess"] as? String == "public"
        )
    }

    var slug: String { "\(owner)/\(repo)" }

    var releaseAPIURL: URL? {
        URL(string: "https://\(UpdateConfig.apiHost)/repos/\(slug)/releases/tags/\(tag)")
    }

    var releasePageURL: URL? {
        URL(string: "https://github.com/\(slug)/releases/tag/\(tag)")
    }

    /// Direct download link. github.com redirects it to signed storage. Anonymous only when the repo is public.
    func downloadURLString(for assetName: String) -> String {
        "https://github.com/\(slug)/releases/download/\(tag)/\(assetName)"
    }

    var ipaURLString: String { downloadURLString(for: ipaAssetName) }
    var manifestURL: URL? { URL(string: downloadURLString(for: UpdateConfig.manifestAssetName)) }
}

enum UpdateConfig {
    private static let info = Bundle.main.infoDictionary ?? [:]

    static let feed = UpdateFeed(info: info)
    static let manifestAssetName = "version.json"
    /// The bundle ID every downloaded build must carry. Read from its own key, because LiveContainer can
    /// replace CFBundleIdentifier.
    static let bundleID = info["AppBundleIdentifier"] as? String ?? ""

    static let autoCheckInterval: TimeInterval = 6 * 60 * 60

    static let apiHost = "api.github.com"
    static let apiVersion = "2022-11-28"
    static let userAgent = "\(AppInfo.name)-iOS-Updater"

    static var tokenCreationURL: URL? {
        URL(string: "https://github.com/settings/personal-access-tokens/new")
    }

    enum Keychain {
        static let service = "\(UpdateConfig.bundleID).github"
        static let account = "github-token"
    }

    enum Key {
        static let autoCheck = "update.autoCheck"
        static let lastCheck = "update.lastCheck"
        static let lastAttempt = "update.lastAttempt"
        static let dismissedBanner = "update.dismissedBanner"
        static let pendingToast = "update.pendingToast"
        static let cachedManifest = "update.cachedManifest"
        static let runningNotes = "update.runningNotes"
    }
}
