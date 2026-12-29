import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

@MainActor
final class NeedYouLogicTests: XCTestCase {
    private func makeLeaf(surfaceID: SurfaceID) -> PaneLeaf {
        PaneLeaf(
            id: UUID(),
            surfaceID: surfaceID,
            surfaces: [PaneSurface(id: surfaceID, title: "Shell")],
            activeSurfaceID: surfaceID
        )
    }

    private func makeSplitTab(
        status: TabStatus,
        s1: SurfaceID,
        s2: SurfaceID,
        paneAgents: [String: AgentSnapshot]?,
        notificationText: String? = nil,
        title: String = "Tab"
    ) -> KouenIPC.Tab {
        let root: PaneNode = .branch(
            direction: .horizontal,
            ratio: 0.5,
            first: .leaf(makeLeaf(surfaceID: s1)),
            second: .leaf(makeLeaf(surfaceID: s2))
        )
        return KouenIPC.Tab(
            id: UUID(),
            title: title,
            cwd: "/tmp/project",
            gitBranch: "main",
            notificationText: notificationText,
            status: status,
            rootPane: root,
            paneAgents: paneAgents
        )
    }

    private func makeSnapshot(tabs: [KouenIPC.Tab]) -> SessionSnapshot {
        let session = SessionGroup(id: UUID(), tabs: tabs, activeTabID: tabs.first?.id)
        let ws = Workspace(id: UUID(), name: "W", sessions: [session], activeSessionID: session.id)
        return SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)
    }

    // Behaviour 1: filtering waiting/error only (excluding done/idle/running) and sorting oldest first
    func testBuildsWaitingAndErrorTabsOldestFirstAndExcludesDone() {
        let base = Date(timeIntervalSince1970: 1_000)
        let sNew = SurfaceID()
        let sOld = SurfaceID()
        let sMid = SurfaceID()
        let sDone = SurfaceID()

        let newestWaiting = KouenIPC.Tab(
            title: "Newest",
            status: .waiting,
            rootPane: .leaf(makeLeaf(surfaceID: sNew)),
            agent: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 1, activity: .awaiting, lastActivityAt: base.addingTimeInterval(300))
        )
        let oldestWaiting = KouenIPC.Tab(
            title: "Oldest",
            status: .waiting,
            rootPane: .leaf(makeLeaf(surfaceID: sOld)),
            agent: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 2, activity: .awaiting, lastActivityAt: base.addingTimeInterval(10))
        )
        let middleError = KouenIPC.Tab(
            title: "Error",
            status: .error,
            rootPane: .leaf(makeLeaf(surfaceID: sMid)),
            agent: AgentSnapshot(kind: .codex, executable: "codex", pid: 3, activity: .errored, lastActivityAt: base.addingTimeInterval(100))
        )
        let doneTab = KouenIPC.Tab(
            title: "Done",
            status: .done,
            rootPane: .leaf(makeLeaf(surfaceID: sDone)),
            agent: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 4, activity: .idle, lastActivityAt: base)
        )
        let idleTab = KouenIPC.Tab(title: "Idle", status: .idle)
        let runningTab = KouenIPC.Tab(title: "Running", status: .running)

        let snapshot = makeSnapshot(tabs: [newestWaiting, doneTab, middleError, idleTab, oldestWaiting, runningTab])
        let items = NeedYouLogic.buildItems(snapshot: snapshot) { tab in
            SessionName(title: tab.title, subtitle: "project ⎇ main")
        }

        XCTAssertEqual(items.map(\.name), ["Oldest", "Error", "Newest"])
        XCTAssertEqual(items.map(\.surfaceID), [sOld, sMid, sNew])
        XCTAssertEqual(items.first?.projectAndBranch, "project ⎇ main")
    }

    // Behaviour 1: split-tab pane resolution (awaiting/errored, single agent fallback, ambiguous -> nil)
    func testSplitTabResolvesMarkedPaneOrSoleAgentOrNilWhenAmbiguous() {
        let base = Date(timeIntervalSince1970: 2_000)
        let (s1, s2) = (SurfaceID(), SurfaceID())

        let markedTab = makeSplitTab(
            status: .waiting,
            s1: s1,
            s2: s2,
            paneAgents: [
                s1.uuidString: AgentSnapshot(kind: .codex, executable: "codex", pid: 1, activity: .working, lastActivityAt: base),
                s2.uuidString: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 2, activity: .awaiting, lastActivityAt: base),
            ],
            title: "Marked"
        )
        let soleAgentTab = makeSplitTab(
            status: .waiting,
            s1: s1,
            s2: s2,
            paneAgents: [
                s2.uuidString: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 3, activity: .idle, lastActivityAt: base.addingTimeInterval(10)),
            ],
            title: "Sole"
        )
        let ambiguousTwoWorkingTab = makeSplitTab(
            status: .waiting,
            s1: s1,
            s2: s2,
            paneAgents: [
                s1.uuidString: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 4, activity: .working, lastActivityAt: base.addingTimeInterval(20)),
                s2.uuidString: AgentSnapshot(kind: .codex, executable: "codex", pid: 5, activity: .working, lastActivityAt: base.addingTimeInterval(20)),
            ],
            title: "AmbiguousWorking"
        )
        let ambiguousTwoAwaitingTab = makeSplitTab(
            status: .waiting,
            s1: s1,
            s2: s2,
            paneAgents: [
                s1.uuidString: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 6, activity: .awaiting, lastActivityAt: base.addingTimeInterval(30)),
                s2.uuidString: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 7, activity: .awaiting, lastActivityAt: base.addingTimeInterval(30)),
            ],
            title: "AmbiguousAwaiting"
        )
        let erroredTab = makeSplitTab(
            status: .error,
            s1: s1,
            s2: s2,
            paneAgents: [
                s1.uuidString: AgentSnapshot(kind: .codex, executable: "codex", pid: 8, activity: .errored, lastActivityAt: base.addingTimeInterval(40)),
                s2.uuidString: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 9, activity: .working, lastActivityAt: base.addingTimeInterval(40)),
            ],
            title: "Errored"
        )

        let items = NeedYouLogic.buildItems(
            snapshot: makeSnapshot(tabs: [markedTab, soleAgentTab, ambiguousTwoWorkingTab, ambiguousTwoAwaitingTab, erroredTab])
        ) { tab in
            SessionName(title: tab.title, subtitle: nil)
        }
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })

        XCTAssertEqual(byName["Marked"]?.surfaceID, s2)
        XCTAssertEqual(byName["Marked"]?.agentKind, .claudeCode)
        XCTAssertEqual(byName["Sole"]?.surfaceID, s2)
        XCTAssertNil(byName["AmbiguousWorking"]?.surfaceID)
        XCTAssertNil(byName["AmbiguousAwaiting"]?.surfaceID)
        XCTAssertEqual(byName["Errored"]?.surfaceID, s1)
        XCTAssertEqual(byName["Errored"]?.agentKind, .codex)
    }

    // Behaviour 3: last 8 non-empty lines, trimming blank lines and stripping escape/control chars
    func testLastScreenLinesTrimsBlankLinesStripsControlsAndKeepsLastEight() {
        let raw = (1...12).map { i in
            "\u{1B}[33mline \(i)\u{1B}[0m\u{07}   \n\n   \t  \n"
        }.joined()

        let lines = NeedYouLogic.lastScreenLines(from: raw)
        XCTAssertEqual(lines.count, 8)
        XCTAssertEqual(lines, (5...12).map { "line \($0)" })
    }

    func testFormatAge() {
        let now = Date(timeIntervalSince1970: 100_000)
        XCTAssertNil(NeedYouLogic.formatAge(since: nil, now: now))
        XCTAssertEqual(NeedYouLogic.formatAge(since: now.addingTimeInterval(-15), now: now), "15s")
        XCTAssertEqual(NeedYouLogic.formatAge(since: now.addingTimeInterval(-240), now: now), "4m")
        XCTAssertEqual(NeedYouLogic.formatAge(since: now.addingTimeInterval(-7200), now: now), "2h")
        XCTAssertEqual(NeedYouLogic.formatAge(since: now.addingTimeInterval(-172800), now: now), "2d")
    }

    func testReasonLabelForErrorPromptAndFallback() {
        XCTAssertEqual(NeedYouLogic.reasonLabel(status: .error, hasPrompt: false), "Failed")
        XCTAssertEqual(NeedYouLogic.reasonLabel(status: .error, hasPrompt: true), "Failed")
        XCTAssertEqual(NeedYouLogic.reasonLabel(status: .waiting, hasPrompt: true), "Needs approval")
        XCTAssertEqual(NeedYouLogic.reasonLabel(status: .waiting, hasPrompt: false), "Waiting for you")
        XCTAssertEqual(NeedYouLogic.reasonLabel(status: .running, hasPrompt: false), "Waiting for you")
    }

    func testShouldShowChangesButton() {
        XCTAssertFalse(NeedYouLogic.shouldShowChangesButton(isSessionFirstLayout: true, isDirty: nil))
        XCTAssertFalse(NeedYouLogic.shouldShowChangesButton(isSessionFirstLayout: true, isDirty: false))
        XCTAssertTrue(NeedYouLogic.shouldShowChangesButton(isSessionFirstLayout: true, isDirty: true))
        XCTAssertFalse(NeedYouLogic.shouldShowChangesButton(isSessionFirstLayout: false, isDirty: true))
        XCTAssertFalse(NeedYouLogic.shouldShowChangesButton(isSessionFirstLayout: false, isDirty: false))
        XCTAssertFalse(NeedYouLogic.shouldShowChangesButton(isSessionFirstLayout: false, isDirty: nil))
    }
}
