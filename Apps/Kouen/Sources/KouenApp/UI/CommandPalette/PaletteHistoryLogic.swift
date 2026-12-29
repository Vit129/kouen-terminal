import Foundation
import KouenCore

/// The kinds of result under the search field.
enum PaletteFilter: String, CaseIterable {
    case all = "All"
    case sessions = "Sessions"
    case files = "Files"
    case commands = "Commands"

    func includes(_ section: PaletteAction.Section) -> Bool {
        switch self {
        case .all: true
        case .sessions: section == .tabs || section == .history
        case .files: section == .files || section == .otherFiles || section == .projects || section == .symbols || section == .grep
        case .commands: [.actions, .navigation, .recipes, .ranCommands, .themes].contains(section)
        }
    }

    var next: PaletteFilter {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

/// A past session in the search window. One started on mobile or Desktop may not be scanned yet,
/// so it can come without a record.
struct PaletteHistoryEntry: Equatable, Identifiable {
    let record: AgentSessionRecord?
    let external: ExternalSessionRow?
    let id: String
    let title: String
    let agentKind: AgentKind
    let projectPath: String
    let updatedAt: Date

    init(_ record: AgentSessionRecord) {
        self.record = record
        external = nil
        id = record.id
        title = record.title.isEmpty ? "Untitled session" : record.title
        agentKind = record.agentKind
        projectPath = record.projectPath
        updatedAt = record.updatedAt
    }

    init(_ row: ExternalSessionRow, record: AgentSessionRecord?) {
        self.record = record
        external = row
        id = row.id
        title = row.session.title
        agentKind = .claudeCode
        projectPath = row.session.projectPath
        updatedAt = row.session.updatedAt
    }
}

/// Everything the search window knows about past sessions.
struct PaletteHistory {
    var records: [AgentSessionRecord] = []
    var external: [ExternalSessionRow] = []
    /// Sessions running in a pane now.
    var openIDs: Set<String> = []
    /// Project folder of each session folder, so worktrees count as their project.
    var roots: [String: String] = [:]

    func root(of path: String) -> String { roots[path] ?? path }

    func projectName(of path: String) -> String {
        ProjectGroupResolver.projectGroupDisplayName(forRootPath: root(of: path))
    }

    /// Projects and agents to filter by, most recent first.
    var projects: [String] { unique(records.map { root(of: $0.projectPath) }) }
    var agents: [AgentKind] { unique(records.map(\.agentKind)) }

    private func unique<T: Hashable>(_ values: [T]) -> [T] {
        var seen = Set<T>()
        return values.filter { seen.insert($0).inserted }
    }

    func matches(_ entry: PaletteHistoryEntry, project: String?, agent: AgentKind?) -> Bool {
        (project == nil || root(of: entry.projectPath) == project) && (agent == nil || entry.agentKind == agent)
    }

    private var externalEntries: [PaletteHistoryEntry] {
        guard !external.isEmpty else { return [] }
        let byID = Dictionary(records.map { ($0.id, $0) }) { first, _ in first }
        return external.map { PaletteHistoryEntry($0, record: byID[$0.id]) }
    }

    // MARK: - Lists

    /// Two rows at most, so opening the window never shows a wall of history: the newest session
    /// from mobile or Desktop, and the session closed last. A single prompt with its answer is
    /// mostly a scripted run, not work to return to.
    func overview() -> [PaletteHistoryEntry] {
        let fromElsewhere = externalEntries.first { !openIDs.contains($0.id) }
        let externalIDs = Set(external.map(\.id))
        let closed = records.lazy.filter {
            $0.messageCount > 2 && $0.liveStatus == nil && $0.placement == .local
                && !openIDs.contains($0.id) && !externalIDs.contains($0.id)
        }.max { $0.updatedAt < $1.updatedAt }
        return [fromElsewhere, closed.map { PaletteHistoryEntry($0) }].compactMap(\.self)
    }

    struct Group {
        let title: String
        var entries: [PaletteHistoryEntry]
    }

    /// All past work: mobile and Desktop first, then by day. Repeated runs of one job share a row.
    func browse(
        project: String?, agent: AgentKind?, unfolded: Set<String>, now: Date = Date()
    ) -> (groups: [Group], similarRuns: [String: Int]) {
        let fromElsewhere = externalEntries.filter { matches($0, project: project, agent: agent) }
        let externalIDs = Set(external.map(\.id))
        let listed = records
            .filter { !externalIDs.contains($0.id) && matches(PaletteHistoryEntry($0), project: project, agent: agent) }
            .sorted { $0.updatedAt > $1.updatedAt }
        let folded = HistoryRunFolding.fold(listed, unfolded: unfolded)
        var groups = [Group(title: "From mobile & Desktop", entries: fromElsewhere)]
        let runIDs = Set(folded.hidden.values.joined().map(\.id))
        for record in folded.visible {
            // An unfolded run stays under its row, whatever its own day.
            let day = AgentHistoryDateGroup.group(for: record.updatedAt, relativeTo: now).rawValue
            if !runIDs.contains(record.id), groups.last?.title != day { groups.append(Group(title: day, entries: [])) }
            groups[groups.count - 1].entries.append(PaletteHistoryEntry(record))
        }
        return (groups.filter { !$0.entries.isEmpty }, folded.hidden.mapValues(\.count))
    }
}
