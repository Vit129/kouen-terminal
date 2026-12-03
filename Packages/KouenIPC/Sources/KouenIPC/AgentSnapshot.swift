import Foundation

/// Identifier for the family of agent currently running in a pane. Driven by
/// `AgentDetector` (process-tree inspection) plus optional hints from CLI
/// hooks. Keep stable strings — they appear in JSON layout files and config.
public enum AgentKind: String, Codable, Sendable, CaseIterable, CodingKeyRepresentable {
    case codex
    case claudeCode = "claude-code"
    case cursor
    case grok
    case pi
    case hermes
    case openClaw = "openclaw"
    case openCode = "opencode"
    case aider
    case gemini
    case goose
    case antigravity
    case kiro
    case copilot
    case generic

    public var displayName: String {
        AgentProviderRegistry.descriptor(for: self).displayName
    }

    /// Two-letter chip shown in the sidebar (uppercase, fixed-width).
    public var chip: String {
        AgentProviderRegistry.descriptor(for: self).chip
    }

    /// Hex color (without #) used for the status dot when this agent is running.
    public var dotHex: String {
        AgentProviderRegistry.descriptor(for: self).dotHex
    }

    /// Shell command to resume a session given its session ID and session mode.
    public func resumeCommand(sessionID: String, mode: AgentSessionMode = .local) -> String {
        AgentLaunchCommands.resume(kind: self, sessionID: sessionID, mode: mode)
    }

    /// Backwards compatibility forwarder for Claude-specific call sites.
    @inlinable
    public func resumeCommand(sessionID: String, claudeMode: ClaudeSessionMode) -> String {
        resumeCommand(sessionID: sessionID, mode: claudeMode)
    }
}

public enum AgentActivity: String, Codable, Sendable {
    case idle
    case working
    case awaiting
    case errored
}

/// Best-effort fallback for when the daemon's process-tree scan can't see the
/// agent (e.g. Claude Code launches as a renamed Node binary that exec's
/// without preserving argv[0]). We infer the kind from the terminal title the
/// agent sets via OSC 0/2.
///
/// Robust to the leading "thinking" glyphs agents prepend (`✱`, `✶`, `✻`, `★`,
/// `*`, `•`, emoji, whitespace) and to single-word abbreviations the agent uses
/// for itself (`Claude` for Claude Code, `Cursor` for Cursor Agent).
public enum AgentTitleInference {
    public static func kind(from rawTitle: String) -> AgentKind? {
        guard !rawTitle.isEmpty else { return nil }
        let lower = rawTitle.lowercased()
        // Skip every leading character that isn't a letter or digit — covers
        // ASCII punctuation, unicode glyphs like ✱✶✻★, and emoji.
        guard let start = lower.firstIndex(where: { $0.isLetter || $0.isNumber }) else { return nil }
        let trimmed = String(lower[start...])

        if matches(trimmed, head: "agy") { return .antigravity }

        // Exact / prefixed match against the full displayName ("Claude Code", "Cursor Agent").
        for kind in AgentKind.allCases where kind != .generic {
            let name = kind.displayName.lowercased()
            if matches(trimmed, head: name) { return kind }
            // Some agents emit their stable raw value in titles ("claude-code").
            let raw = kind.rawValue.lowercased()
            if raw != name, matches(trimmed, head: raw) { return kind }
        }
        // First-word fallback for multi-word names (`Claude` / `Cursor`). Skip
        // single-word agents and `.generic` / `.pi` to avoid false positives
        // like "agent.swift" or "pip install" matching arbitrary content.
        for kind in AgentKind.allCases where kind != .generic && kind != .pi {
            let parts = kind.displayName.lowercased().split(separator: " ")
            guard parts.count > 1, let first = parts.first else { continue }
            if matches(trimmed, head: String(first)) { return kind }
        }
        return nil
    }

    /// True if `trimmed` is exactly `head` or `head` followed by a non-alphanumeric
    /// boundary. Prevents partial-word collisions ("claudette" matching "claude").
    private static func matches(_ trimmed: String, head: String) -> Bool {
        guard trimmed.hasPrefix(head) else { return false }
        if trimmed.count == head.count { return true }
        let next = trimmed[trimmed.index(trimmed.startIndex, offsetBy: head.count)]
        return !(next.isLetter || next.isNumber)
    }
}

public struct AgentSnapshot: Codable, Sendable, Equatable {
    public var kind: AgentKind
    public var executable: String
    public var pid: Int32
    public var activity: AgentActivity
    public var lastActivityAt: Date
    /// Set on subagent entries only — the nearest ancestor pid (in `AgentDetector`'s matched
    /// process set) that spawned this one. `nil` for a surface's primary agent.
    public var parentPID: Int32?

    public init(
        kind: AgentKind,
        executable: String,
        pid: Int32,
        activity: AgentActivity = .idle,
        lastActivityAt: Date = .now,
        parentPID: Int32? = nil
    ) {
        self.kind = kind
        self.executable = executable
        self.pid = pid
        self.activity = activity
        self.lastActivityAt = lastActivityAt
        self.parentPID = parentPID
    }
}

extension AgentSnapshot: Identifiable {
    public var id: String { "\(kind.rawValue)-\(pid)" }
}
