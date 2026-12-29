import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

/// A tab with one leaf per `(kind, sessionID)` record; `live` is the kinds with a running agent.
func makeAgentTab(
    records: [(AgentKind, String?)],
    live: [AgentKind],
    activeIndex: Int = 0,
    title: String = "claude",
    cwd: String = "/tmp/aodd-aisdlc",
    gitBranch: String? = "main",
    taskName: String? = nil
) -> KouenIPC.Tab {
    let leaves = records.map { kind, sessionID in
        let surface = PaneSurface(
            id: UUID(),
            recovery: PaneRecoveryInfo(agentKind: kind, agentSessionID: sessionID, cwd: "/tmp/pane", preCrashActivity: .idle)
        )
        return PaneLeaf(id: UUID(), surfaces: [surface], activeSurfaceID: surface.id)
    }
    var root = PaneNode.leaf(leaves[0])
    for leaf in leaves.dropFirst() {
        root = .branch(direction: .horizontal, ratio: 0.5, first: root, second: .leaf(leaf))
    }
    var tab = KouenIPC.Tab(
        id: UUID(),
        title: title,
        cwd: cwd,
        rootPane: root,
        agent: live.first.map { AgentSnapshot(kind: $0, executable: "agent", pid: 1) },
        activePaneID: leaves[activeIndex].id
    )
    tab.gitBranch = gitBranch
    tab.taskName = taskName
    return tab
}

@MainActor
final class SessionNameLogicTests: XCTestCase {
    private func name(_ tab: KouenIPC.Tab, userNamed: Bool = false, agentTitle: String? = "Fix the login bug") -> SessionName {
        SessionNameLogic.name(for: tab, isUserNamed: userNamed, agentTitle: agentTitle)
    }

    // Behaviour 1
    func testTitleOrderIsUserNameThenTaskNameThenAgentTitleThenProject() {
        let tab = makeAgentTab(records: [(.claudeCode, "s1")], live: [.claudeCode], title: "Mine", taskName: "Task")
        XCTAssertEqual(name(tab, userNamed: true).title, "Mine")
        XCTAssertEqual(name(tab).title, "Task")

        let untasked = makeAgentTab(records: [(.claudeCode, "s1")], live: [.claudeCode], taskName: "")
        XCTAssertEqual(name(untasked).title, "Fix the login bug")
        XCTAssertEqual(name(untasked, agentTitle: nil).title, "aodd-aisdlc")
    }

    // Behaviour 2
    func testNamedTabsShowProjectAndBranchOnTheSecondLine() {
        let tab = makeAgentTab(records: [(.claudeCode, "s1")], live: [.claudeCode], title: "Mine")
        XCTAssertEqual(name(tab).subtitle, "aodd-aisdlc ⎇ main")
        XCTAssertEqual(name(tab, userNamed: true, agentTitle: nil).subtitle, "aodd-aisdlc ⎇ main")

        let tasked = makeAgentTab(records: [(.claudeCode, "s1")], live: [.claudeCode], gitBranch: nil, taskName: "Task")
        XCTAssertEqual(name(tasked, agentTitle: nil).subtitle, "aodd-aisdlc")
    }

    func testProjectNamedTabKeepsTodaysSecondLine() {
        let branched = makeAgentTab(records: [(.claudeCode, "s1")], live: [.claudeCode])
        XCTAssertEqual(name(branched, agentTitle: nil), SessionName(title: "aodd-aisdlc", subtitle: "⎇ main"))

        let branchless = makeAgentTab(records: [(.claudeCode, "s1")], live: [.claudeCode], gitBranch: "")
        XCTAssertEqual(name(branchless, agentTitle: nil), SessionName(title: "aodd-aisdlc", subtitle: nil))
    }

    // Behaviour 3
    func testHelpCarriesNameProjectAndBranch() {
        let tab = makeAgentTab(records: [(.claudeCode, "s1")], live: [.claudeCode])
        XCTAssertEqual(name(tab).help, "Fix the login bug\naodd-aisdlc ⎇ main")
    }

    // Behaviour 4
    func testNoSessionWithoutLiveAgentOfTheSameKindOrSessionID() {
        XCTAssertNil(SessionNameLogic.agentSession(for: makeAgentTab(records: [(.claudeCode, "s1")], live: [])))
        XCTAssertNil(SessionNameLogic.agentSession(for: makeAgentTab(records: [(.claudeCode, "s1")], live: [.codex])))
        XCTAssertNil(SessionNameLogic.agentSession(for: makeAgentTab(records: [(.claudeCode, nil)], live: [.claudeCode])))
        XCTAssertNil(SessionNameLogic.agentSession(for: makeAgentTab(records: [(.claudeCode, "  ")], live: [.claudeCode])))
    }

    func testLiveAgentInPaneAgentsIsEnough() {
        var tab = makeAgentTab(records: [(.codex, "c1")], live: [])
        let surface = tab.rootPane.allSurfaceIDs()[0].uuidString
        tab.paneAgents = [surface: AgentSnapshot(kind: .codex, executable: "codex", pid: 2)]
        XCTAssertEqual(SessionNameLogic.agentSession(for: tab)?.key, AgentSessionKey(kind: .codex, sessionID: "c1"))
    }

    func testSplitPanesPreferTheActivePaneThenAnyMatch() {
        let records: [(AgentKind, String?)] = [(.claudeCode, "left"), (.claudeCode, "right")]
        let right = makeAgentTab(records: records, live: [.claudeCode], activeIndex: 1)
        XCTAssertEqual(SessionNameLogic.agentSession(for: right)?.key.sessionID, "right")
        XCTAssertEqual(SessionNameLogic.agentSession(for: right)?.cwd, "/tmp/pane")

        let mixed = makeAgentTab(records: [(.claudeCode, "left"), (.codex, "c1")], live: [.claudeCode], activeIndex: 1)
        XCTAssertEqual(SessionNameLogic.agentSession(for: mixed)?.key.sessionID, "left")
    }

    func testExitedAgentInTheActivePaneDoesNotNameTheTab() {
        var tab = makeAgentTab(records: [(.claudeCode, "exited"), (.claudeCode, "running")], live: [.claudeCode])
        let running = tab.rootPane.allSurfaceIDs()[1].uuidString
        tab.paneAgents = [running: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 2)]
        XCTAssertEqual(SessionNameLogic.agentSession(for: tab)?.key.sessionID, "running")
    }

    func testAutomationPlaceholderYieldsToTheAgentTitle() {
        let tab = makeAgentTab(records: [(.claudeCode, "s1")], live: [.claudeCode], taskName: "Automation")
        XCTAssertEqual(name(tab).title, "Fix the login bug")
        XCTAssertEqual(name(tab, agentTitle: nil).title, "Automation")
    }
}
