import XCTest
import KouenCore
@testable import KouenApp

final class GitCloneUpdateTests: XCTestCase {
    func testSemVerComparisonIsNumericNotLexical() {
        let v4251 = SemVer("v4.25.1")
        let v490 = SemVer("v4.9.0")
        XCTAssertNotNil(v4251)
        XCTAssertNotNil(v490)
        XCTAssertGreaterThan(v4251!, v490!)
        XCTAssertTrue(AutoUpdateDecision.isNewerVersion(remote: "v4.25.1", current: "v4.9.0"))
        XCTAssertFalse(AutoUpdateDecision.isNewerVersion(remote: "v4.9.0", current: "v4.25.1"))

        XCTAssertLessThan(SemVer("4.9.9")!, SemVer("4.10.0")!)
        XCTAssertLessThan(SemVer("4.25.1")!, SemVer("5.0.0")!)
        XCTAssertEqual(SemVer("v4.25.1"), SemVer("4.25.1"))
    }

    func testSemVerRejectsMalformedAndPrereleaseStrings() {
        let invalid = [
            "",
            "v",
            "v1",
            "v4.25",
            "v4.25.1.0",
            "vv4.25.1",
            "v4.25.1-alpha",
            "v4.25.1-rc.1",
            "4.25.1-beta.2",
            "v4.25.1+build.123",
            "v04.25.1",
            "v4.025.1",
            "v4.25.01",
            "v4.25.1^{}",
            "vNext",
            "release-4.25.1",
        ]
        for raw in invalid {
            XCTAssertNil(SemVer(raw), "Expected \(raw) to be rejected")
        }
    }

    func testParseReleaseTagIgnoresPeeledMalformedAndPrereleaseRefs() {
        XCTAssertEqual(AutoUpdateDecision.parseReleaseTag("refs/tags/v4.25.1"), SemVer(major: 4, minor: 25, patch: 1))
        XCTAssertEqual(AutoUpdateDecision.parseReleaseTag("refs/tags/v0.0.1"), SemVer(major: 0, minor: 0, patch: 1))

        XCTAssertNil(AutoUpdateDecision.parseReleaseTag("refs/tags/v4.25.1^{}"))
        XCTAssertNil(AutoUpdateDecision.parseReleaseTag("refs/tags/v4.26.0-rc.1"))
        XCTAssertNil(AutoUpdateDecision.parseReleaseTag("refs/tags/v4.26.0-beta.1"))
        XCTAssertNil(AutoUpdateDecision.parseReleaseTag("refs/tags/v4.26.0+meta"))
        XCTAssertNil(AutoUpdateDecision.parseReleaseTag("refs/tags/4.26.0"))
        XCTAssertNil(AutoUpdateDecision.parseReleaseTag("refs/tags/vv4.26.0"))
        XCTAssertNil(AutoUpdateDecision.parseReleaseTag("refs/tags/v4.26"))
        XCTAssertNil(AutoUpdateDecision.parseReleaseTag("refs/tags/latest"))
        XCTAssertNil(AutoUpdateDecision.parseReleaseTag("refs/heads/v4.26.0"))
    }

    func testNewestReleaseTagPicksHighestSemVerFromLsRemoteOutput() {
        let lsRemote = """
        1111111111111111111111111111111111111111\trefs/tags/v4.10.0
        2222222222222222222222222222222222222222\trefs/tags/v4.10.0^{}
        3333333333333333333333333333333333333333\trefs/tags/v4.25.1
        4444444444444444444444444444444444444444\trefs/tags/v4.25.1^{}
        5555555555555555555555555555555555555555\trefs/tags/v4.26.0-rc.1
        6666666666666666666666666666666666666666\trefs/tags/v4.27.0^{}
        7777777777777777777777777777777777777777\trefs/tags/9.9.9
        8888888888888888888888888888888888888888\trefs/tags/vNext
        9999999999999999999999999999999999999999\trefs/tags/v4.9.0
        aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\trefs/tags/v4.9.0^{}
        """

        let newest = AutoUpdateDecision.newestReleaseTag(fromLsRemoteOutput: lsRemote)
        XCTAssertEqual(newest, SemVer(major: 4, minor: 25, patch: 1))
        XCTAssertEqual(newest?.description, "4.25.1")
    }

    func testNewestReleaseTagReturnsNilWhenNoValidTagsExist() {
        let lsRemote = """
        1111111111111111111111111111111111111111\trefs/tags/v5.0.0-alpha.1
        2222222222222222222222222222222222222222\trefs/tags/v5.0.0^{}
        3333333333333333333333333333333333333333\trefs/tags/nightly
        """
        XCTAssertNil(AutoUpdateDecision.newestReleaseTag(fromLsRemoteOutput: lsRemote))
        XCTAssertNil(AutoUpdateDecision.newestReleaseTag(fromLsRemoteOutput: ""))
    }

    func testCurrentVersionUsesKouenVersionShort() {
        XCTAssertEqual(GitCloneUpdateChecker.currentVersion, KouenVersion.short)
        XCTAssertNotNil(SemVer(GitCloneUpdateChecker.currentVersion))
    }
}
