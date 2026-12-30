import KouenCore
import KouenIPC
import XCTest
@testable import KouenApp

/// A session outside every listed project used to have no row at all.
@MainActor
final class SidebarUnlistedSessionTests: XCTestCase {
    private var root: URL!
    private var suite = ""
    private var store: ProjectStore!
    private var model: SidebarListModel!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        for folder in ["Personal/app/.git", "Personal/notes", "elsewhere"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        suite = UUID().uuidString
        store = ProjectStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let category = store.addCategory(name: "Personal", sourceFolder: path("Personal"))
        store.projects = [ProjectEntry(path: path("Personal/app"), categoryID: category.id)]
        model = SidebarListModel()
        model.projectStore = store
        model.titleStore = AgentTaskTitleStore { _, _, _ in nil }
        model.userNamedTabIDs = { [] }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }
    private func session(_ folder: String) -> SessionGroup { SessionGroup(tabs: [Tab(cwd: path(folder))]) }

    /// Rows as text: "[group]", "project", "- session", "---".
    private func show(_ sessions: [SessionGroup], until expected: Int) async throws -> [String] {
        let workspace = Workspace(name: "W", sessions: sessions, activeSessionID: sessions.first?.id)
        model.update(from: SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id))
        func open() -> Int { model.rows.filter { if case let .sessionItem(card) = $0 { card.sessionID != nil } else { false } }.count }
        for _ in 0..<100 where open() < expected { try await Task.sleep(for: .milliseconds(50)) }
        return model.rows.compactMap {
            switch $0 {
            case let .groupHeader(_, name, _, _, _, _): "[\(name)]"
            case let .projectHeader(item): item.name
            case let .sessionItem(card): card.sessionID == nil ? nil : "- \(card.title)"
            case .divider: "---"
            default: nil
            }
        }
    }

    func testSessionInTheGroupsOwnFolderShowsUnderThatGroup() async throws {
        let rows = try await show([session("Personal")], until: 1)
        XCTAssertEqual(rows, ["[Personal]", "- Personal", "app"])
    }

    func testSessionOutsideEveryGroupShowsBelowThem() async throws {
        let rows = try await show([session("elsewhere"), session("Personal/notes")], until: 2)
        XCTAssertEqual(rows, ["[Personal]", "- notes", "app", "---", "- elsewhere"])
    }

    func testSessionOfAProjectShowsOnlyThere() async throws {
        let rows = try await show([session("Personal/app"), session("Personal")], until: 2)
        XCTAssertEqual(rows.filter { $0.hasPrefix("-") }.count, 2)
        XCTAssertEqual(rows.prefix(3), ["[Personal]", "- Personal", "app"])
    }

    func testTheRowOfTheSessionOnScreenIsSelected() async throws {
        _ = try await show([session("Personal")], until: 1)
        let card = model.rows.compactMap { if case let .sessionItem(card) = $0 { card } else { nil } }.first { $0.sessionID != nil }
        XCTAssertEqual(card?.isSelected, true)
    }
}
