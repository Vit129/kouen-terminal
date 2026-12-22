import Foundation
import KouenCore
import KouenIPC

/// Pure logic for the new-tab agent picker (validation, command building, worktree naming, launch plan).
public enum NewTabAgentPickerLogic {
    public struct Selection: Sendable, Equatable {
        public var agent: AutomationFormChoices.AgentChoice?
        public var model: String
        public var effort: String?
        public var prompt: String
        public var useWorktree: Bool
        public var baseBranch: String?
        /// Repo root of another project to start in; nil means the current tab's folder.
        public var projectPath: String?

        public init(
            agent: AutomationFormChoices.AgentChoice? = nil,
            model: String = "",
            effort: String? = nil,
            prompt: String = "",
            useWorktree: Bool = false,
            baseBranch: String? = nil,
            projectPath: String? = nil
        ) {
            self.agent = agent
            self.model = model
            self.effort = effort
            self.prompt = prompt
            self.useWorktree = useWorktree
            self.baseBranch = baseBranch
            self.projectPath = projectPath
        }
    }

    /// The three "Where" choices; stored as `projectPath` + `useWorktree`.
    public enum Location: Hashable, Sendable, CaseIterable {
        case thisWorktree, newWorktree, otherProject
    }

    public static func location(of s: Selection) -> Location {
        if s.projectPath != nil { return .otherProject }
        return s.useWorktree ? .newWorktree : .thisWorktree
    }

    /// Updates `selection` to reflect a new "Where" location. No-op when already at `target`
    /// so re-clicking the active segment does not clear a chosen `projectPath` or `baseBranch`.
    public static func applyLocation(_ target: Location, to selection: inout Selection) {
        guard location(of: selection) != target else { return }
        switch target {
        case .thisWorktree:
            selection.projectPath = nil
            selection.useWorktree = false
        case .newWorktree:
            selection.projectPath = nil
            selection.useWorktree = true
        case .otherProject:
            selection.projectPath = ""
            selection.useWorktree = false
        }
        selection.baseBranch = nil
    }

