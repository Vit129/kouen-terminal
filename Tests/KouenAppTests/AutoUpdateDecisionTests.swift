import XCTest
@testable import KouenApp

final class AutoUpdateDecisionTests: XCTestCase {
    func testIsNewerVersion() {
        XCTAssertTrue(AutoUpdateDecision.isNewerVersion(remote: "4.25.1", current: "4.9.0"))
        XCTAssertTrue(AutoUpdateDecision.isNewerVersion(remote: "v4.25.1", current: "v4.9.0"))
        XCTAssertFalse(AutoUpdateDecision.isNewerVersion(remote: "4.25.1", current: "4.25.1"))
        XCTAssertFalse(AutoUpdateDecision.isNewerVersion(remote: "4.9.0", current: "4.25.1"))
        XCTAssertFalse(AutoUpdateDecision.isNewerVersion(remote: "4.26.0-beta.1", current: "4.25.1"))
        XCTAssertFalse(AutoUpdateDecision.isNewerVersion(remote: "not-a-version", current: "4.25.1"))
    }

    func testShouldCheckForUpdate() {
        let now = Date(timeIntervalSince1970: 100_000)
        let interval: TimeInterval = 86_400

        XCTAssertTrue(AutoUpdateDecision.shouldCheckForUpdate(force: true, lastCheck: now, now: now, checkInterval: interval))
        XCTAssertTrue(AutoUpdateDecision.shouldCheckForUpdate(force: false, lastCheck: nil, now: now, checkInterval: interval))

        let recent = now.addingTimeInterval(-3_600)
        XCTAssertFalse(AutoUpdateDecision.shouldCheckForUpdate(force: false, lastCheck: recent, now: now, checkInterval: interval))

        let expired = now.addingTimeInterval(-interval)
        XCTAssertTrue(AutoUpdateDecision.shouldCheckForUpdate(force: false, lastCheck: expired, now: now, checkInterval: interval))
    }

    func testDecideAction() {
        XCTAssertEqual(
            AutoUpdateDecision.decideAction(
                currentVersion: "4.25.1",
                remoteVersion: "4.25.1",
                dismissedVersion: nil,
                isDirty: false,
                isOnMain: true,
                autoInstallEnabled: true,
                force: false
            ),
            .none
        )

        XCTAssertEqual(
            AutoUpdateDecision.decideAction(
                currentVersion: "4.25.1",
                remoteVersion: "4.26.0",
                dismissedVersion: "4.26.0",
                isDirty: false,
                isOnMain: true,
                autoInstallEnabled: true,
                force: false
            ),
            .none
        )

        XCTAssertEqual(
            AutoUpdateDecision.decideAction(
                currentVersion: "4.25.1",
                remoteVersion: "4.26.0",
                dismissedVersion: "4.26.0",
                isDirty: false,
                isOnMain: true,
                autoInstallEnabled: true,
                force: true
            ),
            .autoInstall
        )

        XCTAssertEqual(
            AutoUpdateDecision.decideAction(
                currentVersion: "4.25.1",
                remoteVersion: "4.26.0",
                dismissedVersion: nil,
                isDirty: true,
                isOnMain: true,
                autoInstallEnabled: true,
                force: false
            ),
            .notifyDirtyWorkingTree
        )

        XCTAssertEqual(
            AutoUpdateDecision.decideAction(
                currentVersion: "4.25.1",
                remoteVersion: "4.26.0",
                dismissedVersion: nil,
                isDirty: false,
                isOnMain: true,
                autoInstallEnabled: true,
                force: false
            ),
            .autoInstall
        )

        XCTAssertEqual(
            AutoUpdateDecision.decideAction(
                currentVersion: "4.25.1",
                remoteVersion: "4.26.0",
                dismissedVersion: nil,
                isDirty: false,
                isOnMain: true,
                autoInstallEnabled: false,
                force: false
            ),
            .promptUser
        )

        // Legacy integer dismiss file ("1") from removed version.json format does not suppress a semver release.
        XCTAssertEqual(
            AutoUpdateDecision.decideAction(
                currentVersion: "4.25.1",
                remoteVersion: "4.26.0",
                dismissedVersion: "1",
                isDirty: false,
                isOnMain: true,
                autoInstallEnabled: false,
                force: false
            ),
            .promptUser
        )
    }

    func testNeverAutoInstallsOffMain() {
        XCTAssertEqual(
            AutoUpdateDecision.decideAction(
                currentVersion: "4.25.1", remoteVersion: "4.26.0", dismissedVersion: nil,
                isDirty: false, isOnMain: false, autoInstallEnabled: true, force: true
            ),
            .notifyNotOnMain
        )
    }
}
