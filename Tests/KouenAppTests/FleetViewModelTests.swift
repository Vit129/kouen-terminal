import XCTest
import KouenCore
import Observation
@testable import KouenApp

/// P46 Pillar 6 gap 6: the sidebar Fleet list is the one place that lists every live session across
/// every workspace instead of clicking through tabs one at a time — these test the pure
/// flatten/sort/filter logic behind it (`FleetViewModel.refresh`/`.filteredItems`), no UI.
/// `withObservationTracking`'s `onChange` closure is `@Sendable`, so a plain captured `var`
/// trips Swift 6 strict concurrency — a tiny box keeps mutable observation state without it.
private final class RepublishFlag: @unchecked Sendable {
    var value = false
}

final class FleetViewModelTests: XCTestCase {
    @MainActor
    func testRefreshFlattensAllTabsAndSortsWaitingFirst() {
        let waitingTab = Tab(
            title: "waiting-agent",
            cwd: "/tmp/a",
            notificationText: "Approve?",
            status: .waiting,
            agent: AgentSnapshot(kind: .claudeCode, executable: "/bin/claude", pid: 1, activity: .awaiting)
        )
        let idleTab = Tab(title: "idle-shell", cwd: "/tmp/b")
        let session = SessionGroup(id: UUID(), name: "s", tabs: [idleTab, waitingTab], activeTabID: idleTab.id, sortOrder: 0)
        let ws = Workspace(id: UUID(), name: "MyRepo", sessions: [session], activeSessionID: session.id)
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)

        let model = FleetViewModel()
        model.refresh(from: snap)

