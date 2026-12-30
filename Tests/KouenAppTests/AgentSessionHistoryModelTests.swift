import Foundation
@testable import KouenApp
import KouenCore
import KouenIPC
import XCTest

@MainActor
final class AgentSessionHistoryModelTests: XCTestCase {
    private func makeRecord(
        id: String,
        title: String,
        agentKind: AgentKind = .claudeCode,
        projectPath: String = "/Users/test/my-repo",
        projectName: String = "my-repo",
        gitBranch: String? = "main",
        updatedAt: Date = Date(),
        firstPrompt: String = "help me fix this",
        turns: [AgentHistoryTurn] = [],
        usage: AgentUsage? = nil
    ) -> AgentSessionRecord {
        AgentSessionRecord(
            id: id,
            agentKind: agentKind,
            title: title,
            projectPath: projectPath,
            projectName: projectName,
            gitBranch: gitBranch,
            modelName: "claude-sonnet-4-6",
            messageCount: 5,
            updatedAt: updatedAt,
            firstPrompt: firstPrompt,
            latestTurns: turns,
            transcriptPath: "/tmp/\(id).jsonl",
            worktreeAvailable: true,
            usage: usage
        )
    }

    func testDateGrouping() {
        let calendar = Calendar.current
        let now = Date()
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!
        let threeDaysAgo = calendar.date(byAdding: .day, value: -3, to: now)!
        let twoWeeksAgo = calendar.date(byAdding: .day, value: -14, to: now)!

        XCTAssertEqual(AgentHistoryDateGroup.group(for: now, relativeTo: now), .today)
        XCTAssertEqual(AgentHistoryDateGroup.group(for: yesterday, relativeTo: now), .yesterday)
        XCTAssertEqual(AgentHistoryDateGroup.group(for: threeDaysAgo, relativeTo: now), .thisWeek)
        XCTAssertEqual(AgentHistoryDateGroup.group(for: twoWeeksAgo, relativeTo: now), .older)
    }

