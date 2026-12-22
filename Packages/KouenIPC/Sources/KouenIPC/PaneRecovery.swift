import Foundation

/// Per-pane agent recovery status surfaced after daemon restart or crash.
public enum AgentRecoveryState: String, Codable, Sendable, Equatable {
    /// Resume command queued/typed; awaiting live-process verification.
    case resuming
    case recovered
    case retryable
    /// Saved session confirmed missing on disk or rejected by the CLI. Offers Start Fresh / Dismiss.
    case expired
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
    /// False once the user exited the agent back to the shell (never auto-resume).
    public var wasAgentActive: Bool
    public var failureReason: String?
    public var agentPIDAtSave: Int32?
    public var shellPIDAtSave: Int32?
    /// Command to run again when there is no session ID to resume (`claude rc`, a fresh `agy`).
    public var relaunchCommand: String?

    public init(
        agentKind: AgentKind,
        agentSessionID: String? = nil,
        cwd: String,
        preCrashActivity: AgentActivity,
        state: AgentRecoveryState = .exited,
        lastUpdatedAt: Date = Date(),
        lastRespawnAttemptAt: Date? = nil,
        attemptCount: Int = 0,
        wasAgentActive: Bool = true,
        failureReason: String? = nil,
        agentPIDAtSave: Int32? = nil,
        shellPIDAtSave: Int32? = nil,
        relaunchCommand: String? = nil
    ) {
        self.agentKind = agentKind
        self.agentSessionID = agentSessionID
        self.cwd = cwd
        self.preCrashActivity = preCrashActivity
        self.state = state
        self.lastUpdatedAt = lastUpdatedAt
        self.lastRespawnAttemptAt = lastRespawnAttemptAt
        self.attemptCount = attemptCount
        self.wasAgentActive = wasAgentActive
        self.failureReason = failureReason
        self.agentPIDAtSave = agentPIDAtSave
        self.shellPIDAtSave = shellPIDAtSave
        self.relaunchCommand = relaunchCommand
    }

    private enum CodingKeys: String, CodingKey {
        case agentKind, agentSessionID, cwd, preCrashActivity, state, lastUpdatedAt
        case lastRespawnAttemptAt, attemptCount, wasAgentActive, failureReason
        case agentPIDAtSave, shellPIDAtSave, relaunchCommand
    }

    /// Backward-compatible: v20 `layout.json` records lack the new keys.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agentKind = try c.decode(AgentKind.self, forKey: .agentKind)
        agentSessionID = try c.decodeIfPresent(String.self, forKey: .agentSessionID)
        cwd = try c.decode(String.self, forKey: .cwd)
        preCrashActivity = try c.decode(AgentActivity.self, forKey: .preCrashActivity)
        state = try c.decode(AgentRecoveryState.self, forKey: .state)
        lastUpdatedAt = try c.decode(Date.self, forKey: .lastUpdatedAt)
        lastRespawnAttemptAt = try c.decodeIfPresent(Date.self, forKey: .lastRespawnAttemptAt)
        attemptCount = try c.decodeIfPresent(Int.self, forKey: .attemptCount) ?? 0
        wasAgentActive = try c.decodeIfPresent(Bool.self, forKey: .wasAgentActive) ?? (state != .exited)
        failureReason = try c.decodeIfPresent(String.self, forKey: .failureReason)
        agentPIDAtSave = try c.decodeIfPresent(Int32.self, forKey: .agentPIDAtSave)
        shellPIDAtSave = try c.decodeIfPresent(Int32.self, forKey: .shellPIDAtSave)
        relaunchCommand = try c.decodeIfPresent(String.self, forKey: .relaunchCommand)
    }
}
