import Foundation
import KouenCore
import KouenIPC

struct AgentBridgePRFeedback: Codable, Equatable, Sendable {
    struct PR: Codable, Equatable, Sendable {
        let number: Int
        let url: String
        let headSha: String
        let headRefName: String?
    }

    struct FailedCheck: Codable, Equatable, Sendable {
        let name: String
        let conclusion: String
        let detailsUrl: String?
        let logTail: String?
    }

    struct ReviewThread: Codable, Equatable, Sendable {
        let path: String
        let line: Int?
        let isOutdated: Bool?
        let author: String
        let body: String
        let diffHunk: String?
    }

    let pr: PR
    let localHead: String
    let stale: Bool
    let failedChecks: [FailedCheck]
    let threads: [ReviewThread]
    let prompt: String

    var hasFeedback: Bool {
        !failedChecks.isEmpty || !threads.isEmpty
    }
}

enum SidebarPRFeedbackRouter {
    typealias Runner = @Sendable (_ executable: String, _ arguments: [String], _ directory: String) async -> ProcessResult

    enum TargetResolution: Equatable, Sendable {
        case found(UUID)
        case busyAgent
        case noAgent
    }

    enum Decision: Equatable, Sendable {
        case send(prompt: String, targetSurfaceID: UUID, prNumber: Int)
        case confirmStale(prompt: String, targetSurfaceID: UUID, prNumber: Int, headSha: String, localHead: String)
        case nothingToFix(prNumber: Int)
        case error(String)
    }

    static let missingCLIError =
        "agent-bridge CLI not found. Install agent-bridge on PATH, or set AGENT_BRIDGE_BIN or agentBridgePath in settings."

    static func resolveCLI(
        settingsPath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        if let configured = settingsPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty {
            let expanded = (configured as NSString).expandingTildeInPath
            return isExecutable(expanded) ? expanded : nil
        }

        if let envOverride = environment["AGENT_BRIDGE_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envOverride.isEmpty {
            let expanded = (envOverride as NSString).expandingTildeInPath
            return isExecutable(expanded) ? expanded : nil
        }

        var searchDirs: [String] = []
        if let pathEnv = environment["PATH"] {
            searchDirs.append(contentsOf: pathEnv.split(separator: ":").map(String.init).filter { !$0.isEmpty })
        }
        searchDirs.append(contentsOf: [
            homeDirectory + "/.local/bin",
            homeDirectory + "/.volta/bin",
        ])
        searchDirs.append(contentsOf: ProcessRunner.standardBinSearchPaths)

        var seen = Set<String>()
        for dir in searchDirs where seen.insert(dir).inserted {
            let candidate = (dir as NSString).appendingPathComponent("agent-bridge")
            if isExecutable(candidate) {
                return candidate
            }
        }
        return nil
    }

    static func resolveTargetAgentPane(
        sessionID: SessionID?,
        worktreePath: String,
        sessions: [SessionGroup]
    ) -> TargetResolution {
        let candidateTabs: [Tab]
        let filterByWorktree: Bool

        if let sessionID, let session = sessions.first(where: { $0.id == sessionID }) {
            let active = session.activeTab.map { [$0] } ?? []
            candidateTabs = active + session.tabs.filter { $0.id != session.activeTabID }
            filterByWorktree = false
        } else {
            candidateTabs = sessions.flatMap { session in
                let active = session.activeTab.map { [$0] } ?? []
                return active + session.tabs.filter { $0.id != session.activeTabID }
            }
            filterByWorktree = true
        }

        var sawBusyAgent = false
        for tab in candidateTabs {
            let leaves = tab.rootPane.allLeaves()
            let orderedLeaves: [PaneLeaf]
            if let activePaneID = tab.activePaneID,
               let activeLeaf = leaves.first(where: { $0.id == activePaneID }) {
                orderedLeaves = [activeLeaf] + leaves.filter { $0.id != activePaneID }
            } else {
                orderedLeaves = leaves
            }

            for leaf in orderedLeaves {
                let orderedSurfaces: [PaneSurface]
                if let activeSurfaceID = leaf.activeSurfaceID,
                   let activeSurface = leaf.surfaces.first(where: { $0.id == activeSurfaceID }) {
                    orderedSurfaces = [activeSurface] + leaf.surfaces.filter { $0.id != activeSurfaceID }
                } else {
                    orderedSurfaces = leaf.surfaces
                }

                for surface in orderedSurfaces {
                    if filterByWorktree {
                        guard let cwd = surface.cwd,
                              cwd == worktreePath || cwd.hasPrefix(worktreePath + "/") else {
                            continue
                        }
                    }
                    guard let agent = tab.paneAgents?[surface.id.uuidString] else { continue }
                    if agent.activity == .idle {
                        return .found(surface.id)
                    }
                    sawBusyAgent = true
                }
            }
        }

        return sawBusyAgent ? .busyAgent : .noAgent
    }

    static func evaluate(result: ProcessResult, target: TargetResolution) -> Decision {
        if result.isTimedOut {
            return .error("agent-bridge pr-feedback timed out.")
        }

        switch result.exitCode {
        case 0:
            guard let feedback = try? JSONDecoder().decode(AgentBridgePRFeedback.self, from: Data(result.stdout.utf8)) else {
                return .error("Could not parse PR feedback output from agent-bridge.")
            }
            guard feedback.hasFeedback else {
                return .nothingToFix(prNumber: feedback.pr.number)
            }
            switch target {
            case .noAgent:
                return .error("No active idle agent pane found in this session.")
            case .busyAgent:
                return .error("Agent in this session is busy. Wait until it is idle before sending PR feedback.")
            case let .found(surfaceID):
                if feedback.stale {
                    return .confirmStale(
                        prompt: feedback.prompt,
                        targetSurfaceID: surfaceID,
                        prNumber: feedback.pr.number,
                        headSha: feedback.pr.headSha,
                        localHead: feedback.localHead
                    )
                }
                return .send(prompt: feedback.prompt, targetSurfaceID: surfaceID, prNumber: feedback.pr.number)
            }
        case 2:
            return .error("No open PR found for this branch.")
        case 3:
            return .error("GitHub CLI (gh) is missing or not authenticated. Run 'gh auth login' and retry.")
        default:
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .error(detail.isEmpty ? "agent-bridge pr-feedback failed (exit \(result.exitCode))." : detail)
        }
    }

    static func fetchAndEvaluate(
        worktreePath: String,
        sessionID: SessionID?,
        sessions: [SessionGroup],
        settingsPath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        runner: Runner = { executable, arguments, directory in
            await ProcessRunner.runAsync(executable: executable, arguments: arguments, in: directory, timeout: 30)
        }
    ) async -> Decision {
        guard let cliPath = resolveCLI(
            settingsPath: settingsPath,
            environment: environment,
            homeDirectory: homeDirectory,
            isExecutable: isExecutable
        ) else {
            return .error(missingCLIError)
        }

        let result = await runner(cliPath, ["pr-feedback", "--cwd", worktreePath, "--json"], worktreePath)
        let target = resolveTargetAgentPane(sessionID: sessionID, worktreePath: worktreePath, sessions: sessions)
        return evaluate(result: result, target: target)
    }
}
