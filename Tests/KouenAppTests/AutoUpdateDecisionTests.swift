import XCTest
@testable import KouenApp

final class AutoUpdateDecisionTests: XCTestCase {
    func testIsNewerVersion() {
        XCTAssertTrue(AutoUpdateDecision.isNewerVersion(remote: 2, current: 1))
        XCTAssertFalse(AutoUpdateDecision.isNewerVersion(remote: 1, current: 1))
        XCTAssertFalse(AutoUpdateDecision.isNewerVersion(remote: 0, current: 1))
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
                currentVersion: 1,
                remoteVersion: 1,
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
                currentVersion: 1,
                remoteVersion: 2,
                dismissedVersion: 2,
                isDirty: false,
                isOnMain: true,
                autoInstallEnabled: true,
                force: false
            ),
            .none
        )

        XCTAssertEqual(
            AutoUpdateDecision.decideAction(
                currentVersion: 1,
                remoteVersion: 2,
                dismissedVersion: 2,
                isDirty: false,
                isOnMain: true,
                autoInstallEnabled: true,
                force: true
            ),
            .autoInstall
        )

        XCTAssertEqual(
            AutoUpdateDecision.decideAction(
                currentVersion: 1,
                remoteVersion: 2,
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
                currentVersion: 1,
                remoteVersion: 2,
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
                currentVersion: 1,
                remoteVersion: 2,
                dismissedVersion: nil,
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
                currentVersion: 1, remoteVersion: 2, dismissedVersion: nil,
                isDirty: false, isOnMain: false, autoInstallEnabled: true, force: true
            ),
            .notifyNotOnMain
        )
    }
}
