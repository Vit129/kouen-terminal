import AppKit
import KouenCore
import XCTest
@testable import KouenApp

@MainActor
final class PaletteHistoryTests: XCTestCase {
    private let now = Date()

    private func record(
        _ id: String, hoursAgo: Double = 1, prompt: String = "short", messages: Int = 9, kind: AgentKind = .claudeCode,
        path: String = "/tmp/one", live: String? = nil
    ) -> AgentSessionRecord {
        AgentSessionRecord(id: id, agentKind: kind, title: id, projectPath: path, projectName: "p", messageCount: messages,
                           updatedAt: now.addingTimeInterval(-hoursAgo * 3600), firstPrompt: prompt, transcriptPath: "/tmp/\(id)",
                           worktreeAvailable: true, liveStatus: live)
    }

    private func external(_ id: String, plan: ExternalSessionOpenPlan = .resume, path: String = "/tmp/one") -> ExternalSessionRow {
        ExternalSessionRow(
            session: ExternalClaudeSession(id: id, origin: .mobileWeb, title: id, projectPath: path, updatedAt: now), plan: plan, live: .ended
        )
    }

    private func ids(_ model: PaletteModel) -> [String] {
        model.rows.compactMap { if case let .item(action) = $0 { action.id } else { nil } }
    }

    private func headers(_ model: PaletteModel) -> [String] {
        model.rows.compactMap { if case let .header(title) = $0 { title } else { nil } }
    }

    private func action(_ id: String, _ section: PaletteAction.Section, urgency: Int = 2) -> PaletteAction {
        PaletteAction(id: id, title: id, subtitle: "", symbol: "star", shortcut: "", section: section, urgency: urgency) {}
    }

    private func model(
        _ history: PaletteHistory, actions: [PaletteAction] = [], recentIDs: [String] = [], filter: PaletteFilter = .all,
        found: [AgentSessionRecord] = []
    ) async throws -> PaletteModel {
        let model = PaletteModel(
            actions: actions, recentIDs: recentIDs, parentWindow: nil, filter: filter,
            deferredSearches: [.history: { _ in
                found.map { CommandPaletteController.historyAction(PaletteHistoryEntry($0), projectName: "p", parent: nil) }
            }],
            deferredDelay: .zero
        )
        var loads = 0
        model.loadHistory { _ in loads += 1; return history }
        for _ in 0..<100 where loads < 2 { try await Task.sleep(for: .milliseconds(5)) }
        return model
    }

    // MARK: - On opening

    func testOverviewIsTheNewestFromElsewhereAndTheSessionClosedLast() {
        let history = PaletteHistory(
            records: [record("scripted", hoursAgo: 0, messages: 2), record("open", hoursAgo: 0), record("busy", hoursAgo: 0, live: "busy"),
                      record("phone", hoursAgo: 0), record("older", hoursAgo: 9), record("closed", hoursAgo: 2)],
            external: [external("phone"), external("phone2")], openIDs: ["open"]
        )
        XCTAssertEqual(history.overview().map(\.id), ["phone", "closed"])
        XCTAssertEqual(history.overview()[0].record?.id, "phone", "its transcript is shown too")
        XCTAssertTrue(PaletteHistory().overview().isEmpty)
    }

    func testOpeningShowsOpenSessionsFirstAndAtMostTwoPastOnes() async throws {
        let open = (1...8).map { action("tab\($0)", .tabs, urgency: $0 == 7 ? 0 : ($0 == 5 ? 1 : 2)) }
        let model = try await model(
            PaletteHistory(records: (0..<30).map { record("r\($0)", hoursAgo: Double($0)) }, external: [external("x")]),
            actions: open + [action("used", .actions)], recentIDs: ["tab1", "used"]
        )
        XCTAssertEqual(headers(model).prefix(3), ["Sessions", "Recent", "Past Work"])
        XCTAssertEqual(ids(model).prefix(6), ["tab7", "tab5", "tab1", "tab2", "tab3", "tabs.all"], "waiting, working, then the rest")
        let past = ids(model).filter { $0.hasPrefix("history.") }
        XCTAssertEqual(past, ["history.x", "history.r0", "history.all"])
        XCTAssertEqual(ids(model).filter { $0 == "tab1" }.count, 1, "an open session is not listed again as recent")

        model.selectedIndex = try XCTUnwrap(model.rows.firstIndex { if case let .item(a) = $0 { a.id == "tabs.all" } else { false } })
        model.activateSelected()
        XCTAssertEqual(ids(model).filter { $0.hasPrefix("tab") }.count, 8)
    }

