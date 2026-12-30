import KouenCore
import KouenIPC

/// What a sidebar session row says, and what the Projects search matches it by.
struct SidebarSessionRowText: Equatable {
    let title: String
    /// The second line; nil leaves the row on one line.
    let detail: String?
    let help: String

    /// `branch` titles a session that has no task name, falling back to "main" as before.
    /// `knownBranch` is the branch git actually reported, so no fallback is shown as a fact.
    init(session: SessionGroup, status: TabStatus, taskTitle: String?,
         branch: String, knownBranch: String?, cwd: String) {
        title = taskTitle ?? branch
        detail = Self.alert(in: session, status: status) ?? (knownBranch == title ? nil : knownBranch)
        help = Self.help(title: title, branch: knownBranch, cwd: cwd)
    }

    static func help(title: String, branch: String?, cwd: String) -> String {
        [title, branch.map { "⎇ \($0)" }, cwd.isEmpty ? nil : cwd].compactMap(\.self).joined(separator: "\n")
    }

    /// The question or error of the tab that gives the row its mark, the active tab first.
    private static func alert(in session: SessionGroup, status: TabStatus) -> String? {
        guard status == .waiting || status == .error else { return nil }
        let tabs = [session.activeTab].compactMap(\.self) + session.tabs
        return tabs.lazy
            .filter { SessionGroup(tabs: [$0]).chromeStatus == status }
            .compactMap { tab -> String? in
                let line = (tab.notificationText ?? "")
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                return line.isEmpty ? nil : line
            }
            .first
    }
}

// MARK: - Row marks, moved out of the model

extension SidebarListModel {
    static func activeAgentKinds(in session: SessionGroup) -> [AgentKind] {
        var seen = Set<AgentKind>()
        var kinds: [AgentKind] = []
        for tab in session.tabs {
            for snap in tab.allDetectedAgents where seen.insert(snap.kind).inserted {
                kinds.append(snap.kind)
            }
        }
        if kinds.isEmpty {
            for tab in session.tabs {
                if let kind = tab.effectiveAgentKind, seen.insert(kind).inserted {
                    kinds.append(kind)
                }
            }
        }
        return kinds
    }

    static func primaryRecovery(in session: SessionGroup) -> (surfaceID: SurfaceID, state: AgentRecoveryState, failureReason: String?)? {
        let priority: [AgentRecoveryState: Int] = [.expired: 0, .retryable: 1, .unresolved: 2]
        let actionable: [(surfaceID: SurfaceID, recovery: PaneRecoveryInfo)] = session.tabs
            .flatMap { $0.rootPane.allSurfaceRecoveries() }
            .filter { $0.recovery.state == .expired || $0.recovery.state == .retryable || $0.recovery.state == .unresolved }
        guard let best = actionable.min(by: { (priority[$0.recovery.state] ?? 9) < (priority[$1.recovery.state] ?? 9) }) else {
            return nil
        }
        return (best.surfaceID, best.recovery.state, best.recovery.failureReason)
    }
}
