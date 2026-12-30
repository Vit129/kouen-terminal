import AppKit
import KouenCore
import KouenGit
import Observation

// MARK: - Shared types

struct RepoGitMetadata: Sendable, Equatable {
    let prNumber: Int?
    let prURL: String?
    let prTitle: String?
    let prBaseBranch: String?
    let prChecksStatus: GitHubCLIClient.ChecksStatus?
    /// `nil` when there's no PR at all; `false` covers both real conflicts and GitHub still
    /// computing merge state — P39 G3's merge action treats both the same (don't offer to merge).
    let prMergeable: Bool?
    /// M8: `"APPROVED"` lets `mergePR` offer a checks-waiver — `prMergeable` (no conflicts)
    /// is still always required, never waived.
    let prReviewDecision: String?
    let aheadCount: Int?
    let behindCount: Int?
}

enum SidebarSessionRow: Identifiable {
    case groupHeader(id: String, name: String, rootPath: String?, count: Int, isCollapsed: Bool, status: BoardColumnKind)
    case projectHeader(SidebarProjectHeaderItem)
    case worktreeDisclosure(projectPath: String, count: Int, isExpanded: Bool)
    case sessionItem(SidebarSessionCardItem)
    /// `isInTree` false: no project or group holds its folder.
    case phoneJob(PhoneJob, isInTree: Bool)
    case phoneJobsHeader
    case divider

    var id: String {
        switch self {
        case let .groupHeader(id, _, _, _, _, _): "group-\(id)"
        case let .projectHeader(p): "proj-\(p.path)"
        case let .worktreeDisclosure(path, _, _): "worktrees-\(path)"
        case let .sessionItem(s): "sess-\(s.id)"
        case let .phoneJob(job, _): "job-\(job.id)"
        case .phoneJobsHeader: "phone-jobs"
        case .divider: "divider"
        }
    }
}

struct SidebarProjectHeaderItem: Identifiable, Sendable {
    let path: String
    let name: String
    let categoryID: String?
    let hasWorktrees: Bool
    let sessionsCount: Int
    let isCollapsed: Bool
    /// The project's folder no longer exists (moved/renamed/deleted) — offer Relocate/Remove.
    var isMissing: Bool = false
    /// The primary checkout's branch when git has reported one, and its last activity.
    var branch: String? = nil
    var lastActivityAt: Date? = nil
    var newSessionName = "main"

    var id: String { path }
    /// No session is open, so the header is the project's only row.
    var isIdle: Bool { sessionsCount == 0 }
    /// Clicking an idle header opens a session with this name; nil keeps the collapse toggle.
    var sessionNameOnClick: String? { isIdle && !isMissing ? newSessionName : nil }
}

extension SessionGroup {
    var chromeStatus: TabStatus {
        var statuses = Set<TabStatus>()
        for tab in tabs {
            statuses.insert(tab.status)
            for agent in tab.paneAgents?.values ?? [:].values {
                statuses.insert(agent.activity.chromeStatus)
            }
            if let agent = tab.agent {
                statuses.insert(agent.activity.chromeStatus)
            }
        }
        return [.running, .waiting, .error, .done].first { statuses.contains($0) } ?? .idle
    }
}

private extension AgentActivity {
    var chromeStatus: TabStatus {
        switch self {
        case .working: .running
        case .awaiting: .waiting
        case .errored: .error
        case .idle: .idle
        }
    }
}

struct SidebarSessionCardItem: Identifiable, Sendable {
    let id: String
    let projectPath: String
    let categoryID: String?
    let title: String
    let branch: String
    let subtitle: String?
    let isRunning: Bool
    let isSelected: Bool
    let isDirty: Bool
    let sessionID: SessionID?
    let worktreePath: String?
    var status: TabStatus = .idle
    let subagentsCount: Int
    let localhostPort: Int?
    var isPrimaryCheckout = false
    var lastActivityAt: Date? = nil
    var prInfo: GitHubCLIClient.PRInfo? = nil
    var prRepoPath: String? = nil
    var recoveryState: AgentRecoveryState? = nil
    var recoverySurfaceID: SurfaceID? = nil
    var recoveryFailureReason: String? = nil
    var activeAgentKinds: [AgentKind] = []
    var cwd = ""
    var help = ""
}

struct SidebarWorktreeEntry: Sendable, Equatable, Hashable {
    let path: String
    let head: String
    let branch: String
    let isMain: Bool
    let isLocked: Bool
    var baseBranch: String = "main"
    var aheadCount: Int? = nil
    var behindCount: Int? = nil
    var isMerged: Bool = false
    var lastActivityAt: Date? = nil
}

// MARK: - Observable model

