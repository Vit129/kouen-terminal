import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

@MainActor
final class CloseOtherTabsTests: XCTestCase {
    private func makeWorkspace() -> (Workspace, Tab, Tab, Tab, Tab, SessionGroup, SessionGroup, SessionGroup) {
        let t1 = Tab(id: UUID(), title: "T1")
        let t2a = Tab(id: UUID(), title: "T2a", persistent: true)
        let t2b = Tab(id: UUID(), title: "T2b")
        let t3 = Tab(id: UUID(), title: "T3", persistent: true)
        let s1 = SessionGroup(id: UUID(), name: "S1", tabs: [t1], activeTabID: t1.id)
        let s2 = SessionGroup(id: UUID(), name: "S2", tabs: [t2a, t2b], activeTabID: t2a.id)
        let s3 = SessionGroup(id: UUID(), name: "S3", tabs: [t3], activeTabID: t3.id, persistent: true)
        let ws = Workspace(id: UUID(), name: "W", sessions: [s1, s2, s3], activeSessionID: s1.id)
        return (ws, t1, t2a, t2b, t3, s1, s2, s3)
    }

    private final class RequestLog {
        var requests: [IPCRequest] = []
    }

    private func withCoordinator(snapshot: SessionSnapshot, body: (SessionCoordinator, RequestLog) -> Void) {
        let coord = SessionCoordinator.shared
        let oldRequest = coord.daemonSyncService.requestForTest
        let oldFetch = coord.daemonSyncService.syncFetchSnapshotForTest
        let oldSub = coord.daemonSyncService.ensureSubscriptionForTest
        let oldErr = coord.daemonSyncService.noteDaemonErrorForTest
        let oldSnap = coord.snapshot
        let oldConfirm = coord.sessionLifecycleService.confirmCloseOtherTabs
        coord.sessionLifecycleService.confirmCloseOtherTabs = { _ in true }
        defer {
            coord.sessionLifecycleService.confirmCloseOtherTabs = oldConfirm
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
            return .ok
        }
        body(coord, log)
    }

    func testCloseOtherTabsKeepingActiveSessionClosesEveryOtherSession() {
        let (ws, t1, _, _, _, _, s2, s3) = makeWorkspace()
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)
        withCoordinator(snapshot: snap) { coord, log in
            coord.sessionLifecycleService.closeOtherTabs(keeping: t1.id)

            let closedSessions = log.requests.compactMap { req -> SessionID? in
                if case let .closeSession(id) = req { return id }
                return nil
            }
            let closedTabs = log.requests.compactMap { req -> TabID? in
                if case let .closeTab(id) = req { return id }
                return nil
            }
            XCTAssertEqual(Set(closedSessions), Set([s2.id, s3.id]))
            XCTAssertTrue(closedTabs.isEmpty, "Unexpected closeTab calls: \(closedTabs)")
            XCTAssertFalse(closedTabs.contains(t1.id))
        }
    }

    func testCloseOtherTabsKeepingInactiveSessionClosesOtherSessionsAndOtherTabsInKeptSession() {
        let (ws, _, t2a, t2b, _, s1, s2, s3) = makeWorkspace()
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)
        withCoordinator(snapshot: snap) { coord, log in
            coord.sessionLifecycleService.closeOtherTabs(keeping: t2a.id)

            let closedSessions = log.requests.compactMap { req -> SessionID? in
                if case let .closeSession(id) = req { return id }
                return nil
            }
            let closedTabs = log.requests.compactMap { req -> TabID? in
                if case let .closeTab(id) = req { return id }
                return nil
            }
            XCTAssertEqual(Set(closedSessions), Set([s1.id, s3.id]))
            XCTAssertEqual(closedTabs, [t2b.id])
            XCTAssertFalse(closedSessions.contains(s2.id))
            XCTAssertFalse(closedTabs.contains(t2a.id))
            let selectedSession = log.requests.compactMap { req -> SessionID? in
                if case let .selectSession(_, id) = req { return id }
                return nil
            }
            XCTAssertEqual(selectedSession, [s2.id])
        }
    }

    func testCloseOtherTabsUnknownKeepIDClosesNothing() {
        let (ws, _, _, _, _, _, _, _) = makeWorkspace()
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)
        withCoordinator(snapshot: snap) { coord, log in
            coord.sessionLifecycleService.closeOtherTabs(keeping: UUID())
            XCTAssertTrue(log.requests.isEmpty, "Unknown keepID must not close any tab/session, got: \(log.requests)")
        }
    }

    func testCloseOtherTabsClosesNothingWhenNotConfirmed() {
        let (ws, t1, _, _, _, _, _, _) = makeWorkspace()
        withCoordinator(snapshot: SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)) { coord, log in
            var asked: [Int] = []
            coord.sessionLifecycleService.confirmCloseOtherTabs = { asked.append($0); return false }
            coord.sessionLifecycleService.closeOtherTabs(keeping: t1.id)
            XCTAssertEqual(asked, [3])
            XCTAssertTrue(log.requests.isEmpty)
        }
    }
}
