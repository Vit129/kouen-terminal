import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

@MainActor
final class SidebarMetadataOnlyCdTests: XCTestCase {
    private func makeTempRepos() throws -> (URL, URL, URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("kouen-cd-\(UUID().uuidString)")
        let repoA = base.appendingPathComponent("repoA")
        let repoB = base.appendingPathComponent("repoB")
        let fm = FileManager.default
        try fm.createDirectory(at: repoA.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try fm.createDirectory(at: repoB.appendingPathComponent(".git"), withIntermediateDirectories: true)
        return (base, repoA, repoB)
    }

    func testRefreshMetadataUpdatesFileTreeRootWhenCdToAnotherRepoOnSameBranch() async throws {
        let (base, repoA, repoB) = try makeTempRepos()
        defer { try? FileManager.default.removeItem(at: base) }

        let coord = SessionCoordinator.shared
        let oldFetch = coord.daemonSyncService.asyncFetchSnapshotForTest
        let oldSub = coord.daemonSyncService.ensureSubscriptionForTest
        let oldErr = coord.daemonSyncService.noteDaemonErrorForTest
        let oldSnap = coord.snapshot
        coord.daemonSyncService.ensureSubscriptionForTest = {}
        coord.daemonSyncService.noteDaemonErrorForTest = { _ in }
        defer {
            coord.daemonSyncService.asyncFetchSnapshotForTest = oldFetch
            coord.daemonSyncService.ensureSubscriptionForTest = oldSub
            coord.daemonSyncService.noteDaemonErrorForTest = oldErr
            coord.daemonSyncService.applyLocalSnapshot(oldSnap)
        }

        let sessionID = UUID()
        let tabID = UUID()
        let wsID = UUID()
        let snapA = SessionSnapshot(
            revision: 10,
            workspaces: [Workspace(
                id: wsID,
                name: "W",
                sessions: [SessionGroup(
                    id: sessionID,
                    name: "S",
                    tabs: [Tab(id: tabID, title: "Shell", cwd: repoA.path, gitBranch: "main")],
                    activeTabID: tabID
                )],
                activeSessionID: sessionID
            )],
            activeWorkspaceID: wsID
        )
        let snapB = SessionSnapshot(
            revision: 11,
            workspaces: [Workspace(
                id: wsID,
                name: "W",
                sessions: [SessionGroup(
                    id: sessionID,
                    name: "S",
                    tabs: [Tab(id: tabID, title: "Shell", cwd: repoB.path, gitBranch: "main")],
                    activeTabID: tabID
                )],
                activeSessionID: sessionID
            )],
            activeWorkspaceID: wsID
        )

        let vc = KouenSidebarPanelViewController()
        coord.daemonSyncService.asyncFetchSnapshotForTest = { snapA }
        coord.daemonSyncService.applyLocalSnapshot(snapA)
        vc.refreshMetadata()
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(vc.fileTreeView.shownRoot, repoA.path)

        // Simulate metadataOnly sync arriving with revision 11 (same branch "main") BEFORE
        // the daemon's revision 11 ping — onRevision sees lastRevision == 11 and drops the ping.
        coord.daemonSyncService.asyncFetchSnapshotForTest = { snapB }
        _ = await coord.daemonSyncService.sync(metadataOnly: true)
        XCTAssertEqual(coord.daemonSyncService.lastRevision, 11)
        vc.refreshMetadata()
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertEqual(
            vc.fileTreeView.shownRoot,
            repoB.path,
            "File tree must follow cd to repoB on the same branch even when metadataOnly sync wins the revision race"
        )
    }
}
