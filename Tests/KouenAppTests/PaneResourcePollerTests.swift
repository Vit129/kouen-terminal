import Foundation
import KouenCore
import KouenIPC
import XCTest
@testable import KouenApp

final class PaneResourcePollerTests: XCTestCase {
    func testDecodesProcStatsJSONWithAliveAndMissingRoots() throws {
        let json = """
        {
          "generatedAt": "2026-12-03T11:19:44.834Z",
          "roots": [
            {
              "pid": 4201,
              "alive": true,
              "cpuPercent": 12.4,
              "rssBytes": 880803840,
              "processCount": 3,
              "top": {
                "pid": 4209,
                "command": "node",
                "cpuPercent": 11.8,
                "rssBytes": 650117120
              }
            },
            {
              "pid": 99999,
              "alive": false,
              "cpuPercent": 0,
              "rssBytes": 0,
              "processCount": 0,
              "top": null
            }
          ]
        }
        """

        let snapshot = try ProcStatsSnapshot.decode(from: Data(json.utf8))
        XCTAssertEqual(snapshot.roots.count, 2)
        XCTAssertTrue(snapshot.roots[0].alive)
        XCTAssertEqual(snapshot.roots[0].pid, 4201)
        XCTAssertEqual(snapshot.roots[0].cpuPercent, 12.4)
        XCTAssertEqual(snapshot.roots[0].rssBytes, 880_803_840)
        XCTAssertEqual(snapshot.roots[0].processCount, 3)
        XCTAssertEqual(snapshot.roots[0].top?.command, "node")
        XCTAssertEqual(snapshot.roots[0].top?.pid, 4209)
        XCTAssertFalse(snapshot.roots[1].alive)
        XCTAssertNil(snapshot.roots[1].top)
    }

    func testPerSessionAggregationSumsPanesAndFormatsLabelAndTooltip() {
        let sessionID = UUID()
        let s1 = UUID()
        let s2 = UUID()

        let panes = [
            PaneResourceStats(
                surfaceID: s1,
                paneLabel: "claude",
                pid: 101,
                cpuPercent: 7.4,
                rssBytes: 500 * 1024 * 1024,
                processCount: 2,
                top: .init(pid: 102, command: "claude", cpuPercent: 7.0, rssBytes: 400 * 1024 * 1024)
            ),
            PaneResourceStats(
                surfaceID: s2,
                paneLabel: "codex",
                pid: 201,
                cpuPercent: 5.0,
                rssBytes: 340 * 1024 * 1024,
                processCount: 1,
                top: .init(pid: 201, command: "codex", cpuPercent: 5.0, rssBytes: 340 * 1024 * 1024)
            )
        ]

        let summary = SessionResourceSummary.summarize(sessionID: sessionID, panes: panes, cpuStreak: 0)
        XCTAssertNotNil(summary)
        XCTAssertEqual(summary?.labelText, "12% · 840 MB")
        XCTAssertFalse(summary?.isWarning ?? true)

        let tooltip = summary?.tooltipText ?? ""
        XCTAssertTrue(tooltip.contains("claude: 7% · 500 MB · top: claude (7%, 400 MB)"))
        XCTAssertTrue(tooltip.contains("codex: 5% · 340 MB · top: codex (5%, 340 MB)"))
    }

    func testThresholdLogicForSustainedCPUAndRSSLimit() {
        let sessionID = UUID()
        let surfaceID = UUID()

        // CPU > 80% on single poll -> NOT amber yet; sustained 2 polls -> amber; drops <= 80% -> clears
        var streak = SessionResourceSummary.nextCPUStreak(previous: 0, cpuPercent: 85)
        XCTAssertEqual(streak, 1)
        let firstHighCPU = SessionResourceSummary.summarize(
            sessionID: sessionID,
            panes: [.init(surfaceID: surfaceID, paneLabel: "claude", pid: 10, cpuPercent: 85, rssBytes: 512 * 1024 * 1024, processCount: 1, top: nil)],
            cpuStreak: streak
        )
        XCTAssertFalse(firstHighCPU?.isWarning ?? true)

        streak = SessionResourceSummary.nextCPUStreak(previous: streak, cpuPercent: 81)
        XCTAssertEqual(streak, PaneResourceThresholds.cpuWarningSustainedPolls)
        let secondHighCPU = SessionResourceSummary.summarize(
            sessionID: sessionID,
            panes: [.init(surfaceID: surfaceID, paneLabel: "claude", pid: 10, cpuPercent: 81, rssBytes: 512 * 1024 * 1024, processCount: 1, top: nil)],
            cpuStreak: streak
        )
        XCTAssertTrue(secondHighCPU?.isWarning ?? false)

        streak = SessionResourceSummary.nextCPUStreak(previous: streak, cpuPercent: 80)
        XCTAssertEqual(streak, 0)
        let cooledDown = SessionResourceSummary.summarize(
            sessionID: sessionID,
            panes: [.init(surfaceID: surfaceID, paneLabel: "claude", pid: 10, cpuPercent: 80, rssBytes: 512 * 1024 * 1024, processCount: 1, top: nil)],
            cpuStreak: streak
        )
        XCTAssertFalse(cooledDown?.isWarning ?? true)

        // RSS > 4 GB -> amber immediately even on poll 1 with low CPU
        let over4GB = PaneResourceThresholds.rssWarningBytes + 1024 * 1024
        let highMemory = SessionResourceSummary.summarize(
            sessionID: sessionID,
            panes: [.init(surfaceID: surfaceID, paneLabel: "claude", pid: 10, cpuPercent: 5, rssBytes: over4GB, processCount: 1, top: nil)],
            cpuStreak: 0
        )
        XCTAssertTrue(highMemory?.isWarning ?? false)
        XCTAssertEqual(highMemory?.labelText, "5% · 4.0 GB")
    }

