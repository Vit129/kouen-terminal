import AppKit
import Foundation
import KouenCore
import KouenTerminalKit

/// Handles workspace/session/tab open, select, close, and reorder operations.
@MainActor
final class SessionLifecycleService {
    private unowned let coord: SessionCoordinator
    private var isShowingCloseConfirmation = false

    init(coordinator: SessionCoordinator) {
        self.coord = coordinator
    }

    // MARK: - Open

    func addWorkspace(name: String) {
        Task {
            await coord.requestDaemon(.newWorkspace(name: name))
            await coord.syncFromDaemon()
        }
    }

    /// The last session asked for here was a project to go to, so the side panel stays as it is.
    private(set) var lastNewSessionKeepsSidePanel = false

    /// ⌘T names no folder, and an agent is launched to work in its terminal.
    static func keepsSidePanel(cwd: String?, initialCommand: String?) -> Bool {
        cwd != nil && initialCommand == nil
    }

    func addSession(
        to workspaceID: WorkspaceID,
        cwd: String? = nil,
        name: String? = nil,
        worktreePath: String? = nil,
        parentRepoPath: String? = nil,
        taskName: String? = nil,
        initialCommand: String? = nil,
        followUpText: String? = nil
    ) {
        lastNewSessionKeepsSidePanel = Self.keepsSidePanel(cwd: cwd, initialCommand: initialCommand)
        let resolvedCWD = cwd ?? coord.activeTabCWD ?? coord.newTabFallbackCWD
        let targetRoot = KouenDesign.projectGroupRootPath(for: resolvedCWD)
        let targetIndex: Int?
        if let sessions = coord.snapshot.activeWorkspace?.sessions {
            var matchIndex: Int?
            for index in sessions.indices.reversed() {
                let session = sessions[index]
                let path = (session.activeTab ?? session.tabs.first)?.cwd ?? ""
                if KouenDesign.projectGroupRootPath(for: path) == targetRoot {
                    matchIndex = index
                    break
                }
            }
            targetIndex = matchIndex.map { $0 + 1 }
        } else {
            targetIndex = nil
        }

        Task {
            guard case let .sessionID(sessionID)? = await coord.requestDaemon(.newSession(
                workspaceID: workspaceID,
                cwd: resolvedCWD,
                name: name,
                shell: coord.settings.defaultShell,
                worktreePath: worktreePath,
                parentRepoPath: parentRepoPath,
                taskName: taskName
            )) else {
                await coord.syncFromDaemon()
                return
            }
            await coord.syncFromDaemon()
            if let targetIndex,
               let workspace = coord.snapshot.activeWorkspace,
               workspace.sessions.firstIndex(where: { $0.id == sessionID }) != targetIndex {
                coord.reorderSession(workspaceID: workspaceID, sessionID: sessionID, toIndex: targetIndex)
            }
            // P24: Auto-execute setupScript from kouen.json — skipped when an explicit
            // `initialCommand` was requested (e.g. resuming a past agent session): the two
            // typed one after another into a shell that's still initializing would race.
            if let initialCommand {
                if let tab = coord.snapshot.activeWorkspace?.sessions.first(where: { $0.id == sessionID })?.tabs.first,
                   let surfaceID = tab.rootPane.allSurfaceIDs().first {
                    try? await Task.sleep(for: .milliseconds(500))
                    // `.human`: the user clicked Launch (or Resume) for exactly this command. As
                    // `.automation` the daemon's protected-branch / dirty-tree guard refused it on an
                    // unisolated tab, so the tab opened as a plain shell with no error.
                    await coord.requestDaemon(.sendData(surfaceID: surfaceID.uuidString, data: Data((initialCommand + "\r").utf8), origin: .human))
                    if let followUpText, !followUpText.isEmpty {
                        // ponytail: fixed 3s delay, same CLI cold-start heuristic as SurfaceRegistry.fireAutomationLocked; upgrade to a readiness probe if prompts get lost
                        try? await Task.sleep(for: .seconds(3))
                        await coord.requestDaemon(.sendData(surfaceID: surfaceID.uuidString, data: Data((followUpText + "\r").utf8), origin: .human))
                    }
                }
            } else if let config = ProjectConfig.load(from: parentRepoPath ?? resolvedCWD), let setup = config.setupScript, !setup.isEmpty {
                let repoForTrust = parentRepoPath ?? resolvedCWD
                if ProjectTrustPrompt.ensureTrustedIfNeeded(repoPath: repoForTrust, config: config),
                   let tab = coord.snapshot.activeWorkspace?.sessions.first(where: { $0.id == sessionID })?.tabs.first,
                   let surfaceID = tab.rootPane.allSurfaceIDs().first {
                    // Small delay to let shell initialize before sending command
                    try? await Task.sleep(for: .milliseconds(500))
                    await coord.requestDaemon(.sendData(surfaceID: surfaceID.uuidString, data: Data((setup + "\r").utf8), origin: .automation))
                }
            }
        }
    }

