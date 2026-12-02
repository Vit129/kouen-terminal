import Foundation
import KouenCore
import KouenGit
import KouenIPC

/// Pure picker logic (no AppKit) for the New Scheduled Job form.
public enum AutomationFormChoices {
    public struct Project: Sendable, Equatable {
        public let rootPath: String
        public let displayName: String
        public let workspaceID: UUID?

        public init(rootPath: String, displayName: String, workspaceID: UUID?) {
            self.rootPath = rootPath
            self.displayName = displayName
            self.workspaceID = workspaceID
        }
    }

    public struct AgentChoice: Sendable, Equatable {
        public let id: String
        public let title: String
        public let kind: AgentKind?

        public init(id: String, title: String, kind: AgentKind?) {
            self.id = id
            self.title = title
            self.kind = kind
        }
    }

    public static func projects(
        snapshot: SessionSnapshot,
        recents: [String],
        repoRoot: (String) -> String?,
        activeCwd: String?
    ) -> (items: [Project], defaultIndex: Int) {
        var items: [Project] = []
        var seen: Set<String> = []

        for ws in snapshot.workspaces {
            for session in ws.sessions {
                for tab in session.tabs {
                    let candidate = tab.parentRepoPath ?? tab.cwd
                    guard let root = repoRoot(candidate), !seen.contains(root) else { continue }
                    seen.insert(root)
                    items.append(Project(
                        rootPath: root,
                        displayName: ProjectGroupResolver.projectGroupDisplayName(forRootPath: root),
                        workspaceID: ws.id
                    ))
                }
            }
        }

        for path in recents {
            guard let root = repoRoot(path), !seen.contains(root) else { continue }
            seen.insert(root)
            items.append(Project(
                rootPath: root,
                displayName: ProjectGroupResolver.projectGroupDisplayName(forRootPath: root),
                workspaceID: nil
            ))
        }

        let activeRoot = activeCwd.flatMap(repoRoot)
        let defaultIndex = activeRoot.flatMap { r in items.firstIndex(where: { $0.rootPath == r }) } ?? 0
        return (items, defaultIndex)
    }

    public static func branches(repo: String) -> [String] {
        guard let output = GitRunner.shared.executeOutput(["branch", "--format=%(refname:short)"], in: repo) else {
            return []
        }
        return output
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { AutomationOptions.isValidBranchName($0) }
    }

    public static func defaultBranchSelection(branches: [String], default defaultBranch: String?) -> Int? {
        if let defaultBranch, let idx = branches.firstIndex(of: defaultBranch) {
            return idx
        }
        return branches.isEmpty ? nil : 0
    }

    private static let agentOrder: [AgentKind] = [
        .claudeCode, .codex, .antigravity, .gemini, .copilot, .kiro,
        .hermes, .cursor, .grok, .pi, .openClaw, .openCode, .aider, .goose, .generic
    ]

    public static func displayTitle(for kind: AgentKind) -> String {
        switch kind {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity (agy)"
        case .gemini: return "Gemini"
        case .copilot: return "Copilot"
        case .kiro: return "Kiro"
        case .hermes: return "Hermes"
        case .cursor: return "Cursor"
        case .grok: return "Grok"
        case .pi: return "Pi"
        case .openClaw: return "OpenClaw"
        case .openCode: return "OpenCode"
        case .aider: return "Aider"
        case .goose: return "Goose"
        case .generic: return "Generic"
        }
    }

    public static func agents(catalog: [AgentKind: AgentCatalog.AgentConfig] = AgentCatalog.agents) -> [AgentChoice] {
        var result: [AgentChoice] = [
            AgentChoice(id: "auto", title: "Auto-routed (auto)", kind: nil)
        ]
        let sortedKinds = catalog.keys
            .filter { AgentLaunchCommands.kind(from: $0.rawValue) == $0 }
            .sorted { lhs, rhs in
                let li = agentOrder.firstIndex(of: lhs) ?? Int.max
                let ri = agentOrder.firstIndex(of: rhs) ?? Int.max
                if li != ri { return li < ri }
                return lhs.rawValue < rhs.rawValue
            }
        for kind in sortedKinds {
            result.append(AgentChoice(id: kind.rawValue, title: displayTitle(for: kind), kind: kind))
        }
        return result
    }

    public static func models(
        for kind: AgentKind?,
        catalog: [AgentKind: AgentCatalog.AgentConfig] = AgentCatalog.agents
    ) -> [String] {
        guard let kind, AgentLaunchCommands.supportsModel(kind: kind) else { return [] }
        return catalog[kind]?.models ?? []
    }

    public static func efforts(
        for kind: AgentKind?,
        catalog: [AgentKind: AgentCatalog.AgentConfig] = AgentCatalog.agents
    ) -> [String] {
        guard let kind, AgentLaunchCommands.supportsEffort(kind: kind) else { return [] }
        let levels = catalog[kind]?.effortLevels ?? []
        return levels.filter { AutomationOptions.allowedEfforts.contains($0) }
    }

    public static func effortLabel(_ level: String) -> String {
        switch level {
        case "low": return "Low"
        case "medium": return "Med"
        case "high": return "High"
        case "xhigh": return "XHigh"
        case "max": return "Max"
        default: return level.capitalized
        }
    }

    public static func sessionReuseAvailable(
        agent: AgentChoice,
        isWorktree: Bool,
        isLaunchd: Bool = false
    ) -> (available: Bool, reason: String?) {
        if isLaunchd {
            return (false, "launchd runs are headless and always start fresh")
        }
        guard let kind = agent.kind else {
            return (false, "Auto-routed agents always start fresh")
        }
        guard AgentLaunchCommands.supportsSessionReuse(kind: kind) else {
            return (false, "\(agent.title) cannot resume sessions from the command line")
        }
        if isWorktree {
            return (false, "Reuse needs Current folder (worktrees are new each run)")
        }
        return (true, nil)
    }
}
