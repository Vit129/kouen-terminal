import AppKit
import KouenCore
import KouenIPC
import KouenTerminalEngine
import KouenTerminalKit

/// What the search window finds besides commands and files.
extension CommandPaletteController {
    static func split(of window: NSWindow?) -> MainSplitViewController? {
        window?.contentViewController as? MainSplitViewController
            ?? NSApp.mainWindow?.contentViewController as? MainSplitViewController
    }

    static func activeWorkbenchRoot() -> String {
        let coordinator = SessionCoordinator.shared
        return WorkbenchContextResolver.resolve(
            snapshot: coordinator.snapshot,
            focusedSurfaceID: coordinator.activeSurfaceID,
            currentFilePath: nil
        )?.cwd ?? FileManager.default.currentDirectoryPath
    }

    // MARK: - Sessions

    /// Every session of every workspace, under the name the sidebar shows.
    static func sessionActions(
        in snapshot: SessionSnapshot,
        name: (Tab) -> SessionName = { tabSessionName($0) },
        lastCommand: (Tab) -> String? = { defaultLastCommand(for: $0) }
    ) -> [PaletteAction] {
        struct Draft {
            let id: String
            let title: String
            let subtitle: String
            let symbol: String
            let shortcut: String
            let urgency: Int
            let tab: Tab
            let workspaceID: WorkspaceID
        }
        struct RowKey: Hashable { let title: String; let subtitle: String }

        let activeSessionID = snapshot.activeWorkspace?.activeSessionID
        let drafts: [Draft] = snapshot.workspaces.flatMap { workspace in
            workspace.sessions.flatMap { session in
                session.tabs.enumerated().map { index, tab in
                    let name = name(tab)
                    let isWorking = tab.agent != nil && tab.status == .running
                    let status = tab.status == .waiting ? "Waiting for you" : (isWorking ? "Working" : nil)
                    var details = [status, name.subtitle, KouenDesign.shortenPath(tab.cwd)]
                    if snapshot.workspaces.count > 1 { details.append(workspace.name) }
                    return Draft(
                        id: "tab.\(tab.id.uuidString)",
                        title: readable(name.title),
                        subtitle: details.compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · "),
                        symbol: tab.status == .waiting ? "bell.fill" : (tab.agent != nil ? "sparkles" : "terminal"),
                        // ⌘N reaches only the tabs of the active session.
                        shortcut: session.id == activeSessionID && index < 9 ? "⌘\(index + 1)" : "",
                        urgency: tab.status == .waiting ? 0 : (isWorking ? 1 : 2),
                        tab: tab,
                        workspaceID: workspace.id
                    )
                }
            }
        }
        func counts(_ subtitles: [String]) -> [RowKey: Int] {
            zip(drafts, subtitles).reduce(into: [:]) { $0[RowKey(title: $1.0.title, subtitle: $1.1), default: 0] += 1 }
        }
        let byPlace = counts(drafts.map(\.subtitle))
        let withCommand = drafts.map { draft in
            byPlace[RowKey(title: draft.title, subtitle: draft.subtitle), default: 0] > 1
                ? appendingLastCommand(singleLineCommand(lastCommand(draft.tab)), to: draft.subtitle) : draft.subtitle
        }
        // Still the same, such as two terminals nothing ran in: count them in sidebar order.
        let totals = counts(withCommand)
        var seen: [RowKey: Int] = [:]
        return zip(drafts, withCommand).map { draft, described in
            let key = RowKey(title: draft.title, subtitle: described)
            seen[key, default: 0] += 1
            let total = totals[key, default: 0]
            let subtitle = total > 1 ? "\(described) · \(seen[key, default: 0]) of \(total)" : described
            return PaletteAction(
                id: draft.id,
                title: draft.title,
                subtitle: subtitle,
                symbol: draft.symbol,
                shortcut: draft.shortcut,
                section: .tabs,
                urgency: draft.urgency
            ) {
                select(tabID: draft.tab.id, in: draft.workspaceID)
            }
        }
    }

    static func defaultLastCommand(for tab: Tab) -> String? {
        guard let surfaceID = activeSurfaceID(of: tab) else { return nil }
        return SessionCoordinator.shared.terminalHosts.host(for: surfaceID)?.surfaceView.blocks.last?.command
    }

