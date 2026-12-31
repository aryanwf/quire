import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct GitHubAsset: Decodable {
    let id: Int
    let name: String
    /// API URL. With `Accept: application/octet-stream` it redirects to a signed S3 download.
    let url: String
    let size: Int64?
    let browserDownloadURL: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, url, size
        case browserDownloadURL = "browser_download_url"
    }
}

struct GitHubRelease: Decodable {
    let tagName: String?
    let htmlURL: String?
    let assets: [GitHubAsset]

    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case assets
    }
}

/// Removes the `Authorization` header when GitHub redirects an asset download to its storage host.
/// The signed S3 URL carries its own credentials and rejects requests that also send a token.
final class GitHubRedirectDelegate: NSObject, URLSessionTaskDelegate {
    #if canImport(ObjectiveC)
    @objc(URLSession:task:willPerformHTTPRedirection:newRequest:completionHandler:)
    #endif
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(GitHubClient.strippingAuthorizationIfNeeded(request))
    }
}

/// Reads the rolling release. Without a token it downloads `version.json` and the IPA from the release's direct
/// links on github.com, which GitHub answers with 404 while the feed repo is private. With a token it goes
/// through the REST API, which also works for a private repo. If GitHub rejects the token and the feed is
/// public, it falls back to the direct links.
struct GitHubClient {
    enum Source: Equatable {
        /// REST API with the saved token.
        case api
        /// Direct `releases/download` links, no credentials.
        case directLink
    }

    struct LatestRelease {
        /// The API's release object. nil when the manifest came from the direct link.
        let release: GitHubRelease?
        let manifest: UpdateManifest
        let manifestData: Data
        /// Where to download the IPA: the API asset URL with a token, otherwise the direct link.
        let ipaAssetURL: URL
        let source: Source
        /// Set when a saved token was rejected and the direct links were used instead.
        let tokenError: UpdateError?

        var manifestJSON: String { String(data: manifestData, encoding: .utf8) ?? "<non-UTF-8 manifest>" }
    }

    /// Optional. Only ever sent to api.github.com.
    let token: String?

    let feed: UpdateFeed
    private let session: URLSession

    init(token: String?, feed: UpdateFeed = UpdateConfig.feed, session: URLSession = GitHubClient.sharedSession) {
        self.feed = feed
        self.session = session
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.token = (trimmed?.isEmpty ?? true) ? nil : trimmed
    }