@Observable @MainActor
final class SidebarListModel {
    var rows: [SidebarSessionRow] = []
    var activeSessionID: SessionID?
    var activeWorkspaceID: WorkspaceID?
    private(set) var activeProjectPath: String?
    var isSidebarVisible = false
    private var activeProjectCategoryID: String?
    private(set) var sessions: [SessionGroup] = []
    private var isRebuilding = false

    var phoneJobs: [PhoneJob] = [] {
        didSet { if phoneJobs != oldValue { scheduleRebuild() } }
    }
    /// The job whose conversation is on screen instead of a terminal.
    var shownJobID: String?
    var projectStore: ProjectStore?
    var gitStatuses: [String: ProjectGitStatus] = [:]

    var collapsedGroups = Set<String>()
    var collapsedProjects = Set<String>()
    private(set) var projectReveal: (id: UUID, path: String)?
    private var repositoryRootsByFolder: [String: String] = [:]
    private var expandedWorktreeGroups = Set<String>()
    private(set) var projectWorktrees: [String: [SidebarWorktreeEntry]] = [:]
    var pinnedRepos: Set<String> = {
        let array = SidebarPinnedReposPersistence.load()
        return Set(array)
    }()
    private var repoRootCache: [String: (repoRoot: String?, fetchedAt: Date)] = [:]
    private var repoRootUpdatesInProgress: Set<String> = []
    private var lastWorktreeFetchTime: [String: Date] = [:]
    /// Reflog/worktree-dir mtimes seen at the last `git worktree list` per repo; unchanged → skip.
    private var lastWorktreeSignature: [String: [Date]] = [:]
    @ObservationIgnored private(set) var pendingRebuild: Task<Void, Never>?
    @ObservationIgnored var titleStore = AgentTaskTitleStore.shared
    @ObservationIgnored var userNamedTabIDs = { SessionCoordinator.shared.manuallyRenamedTabIDs }
    @ObservationIgnored private var isObservingTitles = false

    private var gitStatusFetchedAt: [String: Date] = [:]
    private var gitStatusFetchInProgress: Set<String> = []
    private static let gitStatusTTL: TimeInterval = 60.0

    private var primaryRepoCheckCache: [String: (isPrimary: Bool, checkedAt: Date)] = [:]
    private static let primaryRepoCheckTTL: TimeInterval = 10.0
    private static let linkedWorktreeRecheckInterval: TimeInterval = 30.0

    private var prInfoByDir: [String: GitHubCLIClient.PRInfo] = [:]
    private var prFetchedAt: [String: Date] = [:]
    private var prFetchInProgress: Set<String> = []
    private static let prTTL: TimeInterval = 60.0

    // MARK: - Main update

    func update(from snapshot: SessionSnapshot) {
        let newSessions = snapshot.activeWorkspace?.sessions ?? []
        let newActiveSessionID = snapshot.activeWorkspace?.activeSessionID
        let newActiveWorkspaceID = snapshot.activeWorkspaceID

        if newSessions == sessions,
           newActiveSessionID == activeSessionID,
           newActiveWorkspaceID == activeWorkspaceID {
            return
        }

        sessions = newSessions
        activeSessionID = newActiveSessionID
        activeWorkspaceID = newActiveWorkspaceID

        pruneCachesIfNeeded()
        rebuildRows()
    }

    private func pruneCachesIfNeeded() {
        let now = Date()
        if repoRootCache.count > 100 {
            repoRootCache = repoRootCache.filter { now.timeIntervalSince($0.value.fetchedAt) < 300 }
        }
        if gitStatusFetchedAt.count > 100 {
            gitStatusFetchedAt = gitStatusFetchedAt.filter { now.timeIntervalSince($0.value) < 300 }
        }
        if lastWorktreeFetchTime.count > 100 {
            lastWorktreeFetchTime = lastWorktreeFetchTime.filter { now.timeIntervalSince($0.value) < 300 }
        }
        if primaryRepoCheckCache.count > 100 {
            primaryRepoCheckCache = primaryRepoCheckCache.filter { now.timeIntervalSince($0.value.checkedAt) < 300 }
        }
    }

