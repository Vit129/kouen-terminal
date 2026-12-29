import Foundation
import KouenCore
import KouenIPC

/// Rows for what belongs to no listed project: a session in a folder that is not a repository, such as
/// the folder that holds all of them, and the phone jobs a session runs.
extension SidebarListModel {
    /// Whether `session` shows under the project at `projectIdentity`.
    func belongs(_ session: SessionGroup, to projectIdentity: String, identity: (String) -> String) -> Bool {
        if identity(repoRootForSession(session)) == projectIdentity { return true }
        return session.tabs.contains { tab in
            let cwd = identity(tab.cwd)
            if cwd == projectIdentity || cwd.hasPrefix(projectIdentity + "/") { return true }
            return tab.parentRepoPath.map { identity($0) == projectIdentity } ?? false
        }
    }

    /// The group whose source folder holds `path`, the closest one first.
    static func categoryID(holding path: String, in categories: [ProjectCategory], identity: (String) -> String) -> String? {
        let path = identity(path)
        return categories.compactMap { category -> (id: String, folder: String)? in
            guard let folder = category.sourceFolder.map(identity),
                  path == folder || path.hasPrefix(folder + "/") else { return nil }
            return (category.id, folder)
        }
        .max { $0.folder.count < $1.folder.count }?.id
    }

    /// A session's row without the parts that need a repository.
    func unlistedSessionRow(_ session: SessionGroup, categoryID: String?) -> SidebarSessionRow {
        let tab = session.activeTab ?? session.tabs.first
        let cwd = tab?.cwd ?? ""
        let folder = cwd.isEmpty ? session.name : (cwd as NSString).lastPathComponent
        let status = session.chromeStatus
        let text = SidebarSessionRowText(
            session: session, status: status,
            taskTitle: tab.flatMap {
                SessionNameLogic.taskTitle(for: $0, isUserNamed: userNamedTabIDs().contains($0.id),
                                           agentTitle: titleStore.title(for: $0))
            },
            branch: folder, knownBranch: nil, cwd: cwd)
        let recovery = Self.primaryRecovery(in: session)
        return .sessionItem(SidebarSessionCardItem(
            id: session.id.uuidString, projectPath: cwd, categoryID: categoryID,
            title: text.title, branch: folder,
            subtitle: text.detail ?? (text.title == folder ? nil : folder),
            isRunning: true, isSelected: session.id == activeSessionID, isDirty: false,
            sessionID: session.id, worktreePath: nil, status: status,
            subagentsCount: tab?.subagents?.count ?? 0,
            localhostPort: session.tabs.compactMap { $0.listeningPorts.min() }.min(),
            recoveryState: recovery?.state, recoverySurfaceID: recovery?.surfaceID,
            recoveryFailureReason: recovery?.failureReason,
            activeAgentKinds: Self.activeAgentKinds(in: session), cwd: cwd, help: text.help))
    }
}
