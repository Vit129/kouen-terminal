import Foundation
import KouenCore
import KouenIPC

/// Identity of one agent session. A new session id in a pane is a new key, so a new name.
struct AgentSessionKey: Hashable, Sendable {
    let kind: AgentKind
    let sessionID: String
}

struct AgentSessionRef: Equatable, Sendable {
    let key: AgentSessionKey
    let cwd: String
}

/// What a tab pill shows: the label, the optional second line and the hover text.
struct SessionName: Equatable {
    let title: String
    let subtitle: String?

    var help: String {
        [title, subtitle].compactMap(\.self).joined(separator: "\n")
    }
}

enum SessionNameLogic {
    /// Every agent session recorded on the tab's panes, live or not.
    static func recordedSessionKeys(for tab: KouenIPC.Tab) -> [AgentSessionKey] {
        tab.rootPane.allSurfaceRecoveries().compactMap { ref(for: $0.recovery)?.key }
    }

    /// The session that names the tab. A recovery record's `state` reads "exited" even for live
    /// agents, so a record counts only while a live agent of the same kind is on the tab.
    static func agentSession(for tab: KouenIPC.Tab) -> AgentSessionRef? {
        var liveKinds = Set((tab.paneAgents ?? [:]).values.map(\.kind))
        if let kind = tab.agent?.kind { liveKinds.insert(kind) }
        guard !liveKinds.isEmpty else { return nil }

        let matches = tab.rootPane.allSurfaceRecoveries().compactMap { entry -> (SurfaceID, AgentSessionRef)? in
            guard liveKinds.contains(entry.recovery.agentKind), let ref = ref(for: entry.recovery) else { return nil }
            return (entry.surfaceID, ref)
        }
        let activePane = tab.rootPane.allLeaves().first { $0.id == tab.activePaneID }
        let preferred = activePane.map { [$0.activeSurfaceID ?? $0.surfaceID] + $0.surfaces.map(\.id) } ?? []
        for surfaceID in preferred {
            if let match = matches.first(where: { $0.0 == surfaceID }) { return match.1 }
        }
        return matches.first?.1
    }

    static func name(for tab: KouenIPC.Tab, isUserNamed: Bool, agentTitle: String?) -> SessionName {
        let tabTitle = trimmed(tab.title)
        let root = trimmed(tab.parentRepoPath) ?? trimmed(tab.cwd)
        let project = root.map { ProjectGroupResolver.projectGroupDisplayName(forRootPath: $0) }
        let branch = tab.gitBranch.flatMap { $0.isEmpty ? nil : "⎇ \($0)" }

        if let title = (isUserNamed ? tabTitle : nil) ?? trimmed(tab.taskName) ?? trimmed(agentTitle) {
            let subtitle = [project, branch].compactMap(\.self).joined(separator: " ")
            return SessionName(title: title, subtitle: subtitle.isEmpty ? nil : subtitle)
        }
        return SessionName(title: project ?? tabTitle ?? "Shell", subtitle: branch)
    }

    private static func ref(for recovery: PaneRecoveryInfo) -> AgentSessionRef? {
        guard let sessionID = trimmed(recovery.agentSessionID) else { return nil }
        return AgentSessionRef(key: AgentSessionKey(kind: recovery.agentKind, sessionID: sessionID), cwd: recovery.cwd)
    }

    private static func trimmed(_ value: String?) -> String? {
        let text = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }
}
