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
        name: (Tab) -> SessionName = { tabSessionName($0) }
    ) -> [PaletteAction] {
        let activeSessionID = snapshot.activeWorkspace?.activeSessionID
        return snapshot.workspaces.flatMap { workspace in
            workspace.sessions.flatMap { session in
                session.tabs.enumerated().map { index, tab in
                    let name = name(tab)
                    var details = [name.subtitle, KouenDesign.shortenPath(tab.cwd)]
                    if snapshot.workspaces.count > 1 { details.append(workspace.name) }
                    return PaletteAction(
                        id: "tab.\(tab.id.uuidString)",
                        title: name.title,
                        subtitle: details.compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · "),
                        symbol: tab.status == .waiting ? "bell.fill" : (tab.agent != nil ? "sparkles" : "terminal"),
                        // ⌘N reaches only the tabs of the active session.
                        shortcut: session.id == activeSessionID && index < 9 ? "⌘\(index + 1)" : "",
                        section: .tabs
                    ) {
                        select(tabID: tab.id, in: workspace.id)
                    }
                }
            }
        }
    }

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
                title: KouenDesign.pathDisplayName(path),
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

    private static func historyActions(query: String, parent: NSWindow?) async -> [PaletteAction] {
        let limit = PaletteSearchLogic.limit(for: .history)
        let hits = await Task.detached(priority: .userInitiated) {
            let records = await AgentHistoryScanner.shared.getOrScan(force: false)
            // Results by meaning only are guesses; History itself still offers them.
            return Array(AgentHistorySearch.rank(query: query, records: records).filter { !$0.isSemanticMatch }.prefix(limit))
        }.value
        return hits.map { hit in
            let record = hit.record
            let details = [record.agentKind.displayName, record.projectName, hit.snippet]
            return PaletteAction(
                id: "history.\(record.id)",
                title: record.title,
                subtitle: details.compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · ")
                    .replacingOccurrences(of: "\n", with: " "),
                symbol: "clock.arrow.circlepath",
                shortcut: "",
                section: .history
            ) { [weak parent] in
                split(of: parent)?.showSessionHistory(record, query: query)
            }
        }
    }
}
