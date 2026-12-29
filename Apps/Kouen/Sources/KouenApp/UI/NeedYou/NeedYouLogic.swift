import Foundation
import KouenCore
import KouenIPC

struct NeedYouItem: Identifiable, Equatable, Sendable {
    struct Signature: Equatable, Sendable {
        let surfaceID: SurfaceID?
        let status: TabStatus
        let agentKind: AgentKind?
        let notificationText: String?
        let lastActivityAt: Date?
    }

    let workspaceID: WorkspaceID
    let tabID: TabID
    let surfaceID: SurfaceID?
    let status: TabStatus
    let agentKind: AgentKind?
    let name: String
    let projectAndBranch: String?
    let cwd: String
    let notificationText: String?
    let lastActivityAt: Date?

    var id: TabID { tabID }

    var signature: Signature {
        Signature(
            surfaceID: surfaceID,
            status: status,
            agentKind: agentKind,
            notificationText: notificationText,
            lastActivityAt: lastActivityAt
        )
    }
}

enum NeedYouLogic {
    static let allowData = Data("\r".utf8)
    static let denyData = Data([0x1B])
    static let maxPreviewLines = 8
    static let promptChangedMessage = "This prompt changed. Open the terminal to answer."
    static let unreadableMessage = "Could not read this terminal"
    static let ambiguousPaneMessage = "Multiple agents in this tab. Open the terminal to answer."
    static let sendFailedMessage = "Could not send key to this terminal."

    /// Builds the ordered list of waiting/error tabs across every workspace, oldest first.
    /// Split tabs resolve to the single awaiting/errored pane (or sole agent pane); ambiguous
    /// splits keep `surfaceID == nil` so the UI offers Open terminal only.
    @MainActor
    static func buildItems(
        snapshot: SessionSnapshot,
        nameForTab: (Tab) -> SessionName
    ) -> [NeedYouItem] {
        var items: [NeedYouItem] = []
        for workspace in snapshot.workspaces {
            for session in workspace.sessions {
                for tab in session.tabs where tab.status == .waiting || tab.status == .error {
                    let target = resolveTarget(in: tab)
                    let sessionName = nameForTab(tab)
                    let notification = trimmed(tab.notificationText)
                    items.append(NeedYouItem(
                        workspaceID: workspace.id,
                        tabID: tab.id,
                        surfaceID: target.surfaceID,
                        status: tab.status,
                        agentKind: target.agentKind,
                        name: sessionName.title,
                        projectAndBranch: sessionName.subtitle,
                        cwd: tab.cwd,
                        notificationText: notification,
                        lastActivityAt: target.lastActivityAt
                    ))
                }
            }
        }

        return items.sorted { lhs, rhs in
            let lDate = lhs.lastActivityAt ?? .distantFuture
            let rDate = rhs.lastActivityAt ?? .distantFuture
            if lDate != rDate { return lDate < rDate }
            return lhs.tabID.uuidString < rhs.tabID.uuidString
        }
    }

    /// Strips ANSI escape sequences and control characters, drops blank lines, and returns
    /// at most the last `limit` lines while preserving leading indentation for monospace alignment.
    static func lastScreenLines(from rawScreen: String, limit: Int = maxPreviewLines) -> [String] {
        guard limit > 0 else { return [] }
        let cleaned = AgentPermissionPrompt.sanitizeScreen(rawScreen)
        let nonEmpty = cleaned
            .components(separatedBy: "\n")
            .compactMap { line -> String? in
                let trimmedEnd = trimTrailingWhitespace(line)
                return trimmedEnd.trimmingCharacters(in: .whitespaces).isEmpty ? nil : trimmedEnd
            }
        return Array(nonEmpty.suffix(limit))
    }

    static func reasonLabel(status: TabStatus, hasPrompt: Bool) -> String {
        if status == .error { return "Failed" }
        if hasPrompt { return "Needs approval" }
        return "Waiting for you"
    }

    static func shouldShowChangesButton(isSessionFirstLayout: Bool, isDirty: Bool?) -> Bool {
        isSessionFirstLayout && isDirty == true
    }

    static func formatAge(since date: Date?, now: Date) -> String? {
        guard let date else { return nil }
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        return "\(days)d"
    }

    private struct ResolvedTarget {
        let surfaceID: SurfaceID?
        let agentKind: AgentKind?
        let lastActivityAt: Date?
    }

    @MainActor
    private static func resolveTarget(in tab: Tab) -> ResolvedTarget {
        let tracked = NotificationCoordinator.trackedAgents(in: tab)
        let preferredActivity: AgentActivity = tab.status == .error ? .errored : .awaiting
        let secondaryActivity: AgentActivity = tab.status == .error ? .awaiting : .errored

        let preferred = tracked.filter { $0.1.activity == preferredActivity }
        if preferred.count == 1 {
            let (surfaceID, agent) = preferred[0]
            return ResolvedTarget(surfaceID: surfaceID, agentKind: agent.kind, lastActivityAt: agent.lastActivityAt)
        }
        if preferred.count > 1 {
            return ResolvedTarget(surfaceID: nil, agentKind: nil, lastActivityAt: preferred.map(\.1.lastActivityAt).min())
        }

        let secondary = tracked.filter { $0.1.activity == secondaryActivity }
        if secondary.count == 1 {
            let (surfaceID, agent) = secondary[0]
            return ResolvedTarget(surfaceID: surfaceID, agentKind: agent.kind, lastActivityAt: agent.lastActivityAt)
        }
        if secondary.count > 1 {
            return ResolvedTarget(surfaceID: nil, agentKind: nil, lastActivityAt: secondary.map(\.1.lastActivityAt).min())
        }

        if tracked.count == 1 {
            let (surfaceID, agent) = tracked[0]
            return ResolvedTarget(surfaceID: surfaceID, agentKind: agent.kind, lastActivityAt: agent.lastActivityAt)
        }

        if tracked.count > 1 {
            return ResolvedTarget(surfaceID: nil, agentKind: nil, lastActivityAt: tracked.map(\.1.lastActivityAt).min())
        }

        // No tracked agent snapshot: single-pane tabs still have one unambiguous surface
        // (e.g. shell build failure), whereas multi-pane tabs stay surface-less.
        let surfaces = tab.rootPane.allSurfaceIDs()
        if surfaces.count == 1 {
            return ResolvedTarget(surfaceID: surfaces[0], agentKind: tab.effectiveAgentKind, lastActivityAt: nil)
        }
        return ResolvedTarget(surfaceID: nil, agentKind: nil, lastActivityAt: nil)
    }

    private static func trimTrailingWhitespace(_ text: String) -> String {
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            if text[prev] == " " || text[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        return String(text[..<end])
    }

    private static func trimmed(_ value: String?) -> String? {
        let text = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }
}