    static func singleLineCommand(_ command: String?) -> String? {
        guard let command else { return nil }
        let firstLine = command.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func appendingLastCommand(_ command: String?, to subtitle: String) -> String {
        guard let command else { return subtitle }
        return subtitle.isEmpty ? "Last: \(command)" : "\(subtitle) · Last: \(command)"
    }

    private static func activeSurfaceID(of tab: Tab) -> SurfaceID? {
        if let activePaneID = tab.activePaneID,
           let leaf = tab.rootPane.allLeaves().first(where: { $0.id == activePaneID }) {
            return leaf.activeSurfaceID ?? leaf.surfaceID
        }
        return tab.rootPane.surfaceID
    }

    /// A row that says only "~" says nothing.
    private static func readable(_ title: String) -> String { title == "~" ? "Home folder" : title }

    private static func select(tabID: TabID, in workspaceID: WorkspaceID) {
        let coordinator = SessionCoordinator.shared
        if coordinator.snapshot.activeWorkspaceID != workspaceID { coordinator.selectWorkspace(workspaceID) }
        coordinator.selectTab(workspaceID: workspaceID, tabID: tabID)
    }

    // MARK: - Projects, branches and folders

    /// A project or worktree the sidebar knows. Choosing it opens a session there.
    struct ProjectCandidate: Equatable {
        let title: String
        let path: String
        var isWorktree = false
    }

    static func projectActions(candidates: [ProjectCandidate], openPaths: Set<String>, open: @escaping (String) -> Void) -> [PaletteAction] {
        var seen = openPaths
        return candidates.compactMap { candidate in
            guard seen.insert(candidate.path).inserted else { return nil }
            return PaletteAction(
                id: "project.\(candidate.path)",
                title: candidate.title,
                subtitle: KouenDesign.shortenPath(candidate.path),
                symbol: candidate.isWorktree ? "arrow.triangle.branch" : "folder",
                shortcut: "",
                section: .projects
            ) { open(candidate.path) }
        }
    }

    static func folderActions(paths: [String], excluding: Set<String>) -> [PaletteAction] {
        var seen = excluding
        return paths.compactMap { path in
            guard !path.isEmpty, seen.insert(path).inserted else { return nil }
            return PaletteAction(
                id: "project.\(path)",
                title: readable(KouenDesign.pathDisplayName(path)),
                subtitle: KouenDesign.shortenPath(path),
                symbol: "clock.arrow.trianglehead.counterclockwise.rotate.90",
                shortcut: "",
                section: .projects,
                alternate: { openInNewSession(path) }
            ) { changeDirectory(to: path) }
        }
    }

    private static func openInNewSession(_ path: String) {
        let coordinator = SessionCoordinator.shared
        guard let workspaceID = coordinator.snapshot.activeWorkspaceID else { return }
        coordinator.addSession(to: workspaceID, cwd: path, name: KouenDesign.pathDisplayName(path))
    }

    /// Moves the shell there. An agent would read the `cd` as a prompt, so beside one a new session opens.
    private static func changeDirectory(to path: String) {
        let coordinator = SessionCoordinator.shared
        guard let surfaceID = coordinator.activeSurfaceID, coordinator.snapshot.activeWorkspace?.activeTab?.agent == nil else {
            return openInNewSession(path)
        }
        guard let command = FileTreeShellCommand.cdCommand(path: path) else {
            DisplayMessage.show(FileTreeShellCommand.refusedMessage(for: path))
            return
        }
        coordinator.requestDaemon(.sendKeys(surfaceID: surfaceID.uuidString, keys: [command, "Enter"], origin: .human))
    }

    // MARK: - Recipes and commands that ran

    static func recipeActions(_ recipes: [Recipe]) -> [PaletteAction] {
        recipes.map { recipe in
            PaletteAction(
                id: "recipe.\(recipe.id.uuidString)", title: recipe.name, subtitle: recipe.command,
                symbol: "play.rectangle", shortcut: "", section: .recipes
            ) {
                let coordinator = SessionCoordinator.shared
                guard recipe.runImmediately else { return coordinator.openComposer(withInitialText: recipe.command) }
                guard let surfaceID = coordinator.activeSurfaceID else { return }
                coordinator.terminalHostIfExists(for: surfaceID)?.sendInput(Data((recipe.command + "\n").utf8))
            }
        }
    }

    /// Commands that ran in the panes of the current session, newest first and each once per pane.
    static func ranCommandActions() -> [PaletteAction] {
        let coordinator = SessionCoordinator.shared
        let leaves = coordinator.snapshot.activeWorkspace?.activeTab?.rootPane.allLeaves() ?? []
        return leaves.enumerated().flatMap { index, leaf -> [PaletteAction] in
            guard let surfaceID = leaf.activeSurfaceID ?? leaf.surfaceIDs.first,
                  let host = coordinator.terminalHostIfExists(for: surfaceID) else { return [] }
            let label = leaf.surfaces.first { $0.id == surfaceID }?.label ?? "Pane \(index + 1)"
            return ranCommandActions(host.surfaceView.blocks, paneLabel: label) { block in
                coordinator.setActiveSurface(surfaceID)
                host.jumpToBlock(promptLine: block.promptLine)
            }
        }
    }

    static func ranCommandActions(
        _ blocks: [TerminalBlock], paneLabel: String, jump: @escaping (TerminalBlock) -> Void
    ) -> [PaletteAction] {
        var seen = Set<String>()
        return blocks.reversed().compactMap { block in
            guard !block.command.isEmpty, seen.insert(block.command).inserted else { return nil }
            return PaletteAction(
                id: "block.\(paneLabel).\(block.id)", title: block.command, subtitle: paneLabel,
                symbol: "clock", shortcut: "", section: .ranCommands
            ) { jump(block) }
        }
    }

    // MARK: - File contents and session history

    static func deferredSearches(for mode: PaletteMode, parent: NSWindow?) -> [PaletteAction.Section: PaletteModel.DeferredSearch] {
        switch mode {
        case .errors:
            [:]
        case let .grep(_, isRegex):
            [.grep: { await grepActions(query: $0, isRegex: isRegex, limit: 100, parent: parent) }]
        case .normal:
            [
                .otherFiles: otherFilesSearch(parent: parent),
                .grep: { [weak parent] query in
                    let limit = PaletteSearchLogic.limit(for: .grep)
                    let found = await grepActions(query: query, isRegex: false, limit: limit, parent: parent)
                    guard found.count >= limit else { return found }
                    return found + [PaletteAction(
                        id: "grep.all", title: "Show all matches in files", subtitle: query,
                        symbol: "ellipsis", shortcut: "", section: .grep
                    ) { present(relativeTo: parent, mode: .grep(query: query)) }]
                },
                .history: { [weak parent] in await historyActions(query: $0, parent: parent) },
            ]
        }
    }

    static func fileAction(id: String, path: String, section: PaletteAction.Section, parent: NSWindow?) -> PaletteAction {
        PaletteAction(
            id: id, title: (path as NSString).lastPathComponent, subtitle: KouenDesign.shortenPath(path),
            symbol: "doc.text", shortcut: "", section: section
        ) { [weak parent] in split(of: parent)?.contentVC.openFileTab(path: path) }
    }

    /// Files of the other projects that have a session open. Read at the first search, not when the
    /// window opens, and gone with the window.
    private static func otherFilesSearch(parent: NSWindow?) -> PaletteModel.DeferredSearch {
        let tabs = SessionCoordinator.shared.snapshot.workspaces.flatMap(\.sessions).flatMap(\.tabs)
        let roots = PaletteSearchLogic.otherProjects(
            tabs.map { $0.worktreePath ?? KouenDesign.projectGroupRootPath(for: $0.cwd) }, current: activeWorkbenchRoot()
        )
        let files = PaletteOtherFiles(roots: roots)
        return { [weak parent] query in
            await files.matching(query, limit: PaletteSearchLogic.limit(for: .otherFiles, filter: .files)).map {
                fileAction(id: "file.\($0.path)", path: $0.path, section: .otherFiles, parent: parent)
            }
        }
    }

    private static func grepActions(query: String, isRegex: Bool, limit: Int, parent: NSWindow?) async -> [PaletteAction] {
        let root = activeWorkbenchRoot()
        return await PaletteFileSearch.contents(matching: query, isRegex: isRegex, root: root, limit: limit).map { match in
            PaletteAction(
                id: "grep.\(match.absolutePath).\(match.line).\(match.column).\(match.ordinal)",
                title: match.text.isEmpty ? "Match" : match.text,
                subtitle: "\(match.filename):\(match.line):\(match.column) — \(match.relativePath)",
                symbol: "text.magnifyingglass",
                shortcut: "",
                section: .grep
            ) { [weak parent] in
                guard let content = split(of: parent)?.contentVC else { return }
                content.openFileTab(path: match.absolutePath)
                content.navigateCurrentFile(line: match.line, column: match.column)
            }
        }
    }
}
