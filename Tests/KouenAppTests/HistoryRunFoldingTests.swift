import Foundation
import KouenCore
import XCTest
@testable import KouenApp

final class HistoryRunFoldingTests: XCTestCase {
    private func record(_ id: String, _ prompt: String, kind: AgentKind = .antigravity, path: String = "/tmp/p", live: String? = nil) -> AgentSessionRecord {
        AgentSessionRecord(id: id, agentKind: kind, title: prompt, projectPath: path, projectName: "p", messageCount: 3,
                           updatedAt: Date(), firstPrompt: prompt, transcriptPath: "/tmp/\(id)", worktreeAvailable: true, liveStatus: live)
    }
    private let brief = "Read first: AGENTS.md, then review the sidebar for memory leaks and report."

    func testRunsWithTheSameBriefShareOneRowInOrder() {
        let list = [record("a", brief), record("x", "something else that is long enough"),
                    record("b", "  READ first:\n" + brief.dropFirst(12)), record("c", brief)]
        let result = HistoryRunFolding.fold(list, unfolded: [])
        XCTAssertEqual(result.visible.map(\.id), ["a", "x"])
        XCTAssertEqual(result.hidden["a"]?.map(\.id), ["b", "c"])
        XCTAssertEqual(result.leader(ofHidden: "c"), "a")
        XCTAssertNil(result.leader(ofHidden: "x"))

        let open = HistoryRunFolding.fold(list, unfolded: ["a"])
        XCTAssertEqual(open.visible.map(\.id), ["a", "b", "c", "x"])
        XCTAssertEqual(open.hidden["a"]?.count, 2)
    }

    func testShortPromptsOtherAgentsOtherProjectsAndLiveSessionsKeepTheirRow() {
        let list = [record("a", "ทำต่อ"), record("b", "ทำต่อ"), record("c", brief), record("d", brief, kind: .claudeCode),
                    record("e", brief, path: "/tmp/q"), record("f", brief, live: "busy")]
        let result = HistoryRunFolding.fold(list, unfolded: [])
        XCTAssertEqual(result.visible.count, 6)
        XCTAssertTrue(result.hidden.isEmpty)
    }

    @MainActor
    func testModelFoldsTheListAndRevealsAFoldedRun() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = AgentSessionHistoryModel(repoRootResolver: { $0 }, activeCWDProvider: { "/tmp/p" }, workspaceCWDsProvider: { [] },
                                             userDefaults: defaults, historyScanner: { _ in [] })
        model.records = [record("a", brief), record("b", brief), record("c", brief)]
        model.selectedScope = .all
        model.applyFilterNow()
        XCTAssertEqual(model.displayRecords.count, 1)
        XCTAssertFalse(model.hasMoreToLoad, "folded runs are listed, not missing")
        let leader = model.displayRecords[0]
        XCTAssertEqual(model.foldedRunCount(for: leader), 2)

        let hidden = try XCTUnwrap(model.records.first { $0.id != leader.id })
        model.reveal(hidden, query: "")
        model.applyFilterNow()
        XCTAssertEqual(model.selectedRecordID, hidden.id)

        model.toggleRuns(of: leader)
        XCTAssertEqual(model.displayRecords.count, 1)
    }
}
