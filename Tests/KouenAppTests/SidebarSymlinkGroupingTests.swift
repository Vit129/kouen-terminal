import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

@MainActor
final class SidebarSymlinkGroupingTests: XCTestCase {
    func testSessionUnderResolvedPathGroupsUnderSymlinkRegisteredProject() throws {
        let previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("kouen-sym-\(UUID().uuidString)")
        let kouenHome = tempRoot.appendingPathComponent("home")
        let realRepo = tempRoot.appendingPathComponent("real/my-app")
        let symlinkRepo = tempRoot.appendingPathComponent("alias/my-app")
        let fm = FileManager.default
        try fm.createDirectory(at: kouenHome, withIntermediateDirectories: true)
        try fm.createDirectory(at: realRepo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try fm.createDirectory(at: symlinkRepo.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: symlinkRepo, withDestinationURL: realRepo)
        setenv("KOUEN_HOME", kouenHome.path, 1)
        defer {
            if let previousHome { setenv("KOUEN_HOME", previousHome, 1) } else { unsetenv("KOUEN_HOME") }
            try? fm.removeItem(at: tempRoot)
        }

        let store = ProjectStore()
        store.addProject(symlinkRepo.path)

        let model = SidebarListModel()
        model.projectStore = store

        let resolvedCWD = realRepo.resolvingSymlinksInPath().path
        let tab = Tab(id: UUID(), title: "Shell", cwd: resolvedCWD, gitBranch: "main")
        let session = SessionGroup(id: UUID(), name: "Dev", tabs: [tab], activeTabID: tab.id)
        let ws = Workspace(id: UUID(), name: "W", sessions: [session], activeSessionID: session.id)
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)

        model.update(from: snap)

        let hasSessionUnderAlias = model.rows.contains { row in
            if case let .sessionItem(card) = row {
                return card.sessionID == session.id && card.projectPath == symlinkRepo.path
            }
            return false
        }
        let headerCount = model.rows.compactMap { row -> Int? in
            if case let .projectHeader(h) = row, h.path == symlinkRepo.path { return h.sessionsCount }
            return nil
        }.first
        XCTAssertEqual(headerCount, 1, "Expected 1 session grouped under symlink project \(symlinkRepo.path)")
        XCTAssertTrue(hasSessionUnderAlias, "Expected session \(session.id) to be grouped under symlink project \(symlinkRepo.path)")
    }
}
