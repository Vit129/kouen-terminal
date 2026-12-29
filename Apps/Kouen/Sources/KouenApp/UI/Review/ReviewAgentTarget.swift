import Foundation
import KouenIPC

struct ReviewAgentTarget: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let cwd: String
    let agentPID: Int32

    /// Idle agents of the active workspace that work inside the worktree at `root`.
    @MainActor
    static func idle(in root: String) -> [ReviewAgentTarget] {
        let workspace = SessionCoordinator.shared.snapshot.activeWorkspace
        return (workspace?.sessions ?? []).flatMap(\.tabs).flatMap { tab in
            tab.rootPane.allLeaves().flatMap(\.surfaces).compactMap { surface in
                guard let agent = tab.paneAgents?[surface.id.uuidString],
                      agent.activity == .idle,
                      let cwd = surface.cwd,
                      cwd == root || cwd.hasPrefix(root + "/") else { return nil }
                return ReviewAgentTarget(id: surface.id, title: "\(tab.title) · \(surface.label ?? surface.title) · \(agent.kind.displayName)", cwd: cwd, agentPID: agent.pid)
            }
        }
    }
}

enum ReviewAgentOwner: Equatable, Sendable {
    case tab(TabID)
    case browserPane(PaneID)
}

/// Resolves idle agent panes strictly scoped to the owning tab, session, or
/// Git project within the owning workspace — never leaking agents from
/// unrelated tabs, sessions, projects, or other workspaces.
@MainActor
enum DocumentReviewTargetResolver {
    static func targets(
        in snapshot: SessionSnapshot,
        owner: ReviewAgentOwner,
        repoRootResolver: @MainActor (String) -> String? = canonicalGitRepoRoot(for:)
    ) -> [ReviewAgentTarget] {
        guard let location = locateOwner(owner, in: snapshot) else { return [] }
        let owningWorkspace = location.workspace
        let owningSession = location.session
        let owningTab = location.tab

        let owningProjectRoot = resolvedProjectRoot(for: owningTab, surfaceCWD: owningTab.cwd, repoRootResolver: repoRootResolver)

        var repoRootMemo: [String: String?] = [:]
        func cachedRepoRoot(_ path: String) -> String? {
            if let hit = repoRootMemo[path] { return hit }
            let computed = repoRootResolver(path)
            repoRootMemo[path] = computed
            return computed
        }

        var thisTabTargets: [ReviewAgentTarget] = []
        var sameSessionTargets: [ReviewAgentTarget] = []
        var sameProjectTargets: [ReviewAgentTarget] = []

        for session in owningWorkspace.sessions {
            let isSameSession = session.id == owningSession.id
            for tab in session.tabs {
                let isSameTab = tab.id == owningTab.id
                for leaf in tab.rootPane.allLeaves() {
                    for surface in leaf.surfaces {
                        guard let agent = tab.paneAgents?[surface.id.uuidString],
                              agent.activity == .idle else { continue }
                        let cwd = surface.cwd ?? tab.cwd
                        let paneName = surface.label ?? surface.title
                        let agentName = agent.kind.displayName

                        if isSameTab {
                            thisTabTargets.append(ReviewAgentTarget(
                                id: surface.id,
                                title: "This Tab · \(paneName) · \(agentName)",
                                cwd: cwd,
                                agentPID: agent.pid
                            ))
                        } else if isSameSession {
                            sameSessionTargets.append(ReviewAgentTarget(
                                id: surface.id,
                                title: "\(tab.title) · \(paneName) · \(agentName)",
                                cwd: cwd,
                                agentPID: agent.pid
                            ))
                        } else if let owningProjectRoot {
                            let candidateRoot = resolvedProjectRoot(
                                for: tab,
                                surfaceCWD: cwd,
                                repoRootResolver: cachedRepoRoot
                            )
                            guard candidateRoot == owningProjectRoot else { continue }
                            let label = projectLabel(session: session, tab: tab, cwd: cwd)
                            sameProjectTargets.append(ReviewAgentTarget(
                                id: surface.id,
                                title: "\(label) · \(paneName) · \(agentName)",
                                cwd: cwd,
                                agentPID: agent.pid
                            ))
                        }
                    }
                }
            }
        }
        return thisTabTargets + sameSessionTargets + sameProjectTargets
    }

