import Foundation

/// Per-pane agent recovery status surfaced after daemon restart or crash.
public enum AgentRecoveryState: String, Codable, Sendable, Equatable {
    case recovered
    case retryable
    case exited
    case unresolved
}

/// Persisted per-surface agent identity and recovery metadata for automatic or 1-click resume.
public struct PaneRecoveryInfo: Codable, Sendable, Equatable {
    public var agentKind: AgentKind
    public var agentSessionID: String?
    public var cwd: String
    public var preCrashActivity: AgentActivity
    public var state: AgentRecoveryState
    public var lastUpdatedAt: Date
    public var lastRespawnAttemptAt: Date?
    public var attemptCount: Int

    public init(
        agentKind: AgentKind,
        agentSessionID: String? = nil,
        cwd: String,
        preCrashActivity: AgentActivity,
        state: AgentRecoveryState = .exited,
        lastUpdatedAt: Date = Date(),
        lastRespawnAttemptAt: Date? = nil,
        attemptCount: Int = 0
    ) {
        self.agentKind = agentKind
        self.agentSessionID = agentSessionID
        self.cwd = cwd
        self.preCrashActivity = preCrashActivity
        self.state = state
        self.lastUpdatedAt = lastUpdatedAt
        self.lastRespawnAttemptAt = lastRespawnAttemptAt
        self.attemptCount = attemptCount
    }
}