    /// Rebuilds when a title arrives. It only observes: loads stay with the tab bar.
    private func observeAgentTitles() {
        let tabs = sessions.compactMap { $0.activeTab ?? $0.tabs.first }
        // With no agent session the store is never read, so there is nothing to register on.
        guard !isObservingTitles, tabs.contains(where: { SessionNameLogic.agentSession(for: $0) != nil }) else { return }
        isObservingTitles = true
        withObservationTracking {
            for tab in tabs { _ = titleStore.title(for: tab) }
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.isObservingTitles = false
                self?.scheduleRebuild()
            }
        }
    }

    // MARK: - Collapse toggles

    func toggleCollapse(id: String) {
        if collapsedGroups.contains(id) {
            collapsedGroups.remove(id)
        } else {
            collapsedGroups.insert(id)
        }
        rebuildRows()
    }

    func toggleCollapse(rootPath: String) {
        toggleCollapse(id: rootPath)
    }

    func toggleProjectCollapse(path: String) {
        if collapsedProjects.contains(path) {
            collapsedProjects.remove(path)
        } else {
            collapsedProjects.insert(path)
        }
        rebuildRows()
    }

    func expandActiveProjectGroup() {
        guard let activeProjectCategoryID,
              collapsedGroups.remove(activeProjectCategoryID) != nil else { return }
        rebuildRows()
    }

    func revealProject(_ entry: ProjectEntry) {
        if let categoryID = entry.categoryID {
            collapsedGroups.remove(categoryID)
        }
        projectReveal = (UUID(), entry.path)
        rebuildRows()
    }

    /// Returns the path to add, or reveals the existing row in its original category.
    func projectPathForAdd(_ path: String) async -> String? {
        let projectPath = await Task.detached(priority: .utility) {
            ProjectStore.repositoryProjectPath(path)
        }.value
        if let entry = projectStore?.project(at: projectPath) {
            revealProject(entry)
            return nil
        }
        return projectPath
    }

    func toggleWorktreeCollapse(rootPath: String) {
        if expandedWorktreeGroups.contains(rootPath) {
            expandedWorktreeGroups.remove(rootPath)
        } else {
            expandedWorktreeGroups.insert(rootPath)
        }
        rebuildRows()
    }

    // MARK: - Worktrees

    @discardableResult
    func updateWorktrees(force: Bool = false) -> [Task<Void, Never>] {
        let paths = Set(sessions.map { repoRootForSession($0) })
            .union(projectStore?.projects.map(\.path) ?? [])
        let rootPaths = paths.union(paths.compactMap { path in
            repositoryRootsByFolder[path].map { projectStore?.project(at: $0)?.path ?? $0 }
        })
        let now = Date()
        var scans: [Task<Void, Never>] = []
        for rootPath in rootPaths {
            // Linked worktree paths always return nil for worktreeSignature (.git is a file);
            // once mapped to their primary repo root, recheck them less frequently.
            let isMappedLinkedWorktree = repositoryRootsByFolder[rootPath].map { $0 != rootPath } ?? false
            let minInterval: TimeInterval = isMappedLinkedWorktree ? Self.linkedWorktreeRecheckInterval : 3.0
            if !force, let lastFetch = lastWorktreeFetchTime[rootPath],
               now.timeIntervalSince(lastFetch) < minInterval { continue }
            lastWorktreeFetchTime[rootPath] = now
            // Snapshots arrive constantly while a pane prints; only spawn git when a worktree's
            // HEAD moved, registrations changed, or a known checkout disappeared from disk.
            let signature = Self.worktreeSignature(rootPath: rootPath)
            let hasMissingWorktree = projectWorktrees[rootPath]?.contains {
                !FileManager.default.fileExists(atPath: $0.path)
            } ?? false
            if !force, !hasMissingWorktree, let signature, signature == lastWorktreeSignature[rootPath] { continue }
            lastWorktreeSignature[rootPath] = signature
            scans.append(Task {
                let (resolvedPath, worktrees) = await self.fetchWorktrees(for: rootPath)
                let containingRoot = resolvedPath == rootPath ? nil : resolvedPath
                let previousRoot = self.repositoryRootsByFolder[rootPath]
                self.repositoryRootsByFolder[rootPath] = containingRoot
                if previousRoot != containingRoot {
                    self.updateWorktrees()
                    self.scheduleRebuild()
                }
                if let worktrees, self.projectWorktrees[rootPath] != worktrees {
                    self.projectWorktrees[rootPath] = worktrees
                    self.scheduleRebuild()
                }
            })
        }
        return scans
    }

    /// Refreshes the visible project catalog and forces Git to re-read linked worktrees.
    /// Missing worktree directories are omitted by `fetchWorktrees`; registered primary
    /// projects remain in the catalog so moved repositories can still be reconciled.
    func refreshProjects() async {
        primaryRepoCheckCache.removeAll()
        await projectStore?.syncAllWatchedCategories()
        await projectStore?.refreshProjectAvailability()
        rebuildRows()
        for scan in updateWorktrees(force: true) {
            await scan.value
        }
        rebuildRows()
    }

    // MARK: - Row rebuild

    // Batch concurrent async completions (git metadata, repo root, worktrees) into a
    // single rebuild 80 ms after the last one fires instead of one rebuild per result.
    func scheduleRebuild() {
        pendingRebuild?.cancel()
        pendingRebuild = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled, let self else { return }
            self.rebuildRows()
        }
    }

    /// Auto-registers each session's repo as a project — only a real repo root (a `.git`
    /// *directory*). `repoRootForSession` falls back to the raw cwd while git is still resolving,
    /// which used to persist worktrees and non-repo folders as phantom projects.
    private func registerSessionProjects() {
        guard let store = projectStore else { return }
        let now = Date()
        let knownPaths = Set(store.projects.map(\.path))
        for session in sessions {
            let root = repoRootForSession(session)
            guard !root.isEmpty, root != "Other", !knownPaths.contains(root) else { continue }
            if let cached = primaryRepoCheckCache[root],
               now.timeIntervalSince(cached.checkedAt) < Self.primaryRepoCheckTTL {
                if cached.isPrimary { store.addProject(root) }
                continue
            }
            let isPrimary = WorkspaceRepositoryScanner.isPrimaryRepository(root)
            primaryRepoCheckCache[root] = (isPrimary, now)
            if isPrimary {
                store.addProject(root)
            }
        }
    }

    private func rebuildRows() {
        guard !isRebuilding else { return }
        isRebuilding = true
        defer { isRebuilding = false }

        registerSessionProjects()
        observeAgentTitles()

        // Memoize realpath lookups within a single rebuild pass.
        var identityCache: [String: String] = [:]
        func identity(_ path: String) -> String {
            if let cached = identityCache[path] { return cached }
            let resolved = ProjectStore.directoryIdentity(path)
            identityCache[path] = resolved
            return resolved
        }

        var newRows: [SidebarSessionRow] = []
        let activeSession = sessions.first { $0.id == activeSessionID }
        let activeRoot = activeSession.map { repoRootForSession($0) }.flatMap {
            $0 == "Other" ? nil : (repositoryRootsByFolder[$0] ?? $0)
        }
        var activeProject: ProjectEntry?

        if let store = projectStore, (!store.projects.isEmpty || !store.categories.isEmpty) {
            // Explicit repo entries keep their category even when a stored subfolder comes first.
            let availableProjects = store.projects.filter { !store.missingProjectPaths.contains($0.path) }
            let catalog = availableProjects.filter { repositoryRootsByFolder[$0.path] == nil }
            // The same resolved identity serves deduplication and active-project matching.
            let catalogRoots = catalog.map { (project: $0, path: identity($0.path)) }
            var seen = Set(catalogRoots.map(\.path))
            let inferredRoots = availableProjects.compactMap { entry -> (project: ProjectEntry, path: String)? in
                guard let root = repositoryRootsByFolder[entry.path],
                      !store.pendingReconciliationPaths.contains(entry.path) else { return nil }
                let path = identity(root)
                guard seen.insert(path).inserted else { return nil }
                var projected = entry
                projected.path = root
                return (projected, path)
            }
            let inferred = inferredRoots.map(\.project)
            if let activeRoot {
                let root = identity(activeRoot)
                activeProject = (catalogRoots.filter {
                    !store.pendingReconciliationPaths.contains($0.project.path) || $0.project.path == projectReveal?.path
                } + inferredRoots)
                .filter { root == $0.path || root.hasPrefix($0.path + "/") }
                .max { $0.path.count < $1.path.count }?.project
            }
            func shownProjects(in categoryID: String?) -> [ProjectEntry] {
                store.projects(inCategory: categoryID, revealing: projectReveal?.path, identity: identity)
                    .filter { repositoryRootsByFolder[$0.path] == nil }
                    + inferred.filter { $0.categoryID == categoryID }
            }
            let projectsByCategory = store.categories.map { ($0, shownProjects(in: $0.id)) }
            let uncategorized = shownProjects(in: nil)
            let places = jobPlaces(for: projectsByCategory.flatMap(\.1) + uncategorized, categories: store.categories, identity: identity)
            let shownIdentities = (projectsByCategory.flatMap(\.1) + uncategorized).map { identity($0.path) }
            // Until git has answered, the folder may still turn out to be a worktree of a listed project.
            let unlisted = sessions.filter { session in
                guard let cwd = (session.activeTab ?? session.tabs.first)?.cwd, repoRootCache[cwd] != nil else { return false }
                return !shownIdentities.contains { belongs(session, to: $0, identity: identity) }
            }
            let unlistedByCategory = Dictionary(grouping: unlisted) { session in
                Self.categoryID(holding: (session.activeTab ?? session.tabs.first)?.cwd ?? "", in: store.categories, identity: identity)
            }

            // Grouped by user-defined categories (e.g. "Personal")
            for (category, catProjects) in projectsByCategory {
                let isCollapsed = collapsedGroups.contains(category.id)
                newRows.append(.groupHeader(
                    id: category.id,
                    name: category.name,
                    rootPath: nil,
                    count: catProjects.count,
                    isCollapsed: isCollapsed,
                    status: .idle
                ))
                if !isCollapsed {
                    newRows += (unlistedByCategory[category.id] ?? []).map { unlistedSessionRow($0, categoryID: category.id) }
                        + PhoneJobPlaces.rows(places.byCategory[category.id])
                    for project in catProjects.sorted(by: { $0.path.lowercased() < $1.path.lowercased() }) {
                        appendProjectAndSessions(project, into: &newRows, jobs: places.byProject[identity(project.path)], identity: identity)
                    }
                }
            }

            // Standalone / Uncategorized projects
            let unlistedElsewhere = unlistedByCategory[nil] ?? []
            if !store.categories.isEmpty && !(uncategorized.isEmpty && unlistedElsewhere.isEmpty) {
                newRows.append(.divider)
            }
            newRows += unlistedElsewhere.map { unlistedSessionRow($0, categoryID: nil) }
            for project in uncategorized.sorted(by: { $0.path.lowercased() < $1.path.lowercased() }) {
                appendProjectAndSessions(project, into: &newRows, jobs: places.byProject[identity(project.path)], identity: identity)
            }
            newRows += places.elsewhereRows
        } else {
            // Standalone repos without groups: render directly as project headers
            var seenProjects = Set<String>(), entries: [ProjectEntry] = []
            let activeIdentity = activeRoot.map(identity)
            for session in sessions {
                let sessionPath = repoRootForSession(session)
                let rootPath = repositoryRootsByFolder[sessionPath] ?? sessionPath
                let rootIdentity = identity(rootPath)
                guard !rootPath.isEmpty, rootPath != "Other",
                      seenProjects.insert(rootIdentity).inserted else { continue }
                let entry = ProjectEntry(path: rootPath, categoryID: nil)
                if let activeIdentity, activeIdentity == rootIdentity {
                    activeProject = entry
                }
                entries.append(entry)
            }
            let places = jobPlaces(for: entries, categories: [], identity: identity)
            for entry in entries {
                appendProjectAndSessions(entry, into: &newRows, jobs: places.byProject[identity(entry.path)], identity: identity)
            }
            newRows += places.elsewhereRows
        }

        activeProjectPath = activeProject?.path
        activeProjectCategoryID = activeProject?.categoryID
        rows = newRows
    }

    private func jobPlaces(for projects: [ProjectEntry], categories: [ProjectCategory], identity: (String) -> String) -> PhoneJobPlaces {
        PhoneJobPlaces(
            phoneJobs,
            projects: projects.map { project in
                (identity(project.path), ([project.path] + (projectWorktrees[project.path] ?? []).map(\.path)).map(identity))
            },
            categories: categories, identity: identity)
    }

    private func appendProjectAndSessions(
        _ project: ProjectEntry,
        into result: inout [SidebarSessionRow],
        preferredSession: SessionGroup? = nil,
        jobs: [PhoneJob]?,
        identity: (String) -> String
    ) {
        let projectIdentity = identity(project.path)

        // 1. Gather all active sessions belonging to this project
        let matchingSessions: [SessionGroup]
        if let preferred = preferredSession {
            matchingSessions = [preferred]
        } else {
            matchingSessions = sessions.filter { belongs($0, to: projectIdentity, identity: identity) }
        }

        // 2. Gather non-main worktrees for this project
        let discoveredWorktrees = projectWorktrees[project.path]
        let rawWorktrees = discoveredWorktrees ?? []
        let extraWorktrees = rawWorktrees.filter { wt in
            guard !wt.isMain else { return false }
            return !matchingSessions.contains { sess in
                sess.tabs.contains { $0.cwd == wt.path || $0.cwd.hasPrefix(wt.path + "/") }
            }
        }

        let hasWorktrees = rawWorktrees.contains { !$0.isMain }
        // An idle header opens a session instead of collapsing, so it cannot stay collapsed.
        let isCollapsed = collapsedProjects.contains(project.path) && !matchingSessions.isEmpty
        var headerItem = SidebarProjectHeaderItem(
            path: project.path,
            name: ProjectGroupResolver.pathDisplayName(project.path),
            categoryID: project.categoryID,
            hasWorktrees: hasWorktrees,
            sessionsCount: matchingSessions.count,
            isCollapsed: isCollapsed,
            isMissing: !FileManager.default.fileExists(atPath: project.path)
        )
        if isCollapsed {
            result.append(.projectHeader(headerItem))
            return
        }

        let primary = rawWorktrees.first(where: \.isMain)
        let primaryPath = primary?.path ?? project.path
        let primaryIdentity = identity(primaryPath)
        let primarySessions = matchingSessions.filter { session in
            guard let tab = session.activeTab else { return false }
            if let worktreePath = tab.worktreePath { return identity(worktreePath) == primaryIdentity }
            let tabCWD = identity(tab.cwd)
            return (tabCWD == primaryIdentity || tabCWD.hasPrefix(primaryIdentity + "/"))
                && !rawWorktrees.contains { worktree in
                    guard !worktree.isMain else { return false }
                    let wtIdentity = identity(worktree.path)
                    return tabCWD == wtIdentity || tabCWD.hasPrefix(wtIdentity + "/")
                }
        }
        // Wait for discovery before claiming this path is a primary checkout.
        let showsPrimaryCheckout = discoveredWorktrees != nil || headerItem.isMissing
        let primarySession = showsPrimaryCheckout ? primarySessions.first : nil
        let knownPrimaryBranch = [primary?.branch, primarySession?.activeTab?.gitBranch, gitStatuses[project.path]?.branch]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let primaryBranch = knownPrimaryBranch ?? "main"

        headerItem.branch = knownPrimaryBranch
        headerItem.lastActivityAt = primary?.lastActivityAt
        headerItem.newSessionName = primaryBranch
        result.append(.projectHeader(headerItem))
        if primarySession == nil, showsPrimaryCheckout, primary == nil, !headerItem.isMissing {
            fetchGitStatusForProject(project.path)
        }

        if primarySession == nil, showsPrimaryCheckout, !headerItem.isIdle {
            result.append(.sessionItem(SidebarSessionCardItem(
                id: "idle-\(project.path)",
                projectPath: project.path,
                categoryID: project.categoryID,
                title: primaryBranch,
                branch: primaryBranch,
                subtitle: nil,
                isRunning: false,
                isSelected: false,
                isDirty: false,
                sessionID: nil,
                worktreePath: nil,
                subagentsCount: 0,
                localhostPort: nil,
                isPrimaryCheckout: true,
                lastActivityAt: primary?.lastActivityAt,
                cwd: primaryPath,
                help: SidebarSessionRowText.help(title: primaryBranch, branch: knownPrimaryBranch, cwd: primaryPath)
            )))
        }

        // Put the primary checkout first and keep every other session selectable.
        let orderedSessions = [primarySession].compactMap { $0 }
            + matchingSessions.filter { $0.id != primarySession?.id }
        let userNamed = orderedSessions.isEmpty ? [] : userNamedTabIDs()
        for sess in orderedSessions {
            let tab = sess.activeTab ?? sess.tabs.first
            let isPrimary = sess.id == primarySession?.id
            let tabBranch = tab?.gitBranch?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let branch = isPrimary ? primaryBranch : (tabBranch.isEmpty ? "main" : tabBranch)
            let status = sess.chromeStatus
            let text = SidebarSessionRowText(
                session: sess,
                status: status,
                taskTitle: tab.flatMap {
                    SessionNameLogic.taskTitle(for: $0, isUserNamed: userNamed.contains($0.id),
                                               agentTitle: titleStore.title(for: $0))
                },
                branch: branch,
                knownBranch: isPrimary ? knownPrimaryBranch : (tabBranch.isEmpty ? nil : tabBranch),
                cwd: tab?.cwd ?? project.path
            )
            let statusDir = tab?.cwd ?? project.path
            let isDirty = (gitStatuses[statusDir] ?? gitStatuses[project.path])?.isDirty ?? false
            let port = tab?.listeningPorts.first ?? sess.tabs.compactMap({ $0.listeningPorts.min() }).min()
            let isSelected = sess.id == activeSessionID

            let lastActivityAt = isPrimary
                ? ([primary?.lastActivityAt].compactMap { $0 }
                    + sess.tabs.flatMap { Self.agentSnapshots(in: $0).map(\.lastActivityAt) }).max()
                : nil

            let prDir = tab?.cwd ?? project.path
            let prInfo: GitHubCLIClient.PRInfo?
            if SidebarPRLogic.shouldFetchPR(branch: branch) {
                fetchPRInfoIfNeeded(for: prDir)
                prInfo = prInfoByDir[prDir].flatMap { $0.state == .open ? $0 : nil }
            } else {
                prInfo = nil
            }

            let recovery = Self.primaryRecovery(in: sess)
            let cardItem = SidebarSessionCardItem(
                id: sess.id.uuidString,
                projectPath: project.path,
                categoryID: project.categoryID,
                title: text.title,
                branch: branch,
                subtitle: text.detail,
                isRunning: true,
                isSelected: isSelected,
                isDirty: isDirty,
                sessionID: sess.id,
                worktreePath: nil,
                status: status,
                subagentsCount: tab?.subagents?.count ?? 0,
                localhostPort: port,
                isPrimaryCheckout: isPrimary,
                lastActivityAt: lastActivityAt,
                prInfo: prInfo,
                prRepoPath: prDir,
                recoveryState: recovery?.state,
                recoverySurfaceID: recovery?.surfaceID,
                recoveryFailureReason: recovery?.failureReason,
                activeAgentKinds: Self.activeAgentKinds(in: sess),
                cwd: tab?.cwd ?? project.path,
                help: text.help
            )
            result.append(.sessionItem(cardItem))
        }
        result += PhoneJobPlaces.rows(jobs)

        guard !extraWorktrees.isEmpty else { return }
        let isExpanded = expandedWorktreeGroups.contains(project.path)
        result.append(.worktreeDisclosure(projectPath: project.path, count: extraWorktrees.count, isExpanded: isExpanded))
        guard isExpanded else { return }

        for wt in extraWorktrees {
            let prInfo: GitHubCLIClient.PRInfo?
            if SidebarPRLogic.shouldFetchPR(branch: wt.branch) {
                fetchPRInfoIfNeeded(for: wt.path)
                prInfo = prInfoByDir[wt.path].flatMap { $0.state == .open ? $0 : nil }
            } else {
                prInfo = nil
            }

            let cardItem = SidebarSessionCardItem(
                id: "wt-\(wt.path)",
                projectPath: project.path,
                categoryID: project.categoryID,
                title: wt.branch,
                branch: wt.branch,
                subtitle: KouenDesign.shortenPath(wt.path),
                isRunning: false,
                isSelected: false,
                isDirty: false,
                sessionID: nil,
                worktreePath: wt.path,
                subagentsCount: 0,
                localhostPort: nil,
                prInfo: prInfo,
                prRepoPath: wt.path,
                cwd: wt.path,
                help: SidebarSessionRowText.help(title: wt.branch, branch: wt.branch, cwd: wt.path)
            )
            result.append(.sessionItem(cardItem))
        }
    }

    private func fetchGitStatusForProject(_ path: String) {
        let now = Date()
        if let lastFetch = gitStatusFetchedAt[path], now.timeIntervalSince(lastFetch) < Self.gitStatusTTL {
            return
        }
        guard gitStatusFetchInProgress.insert(path).inserted else { return }
        Task { [weak self] in
            let status = await fetchGitStatus(for: path)
            await MainActor.run {
                guard let self else { return }
                self.gitStatusFetchInProgress.remove(path)
                self.gitStatusFetchedAt[path] = Date()
                if let status {
                    self.gitStatuses[path] = status
                    self.scheduleRebuild()
                }
            }
        }
    }

    private func fetchPRInfoIfNeeded(for dir: String) {
        let now = Date()
        if let lastFetch = prFetchedAt[dir], now.timeIntervalSince(lastFetch) < Self.prTTL {
            return
        }
        guard prFetchInProgress.insert(dir).inserted else { return }
        Task { [weak self] in
            let info = await Task.detached(priority: .utility) {
                GitHubCLIClient().prForCurrentBranch(repoPath: dir)
            }.value
            await MainActor.run {
                guard let self else { return }
                self.prFetchInProgress.remove(dir)
                self.prFetchedAt[dir] = Date()
                let previous = self.prInfoByDir[dir]
                if let info {
                    self.prInfoByDir[dir] = info
                } else {
                    self.prInfoByDir.removeValue(forKey: dir)
                }
                if previous != info {
                    self.scheduleRebuild()
                }
            }
        }
    }

    func refreshPRInfo(for dir: String) {
        prFetchedAt.removeValue(forKey: dir)
        fetchPRInfoIfNeeded(for: dir)
    }

    func mergePR(
        prNumber: Int,
        method: GitHubCLIClient.MergeMethod,
        in dir: String
    ) async -> GitHubCLIClient.MergeResult {
        let result = await Task.detached(priority: .userInitiated) {
            GitHubCLIClient().merge(repoPath: dir, prNumber: prNumber, method: method)
        }.value
        if result.success {
            prInfoByDir.removeValue(forKey: dir)
            prFetchedAt.removeValue(forKey: dir)
            updateWorktrees(force: true)
            scheduleRebuild()
        }
        return result
    }

    private static func agentSnapshots(in tab: Tab) -> [AgentSnapshot] {
        // Multiple panes can run the same agent kind with different activity.
        var snapshots = tab.paneAgents.map { Array($0.values) } ?? []
        if let agent = tab.agent { snapshots.append(agent) }
        return snapshots
    }

    // MARK: - Helpers

    func repoRootForSession(_ session: SessionGroup) -> String {
        guard let tab = session.activeTab ?? session.tabs.first else { return "Other" }
        if let parentRepoPath = tab.parentRepoPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !parentRepoPath.isEmpty {
            // Normalize through the same --git-common-dir key as non-worktree tabs of this repo,
            // so a task worktree's session groups with the main repo instead of splitting off.
            return gitRepoRoot(for: parentRepoPath) ?? parentRepoPath
        }
        if let gitRoot = gitRepoRoot(for: tab.cwd) { return gitRoot }
        return tab.cwd.isEmpty ? "Other" : tab.cwd
    }

    private func groupName(forRootPath rootPath: String) -> String {
        KouenDesign.projectGroupDisplayName(forRootPath: rootPath)
    }

    private func gitRepoRoot(for path: String) -> String? {
        let now = Date()
        if let cached = repoRootCache[path], now.timeIntervalSince(cached.fetchedAt) < 60.0 {
            return cached.repoRoot
        }
        if repoRootUpdatesInProgress.insert(path).inserted {
            Task {
                let root = await self.resolveGitRepoRoot(for: path)
                self.repoRootCache[path] = (repoRoot: root, fetchedAt: Date())
                self.repoRootUpdatesInProgress.remove(path)
                self.scheduleRebuild()
            }
        }
        return repoRootCache[path]?.repoRoot
    }

    private func resolveGitRepoRoot(for path: String) async -> String? {
        await Task.detached(priority: .utility) {
            GitService.shared.resolveRepoRoot(for: path)
        }.value
    }

    /// Modification dates of everything `git worktree list --porcelain` output depends on:
    /// `.git/worktrees` (add/remove) and each HEAD reflog (commit, checkout, reset), in a stable
    /// order. Nil when `.git` is not a directory (a linked worktree), so callers fall back to time.
    nonisolated static func worktreeSignature(rootPath: String, fileManager: FileManager = .default) -> [Date]? {
        let git = URL(fileURLWithPath: rootPath).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: git.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        func mtime(_ url: URL) -> Date {
            (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
        }
        let worktreesDir = git.appendingPathComponent("worktrees")
        let names = ((try? fileManager.contentsOfDirectory(atPath: worktreesDir.path)) ?? []).sorted()
        return [mtime(worktreesDir), mtime(git.appendingPathComponent("logs/HEAD"))]
            + names.map { mtime(worktreesDir.appendingPathComponent($0).appendingPathComponent("logs/HEAD")) }
    }

    private func fetchWorktrees(for path: String) async -> (String, [SidebarWorktreeEntry]?) {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return (path, []) }
        return await Task.detached(priority: .utility) {
            let rootPath = ProjectStore.repositoryProjectPath(path)
            guard rootPath == path else { return (rootPath, nil) }
            let infos = GitService.shared.listWorktrees(for: rootPath)
            guard !infos.isEmpty else { return (rootPath, []) }
            let manager = WorktreeManager()
            let worktrees = infos.enumerated().compactMap { index, wt -> SidebarWorktreeEntry? in
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: wt.path, isDirectory: &isDirectory),
                      isDirectory.boolValue else { return nil }
                let isMain = index == 0
                let branch = wt.branch ?? "detached"
                // HEAD's reflog records local activity including checkout, reset and commit.
                let lastActivityAt = isMain ? ["logs/HEAD", "HEAD"].lazy.compactMap { relativePath in
                    try? FileManager.default.attributesOfItem(atPath: wt.path + "/.git/" + relativePath)[.modificationDate] as? Date
                }.first : nil
                let base = isMain ? "main" : (manager.baseBranch(for: branch, in: rootPath) ?? "main")
                let div = isMain ? nil : manager.divergence(repoPath: rootPath, branch: branch, base: base)
                let isMerged = isMain ? false : manager.isMergedOrSquashed(repoPath: rootPath, branch: branch, base: base)
                return SidebarWorktreeEntry(
                    path: wt.path,
                    head: wt.head,
                    branch: branch,
                    isMain: isMain,
                    isLocked: wt.isLocked,
                    baseBranch: base,
                    aheadCount: div?.ahead,
                    behindCount: div?.behind,
                    isMerged: isMerged,
                    lastActivityAt: lastActivityAt
                )
            }
            return (rootPath, worktrees)
        }.value
    }
}
