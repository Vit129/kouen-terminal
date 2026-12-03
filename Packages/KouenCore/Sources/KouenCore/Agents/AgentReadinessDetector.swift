import Foundation
import KouenIPC

/// Detects when an interactive CLI agent in a PTY surface has finished booting
/// and is ready to accept its initial user prompt.
///
/// Distinct from `AgentAttentionDetector.detectPrompt`, which matches approval/confirmation
/// dialogs (`[y/N]`, `Allow tool?`, etc.) rather than idle CLI input prompts.
///
/// Pure and thread-safe (`Sendable`).
public enum AgentReadinessDetector: Sendable {

    // MARK: - Tail Prompt Signatures

    /// Generic bare prompt glyphs used by most TUI/CLI agents (`>`, `❯`, `›`),
    /// optionally inside a box-drawing border (`│ > │` or `│ >`).
    private static let barePromptRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?m)^[ \t]*(?:│[ \t]*)?[>❯›](?:[ \t]+(?:│)?[ \t]*)?$"#)
    }()

    private static let claudePromptRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?im)(?:\bclaude\s*>|^[ \t]*(?:│[ \t]*)?[>❯](?:[ \t]+(?:Try\s+"[^"]*"|│))?[ \t]*$)"#
        )
    }()

    private static let codexPromptRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?im)(?:\bcodex\s*>|\bsend\s+a\s+message\b|^[ \t]*(?:│[ \t]*)?[›>❯](?:[ \t]+(?:│)?[ \t]*)?$)"#
        )
    }()

    private static let geminiPromptRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?im)(?:\bgemini\s*>|\btype\s+your\s+message\b|^[ \t]*(?:│[ \t]*)?[>❯✦](?:[ \t]+(?:│)?[ \t]*)?$)"#
        )
    }()

    private static let kiroPromptRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?im)(?:\bkiro\s*>|^[ \t]*\[?kiro\]?[ \t]*[>❯][ \t]*$|^[ \t]*(?:│[ \t]*)?[>❯](?:[ \t]+(?:│)?[ \t]*)?$)"#
        )
    }()

    private static let copilotPromptRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?im)(?:\bcopilot\s*>|\benter\s+a\s+prompt\b|^[ \t]*(?:│[ \t]*)?[>❯](?:[ \t]+(?:│)?[ \t]*)?$)"#
        )
    }()

    private static let antigravityPromptRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?im)(?:\b(?:agy|antigravity)\s*>|^[ \t]*(?:│[ \t]*)?[>❯](?:[ \t]+(?:│)?[ \t]*)?$)"#
        )
    }()

    private static let openClawPromptRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?im)(?:\bopenclaw\s*>|^[ \t]*(?:│[ \t]*)?[>❯](?:[ \t]+(?:│)?[ \t]*)?$)"#
        )
    }()

    private static let aiderPromptRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?im)(?:\baider\s*>|^[ \t]*>[ \t]*$)"#
        )
    }()

    private static let goosePromptRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?im)(?:\bgoose\s*>|^[ \t]*(?:O\)>|[>❯])[ \t]*$)"#
        )
    }()

    // MARK: - Public API

    /// Returns `true` when the agent is ready to accept an initial prompt.
    ///
    /// - Primary signal: daemon-side OSC 26 `activity == .idle || activity == .awaiting`.
    /// - Fallback signal: per-agent ready-prompt regex matching on the tail of `output`
    ///   (after stripping ANSI escape sequences).
    public static func isReady(activity: AgentActivity?, output: String, agentKind: AgentKind) -> Bool {
        if activity == .idle || activity == .awaiting {
            return true
        }

        // GUI-only launchers (e.g. `.cursor`) do not expose an interactive CLI prompt.
        guard AgentProviderRegistry.descriptor(for: agentKind).supportsInteractivePrompt else {
            return false
        }

        guard !output.isEmpty else { return false }

        let tail = String(output.suffix(2048))
        let clean = AgentAttentionDetector.stripAnsiSequences(from: tail)
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !clean.isEmpty else { return false }

        guard let regex = promptRegex(for: agentKind) else { return false }
        let range = NSRange(clean.startIndex..<clean.endIndex, in: clean)
        return regex.firstMatch(in: clean, options: [], range: range) != nil
    }

    private static func promptRegex(for agentKind: AgentKind) -> NSRegularExpression? {
        switch agentKind {
        case .claudeCode:
            return claudePromptRegex
        case .codex:
            return codexPromptRegex
        case .gemini:
            return geminiPromptRegex
        case .kiro:
            return kiroPromptRegex
        case .copilot:
            return copilotPromptRegex
        case .antigravity:
            return antigravityPromptRegex
        case .openClaw:
            return openClawPromptRegex
        case .aider:
            return aiderPromptRegex
        case .goose:
            return goosePromptRegex
        case .grok, .pi, .hermes, .openCode, .generic:
            return barePromptRegex
        case .cursor:
            return nil
        }
    }
}
