import AppKit
import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

@MainActor
final class SidebarSessionRowMenuTests: XCTestCase {
    private func session(_ cwd: String, persistent: Bool = false) -> SessionGroup {
        let tab = Tab(cwd: cwd)
        return SessionGroup(name: cwd, tabs: [tab], activeTabID: tab.id, persistent: persistent)
    }

    // MARK: - Behaviour 3

    func testMenuOfASessionRow() {
        let sessions = [session("/a", persistent: true), session("/b")]

        let items = SidebarSessionRowMenu.items(for: sessions[0].id, in: sessions)

        XCTAssertEqual(items.map(\.title), [
            "Rename…", "Pin — Keep Running After Quit", "Split Right", "Split Down",
            "Copy Working Directory", "Close Session", "Close Other Sessions",
        ])
        XCTAssertEqual(items.filter(\.isChecked).map(\.command), [.togglePin])
    }

    func testRowWithoutASessionHasNoItemsAndALoneSessionCannotCloseOthers() {
        let only = session("/a")

        XCTAssertTrue(SidebarSessionRowMenu.items(for: nil, in: [only]).isEmpty)
        XCTAssertFalse(SidebarSessionRowMenu.items(for: only.id, in: [only]).contains { $0.command == .closeOthers })
    }

    /// Runs `body` against a stubbed daemon whose active session is the first one.
    private func requests(_ sessions: [SessionGroup], _ body: () -> Void) -> [IPCRequest] {
        let coordinator = SessionCoordinator.shared
        let sync = coordinator.daemonSyncService
        let old = (sync.requestForTest, sync.syncFetchSnapshotForTest, sync.ensureSubscriptionForTest,
                   sync.noteDaemonErrorForTest, coordinator.snapshot)
        defer {
            sync.requestForTest = old.0
            sync.syncFetchSnapshotForTest = old.1
            sync.ensureSubscriptionForTest = old.2
            sync.noteDaemonErrorForTest = old.3
            sync.applyLocalSnapshot(old.4)
        }
        let workspace = Workspace(name: "W", sessions: sessions, activeSessionID: sessions.first?.id)
        let snapshot = SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id)
        var log: [IPCRequest] = []
        sync.ensureSubscriptionForTest = {}
        sync.noteDaemonErrorForTest = { _ in }
        sync.syncFetchSnapshotForTest = { snapshot }
        sync.applyLocalSnapshot(snapshot)
        sync.requestForTest = { log.append($0); return .ok }
        body()
        return log
    }

    func testItemsActOnTheRowsSessionNotTheActiveOne() {
        let sessions = [session("/active"), session("/row")]
        let row = sessions[1]
        let pasteboard = NSPasteboard(name: .init(UUID().uuidString))
        defer { pasteboard.releaseGlobally() }

        let log = requests(sessions) {
            SidebarSessionRowMenu.perform(.togglePin, on: row.id)
            SidebarSessionRowMenu.perform(.copyDirectory, on: row.id, pasteboard: pasteboard)
            SidebarSessionRowMenu.perform(.rename, on: row.id, renamePrompt: { _ in "New name" })
        }

        XCTAssertTrue(log.contains { if case .setSessionPersistent(row.id, true) = $0 { true } else { false } })
        XCTAssertTrue(log.contains { if case .renameTab(row.tabs[0].id, "New name") = $0 { true } else { false } })
        XCTAssertEqual(pasteboard.string(forType: .string), "/row")
    }

    func testCloseOthersAsksFirstAndKeepsTheRowsSession() {
        let sessions = [session("/active"), session("/row"), session("/third")]

        func closed(confirming answer: Bool) -> [SessionID] {
            requests(sessions) {
                SidebarSessionRowMenu.perform(.closeOthers, on: sessions[1].id, confirm: { _, _, _ in answer })
            }.compactMap { if case let .closeSession(id) = $0 { id } else { nil } }
        }

        XCTAssertEqual(closed(confirming: false), [])
        XCTAssertEqual(closed(confirming: true), [sessions[0].id, sessions[2].id])
    }

    // MARK: - Behaviour 4

    private func card(_ id: SessionID, project: String, primary: Bool = false) -> SidebarSessionCardItem {
        SidebarSessionCardItem(
            id: id.uuidString, projectPath: project, categoryID: nil, title: "", branch: "", subtitle: nil,
            isRunning: true, isSelected: false, isDirty: false, sessionID: id, worktreePath: nil,
            subagentsCount: 0, localhostPort: nil, isPrimaryCheckout: primary
        )
    }

    func testDropIsTranslatedToTheWorkspaceIndex() {
        let (primary, a, b, other) = (UUID(), UUID(), UUID(), UUID())
        // The primary checkout shows first although it is third in the workspace.
        let order = [a, other, primary, b]
        let cards = [card(primary, project: "/p", primary: true), card(a, project: "/p"),
                     card(b, project: "/p"), card(other, project: "/q")]
        func index(_ dragged: SessionID, onto target: SessionID) -> Int? {
            SidebarSessionRowMenu.reorderIndex(dragging: dragged, onto: target, cards: cards, workspaceOrder: order)
        }

        XCTAssertEqual(index(a, onto: b), 3)
        XCTAssertEqual(index(b, onto: a), 0)
        XCTAssertEqual(index(b, onto: primary), 0, "dropping on the primary lands right below it")
        XCTAssertNil(index(a, onto: primary), "already right below the primary")
        XCTAssertNil(index(primary, onto: b), "the primary stays first")
        XCTAssertNil(index(a, onto: other), "outside the project")
        XCTAssertNil(index(a, onto: a))
    }

    func testAProjectWithOneSessionHasNowhereToMove() {
        let only = UUID()

        XCTAssertNil(SidebarSessionRowMenu.reorderIndex(
            dragging: only, onto: only, cards: [card(only, project: "/p")], workspaceOrder: [only]))
    }
}