    func launchAgentTab(plan: NewTabAgentPickerLogic.Plan, workspaceID: WorkspaceID) {
        guard let kind = plan.kind else {
            addSession(to: workspaceID)
            return
        }

        if let wt = plan.worktree {
            Task {
                if let config = ProjectConfig.load(from: wt.repoPath),
                   !(config.setupScript ?? "").isEmpty || !(config.archiveScript ?? "").isEmpty {
                    _ = ProjectTrustPrompt.ensureTrustedIfNeeded(repoPath: wt.repoPath, config: config)
                }
                guard case let .worktreePath(path?)? = await coord.requestDaemon(.worktreeCreate(
                    repoPath: wt.repoPath,
                    sessionID: wt.sessionFolder,
                    branch: wt.branch,
                    baseRef: wt.baseRef
                )) else {
                    let errorAlert = NSAlert()
                    errorAlert.messageText = "Couldn't Create Agent Worktree"
                    errorAlert.informativeText = "Failed to create worktree for branch \"\(wt.branch)\" — it may already exist."
                    errorAlert.alertStyle = .warning
                    errorAlert.runModal()
                    return
                }
                let command: String?
                if kind == .cursor {
                    command = AgentLaunchCommands.launch(
                        kind: .cursor,
                        mode: coord.settings.sessionMode(for: .cursor),
                        cwd: path,
                        model: nil,
                        effort: nil
                    )
                } else {
                    command = plan.command
                }
                addSession(
                    to: workspaceID,
                    cwd: path,
                    name: plan.tabName,
                    worktreePath: path,
                    parentRepoPath: wt.repoPath,
                    taskName: wt.branch,
                    initialCommand: command,
                    followUpText: plan.followUpText
                )
            }
        } else {
            addSession(
                to: workspaceID,
                cwd: plan.cwd,
                name: plan.tabName,
                initialCommand: plan.command,
                followUpText: plan.followUpText
            )
        }
    }

    /// P32 F1: explicit task-worktree creation, bypassing the branch-change-reactive
    /// `WorktreeAutoIsolateService`. Creates a dedicated worktree for `taskName`, then routes
    /// through the normal `addSession` path so it gets `setupScript` auto-run (P24) for free.
    /// Returns an error message on failure so the caller can surface it to the user —
    /// every failure path here used to be a silent no-op.
    @discardableResult
    func addAgentTask(to workspaceID: WorkspaceID, taskName: String, baseBranch: String? = nil) -> String? {
        let repoCandidate = coord.activeTabCWD ?? coord.settings.defaultCWD
        let manager = WorktreeManager()
        guard let repoPath = manager.repoRoot(for: repoCandidate) else {
            return "The active tab (\(repoCandidate)) isn't inside a git repository."
        }

        let sanitized = taskName
            .lowercased()
            .replacingOccurrences(of: #"[^a-z0-9-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard !sanitized.isEmpty else {
            return "Task name must contain at least one letter or number."
        }

        let baseRef = baseBranch ?? ProjectConfig.load(from: repoPath)?.baseRef
        guard let worktreePath = manager.create(
            repoPath: repoPath,
            sessionID: sanitized,
            branch: sanitized,
            baseRef: baseRef
        ) else {
            return "Failed to create worktree for branch \"\(sanitized)\" — it may already exist."
        }

        addSession(
            to: workspaceID,
            cwd: worktreePath,
            name: taskName,
            worktreePath: worktreePath,
            parentRepoPath: repoPath,
            taskName: taskName
        )
        return nil
    }

