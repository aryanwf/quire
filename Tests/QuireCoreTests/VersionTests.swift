import XCTest
@testable import QuireCore

final class VersionTests: XCTestCase {
    private func newer(_ remote: String, _ remoteBuild: Int, than local: String, _ localBuild: String) -> Bool {
        VersionComparison.isRemoteNewer(remoteVersion: remote, remoteBuild: remoteBuild, localVersion: local, localBuild: localBuild)
    }

    func testVersionDecidesBeforeBuild() {
        XCTAssertTrue(newer("1.10.0", 1, than: "1.9.9", "500"))
        XCTAssertFalse(newer("1.9.9", 500, than: "1.10.0", "1"))
        XCTAssertTrue(newer("2.0", 1, than: "1.99.99", "1"))
    }

    func testBuildDecidesBetweenEqualVersions() {
        XCTAssertTrue(newer("1.2.0", 31, than: "1.2", "30"))
        XCTAssertFalse(newer("1.2.0", 30, than: "1.2.0", "30"))
        XCTAssertFalse(newer("1.2.0", 9, than: "1.2.0", "10"))
    }

    func testPrereleaseSortsBeforeRelease() {
        XCTAssertTrue(newer("1.5.0", 1, than: "1.5.0-beta.2", "9"))
        XCTAssertTrue(newer("1.5.0-beta.10", 1, than: "1.5.0-beta.2", "1"))
        XCTAssertFalse(newer("1.5.0-beta", 9, than: "1.5.0", "1"))
    }

    func testParsing() {
        XCTAssertEqual(SemanticVersion("v1.2.3+45"), SemanticVersion("1.2.3"))
        for bad in ["", "v", "1..2", "1.x", "1.2.3.4.5.6.7", "-1", "99999999999999999999"] {
            XCTAssertNil(SemanticVersion(bad), bad)
        }
    }

    func testAutomaticChecksRunAtMostEverySixHours() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(UpdateSchedule.isDue(lastAttempt: nil, now: now))
        XCTAssertFalse(UpdateSchedule.isDue(lastAttempt: now.addingTimeInterval(-6 * 3600 + 1), now: now))
        XCTAssertTrue(UpdateSchedule.isDue(lastAttempt: now.addingTimeInterval(-6 * 3600), now: now))
        XCTAssertTrue(UpdateSchedule.isDue(lastAttempt: now.addingTimeInterval(60), now: now), "a clock set back must not block checks")
    }

    func testOnlyAnsweredChecksCountAgainstTheInterval() {
        XCTAssertFalse(UpdateSchedule.countsAsAttempt(.network("offline")))
        XCTAssertTrue(UpdateSchedule.countsAsAttempt(.feedUnreadable(repo: "a/b", withToken: false)))
        XCTAssertTrue(UpdateSchedule.countsAsAttempt(.forbidden("rate limit")))
    }
}
