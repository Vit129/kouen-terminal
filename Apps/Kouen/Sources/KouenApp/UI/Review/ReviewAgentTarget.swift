import Foundation
import KouenIPC

struct ReviewAgentTarget: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let cwd: String
    let agentPID: Int32
}

/// Resolves idle agent panes across the active workspace so document reviews work
/// even when the opened file lives outside any agent's Git worktree (for example,
/// plans stored in a separate memory vault repo).
enum DocumentReviewTargetResolver {
    static func targets(in workspace: Workspace?, activeTabID: TabID?) -> [ReviewAgentTarget] {
        guard let workspace else { return [] }
        var activeTabTargets: [ReviewAgentTarget] = []
        var otherTabTargets: [ReviewAgentTarget] = []

        for session in workspace.sessions {
            for tab in session.tabs {
                let isActiveTab = tab.id == activeTabID
                for leaf in tab.rootPane.allLeaves() {
                    for surface in leaf.surfaces {
                        guard let agent = tab.paneAgents?[surface.id.uuidString],
                              agent.activity == .idle else { continue }
                        let cwd = surface.cwd ?? tab.cwd
                        let paneName = surface.label ?? surface.title
                        let baseName = (cwd as NSString).lastPathComponent
                        let title = isActiveTab
                            ? "Active Tab · \(paneName) · \(agent.kind.displayName)"
                            : (baseName.isEmpty
                                ? "\(tab.title) · \(paneName) · \(agent.kind.displayName)"
                                : "\(tab.title) · \(paneName) · \(agent.kind.displayName) · \(baseName)")
                        let target = ReviewAgentTarget(
                            id: surface.id,
                            title: title,
                            cwd: cwd,
                            agentPID: agent.pid
                        )
                        if isActiveTab {
                            activeTabTargets.append(target)
                        } else {
                            otherTabTargets.append(target)
                        }
                    }
                }
            }
        }
        return activeTabTargets + otherTabTargets
    }
}
