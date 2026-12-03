import Foundation
import KouenIPC

/// Pure policy for classifying and throttling per-pane agent auto-recovery on daemon restart.
public enum AgentRecoveryPolicy: Sendable {
    public static let respawnThrottleSeconds: TimeInterval = 30
    public static let maxAutoAttempts = 2

    public struct RestoreDecision: Sendable, Equatable {
        public let state: AgentRecoveryState
        public let resumeCommand: String?

        public init(state: AgentRecoveryState, resumeCommand: String?) {
            self.state = state
            self.resumeCommand = resumeCommand
        }
    }

    public static func supportsResume(kind: AgentKind) -> Bool {
        guard let cfg = AgentLaunchCommands.configs[kind] else { return false }
        return cfg.resumeStyle != .none
    }

    public static func canAutoResume(_ info: PaneRecoveryInfo, now: Date = Date()) -> Bool {
        guard info.preCrashActivity == .working
                || info.preCrashActivity == .awaiting
                || info.preCrashActivity == .idle else {
            return false
        }
        guard info.attemptCount < maxAutoAttempts else {
            return false
        }
        if let last = info.lastRespawnAttemptAt, now.timeIntervalSince(last) < respawnThrottleSeconds {
            return false
        }
        return true
    }

    public static func classifyOnRestore(
        info: PaneRecoveryInfo,
        isAlreadyLive: Bool,
        liveSessionIDs: Set<String> = [],
        mode: AgentSessionMode = .local,
        now: Date = Date()
    ) -> RestoreDecision {
        if isAlreadyLive {
            return RestoreDecision(state: .recovered, resumeCommand: nil)
        }
        let sid = info.agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !sid.isEmpty, liveSessionIDs.contains(sid) {
            return RestoreDecision(state: .recovered, resumeCommand: nil)
        }
        guard supportsResume(kind: info.agentKind), !sid.isEmpty else {
            if info.preCrashActivity == .idle {
                return RestoreDecision(state: .exited, resumeCommand: nil)
            }
            return RestoreDecision(state: .unresolved, resumeCommand: nil)
        }
        guard canAutoResume(info, now: now) else {
            return RestoreDecision(state: .retryable, resumeCommand: nil)
        }
        let cmd = AgentLaunchCommands.resume(kind: info.agentKind, sessionID: sid, mode: mode)
        return RestoreDecision(state: .recovered, resumeCommand: cmd)
    }

    /// Explicit 1-click retry ignores the auto-attempt cap and idle guard as long as a resume command can be built.
    public static func manualRetryCommand(
        info: PaneRecoveryInfo,
        mode: AgentSessionMode = .local
    ) -> String? {
        let sid = info.agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard supportsResume(kind: info.agentKind), !sid.isEmpty else { return nil }
        return AgentLaunchCommands.resume(kind: info.agentKind, sessionID: sid, mode: mode)
    }
}