    func addTab(to workspaceID: WorkspaceID, cwd: String? = nil) {
        lastNewSessionKeepsSidePanel = false
        Task {
            await coord.requestDaemon(.newTab(workspaceID: workspaceID, cwd: cwd ?? coord.activeTabCWD ?? coord.newTabFallbackCWD, shell: coord.settings.defaultShell))
            await coord.syncFromDaemon()
            try? await Task.sleep(for: .milliseconds(600))
            await coord.syncFromDaemon()
        }
    }

    /// Creates a new session — what ⌘T does — and returns its tab. The tab bar shows one entry
    /// per session, so `.newTab` (a hidden tab inside the current session) looks like it replaced
    /// the visible one.
    func newSessionTab(workspaceID: WorkspaceID, cwd: String, name: String?) async -> TabID? {
        lastNewSessionKeepsSidePanel = false
        guard case let .sessionID(sessionID)? = await coord.requestDaemon(.newSession(
            workspaceID: workspaceID, cwd: cwd, name: name, shell: coord.settings.defaultShell
        )) else {
            await coord.syncFromDaemon()
            return nil
        }
        await coord.syncFromDaemon()
        return coord.snapshot.workspaces.first { $0.id == workspaceID }?
            .sessions.first { $0.id == sessionID }?.tabs.first?.id
    }

    func openDefaultTerminalLaunch(_ launch: DefaultTerminalLaunchRequest, inNewSession: Bool = false) {
        guard let workspaceID = coord.snapshot.activeWorkspace?.id ?? coord.snapshot.workspaces.first?.id else { return }
        let cwd = launch.cwd ?? coord.settings.defaultCWD
        Task {
            let created: TabID?
            if inNewSession {
                created = await newSessionTab(workspaceID: workspaceID, cwd: cwd, name: launch.title)
            } else if case let .tabID(id)? = await coord.requestDaemon(.newTab(workspaceID: workspaceID, cwd: cwd, shell: coord.settings.defaultShell)) {
                created = id
            } else {
                created = nil
            }
            guard let tabID = created else {
                await coord.syncFromDaemon()
                return
            }
            if let title = launch.title, !title.isEmpty {
                await coord.requestDaemon(.renameTab(tabID: tabID, name: title))
            }
            // Same two-step sync as ⌘T (`addTab`): the tab strip/terminal host lags the daemon.
            await coord.syncFromDaemon()
            try? await Task.sleep(for: .milliseconds(600))
            await coord.syncFromDaemon()
            guard let surfaceID = coord.splitPaneCoordinator.preferredSurfaceID(forTab: tabID) else { return }
            coord.selectTab(workspaceID: workspaceID, tabID: tabID)
            coord.setActiveSurface(surfaceID)
            coord.terminalHosts.host(for: surfaceID)?.focusTerminal()
            if let command = launch.command, !command.isEmpty {
                await coord.requestDaemon(.sendData(surfaceID: surfaceID.uuidString, data: Data((command + "\r").utf8), origin: .human))
            }
        }
    }

    // MARK: - Select

    func selectWorkspace(_ id: WorkspaceID) {
        coord.requestDaemon(.selectWorkspace(id: id))
        coord.activeSurfaceID = nil
        coord.syncFromDaemon()
    }

    func selectSession(workspaceID: WorkspaceID, sessionID: SessionID) {
        if coord.snapshot.activeWorkspaceID == workspaceID,
           coord.snapshot.activeWorkspace?.activeSessionID == sessionID {
            return
        }
        coord.requestDaemon(.selectSession(workspaceID: workspaceID, sessionID: sessionID))
        coord.activeSurfaceID = nil
        coord.syncFromDaemon()
    }