    @MainActor
    func testMissingCLIProducesEmptyStateAndLogsOnlyOnce() async {
        let (snapshot, _, _) = makeSnapshotWithAgentPanes()
        var logs: [String] = []

        let poller = PaneResourcePoller(
            snapshotProvider: { snapshot },
            settingsPathProvider: { nil },
            cliResolver: { _ in nil },
            shouldPoll: { true },
            runner: { _, _ in
                XCTFail("Runner must not be invoked when CLI is missing")
                return ProcessResult(exitCode: 0, stdout: "")
            },
            logMessage: { logs.append($0) }
        )

        await poller.refresh()
        await poller.refresh()
        await poller.refresh()

        XCTAssertTrue(poller.statsBySurface.isEmpty)
        XCTAssertTrue(poller.summariesBySession.isEmpty)
        XCTAssertEqual(logs.count, 1)
    }

    @MainActor
    func testPollerAggregatesMultiPaneSessionAndSustainedWarningAcrossPolls() async {
        let (snapshot, sessionID, surfaceIDs) = makeSnapshotWithAgentPanes()
        let firstJSON = """
        {
          "generatedAt": "2026-12-03T11:20:00Z",
          "roots": [
            {"pid": 111, "alive": true, "cpuPercent": 50.0, "rssBytes": 524288000, "processCount": 2, "top": {"pid": 112, "command": "claude", "cpuPercent": 45.0, "rssBytes": 400000000}},
            {"pid": 222, "alive": true, "cpuPercent": 40.0, "rssBytes": 314572800, "processCount": 1, "top": {"pid": 222, "command": "codex", "cpuPercent": 40.0, "rssBytes": 314572800}}
          ]
        }
        """
        let secondJSON = """
        {
          "generatedAt": "2026-12-03T11:20:05Z",
          "roots": [
            {"pid": 111, "alive": true, "cpuPercent": 55.0, "rssBytes": 524288000, "processCount": 2, "top": {"pid": 112, "command": "claude", "cpuPercent": 50.0, "rssBytes": 400000000}},
            {"pid": 222, "alive": true, "cpuPercent": 35.0, "rssBytes": 314572800, "processCount": 1, "top": {"pid": 222, "command": "codex", "cpuPercent": 35.0, "rssBytes": 314572800}}
          ]
        }
        """
        let box = PollCountBox(responses: [firstJSON, secondJSON])

        let poller = PaneResourcePoller(
            snapshotProvider: { snapshot },
            settingsPathProvider: { "/fake/agent-bridge" },
            cliResolver: { $0 },
            shouldPoll: { true },
            runner: { executable, arguments in
                XCTAssertEqual(executable, "/fake/agent-bridge")
                XCTAssertEqual(arguments, ["proc-stats", "--json", "--pid", "111", "--pid", "222"])
                let payload = box.next()
                return ProcessResult(exitCode: 0, stdout: payload)
            },
            logMessage: { XCTFail("Unexpected log: \($0)") }
        )

        await poller.refresh()
        XCTAssertEqual(poller.statsBySurface.count, 2)
        XCTAssertEqual(poller.statsBySurface[surfaceIDs[0]]?.cpuPercent, 50.0)
        XCTAssertEqual(poller.statsBySurface[surfaceIDs[1]]?.cpuPercent, 40.0)
        let firstSummary = poller.summary(for: sessionID)
        XCTAssertEqual(firstSummary?.labelText, "90% · 800 MB")
        XCTAssertFalse(firstSummary?.isWarning ?? true)

        await poller.refresh()
        let secondSummary = poller.summary(for: sessionID)
        XCTAssertEqual(secondSummary?.labelText, "90% · 800 MB")
        XCTAssertTrue(secondSummary?.isWarning ?? false)
    }

