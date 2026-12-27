import Foundation
import KouenCore
import KouenIPC
import KouenSettings
import Observation

/// Claude sessions from mobile, claude.ai/code and Claude Desktop that were not opened in Kouen yet.
/// Refreshes while the sidebar exists, not only while History shows, so the tab badge stays current.
@Observable @MainActor
final class ExternalSessionsModel {
    private(set) var rows: [ExternalSessionRow] = []

    @ObservationIgnored private let store: ClaudeSessionOriginStore
    @ObservationIgnored private let sessionsDirectory: URL
    @ObservationIgnored private let kouenPIDs: @MainActor () -> Set<Int32>
    @ObservationIgnored private let launch: @MainActor (DefaultTerminalLaunchRequest) -> Void
    @ObservationIgnored private let focusPane: @MainActor (Int32) -> Void
    @ObservationIgnored private let repeatWindow: Duration
    @ObservationIgnored private var launchedAt: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var updates: Task<Void, Never>?

    init(
        store: ClaudeSessionOriginStore = .shared,
        sessionsDirectory: URL = ClaudeLiveSessionRegistry.defaultDirectory,
        kouenPIDs: @escaping @MainActor () -> Set<Int32> = { ExternalSessionsModel.claudePIDs(in: SessionCoordinator.shared.snapshot) },
        launch: @escaping @MainActor (DefaultTerminalLaunchRequest) -> Void = {
            SessionCoordinator.shared.sessionLifecycleService.openDefaultTerminalLaunch($0, inNewSession: true)
        },
        focusPane: @escaping @MainActor (Int32) -> Void = { ExternalSessionsModel.focusPane(claudePID: $0) },
        repeatWindow: Duration = .seconds(20)
    ) {
        self.store = store
        self.sessionsDirectory = sessionsDirectory
        self.kouenPIDs = kouenPIDs
        self.launch = launch
        self.focusPane = focusPane
        self.repeatWindow = repeatWindow
    }

    /// Claude processes in Kouen panes.
    nonisolated static func claudePIDs(in snapshot: SessionSnapshot) -> Set<Int32> {
        let tabs = snapshot.workspaces.flatMap(\.sessions).flatMap(\.tabs)
        let agents = tabs.flatMap { Array(($0.paneAgents ?? [:]).values) + [$0.agent].compactMap { $0 } }
        return Set(agents.filter { $0.kind == .claudeCode }.compactMap(\.pid))
    }

    nonisolated static func location(claudePID pid: Int32, in snapshot: SessionSnapshot) -> (workspace: WorkspaceID, tab: TabID, surface: SurfaceID?)? {
        for workspace in snapshot.workspaces {
            for tab in workspace.sessions.flatMap(\.tabs) {
                for (surface, agent) in tab.paneAgents ?? [:] where agent.pid == pid {
                    return (workspace.id, tab.id, UUID(uuidString: surface))
                }
                if tab.agent?.pid == pid { return (workspace.id, tab.id, nil) }
            }
        }
        return nil
    }

    private static func focusPane(claudePID pid: Int32) {
        let coordinator = SessionCoordinator.shared
        guard let target = location(claudePID: pid, in: coordinator.snapshot) else { return }
        coordinator.selectWorkspace(target.workspace)
        coordinator.selectTab(workspaceID: target.workspace, tabID: target.tab)
        guard let surface = target.surface ?? coordinator.splitPaneCoordinator.preferredSurfaceID(forTab: target.tab) else { return }
        coordinator.setActiveSurface(surface)
        coordinator.terminalHosts.host(for: surface)?.focusTerminal()
    }

    // MARK: - Updates

    func start(fallback: Duration = .seconds(60), pause: Duration = .seconds(2)) {
        guard updates == nil else { return }
        let directory = sessionsDirectory.path
        updates = Task { [weak self] in
            let watcher = FileTreeWatcher()
            let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            // The timer also covers a folder Claude creates later and rows that turn 24 hours old.
            let timer = Task {
                var isWatching = false
                while !Task.isCancelled {
                    if !isWatching, FileManager.default.fileExists(atPath: directory) {
                        await watcher.startWatching(rootPath: directory) { continuation.yield() }
                        isWatching = true
                    }
                    continuation.yield()
                    guard (try? await Task.sleep(for: fallback)) != nil else { break }
                }
            }
            for await _ in events {
                guard let self, !Task.isCancelled else { break }
                await self.refresh()
                // Claude rewrites its session file at every status change.
                guard (try? await Task.sleep(for: pause)) != nil else { break }
            }
            timer.cancel()
            await watcher.stopWatching()
        }
    }

    func stop() {
        updates?.cancel()
        updates = nil
    }

    func refresh() async {
        let directory = sessionsDirectory, pids = kouenPIDs(), store = store
        let latest = await Task.detached(priority: .utility) {
            await store.externalRows(registry: .read(directory: directory), kouenPIDs: pids)
        }.value
        if rows != latest { rows = latest }
    }

    // MARK: - Open

    /// Opens a row of the section.
    func open(_ session: ExternalClaudeSession) async {
        await open(id: session.id, projectPath: session.projectPath)
    }

    /// Resume from the History list. Every local Claude session goes through the same rule, whatever
    /// its tag: one started in Kouen may be open in Claude Desktop now. nil when the session has its
    /// own resume command (cloud, background) or belongs to another agent.
    func resumeFromHistory(_ record: AgentSessionRecord) async -> ExternalSessionOpenPlan? {
        guard record.agentKind == .claudeCode, record.resumeCommandOverride == nil, UUID(uuidString: record.id) != nil else { return nil }
        return await open(id: record.id, projectPath: record.projectPath)
    }

    @discardableResult
    private func open(id: String, projectPath: String) async -> ExternalSessionOpenPlan {
        // Claude needs a few seconds to list a session it just opened. Until then a second click
        // would still see "ended" and start a second process on it.
        if let last = launchedAt[id], last.duration(to: .now) < repeatWindow { return .alreadyInKouen }
        launchedAt[id] = .now

        let directory = sessionsDirectory, pids = kouenPIDs()
        let registry = await Task.detached(priority: .userInitiated) { ClaudeLiveSessionRegistry.read(directory: directory) }.value
        let (plan, origin) = await store.openPlan(id: id, projectPath: projectPath, registry: registry, kouenPIDs: pids)
        let copyID = UUID().uuidString.lowercased()
        let mode = KouenSettings.load().sessionMode(for: .claudeCode)
        if let command = plan.command(sessionID: id, copyID: copyID, mode: mode) {
            await store.markOpened(id: id, origin: origin, copyID: plan == .copy ? copyID : nil)
            launch(DefaultTerminalLaunchRequest(
                command: command, cwd: projectPath, title: "Claude Code: \((projectPath as NSString).lastPathComponent)"))
        } else {
            launchedAt[id] = nil
            if let pid = registry.kouenPID(sessionID: id, in: pids) { focusPane(pid) }
        }
        await refresh()
        return plan
    }
}
