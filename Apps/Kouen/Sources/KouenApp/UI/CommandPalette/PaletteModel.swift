import AppKit
import KouenCore
import KouenIPC

enum PaletteRow {
    case header(String)
    case item(PaletteAction)
}

@MainActor
@Observable
final class PaletteModel {
    var query: String = ""
    private(set) var rows: [PaletteRow] = []
    var selectedIndex: Int = 0
    private(set) var selectableIndexes: [Int] = []
    /// File contents or history are still being searched.
    private(set) var isSearching = false

    private(set) var filter: PaletteFilter
    private(set) var history = PaletteHistory()
    /// Narrow past work only; nil shows all.
    private(set) var projectFilter: String?
    private(set) var agentFilter: AgentKind?
    /// Repeated runs behind a row, by its session id.
    private(set) var similarRuns: [String: Int] = [:]
    private(set) var unfoldedRuns: Set<String> = []

    let mode: CommandPaletteController.PaletteMode
    let allActions: [PaletteAction]
    let recentIDs: [String]
    weak var parentWindow: NSWindow?
    weak var panel: NSPanel?

    typealias DeferredSearch = @MainActor (_ query: String) async -> [PaletteAction]
    /// `isFresh` waits for a new scan; without it the sessions found last are returned at once.
    typealias HistoryLoader = @MainActor (_ isFresh: Bool) async -> PaletteHistory

    @ObservationIgnored private var files: (rootPath: String, entries: [PaletteFileEntry]) = ("", [])
    @ObservationIgnored private var fileScanTask: Task<Void, Never>?
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var showsAllOpen = false
    @ObservationIgnored private var deferredTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var deferredResults: [PaletteAction.Section: [PaletteAction]] = [:]
    @ObservationIgnored private let deferredSearches: [PaletteAction.Section: DeferredSearch]
    @ObservationIgnored private let deferredDelay: Duration
    @ObservationIgnored private let symbolIndex = WorkspaceSymbolIndex()

    var placeholder: String {
        switch mode {
        case .normal where filter == .sessions: "Search every session, open or past…"
        case .normal: "Search sessions, files and commands…"
        case .errors: "Search compiler errors…"
        case .grep: "Search text in files…"
        }
    }

    init(
        actions: [PaletteAction],
        recentIDs: [String],
        parentWindow: NSWindow?,
        mode: CommandPaletteController.PaletteMode = .normal,
        filter: PaletteFilter = .all,
        deferredSearches: [PaletteAction.Section: DeferredSearch] = [:],
        deferredDelay: Duration = .milliseconds(200)
    ) {
        self.allActions = actions
        self.recentIDs = recentIDs
        self.parentWindow = parentWindow
        self.mode = mode
        self.filter = filter
        self.deferredSearches = deferredSearches
        self.deferredDelay = deferredDelay
        if case let .grep(initialQuery, _) = mode { query = initialQuery }
        updateQuery(query)
    }

    deinit {
        fileScanTask?.cancel()
        historyTask?.cancel()
        deferredTasks.forEach { $0.cancel() }
    }

    func startFileScan() {
        guard mode == .normal else { return }
        let rootPath = CommandPaletteController.activeWorkbenchRoot()
        guard rootPath != files.rootPath else { return }
        symbolIndex.scan(root: rootPath)
        fileScanTask?.cancel()
        fileScanTask = Task { [weak self] in
            let scan = Task.detached(priority: .userInitiated) { PaletteFileSearch.fileEntries(rootPath: rootPath) }
            let entries = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            guard !Task.isCancelled, let self else { return }
            files = (rootPath, entries)
            rebuildRows(keepsSelection: true)
        }
    }

    func loadHistory(_ load: @escaping HistoryLoader) {
        guard mode == .normal else { return }
        historyTask = Task { [weak self] in
            for isFresh in [false, true] {
                let loaded = await load(isFresh)
                guard !Task.isCancelled, let self else { return }
                history = loaded
                rebuildRows(keepsSelection: true)
            }
        }
    }

    func select(filter: PaletteFilter) {
        self.filter = filter
        projectFilter = nil
        agentFilter = nil
        rebuildRows(keepsSelection: false)
    }

    func narrow(project: String?, agent: AgentKind?) {
        projectFilter = project
        agentFilter = agent
        rebuildRows(keepsSelection: false)
    }

    func toggleSimilarRuns(of id: String) {
        if unfoldedRuns.remove(id) == nil { unfoldedRuns.insert(id) }
        rebuildRows(keepsSelection: true)
    }

    func updateQuery(_ newValue: String) {
        query = newValue
        startDeferredSearches()
        rebuildRows(keepsSelection: false)
    }

    func moveSelection(by offset: Int) {
        guard !selectableIndexes.isEmpty else { return }
        let currentPosition = selectableIndexes.firstIndex(of: selectedIndex) ?? 0
        let targetPosition = (currentPosition + offset + selectableIndexes.count) % selectableIndexes.count
        selectedIndex = selectableIndexes[targetPosition]
    }

    func activateSelected(alternate: Bool = false) {
        activate(rowIndex: selectedIndex, alternate: alternate)
    }

