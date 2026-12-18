import Foundation
import XCTest
@testable import KouenApp
import KouenCore
import KouenIPC

@MainActor
final class ActivityAssertionManagerTests: XCTestCase {
    private var manager: ActivityAssertionManager!

    override func setUp() async throws {
        try await super.setUp()
        manager = ActivityAssertionManager()
    }

    override func tearDown() async throws {
        manager.releaseAll()
        manager = nil
        try await super.tearDown()
    }

    func testBeginAndEndActivity() {
        let key = "test-activity-1"
        XCTAssertFalse(manager.isAsserted(key: key))
        XCTAssertEqual(manager.activeAssertionCount, 0)

        manager.beginActivity(key: key, reason: "Testing activity assertion")
        XCTAssertTrue(manager.isAsserted(key: key))
        XCTAssertEqual(manager.activeAssertionCount, 1)

        // Duplicate beginActivity should be ignored (idempotent)
        manager.beginActivity(key: key, reason: "Testing activity assertion again")
        XCTAssertEqual(manager.activeAssertionCount, 1)

        manager.endActivity(key: key)
        XCTAssertFalse(manager.isAsserted(key: key))
        XCTAssertEqual(manager.activeAssertionCount, 0)
    }

    func testReleaseAssertionsForSurface() {
        let surfaceID = SurfaceID()
        let ptyKey = "pty-build:\(surfaceID.uuidString)"
        let agentKey = "agent:\(surfaceID.uuidString):1234"

        manager.beginActivity(key: ptyKey, surfaceID: surfaceID, reason: "Build")
        manager.beginActivity(key: agentKey, surfaceID: surfaceID, reason: "Agent")

        XCTAssertTrue(manager.isAsserted(key: ptyKey))
        XCTAssertTrue(manager.isAsserted(key: agentKey))

        // Simulating pane death / retire hook
        manager.releaseAssertions(forSurface: surfaceID)

        XCTAssertFalse(manager.isAsserted(key: ptyKey))
        XCTAssertFalse(manager.isAsserted(key: agentKey))
    }

    func testUpdateFromSnapshotReconcilesActiveAndFinished() {
        let surfaceID = SurfaceID()
        let leaf = PaneLeaf(surfaceID: surfaceID)
        let tab = Tab(
            id: UUID(),
            title: "Build Tab",
            cwd: "/tmp",
            status: .running,
            rootPane: .leaf(leaf),
            agent: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 999, activity: .working),
            currentCommand: "swift build"
        )
        let session = SessionGroup(id: UUID(), name: "Build Session", tabs: [tab])
        let workspace = Workspace(id: UUID(), name: "Dev Workspace", sessions: [session])
        let snapshot = SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id)

        manager.update(from: snapshot)

        let ptyKey = "pty-build:\(surfaceID.uuidString)"
        let agentKey = "agent:\(surfaceID.uuidString):999"

        XCTAssertTrue(manager.isAsserted(key: ptyKey))
        XCTAssertTrue(manager.isAsserted(key: agentKey))

        // Idle snapshot (finished build and agent)
        let idleTab = Tab(
            id: tab.id,
            title: "Build Tab",
            cwd: "/tmp",
            status: .idle,
            rootPane: .leaf(leaf),
            agent: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 999, activity: .idle)
        )
        let idleSession = SessionGroup(id: session.id, name: "Build Session", tabs: [idleTab])
        let idleWorkspace = Workspace(id: workspace.id, name: "Dev Workspace", sessions: [idleSession])
        let idleSnapshot = SessionSnapshot(workspaces: [idleWorkspace], activeWorkspaceID: workspace.id)

        manager.update(from: idleSnapshot)

        XCTAssertFalse(manager.isAsserted(key: ptyKey), "PTY build assertion should be released when tab becomes idle")
        XCTAssertFalse(manager.isAsserted(key: agentKey), "Agent assertion should be released when agent becomes idle")
    }

    func testSubagentActivityAssertions() {
        let surfaceID = SurfaceID()
        let leaf = PaneLeaf(surfaceID: surfaceID)
        let subagent = AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 888, activity: .working)
        let tab = Tab(
            id: UUID(),
            title: "Agent Tab",
            cwd: "/tmp",
            status: .idle,
            rootPane: .leaf(leaf),
            subagents: [subagent]
        )
        let session = SessionGroup(id: UUID(), name: "Agent Session", tabs: [tab])
        let workspace = Workspace(id: UUID(), name: "Dev Workspace", sessions: [session])
        let snapshot = SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id)

        manager.update(from: snapshot)

        let subagentKey = "subagent:\(surfaceID.uuidString):888"
        XCTAssertTrue(manager.isAsserted(key: subagentKey), "Working subagent must trigger activity assertion")

        manager.releaseAssertions(forSurface: surfaceID)
        XCTAssertFalse(manager.isAsserted(key: subagentKey), "Pane teardown must release subagent activity assertion")
    }

    func test_TS_2514_FE_IT_splitPanePaneAgentsAssertsOncePerWorkingSurface() {
        let s1 = SurfaceID()
        let s2 = SurfaceID()
        let rootPane = PaneNode.branch(
            direction: .horizontal,
            ratio: 0.5,
            first: .leaf(PaneLeaf(surfaceID: s1)),
            second: .leaf(PaneLeaf(surfaceID: s2))
        )
        let workingCodex = AgentSnapshot(kind: .codex, executable: "codex", pid: 4001, activity: .working)
        let idleClaude = AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 4002, activity: .idle)
        let tab = Tab(
            title: "Split",
            status: .idle,
            rootPane: rootPane,
            agent: workingCodex,
            paneAgents: [s1.uuidString: workingCodex, s2.uuidString: idleClaude],
            currentCommand: "zsh"
        )
        let snapshot = SessionSnapshot(workspaces: [
            Workspace(name: "WS", sessions: [SessionGroup(name: "Sess", tabs: [tab])])
        ])

        manager.update(from: snapshot)
        XCTAssertTrue(manager.isAsserted(key: "agent:\(s1.uuidString):4001"))
        XCTAssertFalse(manager.isAsserted(key: "agent:\(s2.uuidString):4001"), "Sibling idle pane must not duplicate working paneAgent assertion")
        XCTAssertFalse(manager.isAsserted(key: "agent:\(s2.uuidString):4002"))
        XCTAssertEqual(manager.activeAssertionCount, 1)

        // Pane teardown releases the working pane's assertion cleanly
        manager.releaseAssertions(forSurface: s1)
        XCTAssertEqual(manager.activeAssertionCount, 0)
    }
}

