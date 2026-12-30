import Foundation
import KouenCore
import KouenIPC
import KouenSettings
import Observation

/// Claude sessions from mobile, claude.ai/code and Claude Desktop that were not opened in Kouen yet.
/// Refreshes while the sidebar exists.
@Observable @MainActor
final class ExternalSessionsModel {
    private(set) var rows: [ExternalSessionRow] = []
    /// Work sent from the phone that runs without a terminal, for the sidebar.
    private(set) var phoneJobs: [PhoneJob] = []
    @ObservationIgnored var onPhoneJobsChange: @MainActor ([PhoneJob]) -> Void = { _ in }

    /// The jobs outside Kouen, and the conversations Kouen panes show.
    typealias AgyJobs = (jobs: [PhoneJob], openIDs: Set<String>)

    @ObservationIgnored private let store: ClaudeSessionOriginStore
    @ObservationIgnored private let sessionsDirectory: URL
    @ObservationIgnored private let agyDirectory: URL
    @ObservationIgnored private let kouenPIDs: @MainActor () -> Set<Int32>
    @ObservationIgnored private let agyJobs: @MainActor () -> @Sendable () -> AgyJobs
    @ObservationIgnored private let launch: @MainActor (DefaultTerminalLaunchRequest) -> Void
    @ObservationIgnored private let focusPane: @MainActor (Int32) -> Void
    @ObservationIgnored private let repeatWindow: Duration
    @ObservationIgnored private var launchedAt: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var updates: Task<Void, Never>?

    init(
        store: ClaudeSessionOriginStore = .shared,
        sessionsDirectory: URL = ClaudeLiveSessionRegistry.defaultDirectory,
        agyDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli"),
        kouenPIDs: @escaping @MainActor () -> Set<Int32> = { ExternalSessionsModel.claudePIDs(in: SessionCoordinator.shared.snapshot) },
        agyJobs: @escaping @MainActor () -> @Sendable () -> AgyJobs = {
            let panes = ExternalSessionsModel.agentPIDs(.antigravity, in: SessionCoordinator.shared.snapshot)
            return {
                let openIDs = AntigravityPhoneJobs.openIDs(panePIDs: panes)
                return (AntigravityPhoneJobs.read(openIDs: openIDs), openIDs)
            }
        },
        launch: @escaping @MainActor (DefaultTerminalLaunchRequest) -> Void = {
            SessionCoordinator.shared.sessionLifecycleService.openDefaultTerminalLaunch($0, inNewSession: true)
        },
        focusPane: @escaping @MainActor (Int32) -> Void = { ExternalSessionsModel.focusPane(claudePID: $0) },
        repeatWindow: Duration = .seconds(20)
    ) {
        self.store = store
        self.sessionsDirectory = sessionsDirectory
        self.agyDirectory = agyDirectory
        self.kouenPIDs = kouenPIDs
        self.agyJobs = agyJobs
        self.launch = launch
        self.focusPane = focusPane
        self.repeatWindow = repeatWindow
    }

    /// Claude processes in Kouen panes.
    nonisolated static func claudePIDs(in snapshot: SessionSnapshot) -> Set<Int32> { agentPIDs(.claudeCode, in: snapshot) }

    nonisolated static func agentPIDs(_ kind: AgentKind, in snapshot: SessionSnapshot) -> Set<Int32> {
        agentPIDs(kind, in: snapshot.workspaces.flatMap(\.sessions).flatMap(\.tabs))
    }

    nonisolated static func agentPIDs(_ kind: AgentKind, in tabs: [Tab]) -> Set<Int32> {
        let agents = tabs.flatMap { Array(($0.paneAgents ?? [:]).values) + [$0.agent].compactMap { $0 } }
        return Set(agents.filter { $0.kind == kind }.compactMap(\.pid))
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

    func start(fallback: Duration = .seconds(60), pause: Duration = .seconds(1)) {
        guard updates == nil else { return }
        let roots = [sessionsDirectory.path, agyDirectory.path]
        updates = Task { [weak self] in
            let watcher = FileTreeWatcher()
            let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            // The timer also covers folders created later and rows that grow too old.
            let timer = Task {
                var watched: [String] = []
                while !Task.isCancelled {
                    let existing = roots.filter { FileManager.default.fileExists(atPath: $0) }
                    if existing != watched {
                        await watcher.startWatching(rootPaths: existing) { continuation.yield() }
                        watched = existing
                    }
                    continuation.yield()
                    guard (try? await Task.sleep(for: fallback)) != nil else { break }
                }
            }
            for await _ in events {
                guard let self, !Task.isCancelled else { break }
                await self.refresh()
                // Claude and agy rewrite their local state files on every status change.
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
        let directory = sessionsDirectory, pids = kouenPIDs(), store = store, agyJobs = agyJobs()
        let (latest, jobs) = await Task.detached(priority: .utility) {
            let registry = ClaudeLiveSessionRegistry.read(directory: directory)
            let agy = agyJobs()
            return (await store.externalRows(registry: registry, kouenPIDs: pids),
                    await store.withoutCopied(PhoneJobList.read(directory: directory, kouenPIDs: pids), registry: registry)
                        + store.withoutClosed(agy.jobs, openIDs: agy.openIDs))
        }.value
        if rows != latest { rows = latest }
        if phoneJobs != jobs {
            phoneJobs = jobs
            onPhoneJobsChange(jobs)
        }
    }

    // MARK: - Open

    /// Opens one of `rows`.
    func open(_ session: ExternalClaudeSession) async {
        await open(id: session.id, projectPath: session.projectPath)
    }

    /// "Continue here" on a phone job. The phone may still use it, so Claude continues in a copy; agy has one
    /// conversation that both can write to.
    @discardableResult
    func continueHere(_ job: PhoneJob) async -> ExternalSessionOpenPlan {
        guard job.agent == .antigravity else { return await open(id: job.id, projectPath: job.projectPath) }
        guard ExternalSessionOpenPlan.folderExists(job.projectPath) else { return .unavailable }
        if let last = launchedAt[job.id], last.duration(to: .now) < repeatWindow { return .alreadyInKouen }
        launchedAt[job.id] = .now
        let mode = KouenSettings.load().sessionMode(for: .antigravity)
        launch(DefaultTerminalLaunchRequest(
            command: AgentLaunchCommands.resume(kind: .antigravity, sessionID: job.id, mode: mode), cwd: job.projectPath, title: job.title))
        return .resume
    }

    /// Resume from the search window. Every local Claude session goes through the same rule, whatever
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
