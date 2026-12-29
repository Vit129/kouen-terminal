import Foundation
import KouenCore
import KouenIPC

/// Caches agent task titles so rendering never reads a transcript. `refresh(tabs:)` starts loads
/// off the main thread; `title(for:)` only reads, and observers redraw when a title arrives.
@MainActor
@Observable
final class AgentTaskTitleStore {
    typealias Loader = @Sendable (AgentKind, String, String?) -> String?

    static let shared = AgentTaskTitleStore { AgentTaskTitle.load(kind: $0, sessionID: $1, cwd: $2) }

    private var titles: [AgentSessionKey: String] = [:]
    @ObservationIgnored private var retained: Set<AgentSessionKey> = []
    @ObservationIgnored private var attempts: [AgentSessionKey: Date] = [:]
    @ObservationIgnored private var loads: [AgentSessionKey: Task<Void, Never>] = [:]
    @ObservationIgnored private let loader: Loader
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let retryInterval: TimeInterval = 5

    init(now: @escaping () -> Date = Date.init, loader: @escaping Loader) {
        self.now = now
        self.loader = loader
    }

    func title(for tab: KouenIPC.Tab) -> String? {
        SessionNameLogic.agentSession(for: tab).flatMap { titles[$0.key] }
    }

    /// `tabs` must be every tab in the snapshot: sessions missing from it are dropped.
    func refresh(tabs: [KouenIPC.Tab]) {
        retained = Set(tabs.flatMap(SessionNameLogic.recordedSessionKeys))
        if titles.keys.contains(where: { !retained.contains($0) }) {
            titles = titles.filter { retained.contains($0.key) }
        }
        attempts = attempts.filter { retained.contains($0.key) }
        for tab in tabs {
            if let session = SessionNameLogic.agentSession(for: tab) { load(session) }
        }
    }

    func waitForLoads() async {
        for task in Array(loads.values) { await task.value }
    }

    private func load(_ session: AgentSessionRef) {
        let key = session.key
        guard titles[key] == nil, loads[key] == nil else { return }
        let time = now()
        if let last = attempts[key], time.timeIntervalSince(last) < retryInterval { return }
        attempts[key] = time
        loads[key] = Task.detached(priority: .utility) { [weak self, loader] in
            let title = loader(key.kind, key.sessionID, session.cwd)
            await self?.finish(key, title: title)
        }
    }

    private func finish(_ key: AgentSessionKey, title: String?) {
        loads[key] = nil
        guard let title, retained.contains(key) else { return }
        titles[key] = title
    }
}
