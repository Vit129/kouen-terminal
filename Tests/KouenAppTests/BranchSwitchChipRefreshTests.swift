import XCTest
import KouenGit
import KouenIPC
@testable import KouenApp

@MainActor
final class BranchSwitchChipRefreshTests: XCTestCase {
    func testSwitchBranchDefaultSuccessPostsFileTreeDidChangeForPinnedRepo() async {
        let coord = SessionCoordinator.shared
        let oldFetch = coord.daemonSyncService.syncFetchSnapshotForTest
        let oldSub = coord.daemonSyncService.ensureSubscriptionForTest
        let oldErr = coord.daemonSyncService.noteDaemonErrorForTest
        coord.daemonSyncService.ensureSubscriptionForTest = {}
        coord.daemonSyncService.noteDaemonErrorForTest = { _ in }
        coord.daemonSyncService.syncFetchSnapshotForTest = { coord.snapshot }
        defer {
            coord.daemonSyncService.syncFetchSnapshotForTest = oldFetch
            coord.daemonSyncService.ensureSubscriptionForTest = oldSub
            coord.daemonSyncService.noteDaemonErrorForTest = oldErr
        }

        let refreshed = expectation(description: "fileTreeDidChange or KouenActiveTabGitBranchDidChange posted")
        refreshed.assertForOverFulfill = false
        let token1 = NotificationCenter.default.addObserver(forName: .fileTreeDidChange, object: nil, queue: .main) { _ in
            refreshed.fulfill()
        }
        let token2 = NotificationCenter.default.addObserver(
            forName: Notification.Name("KouenActiveTabGitBranchDidChange"),
            object: nil,
            queue: .main
        ) { _ in
            refreshed.fulfill()
        }
        defer {
            NotificationCenter.default.removeObserver(token1)
            NotificationCenter.default.removeObserver(token2)
        }

        BranchSwitchHelper.shared.switchBranch(
            rootPath: "/tmp/pinned-repo",
            branch: "feature/test",
            execute: { _, _, _ in GitResult(exitCode: 0, stdout: "", stderr: "") },
            notify: { _ in }
        )

        await fulfillment(of: [refreshed], timeout: 1.5)
    }
}
