import Foundation
import KouenIPC

/// Pure policy for classifying and throttling per-pane agent auto-recovery on daemon restart.
public enum AgentRecoveryPolicy: Sendable {
    public static let respawnThrottleSeconds: TimeInterval = 30
    public static let maxAutoAttempts = 2

    public struct RestoreDecision: Sendable, Equatable {
        public let state: AgentRecoveryState
        public let resumeCommand: String?
        public let failureReason: String?

        public init(state: AgentRecoveryState, resumeCommand: String?, failureReason: String? = nil) {
            self.state = state
            self.resumeCommand = resumeCommand
            self.failureReason = failureReason
        }
    }

    public enum RuntimeFailureKind: Sendable, Equatable {
        case sessionExpired(reason: String)
        case transientFailure(reason: String)
    }

    /// Classifies a failed post-resume launch from the CLI's output tail / exit code.
    public static func classifyRuntimeResumeFailure(outputTail: String, exitCode: Int32?, kind: AgentKind) -> RuntimeFailureKind {
        let patterns = [
            "no conversation found", "session not found", "conversation .{0,80}not found",
            "rollout .{0,120}not found", "invalid session", "session (has )?expired",
            "no session found", "could not find (a )?(session|conversation)"
        ]
        let lower = outputTail.lowercased()
        for p in patterns where lower.range(of: p, options: .regularExpression) != nil {
            return .sessionExpired(reason: "CLI reported session not found\(exitCode.map { " (exit \($0))" } ?? "")")
        }
        if exitCode == 127 { return .transientFailure(reason: "Agent binary not found (exit 127)") }
        return .transientFailure(reason: "Resume failed\(exitCode.map { " (exit \($0))" } ?? "")")
    }

    /// Command that starts a brand-new agent session (used by Start Fresh).
    public static func freshLaunchCommand(info: PaneRecoveryInfo, mode: AgentSessionMode = .local) -> String? {
        guard info.agentKind != .generic else { return nil }
        return AgentLaunchCommands.launch(kind: info.agentKind, mode: mode, cwd: info.cwd)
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
        sessionExistence: AgentSessionExistence = .unknown,
        now: Date = Date()
    ) -> RestoreDecision {
        if isAlreadyLive {
            return RestoreDecision(state: .recovered, resumeCommand: nil)
        }
        let sid = info.agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !sid.isEmpty, liveSessionIDs.contains(sid) {
            return RestoreDecision(state: .recovered, resumeCommand: nil)
        }
        if !info.wasAgentActive {
            return RestoreDecision(state: .exited, resumeCommand: nil)
        }
        // A working agy had a conversation we could not identify: leave it unresolved rather
        // than hide the loss behind a blank session.
        if sid.isEmpty, let relaunch = info.relaunchCommand,
           info.agentKind == .claudeCode || info.preCrashActivity == .idle {
            guard canAutoResume(info, now: now) else {
                return RestoreDecision(state: .retryable, resumeCommand: nil)
            }
            return RestoreDecision(state: .resuming, resumeCommand: relaunch)
        }
        guard supportsResume(kind: info.agentKind), !sid.isEmpty else {
            if info.preCrashActivity == .idle {
                return RestoreDecision(state: .exited, resumeCommand: nil)
            }
            return RestoreDecision(state: .unresolved, resumeCommand: nil)
        }
        if case let .missing(reason) = sessionExistence {
            return RestoreDecision(state: .expired, resumeCommand: nil, failureReason: reason)
        }
        guard canAutoResume(info, now: now) else {
            return RestoreDecision(state: .retryable, resumeCommand: nil)
        }
        let cmd = AgentLaunchCommands.resume(kind: info.agentKind, sessionID: sid, mode: mode)
        return RestoreDecision(state: .resuming, resumeCommand: cmd)
    }

    /// Explicit 1-click retry ignores the auto-attempt cap and idle guard as long as a resume command can be built.
    public static func manualRetryCommand(
        info: PaneRecoveryInfo,
        mode: AgentSessionMode = .local
    ) -> String? {
        let sid = info.agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard info.state != .expired else { return nil }
        if sid.isEmpty, let relaunch = info.relaunchCommand { return relaunch }
        guard supportsResume(kind: info.agentKind), !sid.isEmpty else { return nil }
        return AgentLaunchCommands.resume(kind: info.agentKind, sessionID: sid, mode: mode)
    }
}
