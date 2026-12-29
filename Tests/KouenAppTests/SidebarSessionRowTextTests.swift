import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

@MainActor
final class SidebarSessionRowTextTests: XCTestCase {
    private var cleanUps: [() -> Void] = []

    override func tearDown() async throws {
        cleanUps.forEach { $0() }
        cleanUps = []
    }

    /// Projects with a bare `.git` directory: enough to register, with no git process needed.
    private func makeSidebar(_ names: [String], title: String? = nil) throws -> (SidebarListModel, [String]) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanUps.append {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let paths = try names.map { name in
            let repo = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
            return repo.path
        }
        let store = ProjectStore(userDefaults: defaults)
        store.projects = paths.map { ProjectEntry(path: $0, categoryID: nil) }
        let model = SidebarListModel()
        model.projectStore = store
        model.titleStore = AgentTaskTitleStore { _, _, _ in title }
        model.userNamedTabIDs = { [] }
        return (model, paths)
    }

    private func snapshot(_ sessions: [SessionGroup]) -> SessionSnapshot {
        let workspace = Workspace(name: "W", sessions: sessions, activeSessionID: sessions.first?.id)
        return SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id)
    }

    private func cards(_ model: SidebarListModel) -> [SidebarSessionCardItem] {
        model.rows.compactMap { if case let .sessionItem(card) = $0 { card } else { nil } }
    }

    private func headers(_ model: SidebarListModel) -> [SidebarProjectHeaderItem] {
        model.rows.compactMap { if case let .projectHeader(item) = $0 { item } else { nil } }
    }

    private func agentTab(cwd: String, taskName: String? = nil) -> KouenIPC.Tab {
        makeAgentTab(records: [(.claudeCode, "s1")], live: [.claudeCode], cwd: cwd, taskName: taskName)
    }

    // Behaviour 1
    func testRowIsTitledByUserNameThenTaskNameThenAgentTitleThenBranch() async throws {
        let (model, paths) = try makeSidebar(["app"], title: "Fix login")
        var userNamed = agentTab(cwd: paths[0], taskName: "Worktree task")
        userNamed.title = "Mine"
        let task = agentTab(cwd: paths[0], taskName: "Worktree task")
        let automation = agentTab(cwd: paths[0], taskName: "Automation")
        let plain = Tab(cwd: paths[0], gitBranch: "feature")
        model.userNamedTabIDs = { [userNamed.id] }
        let tabs = [userNamed, task, automation, plain]
        model.titleStore.refresh(tabs: tabs)
        await model.titleStore.waitForLoads()

        model.update(from: snapshot(tabs.map { SessionGroup(tabs: [$0]) }))

        XCTAssertEqual(cards(model).map(\.title), ["Mine", "Worktree task", "Fix login", "feature"])
    }

    // Behaviour 2
    func testSecondLineIsTheQuestionThenTheBranchThenNothing() throws {
        let (model, paths) = try makeSidebar(["app"])
        let waiting = Tab(cwd: paths[0], gitBranch: "main", notificationText: "Run tests?\n  (y/n)",
                          status: .waiting, taskName: "A")
        let failed = Tab(cwd: paths[0], gitBranch: "main", notificationText: "Build failed", status: .error)
        let named = Tab(cwd: paths[0], gitBranch: "main", notificationText: "old news", taskName: "B")
        let plain = Tab(cwd: paths[0], gitBranch: "main", status: .waiting)

        model.update(from: snapshot([waiting, failed, named, plain].map { SessionGroup(tabs: [$0]) }))

        XCTAssertEqual(cards(model).map(\.subtitle), ["Run tests? (y/n)", "Build failed", "main", nil])
        XCTAssertEqual(cards(model).first?.help, "A\n⎇ main\n\(paths[0])")
    }

    // Behaviour 4
    func testProjectWithoutSessionIsOneHeaderThatOpensASession() throws {
        let (model, paths) = try makeSidebar(["app"])
        model.gitStatuses[paths[0]] = ProjectGitStatus(branch: "trunk", isDirty: false)
        model.update(from: snapshot([SessionGroup(tabs: [Tab(cwd: "/", gitBranch: nil)])]))
        model.toggleProjectCollapse(path: paths[0])

        XCTAssertEqual(model.rows.map(\.id), ["proj-\(paths[0])"])
        let header = try XCTUnwrap(headers(model).first)
        XCTAssertTrue(header.isIdle)
        XCTAssertFalse(header.isCollapsed)
        XCTAssertEqual(header.branch, "trunk")
        XCTAssertEqual(header.sessionNameOnClick, "trunk")

        var missing = header
        missing.isMissing = true
        XCTAssertNil(missing.sessionNameOnClick)
    }

    // Behaviour 5
    func testSearchFindsSessionsAndIdleProjectsByBranchPathAndName() throws {
        let (model, paths) = try makeSidebar(["app", "idle"])
        model.gitStatuses[paths[1]] = ProjectGitStatus(branch: "release-9", isDirty: false)
        let tab = Tab(cwd: paths[0] + "/deep", gitBranch: "feature-x", taskName: "Polish icons")
        model.update(from: snapshot([SessionGroup(tabs: [tab])]))

        func found(_ query: String) -> [String] {
            SidebarSessionRowText.filter(model.rows, query: query).compactMap {
                if case let .projectHeader(item) = $0 { item.path } else { nil }
            }
        }
        for query in ["polish", "feature-x", "app/deep"] {
            XCTAssertEqual(found(query), [paths[0]], query)
        }
        XCTAssertEqual(found("release-9"), [paths[1]])
    }

    // Behaviours 6 and 7
    func testArrivingAgentTitleRenamesTheRowOnceWithoutMovingIt() async throws {
        let (model, paths) = try makeSidebar(["app"], title: "Fix login")
        let tab = agentTab(cwd: paths[0])
        let sessions = [SessionGroup(tabs: [tab]), SessionGroup(tabs: [Tab(cwd: paths[0], gitBranch: "other")])]
        model.update(from: snapshot(sessions))
        // Let the repo-root lookup's own rebuild finish, so only the title can cause the next one.
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { model.pendingRebuild != nil }
        }, object: nil)
        await fulfillment(of: [settled], timeout: 10)
        await model.pendingRebuild?.value
        // A rebuild never starts a transcript read, so the title is not there yet.
        await model.titleStore.waitForLoads()
        XCTAssertNil(model.titleStore.title(for: tab))
        XCTAssertEqual(cards(model).map(\.title), ["main", "other"])
        let ids = model.rows.map(\.id)

        model.titleStore.refresh(tabs: [tab])
        let renamed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { self.cards(model).first?.title == "Fix login" }
        }, object: nil)
        await fulfillment(of: [renamed], timeout: 10)

        XCTAssertEqual(model.rows.map(\.id), ids)
        XCTAssertEqual(cards(model).map(\.isSelected), [true, false])
        let rebuild = model.pendingRebuild
        await rebuild?.value
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.pendingRebuild, rebuild, "a rebuild must not schedule the next one")
    }

    // Behaviour 7
    func testIdleProjectIsStillRevealedByItsHeader() throws {
        let (model, paths) = try makeSidebar(["app"])
        model.revealProject(ProjectEntry(path: paths[0], categoryID: nil))
        XCTAssertEqual(model.projectReveal?.path, paths[0])
        XCTAssertEqual(model.rows.map(\.id), ["proj-\(paths[0])"])
    }
}
