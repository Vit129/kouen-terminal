import AppKit
import KouenCore
import KouenIPC

enum PaletteRow {
    case header(PaletteAction.Section)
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

    let mode: CommandPaletteController.PaletteMode
    let allActions: [PaletteAction]
    let recentIDs: [String]
    weak var parentWindow: NSWindow?
    weak var panel: NSPanel?

    typealias DeferredSearch = @MainActor (_ query: String) async -> [PaletteAction]

    @ObservationIgnored private var files: (rootPath: String, entries: [PaletteFileEntry]) = ("", [])
    @ObservationIgnored private var fileScanTask: Task<Void, Never>?
    @ObservationIgnored private var deferredTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var deferredResults: [PaletteAction.Section: [PaletteAction]] = [:]
    @ObservationIgnored private let deferredSearches: [PaletteAction.Section: DeferredSearch]
    @ObservationIgnored private let deferredDelay: Duration
    @ObservationIgnored private let symbolIndex = WorkspaceSymbolIndex()

    var placeholder: String {
        switch mode {
        case .normal: "Search sessions, files, history and commands…"
        case .errors: "Search compiler errors…"
        case .grep: "Search text in files…"
        }
    }

    init(
        actions: [PaletteAction],
        recentIDs: [String],
        parentWindow: NSWindow?,
        mode: CommandPaletteController.PaletteMode = .normal,
        deferredSearches: [PaletteAction.Section: DeferredSearch] = [:],
        deferredDelay: Duration = .milliseconds(200)
    ) {
        self.allActions = actions
        self.recentIDs = recentIDs
        self.parentWindow = parentWindow
        self.mode = mode
        self.deferredSearches = deferredSearches
        self.deferredDelay = deferredDelay
        if case let .grep(initialQuery, _) = mode { query = initialQuery }
        updateQuery(query)
    }

    deinit {
        fileScanTask?.cancel()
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
        CommandPaletteController.recordUsage(action.id)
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

    private func rebuildRows(keepsSelection: Bool) {
        let selectedID = keepsSelection ? selectedAction?.id : nil
        let query = trimmedQuery
        var newRows: [PaletteRow] = []
        var selectable: [Int] = []
        func append(_ section: PaletteAction.Section, _ entries: some Collection<PaletteAction>) {
            guard !entries.isEmpty else { return }
            newRows.append(.header(section))
            for action in entries {
                selectable.append(newRows.count)
                newRows.append(.item(action))
            }
        }

        if mode == .normal, query.isEmpty {
            append(.recent, recentActions())
            for section in [PaletteAction.Section.tabs, .actions, .navigation, .recipes, .projects, .themes] {
                append(section, allActions.filter { $0.section == section })
            }
        } else {
            let matches = query.isEmpty
                ? [PaletteAction.Section.errors: allActions.map { ($0, 0) }]
                : self.matches(query: query)
            for section in PaletteSearchLogic.order(bestScores: matches.compactMapValues { $0.first?.score }) {
                append(section, (matches[section] ?? []).prefix(PaletteSearchLogic.limit(for: section)).map(\.action))
            }
            for section in PaletteSearchLogic.deferredSections {
                append(section, deferredResults[section] ?? [])
            }
        }

        rows = newRows
        selectableIndexes = selectable
        selectedIndex = selectable.first { index in
            guard let selectedID, case let .item(action) = newRows[index] else { return false }
            return action.id == selectedID
        } ?? selectable.first ?? 0
    }

    private var selectedAction: PaletteAction? {
        guard rows.indices.contains(selectedIndex), case let .item(action) = rows[selectedIndex] else { return nil }
        return action
    }

    private func matches(query: String) -> [PaletteAction.Section: [(action: PaletteAction, score: Int)]] {
        var found = allActions.compactMap { action -> (action: PaletteAction, score: Int)? in
            guard let score = PaletteSearchLogic.score(query: query, title: action.title, subtitle: action.subtitle) else { return nil }
            return (action, score + (recentIDs.firstIndex(of: action.id).map { 15 - $0 } ?? 0))
        }
        if mode == .normal { found += fileMatches(query: query) + symbolMatches(query: query) }
        return Dictionary(grouping: found, by: \.action.section).mapValues { $0.sorted { $0.score > $1.score } }
    }

    private func recentActions() -> [PaletteAction] {
        let actions = recentIDs.compactMap { id in allActions.first { $0.id == id } }
        let scope = SessionCoordinator.shared.activeTabCWD
        let recentFiles = WorkbenchMRU.shared.entries.filter { path in scope.map(path.hasPrefix) ?? true }
        return actions + recentFiles.prefix(5).map { path in
            fileAction(id: "recent-file.\(path)", path: path, subtitle: KouenDesign.shortenPath(path), section: .recent)
        }
    }

    private func fileMatches(query: String) -> [(action: PaletteAction, score: Int)] {
        files.entries
            .compactMap { entry in
                PaletteSearchLogic.score(query: query, title: entry.fileName, subtitle: entry.relativePath).map { (entry, $0) }
            }
            // Among equal matches the shortest path is the closest one.
            .sorted { ($0.1, -$0.0.relativePath.utf8.count) > ($1.1, -$1.0.relativePath.utf8.count) }
            .prefix(PaletteSearchLogic.limit(for: .files))
            .map { entry, score in
                (fileAction(id: "file.\(entry.path)", path: entry.path, subtitle: entry.relativePath, section: .files), score)
            }
    }

    private func fileAction(id: String, path: String, subtitle: String, section: PaletteAction.Section) -> PaletteAction {
        PaletteAction(
            id: id, title: (path as NSString).lastPathComponent, subtitle: subtitle,
            symbol: "doc.text", shortcut: "", section: section
        ) { [weak parentWindow] in
            CommandPaletteController.split(of: parentWindow)?.contentVC.openFileTab(path: path)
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