        XCTAssertEqual(model.items.count, 2)
        XCTAssertEqual(model.items.first?.title, "waiting-agent", "a waiting tab must sort before an idle one")
        XCTAssertEqual(model.waitingCount, 1)
    }

    /// Found live: two blank shell tabs in the same session/cwd render identically, so
    /// `isActive` marking which one you're looking at is the only way to tell them apart.
    @MainActor
    func testRefreshMarksTheActiveSurfaceAndOnlyThatOne() {
        let tabA = Tab(title: "Shell", cwd: "/tmp")
        let tabB = Tab(title: "Shell", cwd: "/tmp")
        let session = SessionGroup(id: UUID(), name: "s", tabs: [tabA, tabB], activeTabID: tabA.id, sortOrder: 0)
        let ws = Workspace(id: UUID(), name: "W", sessions: [session], activeSessionID: session.id)
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)

        let activeSurfaceID = tabB.rootPane.allSurfaceIDs().first
        let model = FleetViewModel()
        model.refresh(from: snap, activeSurfaceID: activeSurfaceID)

        XCTAssertEqual(model.items.count, 2)
        let activeItems = model.items.filter(\.isActive)
        XCTAssertEqual(activeItems.count, 1, "exactly one row must be marked active")
        XCTAssertEqual(activeItems.first?.tabID, tabB.id.uuidString)
    }

    @MainActor
    func testFilterTextMatchesTitleCwdAndAgentName() {
        let tab = Tab(
            title: "review-pr",
            cwd: "/Users/dev/kouen-terminal",
            agent: AgentSnapshot(kind: .codex, executable: "/bin/codex", pid: 1)
        )
        let session = SessionGroup(id: UUID(), name: "s", tabs: [tab], activeTabID: tab.id, sortOrder: 0)
        let ws = Workspace(id: UUID(), name: "kouen-terminal", sessions: [session], activeSessionID: session.id)
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)

        let model = FleetViewModel()
        model.refresh(from: snap)

        model.filterText = "codex"
        XCTAssertEqual(model.filteredItems.count, 1)

        model.filterText = "no-match-xyz"
        XCTAssertTrue(model.filteredItems.isEmpty)
    }

    // MARK: - [TS-P54-007] [FE-UT] Filter by Agents and Waiting
    @MainActor
    func testProjectTabFiltersAgentsAndWaiting() {
        let waitingAgentTab = Tab(
            title: "agent-waiting",
            cwd: "/tmp/a",
            status: .waiting,
            agent: AgentSnapshot(kind: .claudeCode, executable: "/bin/claude", pid: 1, activity: .awaiting)
        )
        let busyAgentTab = Tab(
            title: "agent-busy",
            cwd: "/tmp/b",
            status: .running,
            agent: AgentSnapshot(kind: .codex, executable: "/bin/codex", pid: 2, activity: .working)
        )
        let shellTab = Tab(title: "idle-shell", cwd: "/tmp/c")

        let session = SessionGroup(id: UUID(), name: "s", tabs: [waitingAgentTab, busyAgentTab, shellTab], activeTabID: shellTab.id, sortOrder: 0)
        let ws = Workspace(id: UUID(), name: "W", sessions: [session], activeSessionID: session.id)
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)

        let model = FleetViewModel()
        model.refresh(from: snap)

        XCTAssertEqual(model.items.count, 3)

        // All items
        XCTAssertEqual(model.itemsFor(filter: .all).count, 3)

        // Agents only (agentName != nil)
        let agentItems = model.itemsFor(filter: .agents)
        XCTAssertEqual(agentItems.count, 2)
        XCTAssertTrue(agentItems.allSatisfy { $0.agentName != nil })

        // Waiting only (isWaiting == true)
        let waitingItems = model.itemsFor(filter: .waiting)
        XCTAssertEqual(waitingItems.count, 1)
        XCTAssertEqual(waitingItems.first?.title, "agent-waiting")
    }

    /// Memory investigation (Nov 2026): `refresh` runs on every `snapshotChanged`, and this
    /// model is `@Observable` — an unconditional `items = ...` republishes even when nothing
    /// changed, rebuilding `FleetView`'s `List` and feeding the RenderBox churn seen in the
    /// heap snapshot. Re-refreshing with an identical snapshot must not republish.
    @MainActor
    func testRefreshWithUnchangedSnapshotDoesNotRepublishItems() {
        let tab = Tab(title: "shell", cwd: "/tmp")
        let session = SessionGroup(id: UUID(), name: "s", tabs: [tab], activeTabID: tab.id, sortOrder: 0)
        let ws = Workspace(id: UUID(), name: "W", sessions: [session], activeSessionID: session.id)
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)

        let model = FleetViewModel()
        model.refresh(from: snap)
        XCTAssertEqual(model.items.count, 1)

        let republishFlag = RepublishFlag()
        withObservationTracking {
            _ = model.items
        } onChange: {
            republishFlag.value = true
        }
        model.refresh(from: snap)

        XCTAssertFalse(republishFlag.value, "an unchanged snapshot must not reassign `items`")    }

    /// The guard must not be so greedy that a real change is swallowed — a tab that starts
    /// waiting after the first refresh still has to reach the list.
    @MainActor
    func testRefreshWithChangedSnapshotStillUpdatesItems() {
        let tab = Tab(title: "shell", cwd: "/tmp")
        let session = SessionGroup(id: UUID(), name: "s", tabs: [tab], activeTabID: tab.id, sortOrder: 0)
        let ws = Workspace(id: UUID(), name: "W", sessions: [session], activeSessionID: session.id)
        let model = FleetViewModel()
        model.refresh(from: SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id))
        XCTAssertEqual(model.waitingCount, 0)

        var waitingTab = Tab(title: "shell", cwd: "/tmp")
        waitingTab.status = .waiting
        let waitingSession = SessionGroup(id: session.id, name: "s", tabs: [waitingTab], activeTabID: waitingTab.id, sortOrder: 0)
        let waitingWS = Workspace(id: ws.id, name: "W", sessions: [waitingSession], activeSessionID: waitingSession.id)

        model.refresh(from: SessionSnapshot(workspaces: [waitingWS], activeWorkspaceID: ws.id))
        XCTAssertEqual(model.waitingCount, 1)
    }
}

