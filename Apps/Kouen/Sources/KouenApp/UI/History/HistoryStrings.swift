import Foundation
import KouenCore

/// The single source of user-visible text in the History UI.
enum HistoryStrings {
    // MARK: Search and list
    static let searchPlaceholder = "Search prompts, conversations, and session details"
    static let scanningTranscripts = "Scanning agent transcripts..."
    static let clearSearch = "Clear search"
    static let resetFilters = "Reset filters"
    static let cloudAgentsNote = "Antigravity Cloud Agents live on antigravity.google.com"
    static let loadMore = "Load More"
    static let noMatchSearch = "No sessions match this search"
    static let noMatchFilters = "No sessions match these filters"
    static let noHistory = "No session history found"
    static let scanningIncomplete = "Scanning history… results may be incomplete"
    static let searching = "Searching…"
    static let countsHelp = "Counts use the current repository scope and selected agent filters"
    static let refreshHelp = "Refresh history from disk"
    static let footerHints = "↑↓ · ⏎ resume · ⌥⏎ menu"
    static let untitledSession = "Untitled Session"
    static let bestMatches = "Best matches"
    static let unknownProject = "Unknown Project"
    static let separator = "·"

    static func sessionsOf(_ shown: Int, _ total: Int) -> String { "\(shown) of \(total) sessions" }

    static func footerCount(_ count: Int, allRepos: Bool) -> String {
        "\(count) session\(count == 1 ? "" : "s")\(allRepos ? " · all repos" : "")"
    }

    static func currentProject(_ label: String) -> String { "Current Project · \(label)" }

    static let groupingLabels = AgentHistoryGrouping.Labels(
        unknownProject: unknownProject,
        currentProject: { currentProject($0) }
    )

    static func scopeTitle(_ scope: HistoryScope) -> String {
        switch scope {
        case .workspace: return "Workspace"
        case .repo: return "Project"
        case .all: return "All"
        }
    }

    static func dateGroupTitle(_ group: AgentHistoryDateGroup) -> String {
        switch group {
        case .today: return "Today"
        case .yesterday: return "Yesterday"
        case .thisWeek: return "This week"
        case .older: return "Older"
        }
    }

    // MARK: Agent filters
    static let allAgents = "All"
    static let more = "More"
    static let manageShortcutsMenu = "Manage shortcuts…"
    static let moreFiltersHelp = "More agent filters and shortcut settings"
    static let chipClaude = "Claude"
    static let chipCopilot = "Copilot"
    static let chipCodex = "Codex"
    static let chipAntigravity = "Antigravity"

    static func filterChipHelp(agentName: String?) -> String {
        guard let agentName else { return "Show sessions from all agents" }
        return "Show only \(agentName) sessions"
    }

    // MARK: Row and actions
    static let live = "live"
    static let semantic = "Semantic"
    static let goToTab = "Go to tab"
    static let resume = "Resume"
    static let resumeInNewTab = "Resume in new tab"
    static let resumeUnavailableHelp = "This session's worktree is unavailable"
    static let worktreeUnavailable = "worktree unavailable"
    static let copyResumeCommand = "Copy resume command"
    static let copySessionID = "Copy session ID"
    static let sessionOptions = "Session Options"

    static func messages(_ count: Int) -> String { "\(count) msgs" }
    static func handOff(to agent: String) -> String { "Hand off to \(agent)" }
    static func copyCommandForTurn(_ turn: Int, position: String) -> String {
        "Copy command for turn #\(turn) (\(position))"
    }

    // MARK: Details
    static let firstPrompt = "First Prompt"
    static let latestTurns = "Latest Turns"
    static let scopePicker = "Scope"
    static let noPrompt = "No prompt was captured"
    static let noTurns = "No conversation turns were captured"
    static let you = "You"
    static let agent = "Agent"
    static let worktreeAvailableDetail = "Worktree available"
    static let worktreeUnavailableDetail = "Worktree unavailable"
    static let usage = "Usage"
    static let context = "Context"
    static let output = "Output"

    static func labelColon(_ label: String) -> String { label + ":" }

    // MARK: Search evidence
    static let titleMatch = "Title match"
    static let branch = "Branch"
    static let repo = "Repo"
    static let file = "File"
    static let tool = "Tool"
    static let related = "Related"
    static let content = "Content"

    // MARK: Shortcut manager
    static let manageShortcutsTitle = "Manage shortcuts"
    static let chooseUpToFive = "Choose up to five visible agents"
    static let shortcutOrder = "Shortcut order"
    static let noShortcuts = "No shortcuts selected"
    static let reorderHint = "Drag to change shortcut order"
    static let dragToReorder = "Drag to reorder"
    static let autoSaved = "Changes are saved automatically"
    static let done = "Done"

    static func shortcutsCount(_ count: Int) -> String { "\(count) of 5" }
    static func shortcutsSelected(_ count: Int) -> String { "\(count) of 5 shortcuts selected" }
    static func reorderLabel(_ agent: String) -> String { "Reorder \(agent) shortcut" }
}
