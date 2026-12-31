import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import QuireCore

final class FeedTests: XCTestCase {
    private let privateFeed = UpdateFeed(owner: "someone", repo: "app", tag: "latest", ipaAssetName: "App.ipa", isPublic: false)
    private let version = #"{"version":"2.0.0","build":20,"size":1,"sha256":"x","ipaURL":"https://github.com/someone/app/releases/download/latest/App.ipa"}"#
    private let manifestLink = "https://github.com/someone/app/releases/download/latest/version.json"
    private let releaseAPI = "https://api.github.com/repos/someone/app/releases/tags/latest"
    private let release = #"{"assets":[{"id":1,"name":"App.ipa","url":"https://api.github.com/assets/1"},{"id":2,"name":"version.json","url":"https://api.github.com/assets/2"}]}"#

    private func client(_ feed: UpdateFeed, token: String?, _ answers: [String: (Int, String)]) -> GitHubClient {
        StubProtocol.answers = answers
        StubProtocol.requests = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return GitHubClient(token: token, feed: feed, session: URLSession(configuration: configuration))
    }

    private func assertFails(_ client: GitHubClient, with expected: UpdateError, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await client.fetchLatest()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? UpdateError, expected, file: file, line: line)
        }
    }

    func testPublicFeedNeedsNoToken() async throws {
        let latest = try await client(testFeed, token: nil, [manifestLink: (200, version)]).fetchLatest()
        XCTAssertEqual(latest.manifest.build, 20)
        XCTAssertEqual(latest.ipaAssetURL.absoluteString, testFeed.ipaURLString)
        XCTAssertNil(StubProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"))
    }

    func testPrivateFeedWithoutATokenExplainsItself() async {
        let client = client(privateFeed, token: nil, [:])
        await assertFails(client, with: .feedUnreadable(repo: "someone/app", withToken: false))
    }

    func testPrivateFeedWorksWithAToken() async throws {
        let latest = try await client(privateFeed, token: "secret", [releaseAPI: (200, release), "https://api.github.com/assets/2": (200, version)]).fetchLatest()
        XCTAssertEqual(latest.source, .api)
        XCTAssertEqual(latest.ipaAssetURL.absoluteString, "https://api.github.com/assets/1")
        XCTAssertTrue(StubProtocol.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer secret" })
    }

    func testTokenWithoutAccessIsNotRetriedAnonymouslyOnAPrivateFeed() async {
        let client = client(privateFeed, token: "secret", [:])
        await assertFails(client, with: .feedUnreadable(repo: "someone/app", withToken: true))
        XCTAssertEqual(StubProtocol.requests.count, 1)
    }

    func testRejectedTokenFallsBackOnAPublicFeed() async throws {
        let latest = try await client(testFeed, token: "expired", [releaseAPI: (401, "{}"), manifestLink: (200, version)]).fetchLatest()
        XCTAssertEqual(latest.tokenError, .unauthorized)
        XCTAssertNil(StubProtocol.requests.last?.value(forHTTPHeaderField: "Authorization"))
    }

    func testReleaseBeingPublished() async {
        let client = client(privateFeed, token: "secret", [releaseAPI: (200, #"{"assets":[]}"#)])
        await assertFails(client, with: .releaseIncomplete("version.json"))
    }

    func testTokenOnlyGoesToTheAPI() throws {
        let client = GitHubClient(token: "secret", feed: privateFeed)
        for host in ["https://github.com/x", "https://release-assets.githubusercontent.com/x", "https://api.github.com.evil.example/x"] {
            XCTAssertNil(client.request(try XCTUnwrap(URL(string: host)), accept: "*/*").value(forHTTPHeaderField: "Authorization"), host)
        }
        var redirect = URLRequest(url: try XCTUnwrap(URL(string: "https://release-assets.githubusercontent.com/x")))
        redirect.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        XCTAssertNil(GitHubClient.strippingAuthorizationIfNeeded(redirect).value(forHTTPHeaderField: "Authorization"))
    }

    /// Talks to GitHub. Set LIVE_FEED=owner/repo/tag/ipa-name, and LIVE_FEED_TOKEN for a private repo.
    func testLiveFeed() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let parts = environment["LIVE_FEED"]?.split(separator: "/").map(String.init), parts.count == 4 else {
            throw XCTSkip("LIVE_FEED isn't set")
        }
        let feed = UpdateFeed(owner: parts[0], repo: parts[1], tag: parts[2], ipaAssetName: parts[3], isPublic: false)
        let client = GitHubClient(token: environment["LIVE_FEED_TOKEN"], feed: feed)
        let latest = try await client.fetchLatest(allowAnonymousFallback: false)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: target) }
        let file = try await client.downloadAsset(at: latest.ipaAssetURL, to: target) { _, _ in }
        let digest = try FileHasher.sizeAndSHA256(of: file)
        XCTAssertEqual(digest.size, latest.manifest.size)
        XCTAssertEqual(digest.sha256, latest.manifest.sha256)
        print("Live feed: \(latest.manifest.displayVersion) through \(latest.source), \(digest.size) bytes")
    }
}

private final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var answers: [String: (Int, String)] = [:]
    nonisolated(unsafe) static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.requests.append(request)
        let url = request.url!
        let (status, body) = Self.answers[url.absoluteString] ?? (404, #"{"message":"Not Found"}"#)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