    @MainActor
    func testPausedWhenWindowHiddenAndOmittedWhenDead() async {
        let (snapshot, sessionID, _) = makeSnapshotWithAgentPanes()

        let pausedPoller = PaneResourcePoller(
            pollInterval: 60,
            snapshotProvider: { snapshot },
            settingsPathProvider: { "/fake/agent-bridge" },
            cliResolver: { $0 },
            shouldPoll: { false },
            runner: { _, _ in
                XCTFail("Runner must not be invoked when paused")
                return ProcessResult(exitCode: 0, stdout: "")
            },
            logMessage: { _ in }
        )
        pausedPoller.start()
        await Task.yield()
        pausedPoller.stop()
        XCTAssertTrue(pausedPoller.statsBySurface.isEmpty)

        let deadJSON = """
        {
          "generatedAt": "2026-12-03T11:20:00Z",
          "roots": [
            {"pid": 111, "alive": false, "cpuPercent": 0, "rssBytes": 0, "processCount": 0, "top": null},
            {"pid": 222, "alive": false, "cpuPercent": 0, "rssBytes": 0, "processCount": 0, "top": null}
          ]
        }
        """
        let activePoller = PaneResourcePoller(
            snapshotProvider: { snapshot },
            settingsPathProvider: { "/fake/agent-bridge" },
            cliResolver: { $0 },
            shouldPoll: { true },
            runner: { _, _ in ProcessResult(exitCode: 0, stdout: deadJSON) },
            logMessage: { XCTFail("Unexpected log: \($0)") }
        )
        await activePoller.refresh()
        XCTAssertTrue(activePoller.statsBySurface.isEmpty)
        XCTAssertNil(activePoller.summary(for: sessionID))
    }

    @MainActor
    func testCollectTargetsIncludesPlainShellPanesAndPrefersSurfacePIDOverAgentPID() {
        let shellSurfaceID = UUID()
        let agentSurfaceID = UUID()
        let shellSurf = PaneSurface(id: shellSurfaceID, title: "zsh", label: "Build", pid: 501)
        let agentSurf = PaneSurface(id: agentSurfaceID, title: "claude", label: nil, pid: 601)
        let leaf1 = PaneLeaf(id: UUID(), surfaces: [shellSurf], activeSurfaceID: shellSurfaceID)
        let leaf2 = PaneLeaf(id: UUID(), surfaces: [agentSurf], activeSurfaceID: agentSurfaceID)
        let agentSnap = AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 699, activity: .working)
        let tab = Tab(
            id: UUID(),
            title: "Work",
            cwd: "/tmp/repo",
            rootPane: .branch(direction: .horizontal, ratio: 0.5, first: .leaf(leaf1), second: .leaf(leaf2)),
            agent: agentSnap,
            paneAgents: [agentSurfaceID.uuidString: agentSnap],
            activePaneID: leaf1.id
        )
        let session = SessionGroup(id: UUID(), name: "feat", tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "Main", sessions: [session], activeSessionID: session.id)
        let snapshot = SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id)

        let targets = PaneResourcePoller.collectTargets(from: snapshot)
        XCTAssertEqual(targets.count, 2)
        XCTAssertEqual(targets.map(\.surfaceID), [shellSurfaceID, agentSurfaceID])
        XCTAssertEqual(targets.map(\.pid), [501, 601])
        XCTAssertEqual(targets.map(\.paneLabel), ["Build", "Claude Code"])
    }

    @MainActor
    func testTabDisplayTitlePrefersProjectNameOverAgentTitle() {
        let worktreeTab = Tab(
            id: UUID(),
            title: "agy",
            cwd: "/Users/dev/Git/kouen-terminal/.kouen-worktrees/feat-x",
            parentRepoPath: "/Users/dev/Git/kouen-terminal"
        )
        XCTAssertEqual(tabDisplayTitle(worktreeTab), "kouen-terminal")

        let repoTab = Tab(
            id: UUID(),
            title: "claude",
            cwd: "/Users/dev/Git/my-project"
        )
        XCTAssertEqual(tabDisplayTitle(repoTab), "my-project")
    }

    private func makeSnapshotWithAgentPanes() -> (SessionSnapshot, SessionID, [SurfaceID]) {
        let s1 = UUID()
        let s2 = UUID()
        let surf1 = PaneSurface(id: s1, title: "claude", label: "Agent 1")
        let surf2 = PaneSurface(id: s2, title: "codex", label: "Agent 2")
        let leaf1 = PaneLeaf(id: UUID(), surfaces: [surf1], activeSurfaceID: s1)
        let leaf2 = PaneLeaf(id: UUID(), surfaces: [surf2], activeSurfaceID: s2)
        let snap1 = AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 111, activity: .working)
        let snap2 = AgentSnapshot(kind: .codex, executable: "codex", pid: 222, activity: .working)
        let tab = Tab(
            id: UUID(),
            title: "Work",
            cwd: "/tmp/repo",
            rootPane: .branch(direction: .horizontal, ratio: 0.5, first: .leaf(leaf1), second: .leaf(leaf2)),
            agent: snap1,
            paneAgents: [s1.uuidString: snap1, s2.uuidString: snap2],
            activePaneID: leaf1.id
        )
        let session = SessionGroup(id: UUID(), name: "feat", tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "Main", sessions: [session], activeSessionID: session.id)
        return (SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id), session.id, [s1, s2])
    }
}

private final class PollCountBox: @unchecked Sendable {
    private let lock = NSLock()
    private let responses: [String]
    private var index = 0

    init(responses: [String]) {
        self.responses = responses
    }

    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        let value = responses[min(index, responses.count - 1)]
        index += 1
        return value
    }
}
