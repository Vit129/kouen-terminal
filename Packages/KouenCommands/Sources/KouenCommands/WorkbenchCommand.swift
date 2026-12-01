import Foundation

/// Intent-only workbench command vocabulary. No AppKit, no shell execution.
/// Consumers (app ex commands, CLI, MCP) execute these through existing IPC paths.
public enum WorkbenchCommand: Codable, Sendable, Equatable {
    // Navigation
    case find(query: String)
    case recent
    case copyPath(relative: Bool)
    case cd(path: String)
    case mark(name: String, path: String)
    // File preview
    case view(path: String)       // open file in sidebar viewer; fuzzy partial name accepted
    // Search / errors
    case grep(query: String)
    case errors
    // Tasks
    case make(target: String?)   // nil = default, "build", "test", "last"
    // State / board
    case board
    case attention
    case ack
    // Agents
    case agent(waiting: Bool)    // list agents; waiting=true filters to blocking-only
}
