import AppKit
import Foundation
import KouenCore
import KouenIPC
import XCTest
@testable import KouenApp

@MainActor
final class NotificationCoordinatorPaneAgentsTests: XCTestCase {
    private func ensureNSApp() {
        _ = NSApplication.shared
    }

    private func withMutedAlerts(_ body: () -> Void) {
        let coord = SessionCoordinator.shared
        let prevBanner = coord.settings.systemNotificationsEnabled
        let prevSound = coord.settings.notificationSoundEnabled
        coord.settings.systemNotificationsEnabled = false
        coord.settings.notificationSoundEnabled = false
        defer {
            coord.settings.systemNotificationsEnabled = prevBanner
            coord.settings.notificationSoundEnabled = prevSound
        }
        body()
    }
    private func makeSnapshot(tab: Tab) -> SessionSnapshot {
        let ses = SessionGroup(id: SessionID(), tabs: [tab], activeTabID: tab.id)
        let ws = Workspace(id: WorkspaceID(), name: "W", sessions: [ses], activeSessionID: ses.id)
        return SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)
    }

    private func makeLeaf(surfaceID: SurfaceID) -> PaneLeaf {
        PaneLeaf(
            id: UUID(),
            surfaceID: surfaceID,
            surfaces: [PaneSurface(id: surfaceID, title: "Shell")],
            activeSurfaceID: surfaceID
        )
    }

    private func agent(_ kind: AgentKind = .claudeCode, pid: Int32 = 100, activity: AgentActivity) -> AgentSnapshot {
        AgentSnapshot(kind: kind, executable: kind.rawValue, pid: pid, activity: activity)
    }

    func testAgentBrowserPaneAutoClosesForNonFirstSplitPane() {
        ensureNSApp()
        let coord = SessionCoordinator.shared
        let notif = NotificationCoordinator(coordinator: coord)
        let (s1, s2, browserPaneID) = (SurfaceID(), SurfaceID(), PaneID())
        let root: PaneNode = .branch(direction: .horizontal, ratio: 0.5, first: .leaf(makeLeaf(surfaceID: s1)), second: .leaf(makeLeaf(surfaceID: s2)))
        defer { coord.splitPaneCoordinator.forgetOrigin(s2) }

        coord.splitPaneCoordinator.trackAgentBrowserPane(browserPaneID, origin: s2)
        XCTAssertEqual(coord.splitPaneCoordinator.trackedAgentBrowserPaneCount(for: s2), 1)

        let workingTab = Tab(
            id: TabID(),
            cwd: "/tmp",
            rootPane: root,
            agent: agent(pid: 200, activity: .working),
            paneAgents: [s2.uuidString: agent(pid: 200, activity: .working)]
        )
        withMutedAlerts {
            notif.pushAgentActivityNotifications(from: makeSnapshot(tab: workingTab))
            XCTAssertEqual(coord.splitPaneCoordinator.trackedAgentBrowserPaneCount(for: s2), 1)

            var idleTab = workingTab
            idleTab.agent = agent(pid: 200, activity: .idle)
            idleTab.paneAgents = [s2.uuidString: agent(pid: 200, activity: .idle)]
            notif.pushAgentActivityNotifications(from: makeSnapshot(tab: idleTab))
        }

        XCTAssertEqual(coord.splitPaneCoordinator.trackedAgentBrowserPaneCount(for: s2), 0,
                       "Browser pane opened by an agent in the second split pane must auto-close when that agent goes idle")
    }

    func testEachSplitPaneAgentAutoClosesOnlyItsOwnBrowserPane() {
        ensureNSApp()
        let coord = SessionCoordinator.shared
        let notif = NotificationCoordinator(coordinator: coord)
        let (s1, s2, browser1, browser2) = (SurfaceID(), SurfaceID(), PaneID(), PaneID())
        let root: PaneNode = .branch(direction: .horizontal, ratio: 0.5, first: .leaf(makeLeaf(surfaceID: s1)), second: .leaf(makeLeaf(surfaceID: s2)))
        defer {
            coord.splitPaneCoordinator.forgetOrigin(s1)
            coord.splitPaneCoordinator.forgetOrigin(s2)
        }

        coord.splitPaneCoordinator.trackAgentBrowserPane(browser1, origin: s1)
        coord.splitPaneCoordinator.trackAgentBrowserPane(browser2, origin: s2)

        let workingTab = Tab(
            id: TabID(),
            cwd: "/tmp",
            rootPane: root,
            agent: agent(.claudeCode, pid: 101, activity: .working),
            paneAgents: [
                s1.uuidString: agent(.claudeCode, pid: 101, activity: .working),
                s2.uuidString: agent(.codex, pid: 102, activity: .working),
            ]
        )
        withMutedAlerts {
            notif.pushAgentActivityNotifications(from: makeSnapshot(tab: workingTab))

            var s1IdleTab = workingTab
            s1IdleTab.paneAgents = [
                s1.uuidString: agent(.claudeCode, pid: 101, activity: .idle),
                s2.uuidString: agent(.codex, pid: 102, activity: .working),
            ]
            notif.pushAgentActivityNotifications(from: makeSnapshot(tab: s1IdleTab))
        }

        XCTAssertEqual(coord.splitPaneCoordinator.trackedAgentBrowserPaneCount(for: s1), 0)
        XCTAssertEqual(coord.splitPaneCoordinator.trackedAgentBrowserPaneCount(for: s2), 1)
    }

    func testSinglePaneTabWithBothTabAgentAndPaneAgentsDoesNotDuplicateStateChanges() {
        ensureNSApp()
        let coord = SessionCoordinator.shared
        let notif = NotificationCoordinator(coordinator: coord)
        let (s1, browserPaneID) = (SurfaceID(), PaneID())
        let root: PaneNode = .leaf(makeLeaf(surfaceID: s1))
        defer { coord.splitPaneCoordinator.forgetOrigin(s1) }

        var events: [(String, String)] = []
        let observer = NotificationCenter.default.addObserver(
            forName: NotificationBus.shared.agentStateChanged, object: nil, queue: .main
        ) { note in
            let sid = note.userInfo?["surfaceID"] as? String
            let act = note.userInfo?["activity"] as? String
            if let sid, let act, sid == s1.uuidString {
                MainActor.assumeIsolated { events.append((sid, act)) }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        coord.splitPaneCoordinator.trackAgentBrowserPane(browserPaneID, origin: s1)

        let workingTab = Tab(
            id: TabID(),
            cwd: "/tmp",
            rootPane: root,
            agent: agent(pid: 300, activity: .working),
            paneAgents: [s1.uuidString: agent(pid: 300, activity: .working)]
        )
        withMutedAlerts {
            notif.pushAgentActivityNotifications(from: makeSnapshot(tab: workingTab))

            var idleTab = workingTab
            idleTab.agent = agent(pid: 300, activity: .idle)
            idleTab.paneAgents = [s1.uuidString: agent(pid: 300, activity: .idle)]
            notif.pushAgentActivityNotifications(from: makeSnapshot(tab: idleTab))
        }

        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(events.map(\.1), ["working", "idle"])
        XCTAssertEqual(coord.splitPaneCoordinator.trackedAgentBrowserPaneCount(for: s1), 0)
    }

    func testSinglePaneTabWithoutPaneAgentsFallsBackToTabAgent() {
        ensureNSApp()
        let coord = SessionCoordinator.shared
        let notif = NotificationCoordinator(coordinator: coord)
        let (s1, browserPaneID) = (SurfaceID(), PaneID())
        let root: PaneNode = .leaf(makeLeaf(surfaceID: s1))
        defer { coord.splitPaneCoordinator.forgetOrigin(s1) }

        coord.splitPaneCoordinator.trackAgentBrowserPane(browserPaneID, origin: s1)
        let workingTab = Tab(id: TabID(), cwd: "/tmp", rootPane: root, agent: agent(pid: 400, activity: .working), paneAgents: nil)
        var idleTab = workingTab
        idleTab.agent = agent(pid: 400, activity: .idle)

        withMutedAlerts {
            notif.pushAgentActivityNotifications(from: makeSnapshot(tab: workingTab))
            notif.pushAgentActivityNotifications(from: makeSnapshot(tab: idleTab))
        }

        XCTAssertEqual(coord.splitPaneCoordinator.trackedAgentBrowserPaneCount(for: s1), 0)
    }
}
