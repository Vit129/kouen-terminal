import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

@MainActor
final class TabRenameTests: XCTestCase {
    private final class RequestLog {
        var requests: [IPCRequest] = []
    }

    private func withCoordinator(
        snapshot: SessionSnapshot,
        options: [OptionEntry] = [],
        body: (SessionCoordinator, RequestLog) -> Void
    ) {
        let coord = SessionCoordinator.shared
        let oldRequest = coord.daemonSyncService.requestForTest
        let oldFetch = coord.daemonSyncService.syncFetchSnapshotForTest
        let oldSub = coord.daemonSyncService.ensureSubscriptionForTest
        let oldErr = coord.daemonSyncService.noteDaemonErrorForTest
        let oldSnap = coord.snapshot
        defer {
            coord.daemonSyncService.requestForTest = oldRequest
            coord.daemonSyncService.syncFetchSnapshotForTest = oldFetch
            coord.daemonSyncService.ensureSubscriptionForTest = oldSub
            coord.daemonSyncService.noteDaemonErrorForTest = oldErr
            coord.daemonSyncService.applyLocalSnapshot(oldSnap)
        }
        let log = RequestLog()
        coord.daemonSyncService.ensureSubscriptionForTest = {}
        coord.daemonSyncService.noteDaemonErrorForTest = { _ in }
        coord.daemonSyncService.syncFetchSnapshotForTest = { snapshot }
        coord.daemonSyncService.applyLocalSnapshot(snapshot)
        coord.daemonSyncService.requestForTest = { req in
            log.requests.append(req)
            if case .showOptions = req { return .options(options) }
            return .ok
        }
        body(coord, log)
    }

    func testBeginRenameTabSendsRenameRequestForTargetTab() {
        let t1 = Tab(id: UUID(), title: "Shell", cwd: "/tmp/repo-a")
        let t2 = Tab(id: UUID(), title: "Shell", cwd: "/tmp/repo-b")
        let s1 = SessionGroup(id: UUID(), name: "S1", tabs: [t1], activeTabID: t1.id)
        let s2 = SessionGroup(id: UUID(), name: "S2", tabs: [t2], activeTabID: t2.id)
        let ws = Workspace(id: UUID(), name: "W", sessions: [s1, s2], activeSessionID: s1.id)
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)

        withCoordinator(snapshot: snap) { coord, log in
            coord.beginRenameTab(tabID: t2.id) { current in
                XCTAssertEqual(current, "repo-b")
                return "  Backend API  "
            }
            let renames = log.requests.compactMap { req -> (TabID, String)? in
                if case let .renameTab(id, name) = req { return (id, name) }
                return nil
            }
            XCTAssertEqual(renames.count, 1)
            XCTAssertEqual(renames.first?.0, t2.id)
            XCTAssertEqual(renames.first?.1, "Backend API")
            XCTAssertTrue(coord.manuallyRenamedTabIDs.contains(t2.id))
        }
    }

    func testBeginRenameTabEmptyOrCancelDoesNothing() {
        let t1 = Tab(id: UUID(), title: "Shell", cwd: "/tmp/repo-a")
        let s1 = SessionGroup(id: UUID(), name: "S1", tabs: [t1], activeTabID: t1.id)
        let ws = Workspace(id: UUID(), name: "W", sessions: [s1], activeSessionID: s1.id)
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)

        withCoordinator(snapshot: snap) { coord, log in
            coord.beginRenameTab(tabID: t1.id) { _ in nil }
            coord.beginRenameTab(tabID: t1.id) { _ in "   \n  " }
            let renames = log.requests.filter {
                if case .renameTab = $0 { return true }
                return false
            }
            XCTAssertTrue(renames.isEmpty)
        }
    }

    func testTabDisplayTitlePrefersUserSetNameButKeepsUnrenamedTabsUnchanged() {
        let unrenamed = Tab(id: UUID(), title: "vim main.swift", cwd: "/tmp/my-project")
        let renamed = Tab(id: UUID(), title: "Backend API", cwd: "/tmp/my-project")
        let renamedWorktree = Tab(id: UUID(), title: "Auth Fix", cwd: "/tmp/wt", parentRepoPath: "/tmp/kouen-terminal")

        XCTAssertEqual(tabDisplayTitle(unrenamed, manuallyRenamedTabIDs: []), "my-project")
        XCTAssertEqual(tabDisplayTitle(renamed, manuallyRenamedTabIDs: [renamed.id]), "Backend API")
        XCTAssertEqual(tabDisplayTitle(renamedWorktree, manuallyRenamedTabIDs: [renamedWorktree.id]), "Auth Fix")
    }

    func testAdoptSynchronizeOptionsTracksManuallyRenamedTabs() {
        let t1 = Tab(id: UUID(), title: "Shell", cwd: "/tmp/repo-a")
        let t2 = Tab(id: UUID(), title: "Custom", cwd: "/tmp/repo-b")
        let s1 = SessionGroup(id: UUID(), name: "S1", tabs: [t1, t2], activeTabID: t1.id)
        let ws = Workspace(id: UUID(), name: "W", sessions: [s1], activeSessionID: s1.id)
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)
        let opts = [
            OptionEntry(scope: "tab", target: t1.id.uuidString, key: "automatic-rename", value: "on"),
            OptionEntry(scope: "tab", target: t2.id.uuidString, key: "automatic-rename", value: "off"),
        ]

        withCoordinator(snapshot: snap, options: opts) { coord, _ in
            coord.adoptSynchronizeOptions()
            XCTAssertFalse(coord.manuallyRenamedTabIDs.contains(t1.id))
            XCTAssertTrue(coord.manuallyRenamedTabIDs.contains(t2.id))
        }
    }
}