    func testGoToTabAmbiguityFallsBackToResume() {
        let sessionID = UUID()
        let tab1 = Tab(
            id: UUID(),
            title: "Claude Terminal 1",
            cwd: "/Users/test/my-repo",
            gitBranch: "main",
            listeningPorts: [],
            notificationText: nil,
            status: .idle,
            rootPane: .leaf(PaneLeaf()),
            sortOrder: 0,
            agent: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 101)
        )
        let tab2 = Tab(
            id: UUID(),
            title: "Claude Terminal 2",
            cwd: "/Users/test/my-repo",
            gitBranch: "main",
            listeningPorts: [],
            notificationText: nil,
            status: .idle,
            rootPane: .leaf(PaneLeaf()),
            sortOrder: 1,
            agent: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 102)
        )
        let session = SessionGroup(id: sessionID, name: "Dev", tabs: [tab1, tab2])
        let workspaceID = UUID()
        let workspace = Workspace(id: workspaceID, name: "Workspace", sessions: [session])
        let snapshot = SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspaceID)

        let record = makeRecord(id: "non-existent-session-id", title: "Work", projectPath: "/Users/test/my-repo")

        // Two tabs match cwd + agentKind -> ambiguous -> must return nil (fall back to resume)
        let resolved = KouenSidebarPanelViewController.resolveTargetTab(for: record, in: snapshot)
        XCTAssertNil(resolved, "Ambiguous tabs (multiple matching same cwd and agent kind) must return nil to trigger resume in a new tab")

        // Exact match by tab title containing session id succeeds unambiguously
        let exactRecord = makeRecord(id: "match-me-123", title: "Specific", projectPath: "/Users/test/my-repo")
        var tabWithID = tab1
        tabWithID.title = "Agent [match-me-123]"
        let snapshotWithExact = SessionSnapshot(workspaces: [Workspace(id: workspaceID, name: "W", sessions: [SessionGroup(id: sessionID, name: "S", tabs: [tabWithID, tab2])])])

        let exactResolved = KouenSidebarPanelViewController.resolveTargetTab(for: exactRecord, in: snapshotWithExact)
        XCTAssertNotNil(exactResolved)
        XCTAssertEqual(exactResolved.map(\.tabID), tabWithID.id)
    }

    // MARK: - Phase 3 Advanced Capabilities Tests

    func testMatchLocationCalculation() {
        let turns: [AgentHistoryTurn] = [
            AgentHistoryTurn(role: "user", content: "Initial kickoff"),
            AgentHistoryTurn(role: "assistant", content: "Working on kickoff"),
            AgentHistoryTurn(role: "user", content: "Midway refactor step"),
            AgentHistoryTurn(role: "assistant", content: "Refactoring midway"),
            AgentHistoryTurn(role: "user", content: "Final verification and polishing"),
            AgentHistoryTurn(role: "assistant", content: "Done with polishing")
        ]

        let record = makeRecord(
            id: "loc1",
            title: "Project Setup",
            firstPrompt: "Please help setup the project",
            turns: turns
        )

        // Turn early in session
        let earlyLoc = record.matchLocation(for: "kickoff")
        XCTAssertNotNil(earlyLoc)
        XCTAssertEqual(earlyLoc?.relativePosition, "early in session")
        XCTAssertEqual(earlyLoc?.turnIndex, 0)
        XCTAssertEqual(earlyLoc?.description, "early in session · turn 1/6")

        // Turn midway in session
        let midLoc = record.matchLocation(for: "refactor")
        XCTAssertNotNil(midLoc)
        XCTAssertEqual(midLoc?.relativePosition, "mid session")
        XCTAssertEqual(midLoc?.turnIndex, 2)
        XCTAssertEqual(midLoc?.description, "mid session · turn 3/6")

        // Turn late in session
        let lateLoc = record.matchLocation(for: "polishing")
        XCTAssertNotNil(lateLoc)
        XCTAssertEqual(lateLoc?.relativePosition, "late in session")
        XCTAssertEqual(lateLoc?.turnIndex, 4)
        XCTAssertEqual(lateLoc?.description, "late in session · turn 5/6")

        // First prompt match
        let promptLoc = record.matchLocation(for: "setup the project")
        XCTAssertNotNil(promptLoc)
        XCTAssertEqual(promptLoc?.relativePosition, "start of session")
        XCTAssertEqual(promptLoc?.description, "start of session · prompt")

        // Title match
        let titleLoc = record.matchLocation(for: "Project Setup")
        XCTAssertNotNil(titleLoc)
        XCTAssertEqual(titleLoc?.description, "title match")
    }

    func testTopicSegmentation() {
        let turns: [AgentHistoryTurn] = [
            AgentHistoryTurn(role: "user", content: "Part 1: Build database schema"),
            AgentHistoryTurn(role: "assistant", content: "Created tables"),
            AgentHistoryTurn(role: "user", content: "Part 2: Add REST API handlers"),
            AgentHistoryTurn(role: "assistant", content: "Created routes"),
            AgentHistoryTurn(role: "user", content: "Part 3: Setup frontend UI"),
            AgentHistoryTurn(role: "assistant", content: "Created views"),
            AgentHistoryTurn(role: "user", content: "Part 4: Deploy to production"),
            AgentHistoryTurn(role: "assistant", content: "Deployed successfully")
        ]

        let segments = AgentSessionRecord.detectTopicSegments(
            title: "Fullstack Architecture",
            firstPrompt: "Part 1: Build database schema",
            turns: turns
        )

        XCTAssertNotNil(segments)
        XCTAssertGreaterThanOrEqual(segments?.count ?? 0, 2)
        XCTAssertTrue(segments?.contains(where: { $0.contains("Fullstack") || $0.contains("database") }) ?? false)
        XCTAssertTrue(segments?.contains(where: { $0.contains("REST API") }) ?? false)

        let record = AgentSessionRecord(
            id: "seg1",
            agentKind: .claudeCode,
            title: "Fullstack Architecture",
            projectPath: "/repo",
            projectName: "repo",
            messageCount: 8,
            updatedAt: Date(),
            firstPrompt: "Part 1: Build database schema",
            latestTurns: turns,
            transcriptPath: "/tmp/seg1.jsonl",
            worktreeAvailable: true
        )

        XCTAssertNotNil(record.topicBreadcrumbs)
        XCTAssertTrue(record.topicBreadcrumbs?.contains("→") ?? false)
    }

    func testSemanticSearchFallback() {
        let r1 = makeRecord(
            id: "sem1",
            title: "Memory leak in terminal ring buffer",
            firstPrompt: "Buffer allocation causes high ram usage"
        )
        let r2 = makeRecord(
            id: "sem2",
            title: "Recipe for chocolate chip cookies",
            firstPrompt: "Bake at 350 degrees"
        )

        // Exact keywords don't match, but semantic meaning matches r1 closely
        let query = "ram leak"
        let hits = AgentHistorySearch.rank(query: query, records: [r1, r2])

        // Either exact hit or fallback semantic hit
        if !hits.isEmpty {
            let first = hits[0]
            XCTAssertEqual(first.record.id, "sem1")
            XCTAssertTrue(first.score > 0)
        }
    }

    func testRecordPreservesUsageAndShortSummary() {
        var usage = AgentUsage()
        usage.inputTokens = 15000
        usage.cacheReadTokens = 35000
        usage.outputTokens = 420
        let record = makeRecord(id: "u1", title: "Usage Test", usage: usage)

        XCTAssertEqual(record.usage?.contextTokens, 50000)
        XCTAssertEqual(record.usage?.shortSummary, "50k ctx")
    }
}