    func activate(rowIndex: Int, alternate: Bool = false) {
        guard rows.indices.contains(rowIndex), case let .item(action) = rows[rowIndex] else { return }
        switch action.stays {
        case let .filter(filter)?: return select(filter: filter)
        case .openSessions?:
            showsAllOpen = true
            return rebuildRows(keepsSelection: false)
        case nil: break
        }
        if let entry = action.history {
            guard PaletteHistoryCommands.canOpen(entry) else { return NSSound.beep() }
            if alternate, let view = panel?.contentView {
                return PaletteHistoryCommands.showHandoffMenu(entry, in: view) { [weak self] in self?.close() }
            }
        }
        // Sessions have their own list on opening; Recent is for commands and folders.
        if action.section != .tabs, allActions.contains(where: { $0.id == action.id }) {
            CommandPaletteController.recordUsage(action.id)
        }
        panel?.close()
        if alternate, let run = action.alternate { run() } else { action.handler() }
    }

    func close() {
        panel?.close()
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: - File contents and history

    private func startDeferredSearches() {
        deferredTasks.forEach { $0.cancel() }
        deferredTasks = []
        deferredResults = [:]
        let query = trimmedQuery
        let minimum = mode == .normal ? PaletteSearchLogic.minimumDeferredLength : 1
        guard query.count >= minimum, !deferredSearches.isEmpty else {
            isSearching = false
            return
        }
        isSearching = true
        var waiting = deferredSearches.count
        deferredTasks = deferredSearches.map { section, search in
            Task { [weak self, deferredDelay] in
                do { try await Task.sleep(for: deferredDelay) } catch { return }
                let found = await search(query)
                guard !Task.isCancelled, let self else { return }
                deferredResults[section] = found
                waiting -= 1
                isSearching = waiting > 0
                rebuildRows(keepsSelection: true)
            }
        }
    }

    // MARK: - Rows

    /// The row's place and what it shows. By place alone the list kept drawing an old header where a
    /// result had come; by content alone a command under Recent and under Commands would be one row.
    func rowID(at index: Int) -> String {
        guard rows.indices.contains(index) else { return "" }
        return switch rows[index] {
        case let .header(title): "\(index).header.\(title)"
        case let .item(action): "\(index).\(action.id)"
        }
    }

    var identifiedRows: [(id: String, index: Int, row: PaletteRow)] {
        rows.indices.map { (rowID(at: $0), $0, rows[$0]) }
    }

    private func rebuildRows(keepsSelection: Bool) {
        let selectedID = keepsSelection ? selectedAction?.id : nil
        let query = trimmedQuery
        var newRows: [PaletteRow] = []
        var selectable: [Int] = []
        similarRuns = [:]
        func append(_ title: String, _ entries: some Collection<PaletteAction>) {
            guard !entries.isEmpty else { return }
            newRows.append(.header(title))
            for action in entries {
                selectable.append(newRows.count)
                newRows.append(.item(action))
            }
        }

        if mode == .normal, query.isEmpty {
            switch filter {
            case .sessions:
                let past = history.browse(project: projectFilter, agent: agentFilter, unfolded: unfoldedRuns)
                similarRuns = past.similarRuns
                for group in past.groups { append(group.title, group.entries.map { historyAction($0) }) }
            case .files:
                append(PaletteAction.Section.recent.title, recentFileActions())
                append(PaletteAction.Section.projects.title, allActions.filter { $0.section == .projects })
            case .all, .commands:
                if filter == .all {
                    append(PaletteAction.Section.tabs.title, openSessionActions())
                    append(PaletteAction.Section.recent.title, recentActions())
                    append("Past Work", pastWorkActions())
                }
                for section in [PaletteAction.Section.actions, .navigation, .recipes, .projects, .themes] where filter.includes(section) {
                    append(section.title, allActions.filter { $0.section == section })
                }
            }
        } else {
            let matches = query.isEmpty
                ? [PaletteAction.Section.errors: allActions.map { ($0, 0) }]
                : self.matches(query: query)
            for section in PaletteSearchLogic.order(bestScores: matches.compactMapValues { $0.first?.score }) {
                guard isListed(section) else { continue }
                append(section == .files ? "Files in \(KouenDesign.pathDisplayName(files.rootPath))" : section.title, (matches[section] ?? []).prefix(PaletteSearchLogic.limit(for: section, filter: filter)).map(\.action))
            }
            for section in PaletteSearchLogic.deferredSections where isListed(section) {
                append(section.title, section == .history ? foundHistory() : found(section))
            }
        }

        rows = newRows
        selectableIndexes = selectable
        selectedIndex = selectable.first { index in
            guard let selectedID, case let .item(action) = newRows[index] else { return false }
            return action.id == selectedID
        } ?? selectable.first ?? 0
    }

    var selectedAction: PaletteAction? {
        guard rows.indices.contains(selectedIndex), case let .item(action) = rows[selectedIndex] else { return nil }
        return action
    }

    private func matches(query: String) -> [PaletteAction.Section: [(action: PaletteAction, score: Int)]] {
        var found = allActions.compactMap { action -> (action: PaletteAction, score: Int)? in
            guard let score = PaletteSearchLogic.score(query: query, title: action.title, subtitle: action.subtitle) else { return nil }
            return (action, score + (recentIDs.firstIndex(of: action.id).map { 15 - $0 } ?? 0))
        }
        if mode == .normal, filter == .all || filter == .files { found += fileMatches(query: query) + symbolMatches(query: query) }
        return Dictionary(grouping: found, by: \.action.section).mapValues { $0.sorted { $0.score > $1.score } }
    }

    private func isListed(_ section: PaletteAction.Section) -> Bool {
        guard mode == .normal else { return true }
        // A project or an agent narrows past work; open sessions have neither to go by.
        if section == .tabs, projectFilter != nil || agentFilter != nil { return false }
        return filter.includes(section)
    }

    private func found(_ section: PaletteAction.Section) -> [PaletteAction] {
        let found = deferredResults[section] ?? []
        return section == .otherFiles ? Array(found.prefix(PaletteSearchLogic.limit(for: section, filter: filter))) : found
    }

    private func openSessionActions() -> [PaletteAction] {
        let open = allActions.filter { $0.section == .tabs }
        let ranked = open.enumerated().sorted { ($0.element.urgency, $0.offset) < ($1.element.urgency, $1.offset) }.map(\.element)
        let limit = 5
        guard !showsAllOpen, ranked.count > limit + 1 else { return ranked }
        return ranked.prefix(limit) + [PaletteAction(
            id: "tabs.all", title: "Show \(ranked.count - limit) more open sessions", subtitle: "Waiting and working ones come first",
            symbol: "ellipsis", shortcut: "", section: .tabs, stays: .openSessions
        ) {}]
    }

    private func pastWorkActions() -> [PaletteAction] {
        guard !history.records.isEmpty || !history.external.isEmpty else { return [] }
        return history.overview().map { historyAction($0) } + [PaletteAction(
            id: "history.all", title: "All past work", subtitle: "By day, with filters for project and agent",
            symbol: "clock.arrow.circlepath", shortcut: "›", section: .history, stays: .filter(.sessions)
        ) {}]
    }

    private func historyAction(_ entry: PaletteHistoryEntry) -> PaletteAction {
        CommandPaletteController.historyAction(entry, projectName: history.projectName(of: entry.projectPath), parent: parentWindow)
    }

    /// Found sessions with the runs of one job folded, as many as the filter shows.
    private func foundHistory() -> [PaletteAction] {
        let found = (deferredResults[.history] ?? []).filter { action in
            action.history.map { history.matches($0, project: projectFilter, agent: agentFilter) } ?? true
        }
        let folded = HistoryRunFolding.fold(found.compactMap(\.history?.record), unfolded: unfoldedRuns)
        similarRuns = folded.hidden.mapValues(\.count)
        let byID = Dictionary(found.map { ($0.id, $0) }) { first, _ in first }
        let rows = folded.visible.compactMap { byID["history.\($0.id)"] } + found.filter { $0.history == nil }
        let limit = PaletteSearchLogic.limit(for: .history, filter: filter)
        guard rows.count > limit else { return rows }
        return rows.prefix(limit) + [PaletteAction(
            id: "history.all", title: "All matching sessions", subtitle: trimmedQuery,
            symbol: "ellipsis", shortcut: "›", section: .history, stays: .filter(.sessions)
        ) {}]
    }

    private func recentActions() -> [PaletteAction] {
        recentIDs.compactMap { id in allActions.first { $0.id == id && $0.section != .tabs } } + recentFileActions()
    }

    private func recentFileActions() -> [PaletteAction] {
        let scope = SessionCoordinator.shared.activeTabCWD
        let recentFiles = WorkbenchMRU.shared.entries.filter { path in scope.map(path.hasPrefix) ?? true }
        return recentFiles.prefix(5).map { path in
            CommandPaletteController.fileAction(id: "recent-file.\(path)", path: path, section: .recent, parent: parentWindow)
        }
    }

    private func fileMatches(query: String) -> [(action: PaletteAction, score: Int)] {
        PaletteSearchLogic.files(files.entries, matching: query, limit: PaletteSearchLogic.limit(for: .files, filter: filter)).map { entry, score in
            (CommandPaletteController.fileAction(id: "file.\(entry.path)", path: entry.path, section: .files, parent: parentWindow), score)
        }
    }

    private func symbolMatches(query: String) -> [(action: PaletteAction, score: Int)] {
        guard query.count >= 2 else { return [] }
        return symbolIndex.completions(prefix: query, limit: 10).map { symbol in
            (action: PaletteAction(
                id: "symbol.\(symbol)",
                title: symbol,
                subtitle: "Symbol",
                symbol: "curlybraces",
                shortcut: "",
                section: .symbols
            ) {
                let coordinator = SessionCoordinator.shared
                guard let surfaceID = coordinator.activeSurfaceID else { return }
                coordinator.requestDaemon(.sendKeys(surfaceID: surfaceID.uuidString, keys: [symbol], origin: .human))
            }, score: PaletteSearchLogic.score(query: query, title: symbol) ?? 0)
        }
    }
}