    static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: GitHubRedirectDelegate(), delegateQueue: nil)
    }()

    var hasToken: Bool { token != nil }

    /// The token is attached only to api.github.com requests, never to github.com or the storage hosts.
    func request(_ url: URL, accept: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if url.host?.lowercased() == UpdateConfig.apiHost {
            if let token {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            request.setValue(UpdateConfig.apiVersion, forHTTPHeaderField: "X-GitHub-Api-Version")
        }
        request.setValue(UpdateConfig.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// GET /repos/{owner}/{repo}/releases/tags/{tag}
    func fetchRelease() async throws -> GitHubRelease {
        guard let url = feed.releaseAPIURL else { throw UpdateError.manifestInvalid("Bad release URL") }
        let data = try await fetch(request(url, accept: "application/vnd.github+json"), context: "the \(feed.tag) release", hidden: true)
        do {
            return try JSONDecoder().decode(GitHubRelease.self, from: data)
        } catch {
            throw UpdateError.manifestInvalid("Release JSON: \(error.localizedDescription)")
        }
    }

    /// Fetches `version.json` and works out where the IPA is.
    ///
    /// Without a token this uses the direct links. With a token it uses the API, and when GitHub rejects the token
    /// (401/403/404) and the feed is public it retries anonymously, unless `allowAnonymousFallback` is false (the
    /// token test).
    func fetchLatest(allowAnonymousFallback: Bool = true) async throws -> LatestRelease {
        guard hasToken else { return try await fetchLatestAnonymously(tokenError: nil) }
        do {
            return try await fetchLatestViaAPI()
        } catch let error as UpdateError {
            guard allowAnonymousFallback, feed.isPublic, Self.isTokenRelated(error) else { throw error }
            return try await fetchLatestAnonymously(tokenError: error)
        }
    }

    /// GET https://github.com/{owner}/{repo}/releases/download/{tag}/version.json, following the redirect to
    /// GitHub's storage host.
    private func fetchLatestAnonymously(tokenError: UpdateError?) async throws -> LatestRelease {
        guard let manifestURL = feed.manifestURL else { throw UpdateError.manifestInvalid("Bad manifest URL") }
        let data = try await fetch(request(manifestURL, accept: "application/octet-stream"), context: "\(UpdateConfig.manifestAssetName) on the \(feed.tag) release", hidden: true)
        let manifest = try Self.decodeManifest(data)
        guard let ipaURL = manifest.ipaURL.flatMap(URL.init(string:)) ?? URL(string: feed.ipaURLString) else {
            throw UpdateError.releaseIncomplete(feed.ipaAssetName)
        }
        return LatestRelease(release: nil, manifest: manifest, manifestData: data, ipaAssetURL: ipaURL, source: .directLink, tokenError: tokenError)
    }

    /// Fetches the release through the API, then downloads and decodes `version.json` from it.
    private func fetchLatestViaAPI() async throws -> LatestRelease {
        let release = try await fetchRelease()
        guard let manifestAsset = release.assets.first(where: { $0.name == UpdateConfig.manifestAssetName }),
              let manifestURL = URL(string: manifestAsset.url) else {
            throw UpdateError.releaseIncomplete(UpdateConfig.manifestAssetName)
        }
        let data = try await fetch(request(manifestURL, accept: "application/octet-stream"), context: UpdateConfig.manifestAssetName)
        let manifest = try Self.decodeManifest(data)
        let ipaURLString = release.assets.first(where: { $0.name == feed.ipaAssetName })?.url ?? manifest.ipaAssetAPIURL
        guard let ipaURLString, let ipaURL = URL(string: ipaURLString) else {
            throw UpdateError.releaseIncomplete(feed.ipaAssetName)
        }
        return LatestRelease(release: release, manifest: manifest, manifestData: data, ipaAssetURL: ipaURL, source: .api, tokenError: nil)
    }

    private static func decodeManifest(_ data: Data) throws -> UpdateManifest {
        do {
            return try JSONDecoder().decode(UpdateManifest.self, from: data)
        } catch {
            throw UpdateError.manifestInvalid(describe(decodingError: error))
        }
    }

    /// Errors that a bad, expired or under-scoped token causes on the API but not on the direct links.
    private static func isTokenRelated(_ error: UpdateError) -> Bool {
        switch error {
        case .unauthorized, .forbidden, .notFound, .feedUnreadable: return true
        default: return false
        }
    }

    /// Downloads a release asset to `destination` with progress.
    func downloadAsset(at url: URL, to destination: URL, progress: @escaping AssetDownloader.Progress) async throws -> URL {
        let downloader = AssetDownloader(destination: destination, onProgress: progress)
        return try await downloader.download(request(url, accept: "application/octet-stream"))
    }

    /// `hidden` marks requests where GitHub's 404 can also mean "private, and you can't see it".
    private func fetch(_ request: URLRequest, context: String, hidden: Bool = false) async throws -> Data {
        let result: (Data, URLResponse)
        do {
            result = try await session.data(for: request)
        } catch {
            throw UpdateError.wrap(error)
        }
        let (data, response) = result
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError.network("No HTTP response for \(context)")
        }
        if http.statusCode == 404, hidden, !feed.isPublic {
            throw UpdateError.feedUnreadable(repo: feed.slug, withToken: hasToken)
        }
        if let error = Self.error(forStatus: http.statusCode, context: context, body: data) {
            throw error
        }
        return data
    }

    // MARK: Helpers

    static func strippingAuthorizationIfNeeded(_ request: URLRequest) -> URLRequest {
        var redirected = request
        if redirected.url?.host?.lowercased() != UpdateConfig.apiHost {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return redirected
    }

    /// nil for 2xx, otherwise the matching `UpdateError`.
    static func error(forStatus status: Int, context: String, body: Data? = nil) -> UpdateError? {
        switch status {
        case 200..<300:
            return nil
        case 401:
            return .unauthorized
        case 403, 429:
            return .forbidden(apiMessage(from: body) ?? "HTTP \(status)")
        case 404:
            return .notFound(context)
        default:
            return .http(status, context)
        }
    }

    private static func apiMessage(from body: Data?) -> String? {
        guard let body,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let message = object["message"] as? String else { return nil }
        return message
    }

    private static func describe(decodingError error: Error) -> String {
        guard let decodingError = error as? DecodingError else { return error.localizedDescription }
        switch decodingError {
        case .keyNotFound(let key, _): return "missing key \"\(key.stringValue)\""
        case .typeMismatch(_, let context): return "wrong type at \(context.codingPath.map(\.stringValue).joined(separator: "."))"
        case .valueNotFound(_, let context): return "null at \(context.codingPath.map(\.stringValue).joined(separator: "."))"
        case .dataCorrupted(let context): return context.debugDescription
        @unknown default: return error.localizedDescription
        }
    }
}
