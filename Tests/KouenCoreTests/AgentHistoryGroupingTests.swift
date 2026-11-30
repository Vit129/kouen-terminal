import Foundation
@testable import KouenCore
import XCTest

final class AgentHistoryGroupingTests: XCTestCase {
    private let labels = AgentHistoryGrouping.Labels(unknownProject: "?", currentProject: { "Now · \($0)" })

    private func record(_ id: String, _ path: String, _ age: TimeInterval = 0) -> AgentSessionRecord {
        AgentSessionRecord(
            id: id, agentKind: .codex, title: id, projectPath: path, projectName: "",
            messageCount: 1, updatedAt: Date(timeIntervalSince1970: 1_000 - age), firstPrompt: "",
            latestTurns: [], transcriptPath: "/t/\(id)", worktreeAvailable: true
        )
    }

    func test_TS_2907_BE_UT_NewestFirstBreaksTiesById() {
        let sorted = AgentHistoryGrouping.newestFirst([record("b", "/p"), record("old", "/p", 5), record("a", "/p")])
        XCTAssertEqual(sorted.map(\.id), ["a", "b", "old"])
    }

    func test_TS_2908_BE_UT_GroupsByRootInFirstSeenOrder() {
        let groups = AgentHistoryGrouping.projectGroups(
            records: [record("1", "/r/a/src"), record("2", "/r/b"), record("3", "/r/a/lib")],
            rootFor: { $0.hasPrefix("/r/a") ? "/r/a" : $0 }, activeRoot: nil, labels: labels)
        XCTAssertEqual(groups.map(\.title), ["a", "b"])
        XCTAssertEqual(groups.map { $0.records.map(\.id) }, [["1", "3"], ["2"]])
    }

    func test_TS_2909_BE_UT_DuplicateNamesAreDisambiguatedByParentDirectory() {
        let groups = AgentHistoryGrouping.projectGroups(
            records: [record("1", "/x/app"), record("2", "/y/app")], rootFor: { $0 }, activeRoot: nil, labels: labels)
        XCTAssertEqual(groups.map(\.title), ["app · /x", "app · /y"])
    }

    func test_TS_2910_BE_UT_ActiveRootIsPinnedFirstAndTitled() {
        let groups = AgentHistoryGrouping.projectGroups(
            records: [record("1", "/x/one"), record("2", "/x/two")], rootFor: { $0 }, activeRoot: "/x/two", labels: labels)
        XCTAssertEqual(groups.map(\.root), ["/x/two", "/x/one"])
        XCTAssertEqual(groups.first?.title, "Now · two")
    }

    func test_TS_2911_BE_UT_EmptyRootNameUsesUnknownLabel() {
        XCTAssertEqual(AgentHistoryGrouping.projectName(forRoot: "", unknown: "?"), "?")
        XCTAssertEqual(AgentHistoryGrouping.projectName(forRoot: "/a/b", unknown: "?"), "b")
    }
}