    func selectTab(workspaceID: WorkspaceID, tabID: TabID) {
        if coord.snapshot.activeWorkspaceID == workspaceID,
           coord.snapshot.activeWorkspace?.activeTabID == tabID {
            return
        }
        coord.requestDaemon(.selectTab(workspaceID: workspaceID, tabID: tabID))
        coord.activeSurfaceID = nil
        coord.syncFromDaemon()
        coord.splitPaneCoordinator.refreshWorktreeCache(forTab: tabID)
    }

    func selectAdjacentSession(offset: Int) {
        guard let workspace = coord.snapshot.activeWorkspace,
              let activeSessionID = workspace.activeSessionID,
              let index = workspace.sessions.firstIndex(where: { $0.id == activeSessionID }),
              !workspace.sessions.isEmpty
        else { return }
        let count = workspace.sessions.count
        let nextIndex = (index + offset % count + count) % count
        selectSession(workspaceID: workspace.id, sessionID: workspace.sessions[nextIndex].id)
    }

    func moveActiveSession(offset: Int) {
        guard offset != 0,
              let workspace = coord.snapshot.activeWorkspace,
              let activeSessionID = workspace.activeSessionID,
              let index = workspace.sessions.firstIndex(where: { $0.id == activeSessionID })
        else { return }
        let targetIndex = index + offset
        guard workspace.sessions.indices.contains(targetIndex) else { return }
        coord.reorderSession(workspaceID: workspace.id, sessionID: activeSessionID, toIndex: targetIndex)
    }

    // MARK: - Close

    func closeActiveTab() {
        guard let disposition = activeTabCloseDisposition() else { return }
        performClose(disposition)
    }