    private static func locateOwner(
        _ owner: ReviewAgentOwner,
        in snapshot: SessionSnapshot
    ) -> (workspace: Workspace, session: SessionGroup, tab: Tab)? {
        for workspace in snapshot.workspaces {
            for session in workspace.sessions {
                for tab in session.tabs {
                    switch owner {
                    case .tab(let tabID):
                        if tab.id == tabID {
                            return (workspace, session, tab)
                        }
                    case .browserPane(let paneID):
                        if tab.rootPane.allBrowserLeaves().contains(where: { $0.id == paneID }) {
                            return (workspace, session, tab)
                        }
                    }
                }
            }
        }
        return nil
    }

    private static func resolvedProjectRoot(
        for tab: Tab,
        surfaceCWD: String,
        repoRootResolver: (String) -> String?
    ) -> String? {
        // Kouen-managed worktrees store their main repo root on `parentRepoPath`.
        if let parentRepo = tab.parentRepoPath, !parentRepo.isEmpty {
            let worktreeRoot = normalizePath(tab.worktreePath ?? tab.cwd)
            let normalizedCWD = normalizePath(surfaceCWD)
            if normalizedCWD == worktreeRoot || normalizedCWD.hasPrefix(worktreeRoot + "/") {
                return normalizePath(parentRepo)
            }
        }
        return repoRootResolver(surfaceCWD).map(normalizePath)
    }

    private static func projectLabel(session: SessionGroup, tab: Tab, cwd: String) -> String {
        let base = session.name.isEmpty ? tab.title : "\(session.name) · \(tab.title)"
        if let branch = tab.gitBranch, !branch.isEmpty {
            return "\(base) [\(branch)]"
        }
        let folder = (cwd as NSString).lastPathComponent
        return folder.isEmpty ? base : "\(base) [\(folder)]"
    }

    private static func normalizePath(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
    }

    @MainActor private static var gitRootCache: [String: (value: String?, expiresAt: Date)] = [:]
    private static let gitRootCacheTTL: TimeInterval = 5.0
    private static let gitRootCacheLimit = 256

    /// Pure-Swift canonical Git common-dir root lookup (no subprocesses, safe on @MainActor).
    /// Handles main checkouts and linked worktrees (`gitdir:` + `commondir` or `/worktrees/<name>`).
    /// Returns `nil` when `path` is not inside a Git repository.
    @MainActor
    static func canonicalGitRepoRoot(for path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let now = Date()
        if let cached = gitRootCache[path], cached.expiresAt > now {
            return cached.value
        }
        let resolved = computeCanonicalGitRepoRoot(for: path)
        if gitRootCache.count >= gitRootCacheLimit {
            gitRootCache.removeAll(keepingCapacity: true)
        }
        gitRootCache[path] = (resolved, now.addingTimeInterval(gitRootCacheTTL))
        return resolved
    }

    private static func computeCanonicalGitRepoRoot(for path: String) -> String? {
        guard !path.isEmpty else { return nil }
        var url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let fm = FileManager.default

        for _ in 0..<16 {
            let dotGit = url.appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) {
                if isDirectory.boolValue {
                    return url.path
                }
                guard let content = try? String(contentsOf: dotGit, encoding: .utf8),
                      let gitdirLine = content.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") })
                else { return nil }
                let rawGitDir = gitdirLine.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                let gitDirURL = rawGitDir.hasPrefix("/")
                    ? URL(fileURLWithPath: rawGitDir, isDirectory: true)
                    : url.appendingPathComponent(rawGitDir, isDirectory: true)
                let resolvedGitDir = gitDirURL.resolvingSymlinksInPath().standardizedFileURL

                let commonDirFile = resolvedGitDir.appendingPathComponent("commondir")
                if let commonRaw = try? String(contentsOf: commonDirFile, encoding: .utf8) {
                    let trimmed = commonRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                    let commonURL = (trimmed.hasPrefix("/")
                        ? URL(fileURLWithPath: trimmed, isDirectory: true)
                        : resolvedGitDir.appendingPathComponent(trimmed, isDirectory: true))
                        .resolvingSymlinksInPath()
                        .standardizedFileURL
                    if commonURL.lastPathComponent == ".git" {
                        return commonURL.deletingLastPathComponent().path
                    }
                    return commonURL.path
                }

                if let marker = resolvedGitDir.path.range(of: "/.git/worktrees/") {
                    return String(resolvedGitDir.path[..<marker.lowerBound])
                }
                return nil
            }
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }
            url = parent
        }
        return nil
    }
}
