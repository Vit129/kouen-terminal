import AppKit
import KouenCore
import KouenIPC
import XCTest
@testable import KouenApp

/// The sidebar has one row per session, so a reopened tab has to be a session to be found again.
@MainActor
final class ReopenClosedTabTests: XCTestCase {
    private final class Daemon {
        var requests: [IPCRequest] = []
        var snapshot: SessionSnapshot
        var isFailing = false
        init(_ snapshot: SessionSnapshot) { self.snapshot = snapshot }
    }

    private func makeDaemon() -> (Daemon, SessionCoordinator) {
        let tab = Tab(id: UUID(), title: "Open")
        let session = SessionGroup(id: UUID(), name: "Open", tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "W", sessions: [session], activeSessionID: session.id)
        let daemon = Daemon(SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id))
        let coord = SessionCoordinator.shared
        let sync = coord.daemonSyncService
        let old = (sync.requestForTest, sync.syncFetchSnapshotForTest, sync.asyncFetchSnapshotForTest, sync.ensureSubscriptionForTest, sync.noteDaemonErrorForTest)
        let (oldSnapshot, oldClosed) = (coord.snapshot, coord.closedTabs)
        addTeardownBlock { @MainActor in
            (sync.requestForTest, sync.syncFetchSnapshotForTest, sync.asyncFetchSnapshotForTest, sync.ensureSubscriptionForTest, sync.noteDaemonErrorForTest) = old
            sync.applyLocalSnapshot(oldSnapshot)
            coord.closedTabs = oldClosed
        }
        coord.closedTabs = []
        sync.ensureSubscriptionForTest = {}
        sync.noteDaemonErrorForTest = { _ in }
        sync.syncFetchSnapshotForTest = { daemon.snapshot }
        sync.asyncFetchSnapshotForTest = { daemon.snapshot }
        sync.requestForTest = { request in
            daemon.requests.append(request)
            guard case let .newSession(workspaceID, cwd, _, _, _, _, _) = request else { return .ok }
            if daemon.isFailing { return .error("no") }
            let tab = Tab(id: UUID(), title: "Shell", cwd: cwd ?? "")
            let session = SessionGroup(id: UUID(), name: "New", tabs: [tab], activeTabID: tab.id)
            let index = daemon.snapshot.workspaces.firstIndex { $0.id == workspaceID }!
            daemon.snapshot.workspaces[index].sessions.append(session)
            return .sessionID(session.id)
        }
        sync.applyLocalSnapshot(daemon.snapshot)
        return (daemon, coord)
    }

    func testComesBackAsItsOwnSessionWithFolderAndName() async {
        let (daemon, coord) = makeDaemon()
        coord.closedTabs = [ClosedTab(cwd: "/tmp", title: "Fix login")]
        let first = coord.sessionLifecycleService.reopenLastClosedTab()
        XCTAssertNil(coord.sessionLifecycleService.reopenLastClosedTab(), "a second press must not open the same one twice")
        await first?.value

        let folders = daemon.requests.compactMap { if case let .newSession(_, cwd, _, _, _, _, _) = $0 { cwd } else { nil } }
        XCTAssertEqual(folders, ["/tmp"])
        XCTAssertFalse(daemon.requests.contains { if case .newTab = $0 { true } else { false } })
        let names = daemon.requests.compactMap { if case let .renameTab(id, name) = $0 { [id.uuidString, name] } else { nil } }
        XCTAssertEqual(names, [[daemon.snapshot.workspaces[0].sessions[1].tabs[0].id.uuidString, "Fix login"]])
        XCTAssertTrue(coord.closedTabs.isEmpty)
    }

    func testEachPressBringsBackTheOneClosedBefore() async {
        let (daemon, coord) = makeDaemon()
        for index in 1 ... 12 {
            coord.sessionLifecycleService.rememberTabForReopen(Tab(id: UUID(), title: "T\(index)", cwd: "/tmp/\(index)"))
        }
        XCTAssertEqual(coord.closedTabs.count, 10, "only the last ten are kept")
        await coord.sessionLifecycleService.reopenLastClosedTab()?.value
        await coord.sessionLifecycleService.reopenLastClosedTab()?.value

        let folders = daemon.requests.compactMap { if case let .newSession(_, cwd, _, _, _, _, _) = $0 { cwd } else { nil } }
        XCTAssertEqual(folders, ["/tmp/12", "/tmp/11"])
    }

    func testResumesTheAgentThatWasRunning() async {
        let (daemon, coord) = makeDaemon()
        coord.sessionLifecycleService.rememberTabForReopen(agentTab(isRunning: true))
        await coord.sessionLifecycleService.reopenLastClosedTab()?.value

        let folders = daemon.requests.compactMap { if case let .newSession(_, cwd, _, _, _, _, _) = $0 { cwd } else { nil } }
        XCTAssertEqual(folders, ["/tmp/agent"], "a conversation resumes in the folder it ran in")
        let typed = daemon.requests.compactMap { if case let .sendData(_, data, _) = $0 { String(decoding: data, as: UTF8.self) } else { nil } }
        let mode = coord.settings.sessionMode(for: .claudeCode)
        XCTAssertEqual(typed, [AgentKind.claudeCode.resumeCommand(sessionID: "abc-123", mode: mode) + "\r"])
    }

    func testAnAgentThatWasExitedStaysClosed() async {
        let (daemon, coord) = makeDaemon()
        coord.sessionLifecycleService.rememberTabForReopen(agentTab(isRunning: false))
        await coord.sessionLifecycleService.reopenLastClosedTab()?.value

        XCTAssertFalse(daemon.requests.contains { if case .sendData = $0 { true } else { false } })
    }

    private func agentTab(isRunning: Bool) -> Tab {
        let surfaceID = UUID()
        let recovery = PaneRecoveryInfo(agentKind: .claudeCode, agentSessionID: "abc-123", cwd: "/tmp/agent", preCrashActivity: .idle)
        let surface = PaneSurface(id: surfaceID, recovery: recovery)
        var tab = Tab(id: UUID(), title: "T", cwd: "/tmp", rootPane: .leaf(PaneLeaf(surfaceID: surfaceID, surfaces: [surface])))
        tab.paneAgents = isRunning ? [surfaceID.uuidString: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 1)] : [:]
        return tab
    }

    func testMenuHasItOnAShortcutNothingElseUses() throws {
        _ = NSApplication.shared // The menu points at the app's delegate.
        let items = MainMenuBuilder.build().items.compactMap(\.submenu).flatMap(\.items)
        let item = try XCTUnwrap(items.first { $0.action == #selector(MenuTarget.reopenClosedTab) })
        XCTAssertEqual(item.keyEquivalent, "t")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .control])
        XCTAssertEqual(items.filter {
            $0.keyEquivalent.lowercased() == "t" && $0.keyEquivalentModifierMask == [.command, .control]
        }.count, 1)
    }

    func testMenuItemIsOnlyEnabledAfterSomethingWasClosed() throws {
        let (_, coord) = makeDaemon()
        let item = NSMenuItem(title: "", action: #selector(MenuTarget.reopenClosedTab), keyEquivalent: "")
        coord.closedTabs = []
        XCTAssertFalse(MenuTarget.shared.validateMenuItem(item))
        coord.closedTabs = [ClosedTab(cwd: "/tmp", title: "Fix login")]
        XCTAssertTrue(MenuTarget.shared.validateMenuItem(item))
    }

    func testCanBeTriedAgainWhenTheDaemonFails() async {
        let (daemon, coord) = makeDaemon()
        daemon.isFailing = true
        coord.closedTabs = [ClosedTab(cwd: "/tmp", title: "Fix login")]
        await coord.sessionLifecycleService.reopenLastClosedTab()?.value
        XCTAssertEqual(coord.closedTabs.map(\.title), ["Fix login"])
    }
}
