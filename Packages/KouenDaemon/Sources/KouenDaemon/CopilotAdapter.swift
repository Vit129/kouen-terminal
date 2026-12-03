import Foundation
import KouenCore

/// GitHub Copilot CLI implementation of `HeadlessCLIAdapter`.
///
/// Drives `copilot -p <prompt> --output-format json --allow-all-tools` in headless mode.
/// Verified against a real local install — captured JSONL shape:
/// ```
/// {"type":"assistant.message_delta","data":{"messageId":"...","deltaContent":"hi"}}
/// {"type":"assistant.message","data":{"messageId":"...","content":"hi","toolRequests":[]}}
/// {"type":"result","sessionId":"d6fd...","exitCode":0,"usage":{...}}
/// ```
/// `assistant.message_delta` is an incremental chunk (like `AgyAdapter`'s `text_delta`) —
/// ignored in favor of `assistant.message`, which carries each turn's complete `content`.
/// `result` carries no text field at all, only `exitCode`/`sessionId`/`usage` — `isError`
/// comes from `exitCode != 0` (a precise signal Copilot itself reports, unlike Codex's
/// `turn.completed`), and `resultText` falls back to the engine's own last-`.assistantText`
/// tracking (`ClaudeCodeHarness.finish(id:exitCode:)`), same shape as `CodexAdapter`.
///
/// Unlike Codex/Agy, `--session-id <uuid>` DOES let the caller set the id for a *new* session
/// (confirmed: `--session-id <id> Resume an existing session or task by ID, or set the UUID
/// for a new session`) — so `id`/`resumeSessionID` map onto it exactly the way Claude's
/// `--session-id`/`--resume` do; no "CLI assigns its own id" workaround needed here. No
/// cost-in-USD is exposed (only `usage.premiumRequests`), so `totalCostUSD` stays nil.
public struct CopilotAdapter: HeadlessCLIAdapter {
    public let agentKind: AgentKind = .copilot
    public let binaryName: String = "copilot"
    /// GitHub's official install is `npm install -g @github/copilot` (a plain `copilot` on
    /// PATH, first two fallbacks below). The third is where `gh copilot` itself downloads a
    /// private copy when only the `gh` CLI extension is installed — real path confirmed on a
    /// local machine, not officially documented as stable, kept as a last-resort fallback.
    public let candidateBinaryPaths: [String] = [
        "~/.local/bin/copilot",
        "/opt/homebrew/bin/copilot",
        "~/.local/share/gh/copilot/copilot",
    ]

    public init() {}

    public func probeCommand(shellPath: String) -> String {
        shellPath.hasSuffix("zsh") ? "whence -p copilot" : "type -P copilot"
    }

    /// Uses `--allow-tool` / `--deny-tool` rules (verified against `copilot 1.0.119`
    /// `copilot help permissions`) to enforce `.readonly` vs `.edit` in non-interactive `-p` mode
    /// where deny rules take precedence over allow rules.
    public func buildArguments(
        id: UUID, prompt: String, profile: ClaudeCodeHarness.Profile,
        model: String?, effort: String?, resumeSessionID: UUID?
    ) -> [String] {
        var args = ["-p", prompt, "--output-format", "json", "--no-color"]
        switch profile {
        case .readonly:
            args += [
                "--allow-tool", "read",
                "--allow-tool", "url",
                "--deny-tool", "write",
                "--deny-tool", "shell",
            ]
        case .edit:
            args += [
                "--allow-tool", "read",
                "--allow-tool", "write",
                "--allow-tool", "shell(git status:*)",
                "--allow-tool", "shell(git diff:*)",
                "--allow-tool", "shell(git log:*)",
                "--deny-tool", "shell(rm:*)",
                "--deny-tool", "shell(sudo:*)",
                "--deny-tool", "shell(git push:*)",
            ]
        }
        args += ["--session-id", (resumeSessionID ?? id).uuidString]
        if let model { args += ["--model", model] }
        return args
    }

    private struct AssistantMessageLine: Decodable {
        struct Data: Decodable { var content: String? }
        var type: String
        var data: Data
    }

    private struct ResultLine: Decodable {
        var type: String
        var exitCode: Int
        var sessionId: String?
    }

    public func parseLine(_ lineData: Data) -> [HeadlessRunEvent] {
        if let line = try? JSONDecoder().decode(AssistantMessageLine.self, from: lineData),
           line.type == "assistant.message", let content = line.data.content
        {
            return [.assistantText(content)]
        }
        if let line = try? JSONDecoder().decode(ResultLine.self, from: lineData), line.type == "result" {
            var events: [HeadlessRunEvent] = [.result(text: nil, costUSD: nil, isError: line.exitCode != 0)]
            if let sid = line.sessionId, !sid.isEmpty {
                events.append(.sessionID(sid))
            }
            return events
        }
        return []
    }
}