    /// Projects shown in the sidebar Session panel (category-grouped entries first, then
    /// uncategorized entries, then any live session repos not yet in the store).
    static func sessionPanelProjects(
        entries: [ProjectEntry],
        categories: [ProjectCategory],
        pendingReconciliationPaths: Set<String> = [],
        snapshot: SessionSnapshot,
        repoRoot: (String) -> String?,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> [AutomationFormChoices.Project] {
        let available = entries.filter {
            fileExists($0.path) && !pendingReconciliationPaths.contains($0.path)
        }
        var orderedEntries: [ProjectEntry] = []
        let categoryIDs = Set(categories.map(\.id))
        for category in categories {
            orderedEntries.append(contentsOf: available
                .filter { $0.categoryID == category.id }
                .sorted { $0.path.lowercased() < $1.path.lowercased() })
        }
        orderedEntries.append(contentsOf: available
            .filter { $0.categoryID == nil || !categoryIDs.contains($0.categoryID ?? "") }
            .sorted { $0.path.lowercased() < $1.path.lowercased() })

        var items: [AutomationFormChoices.Project] = []
        var seenIdentities: Set<String> = []
        for entry in orderedEntries {
            let identity = ProjectStore.directoryIdentity(entry.path)
            guard seenIdentities.insert(identity).inserted else { continue }
            items.append(AutomationFormChoices.Project(
                rootPath: entry.path,
                displayName: ProjectGroupResolver.projectGroupDisplayName(forRootPath: entry.path),
                workspaceID: nil
            ))
        }

        for ws in snapshot.workspaces {
            for session in ws.sessions {
                for tab in session.tabs {
                    let candidate = tab.parentRepoPath ?? tab.cwd
                    guard let root = repoRoot(candidate) else { continue }
                    let identity = ProjectStore.directoryIdentity(root)
                    guard seenIdentities.insert(identity).inserted else { continue }
                    items.append(AutomationFormChoices.Project(
                        rootPath: root,
                        displayName: ProjectGroupResolver.projectGroupDisplayName(forRootPath: root),
                        workspaceID: ws.id
                    ))
                }
            }
        }
        return items
    }

    /// Projects other than the current one, plus a browsed folder not in the list yet.
    public static func otherProjectChoices(
        projects: [AutomationFormChoices.Project],
        repoRoot: String?,
        selectedPath: String?
    ) -> [AutomationFormChoices.Project] {
        let currentIdentity = repoRoot.map(ProjectStore.directoryIdentity)
        var list = projects.filter {
            guard let currentIdentity else { return true }
            return ProjectStore.directoryIdentity($0.rootPath) != currentIdentity
        }
        if let path = selectedPath, !path.isEmpty {
            let pathIdentity = ProjectStore.directoryIdentity(path)
            if !list.contains(where: { ProjectStore.directoryIdentity($0.rootPath) == pathIdentity }) {
                list.append(AutomationFormChoices.Project(
                    rootPath: path,
                    displayName: ProjectGroupResolver.projectGroupDisplayName(forRootPath: path),
                    workspaceID: nil
                ))
            }
        }
        return list
    }

    /// Returns the category whose `sourceFolder` (or existing projects' parent folder) contains `path`.
    static func matchingCategoryID(
        for path: String,
        categories: [ProjectCategory],
        projects: [ProjectEntry] = []
    ) -> String? {
        guard !path.isEmpty else { return nil }
        let target = ProjectStore.directoryIdentity(path)
        var bestSource: (id: String, length: Int)?
        for category in categories {
            guard let rawSource = category.sourceFolder, !rawSource.isEmpty else { continue }
            let source = ProjectStore.directoryIdentity(rawSource)
            let prefix = source == "/" ? "/" : source + "/"
            guard target == source || target.hasPrefix(prefix) else { continue }
            if bestSource == nil || source.count > bestSource!.length {
                bestSource = (category.id, source.count)
            }
        }
        if let bestSource { return bestSource.id }

        let home = ProjectStore.directoryIdentity(FileManager.default.homeDirectoryForCurrentUser.path)
        let knownCategoryIDs = Set(categories.map(\.id))
        var bestInferred: (id: String, length: Int, count: Int)?
        for category in categories {
            var countsByParent: [String: Int] = [:]
            for entry in projects where entry.categoryID == category.id && knownCategoryIDs.contains(category.id) {
                let entryIdentity = ProjectStore.directoryIdentity(entry.path)
                let parent = (entryIdentity as NSString).deletingLastPathComponent
                guard !parent.isEmpty, parent != "/", parent != home else { continue }
                let prefix = parent + "/"
                guard target == parent || target.hasPrefix(prefix) else { continue }
                countsByParent[parent, default: 0] += 1
            }
            for (parent, count) in countsByParent {
                let isBetter = bestInferred.map {
                    parent.count > $0.length || (parent.count == $0.length && count > $0.count)
                } ?? true
                if isBetter {
                    bestInferred = (category.id, parent.count, count)
                }
            }
        }
        return bestInferred?.id
    }

    /// Folder and repo the launch uses: the picked project, or the current tab's.
    public static func target(_ s: Selection, cwd: String, repoRoot: String?) -> (cwd: String, repoRoot: String?) {
        guard let project = s.projectPath else { return (cwd, repoRoot) }
        return (project, project)
    }

    public struct WorktreeRequest: Sendable, Equatable {
        public var repoPath: String
        public var sessionFolder: String
        public var branch: String
        public var baseRef: String?

        public init(repoPath: String, sessionFolder: String, branch: String, baseRef: String? = nil) {
            self.repoPath = repoPath
            self.sessionFolder = sessionFolder
            self.branch = branch
            self.baseRef = baseRef
        }
    }

    public struct Plan: Sendable, Equatable {
        public var kind: AgentKind?
        public var command: String?
        public var followUpText: String?
        public var tabName: String
        public var worktree: WorktreeRequest?
        public var cwd: String

        public init(
            kind: AgentKind?,
            command: String?,
            followUpText: String?,
            tabName: String,
            worktree: WorktreeRequest?,
            cwd: String
        ) {
            self.kind = kind
            self.command = command
            self.followUpText = followUpText
            self.tabName = tabName
            self.worktree = worktree
            self.cwd = cwd
        }
    }

    public static func agentChoices(
        catalog: [AgentKind: AgentCatalog.AgentConfig] = AgentCatalog.agents
    ) -> [AutomationFormChoices.AgentChoice] {
        AutomationFormChoices.agents(catalog: catalog).filter { choice in
            choice.kind.map(pickerKinds.contains) ?? false
        }
    }

    /// The picker only offers the agents this setup actually runs.
    static let pickerKinds: Set<AgentKind> = [.claudeCode, .antigravity]

    /// Menu label: the CLI's own display name, else `claude-opus-5-5` → `Opus 5.5` for a saved id
    /// that is no longer listed.
    public static func modelLabel(_ id: String, agyCatalog: AgyModelCatalog.Catalog?, claudeModels: [[String]]? = nil) -> String {
        if let pair = (claudeModels ?? ClaudeModelCatalog.fallback).first(where: { $0.first == id }), pair.count > 1 {
            return pair[1]
        }
        // agy also serves Claude models: its `claude-` ids read better as "Opus 5.5" than its own label.
        if !id.hasPrefix("claude-"), let pair = agyCatalog?.models.first(where: { $0.first == id }), pair.count > 1 {
            return pair[1]
        }
        let parts = id.split(separator: "-")
        guard parts.count >= 3, parts[0] == "claude" else { return id }
        return parts[1].capitalized + " " + parts.dropFirst(2).joined(separator: ".")
    }

    /// Model ids for the picker menu: `agy models` for agy, `claude`'s own list for Claude.
    public static func models(
        for kind: AgentKind,
        agyCatalog: AgyModelCatalog.Catalog?,
        claudeModels: [[String]]? = nil
    ) -> [String] {
        switch kind {
        case .claudeCode: return (claudeModels ?? ClaudeModelCatalog.fallback).compactMap(\.first)
        case .antigravity: return agyCatalog?.models.compactMap(\.first) ?? []
        default: return AutomationFormChoices.models(for: kind)
        }
    }

    /// Effort levels the CLIs reported at runtime, nil when none were discovered (not installed, or
    /// the other agent kinds, which keep their static catalog).
    public static func discoveredEfforts(
        for kind: AgentKind,
        agyCatalog: AgyModelCatalog.Catalog?,
        claudeEfforts: [String]?
    ) -> [String]? {
        switch kind {
        case .claudeCode: return claudeEfforts
        case .antigravity: return agyCatalog?.efforts.filter(AutomationOptions.isValidEffort)
        default: return nil
        }
    }

    /// Discovered levels when there are any, else the static catalog levels.
    public static func efforts(
        for kind: AgentKind,
        agyCatalog: AgyModelCatalog.Catalog?,
        claudeEfforts: [String]?
    ) -> [String] {
        discoveredEfforts(for: kind, agyCatalog: agyCatalog, claudeEfforts: claudeEfforts)
            ?? AutomationFormChoices.efforts(for: kind)
    }

    public static func validate(
        _ s: Selection,
        repoRoot: String?,
        otherProjectIsGitRepo: Bool = true,
        discoveredEfforts: [String]? = nil
    ) -> String? {
        let trimmedPrompt = s.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let kind = s.agent?.kind else {
            if !trimmedPrompt.isEmpty {
                return "Pick an agent to send a prompt to"
            }
            return nil
        }

        let trimmedModel = s.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if AgentLaunchCommands.supportsModel(kind: kind), !trimmedModel.isEmpty {
            if !AutomationOptions.isValidModel(trimmedModel) {
                return "Invalid model name"
            }
        }

        if AgentLaunchCommands.supportsEffort(kind: kind), let effort = s.effort {
            if !AutomationOptions.isValidEffort(effort) {
                return "Invalid effort level"
            }
            if let discoveredEfforts, !discoveredEfforts.isEmpty, !discoveredEfforts.contains(effort) {
                return "Invalid effort level"
            }
        }

        if s.prompt.count > 8000 {
            return "Prompt is too long (max 8000 characters)"
        }

        if s.projectPath != nil, s.projectPath?.isEmpty != false {
            return "Pick a project"
        }

        if s.useWorktree {
            if s.projectPath != nil, !otherProjectIsGitRepo {
                return "Selected folder is not a git repository"
            }
            guard target(s, cwd: "", repoRoot: repoRoot).repoRoot != nil else {
                return "This folder is not inside a git repository"
            }
            if let base = s.baseBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty {
                if !AutomationOptions.isValidBranchName(base) {
                    return "Invalid base branch name"
                }
            }
        }

        return nil
    }

    public static func command(for s: Selection, mode: AgentSessionMode, cwd: String) -> String? {
        guard let kind = s.agent?.kind else { return nil }
        let trimmedModel = s.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (AgentLaunchCommands.supportsModel(kind: kind) && !trimmedModel.isEmpty) ? trimmedModel : nil
        let effort = AgentLaunchCommands.supportsEffort(kind: kind) ? s.effort : nil
        return AgentLaunchCommands.launch(kind: kind, mode: mode, cwd: cwd, model: model, effort: effort)
    }

    public static func worktreeNames(
        agent: AgentKind,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> (folder: String, branch: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyMMdd-HHmmss"
        let stamp = formatter.string(from: now)
        return (
            folder: "agent-\(agent.chip.lowercased())-\(stamp)",
            branch: "agent/\(agent.rawValue)-\(stamp)"
        )
    }

    public static func makePlan(
        _ s: Selection,
        cwd: String,
        repoRoot: String?,
        settings: KouenSettings,
        now: Date = Date()
    ) -> Plan {
        let (cwd, repoRoot) = target(s, cwd: cwd, repoRoot: repoRoot)
        guard let kind = s.agent?.kind else {
            return Plan(
                kind: nil,
                command: nil,
                followUpText: nil,
                tabName: "Shell",
                worktree: nil,
                cwd: cwd
            )
        }

        let trimmedPrompt = s.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let followUpText = trimmedPrompt.isEmpty ? nil : trimmedPrompt
        let mode = settings.sessionMode(for: kind)
        let cmd = command(for: s, mode: mode, cwd: cwd)

        if s.useWorktree, let repo = repoRoot {
            let names = worktreeNames(agent: kind, now: now)
            let trimmedBase = s.baseBranch?.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseRef = (trimmedBase?.isEmpty == false) ? trimmedBase : nil
            return Plan(
                kind: kind,
                command: cmd,
                followUpText: followUpText,
                tabName: names.branch,
                worktree: WorktreeRequest(
                    repoPath: repo,
                    sessionFolder: names.folder,
                    branch: names.branch,
                    baseRef: baseRef
                ),
                cwd: cwd
            )
        }

        return Plan(
            kind: kind,
            command: cmd,
            followUpText: followUpText,
            tabName: kind.displayName,
            worktree: nil,
            cwd: cwd
        )
    }
}
