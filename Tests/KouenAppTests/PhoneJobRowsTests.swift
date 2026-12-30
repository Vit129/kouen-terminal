import KouenIPC
import XCTest
@testable import KouenApp
@testable import KouenCore

@MainActor
final class PhoneJobRowsTests: XCTestCase {
    private func job(_ id: String, host: Int32?, agent: AgentKind = .claudeCode, working: Bool = false, updated: Date? = nil) -> PhoneJob {
        PhoneJob(id: id, agent: agent, hostPID: host, title: "Job \(id)", projectPath: "/work/Personal", isWorking: working, updatedAt: updated)
    }

    private func session(hosting pid: Int32, cwd: String) -> SessionGroup {
        var tab = Tab(cwd: cwd)
        tab.paneAgents = [UUID().uuidString: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: pid)]
        return SessionGroup(tabs: [tab])
    }

    /// "s" for a session, "  id" for a job under it, "header" and "id" for jobs without a session.
    private func rows(_ sessions: [SessionGroup], _ jobs: [PhoneJob]) async -> [String] {
        let model = SidebarListModel()
        model.titleStore = AgentTaskTitleStore { _, _, _ in nil }
        model.userNamedTabIDs = { [] }
        let workspace = Workspace(name: "W", sessions: sessions, activeSessionID: sessions.first?.id)
        model.update(from: SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id))
        model.phoneJobs = jobs
        // Finding the folder's repository also schedules a rebuild, which replaces the one before it.
        var awaited: Task<Void, Never>?
        while let latest = model.pendingRebuild, latest != awaited {
            awaited = latest
            await latest.value
        }
        return model.rows.compactMap {
            switch $0 {
            case let .sessionItem(card): card.sessionID == nil ? nil : "s"
            case let .phoneJob(job, isUnderSession): (isUnderSession ? "  " : "") + job.id
            case .phoneJobsHeader: "header"
            default: nil
            }
        }
    }

    private func folder() throws -> String {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.path
    }

    // [PJ-20][FE-UT]
    func testJobsStandUnderTheSessionThatRunsThem() async throws {
        let sessions = [session(hosting: 10, cwd: try folder()), session(hosting: 20, cwd: try folder())]
        let result = await rows(sessions, [job("a", host: 20), job("b", host: 10), job("c", host: 20)])
        XCTAssertEqual(result, ["s", "  b", "s", "  a", "  c"])
    }

    // [PJ-21][FE-UT]
    func testAJobWithoutASessionIsListedAtTheEnd() async throws {
        let result = await rows([session(hosting: 10, cwd: try folder())], [job("agy", host: nil, agent: .antigravity), job("lost", host: 99), job("b", host: 10)])
        XCTAssertEqual(result, ["s", "  b", "header", "agy", "lost"])
    }

    // [PJ-22][FE-UT]
    func testNoJobsAddNothing() async throws {
        let result = await rows([session(hosting: 10, cwd: try folder())], [])
        XCTAssertEqual(result, ["s"])
    }

    // [PJ-23][FE-UT]
    func testDetailSaysWorkingOrTheAge() {
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(PhoneJobText.detail(job("a", host: 1, working: true, updated: now), now: now), "Working · Personal")
        XCTAssertEqual(PhoneJobText.detail(job("a", host: 1, updated: now.addingTimeInterval(-300)), now: now), "Personal · 5m")
        XCTAssertEqual(PhoneJobText.detail(job("a", host: 1), now: now), "Personal")
    }

    // [PJ-24][FE-UT]
    func testAJobThatLeavesTheListStaysReadableAsIdle() {
        let model = PhoneJobConversationModel(job: job("a", host: 1, working: true))
        model.update(from: [job("b", host: 1)])
        XCTAssertEqual(model.job.id, "a")
        XCTAssertFalse(model.job.isWorking)
    }
}
