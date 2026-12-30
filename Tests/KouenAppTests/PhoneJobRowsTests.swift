import KouenIPC
import XCTest
@testable import KouenApp
@testable import KouenCore

@MainActor
final class PhoneJobRowsTests: XCTestCase {
    private var root: URL!
    private var suite = ""

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        for folder in ["Personal/app/.git", "Personal/notes", "elsewhere"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        suite = UUID().uuidString
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    private func job(_ id: String, in folder: String = "/work/Personal", agent: AgentKind = .claudeCode, working: Bool = false, updated: Date? = nil) -> PhoneJob {
        PhoneJob(id: id, agent: agent, title: "Job \(id)", projectPath: folder, isWorking: working, updatedAt: updated)
    }

    private func groupStore() throws -> ProjectStore {
        let store = ProjectStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let category = store.addCategory(name: "Personal", sourceFolder: path("Personal"))
        store.projects = [ProjectEntry(path: path("Personal/app"), categoryID: category.id)]
        return store
    }

    /// "[group]", "project", "- session", "* job" in the tree, "header" and then "job" for the others.
    private func rows(_ folders: [String], _ jobs: [PhoneJob], store: ProjectStore? = nil, collapse: Bool = false) async -> [String] {
        let model = SidebarListModel()
        model.projectStore = store
        model.titleStore = AgentTaskTitleStore { _, _, _ in nil }
        model.userNamedTabIDs = { [] }
        if collapse { model.collapsedGroups = Set(store?.categories.map(\.id) ?? []) }
        let sessions = folders.map { SessionGroup(tabs: [Tab(cwd: path($0))]) }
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
            case let .groupHeader(_, name, _, _, _, _): "[\(name)]"
            case let .projectHeader(item): item.name
            case let .sessionItem(card): card.sessionID == nil ? nil : "- session"
            case let .phoneJob(job, isInTree): (isInTree ? "* " : "") + job.id
            case .phoneJobsHeader: "header"
            default: nil
            }
        }
    }

    // [PJ-20][FE-UT]
    func testAJobStandsInTheProjectOrGroupOfItsFolder() async throws {
        let jobs = [
            job("agy", in: path("Personal/app/Sources"), agent: .antigravity), job("claude", in: path("Personal/app")),
            job("group", in: path("Personal")), job("notes", in: path("Personal/notes"), agent: .antigravity),
        ]
        let result = await rows(["Personal/app"], jobs, store: try groupStore())
        XCTAssertEqual(result, ["[Personal]", "* group", "* notes", "app", "- session", "* agy", "* claude"])
    }

    // [PJ-21][FE-UT]
    func testAJobInNoProjectOrGroupIsListedAtTheEnd() async throws {
        let result = await rows(["Personal/app"], [job("far", in: path("elsewhere")), job("a", in: path("Personal/app"))], store: try groupStore())
        XCTAssertEqual(result, ["[Personal]", "app", "- session", "* a", "header", "far"])
    }

    // [PJ-22][FE-UT]
    func testNoJobsAddNothing() async throws {
        let result = await rows(["Personal/app"], [], store: try groupStore())
        XCTAssertEqual(result, ["[Personal]", "app", "- session"])
    }

    // [PJ-38][FE-UT]
    func testJobsFollowTheSessionsWhenNoProjectIsStored() async throws {
        let result = await rows(["Personal/app"], [job("a", in: path("Personal/app")), job("far", in: path("elsewhere"))])
        XCTAssertEqual(result, ["app", "- session", "* a", "header", "far"])
    }

    // [PJ-39][FE-UT]
    func testACollapsedGroupHidesItsJobs() async throws {
        let result = await rows(["Personal/app"], [job("a", in: path("Personal/app")), job("b", in: path("Personal"))], store: try groupStore(), collapse: true)
        XCTAssertEqual(result, ["[Personal]"])
    }

    // [PJ-40][FE-UT]
    func testAWorktreeCountsAsItsProjectAndTheDeepestFolderWins() {
        let places = PhoneJobPlaces(
            [job("tree", in: "/wt/app-fix/Sources"), job("inner", in: "/w/app/inner"), job("sibling", in: "/w/app-two")],
            projects: [("/w/app", ["/w/app", "/wt/app-fix"]), ("/w/app/inner", ["/w/app/inner"])],
            categories: [], identity: { $0 })
        XCTAssertEqual(places.byProject.mapValues { $0.map(\.id) }, ["/w/app": ["tree"], "/w/app/inner": ["inner"]])
        XCTAssertEqual(places.elsewhere.map(\.id), ["sibling"])
    }

    // [PJ-23][FE-UT]
    func testDetailNamesTheProgramThenWorkingOrTheAge() {
        let now = Date(timeIntervalSince1970: 1000)
        func detail(_ job: PhoneJob, showsFolder: Bool = false) -> String { PhoneJobText.detail(job, showsFolder: showsFolder, now: now) }
        let old = now.addingTimeInterval(-300)
        XCTAssertEqual(detail(job("a", working: true, updated: now)), "Claude rc · Working")
        XCTAssertEqual(detail(job("a", agent: .antigravity, updated: old)), "agy rc · 5m")
        XCTAssertEqual(detail(job("a", agent: .antigravity, updated: old), showsFolder: true), "agy rc · 5m · Personal")
        XCTAssertEqual(detail(job("a")), "Claude rc")
    }

    // [PJ-24][FE-UT]
    func testAJobThatLeavesTheListStaysReadableAsIdle() {
        let model = PhoneJobConversationModel(job: job("a", working: true))
        model.update(from: [job("b")])
        XCTAssertEqual(model.job.id, "a")
        XCTAssertFalse(model.job.isWorking)
    }
}