    // MARK: - All past work

    func testAllPastWorkGoesByDayAndOpensRepeatedRuns() async throws {
        let brief = "Read AGENTS.md first, then review the scanner for leaks."
        let history = PaletteHistory(
            records: [record("a", hoursAgo: 0, prompt: brief), record("b", hoursAgo: 24 * 30, prompt: brief), record("c", hoursAgo: 24 * 40)],
            external: [external("x")]
        )
        let model = try await model(history)
        model.selectedIndex = try XCTUnwrap(model.rows.firstIndex { if case let .item(a) = $0 { a.id == "history.all" } else { false } })
        model.activateSelected()
        XCTAssertEqual(model.filter, .sessions, "the window stays and changes its list")
        XCTAssertEqual(headers(model), ["From mobile & Desktop", "Today", "Older"])
        XCTAssertEqual(ids(model), ["history.x", "history.a", "history.c"])
        XCTAssertEqual(model.similarRuns, ["a": 1])

        model.toggleSimilarRuns(of: "a")
        XCTAssertEqual(headers(model), ["From mobile & Desktop", "Today", "Older"])
        XCTAssertEqual(ids(model), ["history.x", "history.a", "history.b", "history.c"], "runs stay under their row")
    }

    func testProjectAndAgentNarrowPastWorkAndWorktreesCountAsTheirProject() async throws {
        let history = PaletteHistory(
            records: [record("main", hoursAgo: 1, path: "/r"), record("tree", hoursAgo: 2, path: "/r/.w/x"),
                      record("agy", hoursAgo: 3, kind: .antigravity, path: "/r"), record("other", hoursAgo: 4, path: "/o")],
            roots: ["/r/.w/x": "/r"]
        )
        XCTAssertEqual(history.projects, ["/r", "/o"])
        let model = try await model(history, filter: .sessions)
        model.narrow(project: "/r", agent: nil)
        XCTAssertEqual(ids(model), ["history.main", "history.tree", "history.agy"])
        model.narrow(project: "/r", agent: .antigravity)
        XCTAssertEqual(ids(model), ["history.agy"])
        model.select(filter: .all)
        XCTAssertNil(model.projectFilter)
    }

    // MARK: - Typing

    func testTypingShowsAFewSessionsAndTheFilterAllOfThem() async throws {
        let found = (0..<12).map { record("needle\($0)") }
        let model = try await model(PaletteHistory(records: found), actions: [action("needle command", .actions)], found: found)
        model.updateQuery("needle")
        for _ in 0..<200 where model.isSearching { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(ids(model).count, 1 + 5 + 1)
        XCTAssertEqual(ids(model).last, "history.all")

        model.select(filter: .sessions)
        XCTAssertEqual(ids(model).count, 12, "what was typed stays")
        model.select(filter: .commands)
        XCTAssertEqual(ids(model), ["needle command"])
        XCTAssertEqual(PaletteFilter.commands.next, .all)
    }

    // MARK: - What a row does

    func testButtonsNameWhatHappensAndCopyWorksWithoutATranscript() {
        let copy = PaletteHistoryEntry(external("e1", plan: .copy), record: nil)
        XCTAssertEqual(PaletteHistoryCommands.openTitle(copy), "Open copy")
        XCTAssertTrue(PaletteHistoryCommands.canOpen(copy))
        XCTAssertTrue(PaletteHistoryCommands.handoffTargets(copy).isEmpty)
        XCTAssertFalse(PaletteHistoryCommands.canOpen(PaletteHistoryEntry(external("e2", plan: .unavailable), record: nil)))

        XCTAssertEqual(PaletteHistoryCommands.openTitle(PaletteHistoryEntry(record("r", path: "/tmp"))), "Resume")
        XCTAssertEqual(PaletteHistoryCommands.openTitle(PaletteHistoryEntry(record("r", live: "busy"))), "Go to session")
        XCTAssertFalse(PaletteHistoryCommands.canOpen(PaletteHistoryEntry(record("r", path: "/no/such/folder"))))
    }

    // MARK: - Speed

    func testThreeThousandPastSessionsAreListedQuickly() {
        let records = (0..<3000).map { record("r\($0)", hoursAgo: Double($0), prompt: "A different request with number \($0)") }
        let time = ContinuousClock().measure {
            XCTAssertEqual(PaletteHistory(records: records).browse(project: nil, agent: nil, unfolded: []).groups.flatMap(\.entries).count, 3000)
        }
        print("PALETTE-HISTORY 3000 sessions: \(time)")
        XCTAssertLessThan(time, .seconds(1))
    }
}
