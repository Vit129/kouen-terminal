import Foundation

/// The wire shape for an Automation (P41: `kouenAutomation*` MCP tools). Mirrors
/// `KouenCore`'s `KouenAutomation` — same separation `TaskSummary` uses for `KouenTask`.
public struct AutomationSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let repoPath: String
    public let workspaceID: UUID?
    public let agent: String
    public let prompt: String
    public let intervalMinutes: Int
    public let enabled: Bool
    public let lastRunAt: Date?
    public let lastRunStatus: String?
    public let nextRunAt: Date?
    public let createdAt: Date
    public let updatedAt: Date
    public let workspaceMode: String?
    public let baseBranch: String?
    public let schedule: AutomationSchedule?
    public let precheckCommand: String?
    public let precheckTimeoutSeconds: Int?
    public let model: String?
    public let effort: String?
    public let graceSeconds: Int?
    public let sessionMode: String?
    public let lastSessionID: String?

    public init(
        id: UUID, repoPath: String, workspaceID: UUID?, agent: String, prompt: String,
        intervalMinutes: Int, enabled: Bool, lastRunAt: Date?, lastRunStatus: String?,
        nextRunAt: Date?, createdAt: Date, updatedAt: Date,
        workspaceMode: String? = nil, baseBranch: String? = nil,
        schedule: AutomationSchedule? = nil,
        precheckCommand: String? = nil,
        precheckTimeoutSeconds: Int? = nil,
        model: String? = nil,
        effort: String? = nil,
        graceSeconds: Int? = nil,
        sessionMode: String? = nil,
        lastSessionID: String? = nil
    ) {
        self.id = id
        self.repoPath = repoPath
        self.workspaceID = workspaceID
        self.agent = agent
        self.prompt = prompt
        self.intervalMinutes = intervalMinutes
        self.enabled = enabled
        self.lastRunAt = lastRunAt
        self.lastRunStatus = lastRunStatus
        self.nextRunAt = nextRunAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.workspaceMode = workspaceMode
        self.baseBranch = baseBranch
        self.schedule = schedule
        self.precheckCommand = precheckCommand
        self.precheckTimeoutSeconds = precheckTimeoutSeconds
        self.model = model
        self.effort = effort
        self.graceSeconds = graceSeconds
        self.sessionMode = sessionMode
        self.lastSessionID = lastSessionID
    }
}
