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
    @ObservationIgnored private var updates: Task<Void, Never>?

    init(
        store: ClaudeSessionOriginStore = .shared,
        sessionsDirectory: URL = ClaudeLiveSessionRegistry.defaultDirectory,
        kouenPIDs: @escaping @MainActor () -> Set<Int32> = { ExternalSessionsModel.claudePIDs(in: SessionCoordinator.shared.snapshot) },
        launch: @escaping @MainActor (DefaultTerminalLaunchRequest) -> Void = {
            SessionCoordinator.shared.sessionLifecycleService.openDefaultTerminalLaunch($0, inNewSession: true)
        }
    ) {
        self.store = store
        self.sessionsDirectory = sessionsDirectory
        self.kouenPIDs = kouenPIDs
        self.launch = launch
    }

    /// Claude processes in Kouen panes.
    nonisolated static func claudePIDs(in snapshot: SessionSnapshot) -> Set<Int32> {
        let tabs = snapshot.workspaces.flatMap(\.sessions).flatMap(\.tabs)
        let agents = tabs.flatMap { Array(($0.paneAgents ?? [:]).values) + [$0.agent].compactMap { $0 } }
        return Set(agents.filter { $0.kind == .claudeCode }.compactMap(\.pid))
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

    /// Opens a row. A second click before the row disappears does nothing.
    func open(_ session: ExternalClaudeSession) async {
        await open(session, onlyOnce: true)
    }

    /// Resume from the History list, for a session tagged Mobile/Web or Desktop: the same
    /// "never two processes on one session" rule applies. Returns false for any other session.
    func resumeFromHistory(_ record: AgentSessionRecord) async -> Bool {
        guard record.agentKind == .claudeCode, record.resumeCommandOverride == nil, UUID(uuidString: record.id) != nil,
              let origin = record.surfaceTag.flatMap(ClaudeSessionOrigin.init(rawValue:)), origin.isExternal else { return false }
        await open(ExternalClaudeSession(id: record.id, origin: origin, title: record.title,
                                         projectPath: record.projectPath, updatedAt: record.updatedAt), onlyOnce: false)
        return true
    }

    private func open(_ session: ExternalClaudeSession, onlyOnce: Bool) async {
        // Decided again at the click: the session may have started or ended since the last refresh.
        let directory = sessionsDirectory, pids = kouenPIDs()
        let plan = await Task.detached(priority: .userInitiated) {
            ExternalSessionOpenPlan.current(for: session, registry: .read(directory: directory), kouenPIDs: pids)
        }.value
        let copyID = UUID().uuidString.lowercased()
        let mode = KouenSettings.load().sessionMode(for: .claudeCode)
        guard let command = plan.command(sessionID: session.id, copyID: copyID, mode: mode) else { return await refresh() }
        let isFirst = await store.markOpened(session, copyID: plan == .copy ? copyID : nil)
        guard isFirst || !onlyOnce else { return }
        launch(DefaultTerminalLaunchRequest(command: command, cwd: session.projectPath, title: "Claude Code: \(session.projectName)"))
        await refresh()
    }
}