    func closeActiveTabWithConfirmation() {
        guard !isShowingCloseConfirmation else { return }
        guard let disposition = activeTabCloseDisposition(),
              let copy = closeConfirmationCopy(for: disposition)
        else { return }
        isShowingCloseConfirmation = true
        let alert = NSAlert()
        alert.messageText = copy.message
        alert.informativeText = copy.informative
        alert.alertStyle = .warning
        alert.addButton(withTitle: copy.button)
        alert.addButton(withTitle: "Cancel")
        // No default button — neither is auto-triggered by Enter. User must
        // Tab to select a button, then press Space to confirm.
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = ""

        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window) { [weak self, weak window] response in
                Task { @MainActor in
                    self?.isShowingCloseConfirmation = false
                    guard response == .alertFirstButtonReturn else { return }
                    self?.performClose(disposition, closingWindow: window)
                }
            }
        } else {
            let response = alert.runModal()
            isShowingCloseConfirmation = false
            guard response == .alertFirstButtonReturn else { return }
            performClose(disposition)
        }
    }

    func closeActiveTabOnly() {
        guard let tab = coord.snapshot.activeWorkspace?.activeTab else { return }
        rememberTabForReopen(tab)
        coord.splitPaneCoordinator.disposeBrowserPanes(in: [tab])
        let surfaces = tab.rootPane.allSurfaceIDs()
        for surfaceID in surfaces {
            coord.terminalHosts.removeHost(for: surfaceID)
        }
        coord.requestDaemon(.closeTab(tabID: tab.id))
        coord.syncFromDaemon()
    }

    func closeActiveSession() {
        guard let session = coord.snapshot.activeWorkspace?.activeSession else { return }
        closeSession(session)
    }

    func closeSession(_ session: SessionGroup) {
        if let tab = session.activeTab { rememberTabForReopen(tab) }
        coord.splitPaneCoordinator.disposeBrowserPanes(in: session.tabs)
        let surfaces = session.tabs.flatMap { $0.rootPane.allSurfaceIDs() }
        for surfaceID in surfaces {
            coord.terminalHosts.removeHost(for: surfaceID)
        }
        coord.requestDaemon(.closeSession(sessionID: session.id))
        coord.syncFromDaemon()
    }

    func closeActiveWorkspace() {
        guard let id = coord.snapshot.activeWorkspaceID, coord.snapshot.workspaces.count > 1 else { return }
        closeWorkspace(id: id)
    }

    func closeWorkspace(id: WorkspaceID) {
        guard coord.snapshot.workspaces.count > 1 else { return }
        guard let workspace = coord.snapshot.workspaces.first(where: { $0.id == id }) else { return }
        if let session = workspace.activeSession, let tab = session.activeTab {
            rememberTabForReopen(tab)
        }
        coord.splitPaneCoordinator.disposeBrowserPanes(in: workspace.sessions.flatMap(\.tabs))
        let surfaces = workspace.sessions.flatMap { session in
            session.tabs.flatMap { $0.rootPane.allSurfaceIDs() }
        }
        for surfaceID in surfaces {
            coord.terminalHosts.removeHost(for: surfaceID)
        }
        coord.requestDaemon(.closeWorkspace(id: id))
        coord.syncFromDaemon()
    }

    /// Asks before closing `count` other tabs, like the sidebar's "Close other sessions".
    /// Override in tests to avoid the modal.
    var confirmCloseOtherTabs: (_ count: Int) -> Bool = { count in
        let alert = NSAlert()
        alert.messageText = "Close \(count) other tab\(count == 1 ? "" : "s")?"
        alert.informativeText = "Their running shells will be closed, pinned tabs too. This can't be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Close Others")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = ""
        return alert.runModal() == .alertFirstButtonReturn
    }

    func closeOtherTabs(keeping keepID: TabID) {
        guard let workspace = coord.snapshot.activeWorkspace,
              let keptSession = workspace.sessions.first(where: { $0.tabs.contains(where: { $0.id == keepID }) })
        else { return }
        let otherSessions = workspace.sessions.filter { $0.id != keptSession.id }
        let otherTabs = keptSession.tabs.filter { $0.id != keepID }
        guard !otherSessions.isEmpty || !otherTabs.isEmpty else { return }

        let tabsToClose = otherSessions.flatMap(\.tabs) + otherTabs
        guard confirmCloseOtherTabs(tabsToClose.count) else { return }
        coord.splitPaneCoordinator.disposeBrowserPanes(in: tabsToClose)
        for tab in tabsToClose {
            for surfaceID in tab.rootPane.allSurfaceIDs() {
                coord.terminalHosts.removeHost(for: surfaceID)
            }
        }
        for session in otherSessions {
            coord.requestDaemon(.closeSession(sessionID: session.id))
        }
        for tab in otherTabs {
            coord.requestDaemon(.closeTab(tabID: tab.id))
        }
        if workspace.activeSessionID != keptSession.id {
            coord.selectSession(workspaceID: workspace.id, sessionID: keptSession.id)
        }
        if keptSession.activeTabID != keepID {
            coord.selectTab(workspaceID: workspace.id, tabID: keepID)
        }
        coord.syncFromDaemon()
    }

    func closeTabs(under path: String) async {
        let standardParent = (path as NSString).standardizingPath
        var tabsToClose: [Tab] = []
        for workspace in coord.snapshot.workspaces {
            for session in workspace.sessions {
                for tab in session.tabs {
                    let standardTabPath = (tab.cwd as NSString).standardizingPath
                    if standardTabPath == standardParent || standardTabPath.hasPrefix(standardParent + "/") {
                        tabsToClose.append(tab)
                    }
                }
            }
        }
        guard !tabsToClose.isEmpty else { return }
        coord.splitPaneCoordinator.disposeBrowserPanes(in: tabsToClose)
        for tab in tabsToClose {
            for surfaceID in tab.rootPane.allSurfaceIDs() {
                coord.terminalHosts.removeHost(for: surfaceID)
            }
            _ = await coord.requestDaemon(.closeTab(tabID: tab.id))
        }
        _ = await coord.syncFromDaemon()
    }

    /// Comes back as a session of its own: a tab inside the current session has no row in the sidebar.
    @discardableResult
    func reopenLastClosedTab() -> Task<Void, Never>? {
        guard let workspaceID = coord.snapshot.activeWorkspace?.id, let closed = coord.closedTabs.popLast() else { return nil }
        return Task {
            let cwd = closed.cwd.isEmpty ? coord.settings.defaultCWD : closed.cwd
            guard let tabID = await newSessionTab(workspaceID: workspaceID, cwd: cwd, name: nil) else {
                coord.closedTabs.append(closed)
                return
            }
            if !closed.title.isEmpty, closed.title != "Shell" {
                await coord.requestDaemon(.renameTab(tabID: tabID, name: closed.title))
            }
            await coord.syncFromDaemon()
            guard let surfaceID = coord.splitPaneCoordinator.preferredSurfaceID(forTab: tabID) else { return }
            coord.selectTab(workspaceID: workspaceID, tabID: tabID)
            coord.setActiveSurface(surfaceID)
            coord.terminalHosts.host(for: surfaceID)?.focusTerminal()
            if let resume = closed.resume {
                await coord.requestDaemon(.sendData(surfaceID: surfaceID.uuidString, data: Data((resume + "\r").utf8), origin: .human))
            }
        }
    }

    func openTabInActiveWorkspace() {
        guard let workspace = coord.snapshot.activeWorkspace else { return }
        addTab(to: workspace.id)
    }

    // MARK: - Remembered last closed

    func rememberTabForReopen(_ tab: Tab) {
        let agent = SessionNameLogic.agentSession(for: tab)
        let resume = agent.map { $0.key.kind.resumeCommand(sessionID: $0.key.sessionID, mode: coord.settings.sessionMode(for: $0.key.kind)) }
        // A conversation is found from the folder it ran in, which may not be the tab's.
        let cwd = agent.flatMap { $0.cwd.isEmpty ? nil : $0.cwd } ?? tab.cwd
        coord.closedTabs.append(ClosedTab(cwd: cwd, title: tab.title, resume: resume))
        if coord.closedTabs.count > 10 { coord.closedTabs.removeFirst() }
    }

    // MARK: - Private

    private enum ActiveTabCloseDisposition {
        case tab, session, workspace, window
    }

    private struct CloseConfirmationCopy {
        var message: String
        var informative: String
        var button: String
    }

    private func activeTabCloseDisposition() -> ActiveTabCloseDisposition? {
        guard let workspace = coord.snapshot.activeWorkspace,
              let session = workspace.activeSession,
              session.activeTab != nil
        else { return nil }
        if session.tabs.count > 1 { return .tab }
        if workspace.sessions.count > 1 { return .session }
        if coord.snapshot.workspaces.count > 1 { return .workspace }
        return .window
    }

    private func closeConfirmationCopy(for disposition: ActiveTabCloseDisposition) -> CloseConfirmationCopy? {
        guard let workspace = coord.snapshot.activeWorkspace,
              let session = workspace.activeSession,
              let tab = session.activeTab
        else { return nil }
        let tabTitle = KouenPathDisplay.title(for: tab.cwd, fallback: tab.title)
        switch disposition {
        case .tab:
            return CloseConfirmationCopy(
                message: "Close tab \"\(tabTitle)\"?",
                informative: "This will close the tab and its running shell.",
                button: "Close Tab"
            )
        case .session:
            let sessionTitle = session.name.isEmpty ? tabTitle : session.name
            return CloseConfirmationCopy(
                message: "Close session \"\(sessionTitle)\"?",
                informative: "This is the last tab in the session. The session and its running shell will close.",
                button: "Close Session"
            )
        case .workspace:
            return CloseConfirmationCopy(
                message: "Close workspace \"\(workspace.name)\"?",
                informative: "This is the last tab in the workspace. The workspace and its running shell will close.",
                button: "Close Workspace"
            )
        case .window:
            return CloseConfirmationCopy(
                message: "Close Kouen window?",
                informative: "This is the last tab in the window. The running shell will close and the window will close.",
                button: "Close Window"
            )
        }
    }

    private func performClose(_ disposition: ActiveTabCloseDisposition, closingWindow: NSWindow? = nil) {
        switch disposition {
        case .tab:
            closeActiveTabOnly()
        case .session:
            closeActiveSession()
        case .workspace:
            closeActiveWorkspace()
        case .window:
            closeActiveTabOnly()
            (closingWindow ?? NSApp.keyWindow ?? NSApp.mainWindow)?.close()
        }
    }
}
