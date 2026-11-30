@testable import KouenApp
import KouenCore
import XCTest

final class HistorySessionDetailsRecoveryTests: XCTestCase {
    private func record(count: Int, turns: [AgentHistoryTurn]) -> AgentSessionRecord {
        AgentSessionRecord(
            id: "s1", agentKind: .codex, title: "t", projectPath: "/p", projectName: "p",
            messageCount: count, updatedAt: Date(timeIntervalSince1970: 1), firstPrompt: "",
            latestTurns: turns, transcriptPath: "/t/s1", worktreeAvailable: true
        )
    }

    /// A new message on a session whose turns all carry a project must not re-read the transcript.
    func test_TS_2912_FE_UT_NewMessageDoesNotChangeKeyWhenAllTurnsHaveProject() {
        let turns = [AgentHistoryTurn(role: "YOU", content: "a", projectPath: "/p")]
        XCTAssertEqual(
            HistorySessionDetailsView.recoveryKey(for: record(count: 5, turns: turns)),
            HistorySessionDetailsView.recoveryKey(for: record(count: 6, turns: turns)))
    }

    /// While a turn still lacks a project, growth re-recovers; another session always does.
    func test_TS_2913_FE_UT_KeyChangesWhenSessionOrUnrecoveredGrowth() {
        let missing = [AgentHistoryTurn(role: "YOU", content: "a")]
        XCTAssertNotEqual(
            HistorySessionDetailsView.recoveryKey(for: record(count: 5, turns: missing)),
            HistorySessionDetailsView.recoveryKey(for: record(count: 6, turns: missing)))
    }

    /// Switching sessions must not show the previous session's recovered headers.
    func test_TS_2914_FE_UT_RecoveryFromOtherSessionIsNotShown() {
        let stored: (id: String, value: Int)? = ("s1", 7)
        XCTAssertEqual(HistorySessionDetailsView.visibleRecovery(stored, currentID: "s1"), 7)
        XCTAssertNil(HistorySessionDetailsView.visibleRecovery(stored, currentID: "s2"))
    }
}
