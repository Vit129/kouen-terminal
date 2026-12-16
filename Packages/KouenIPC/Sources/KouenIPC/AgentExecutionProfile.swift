import Foundation

/// Execution permission boundary for headless agent runs (aligned across
/// `ClaudeCodeHarness`, IPC `.ccRunStart`,
/// and MCP tools).
public enum AgentExecutionProfile: String, Codable, Sendable, CaseIterable, Equatable {
    case readonly
    case edit
}
