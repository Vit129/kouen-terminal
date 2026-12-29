import Foundation

/// One bubble/row in a live agent transcript, as the Companion renders it. Agent-neutral so the
/// later Codex/Antigravity/Copilot parsers (P57 slice 5) can emit the same shape.
public struct TranscriptItem: Codable, Sendable, Equatable {
    public enum Role: String, Codable, Sendable { case user, assistant, tool }

    /// `<line uuid>#<part index>` — stable across re-reads, so the client can dedupe.
    public let id: String
    public let role: Role
    public let text: String
    public let toolName: String?
    public let toolTarget: String?
    /// "image" for a user-attached image block (the bytes stay on the Mac; the phone shows a chip).
    public let attachment: String?

    public init(id: String, role: Role, text: String, toolName: String? = nil, toolTarget: String? = nil, attachment: String? = nil) {
        self.attachment = attachment
        self.id = id
        self.role = role
        self.text = text
        self.toolName = toolName
        self.toolTarget = toolTarget
    }
}

/// Parses one line of a Claude Code session transcript (`~/.claude/projects/<repo>/<id>.jsonl`).
public enum ClaudeTranscriptLine {
    /// The user-visible items in one JSONL line. Drops what isn't conversation: `tool_result`
    /// plumbing, `thinking`, `isMeta` lines, and slash-command / system-reminder wrappers.
    public static func items(from line: Data) -> [TranscriptItem] {
        guard let json = historyJSONObject(line),
              json["isMeta"] as? Bool != true,
              let msg = json["message"] as? [String: Any] else { return [] }
        let lineID = (json["uuid"] as? String) ?? UUID().uuidString
        let isUser = (msg["role"] as? String)?.lowercased() == "user"

        if let content = msg["content"] as? String {
            return textItem(content, isUser: isUser, id: "\(lineID)#0").map { [$0] } ?? []
        }
        guard let parts = msg["content"] as? [[String: Any]] else { return [] }
        var result: [TranscriptItem] = []
        for (index, part) in parts.enumerated() {
            let id = "\(lineID)#\(index)"
            switch part["type"] as? String {
            case "text":
                if let item = textItem(part["text"] as? String ?? "", isUser: isUser, id: id) { result.append(item) }
            case "image":
                if isUser { result.append(TranscriptItem(id: id, role: .user, text: "", attachment: "image")) }
            case "tool_use":
                let name = part["name"] as? String ?? "Tool"
                result.append(TranscriptItem(id: id, role: .tool, text: "", toolName: name,
                                             toolTarget: toolTarget(part["input"] as? [String: Any])))
            default:
                continue
            }
        }
        return result
    }

    /// The concatenated `text` of a message — `content` as a plain string, or its `text` parts.
    /// Shared with `AgentHistoryScanner.parseClaudeTranscript` (History/search indexing).
    public static func messageText(_ msg: [String: Any]) -> String {
        if let content = msg["content"] as? String { return content }
        guard let parts = msg["content"] as? [[String: Any]] else { return "" }
        return parts.compactMap { $0["text"] as? String }.joined()
    }

    /// Current model, permission mode, and latest usage from raw JSONL lines (last one wins).
    /// Model comes from assistant `message.model`; mode from `permission-mode`; usage from `message.usage`.
    public static func meta<S: Sequence>(from lines: S) -> (model: String?, mode: String?, usage: AgentUsage?) where S.Element == Data {
        var model: String?, mode: String?, usage: AgentUsage?
        for line in lines {
            guard let json = historyJSONObject(line) else { continue }
            if json["type"] as? String == "permission-mode", let m = json["permissionMode"] as? String { mode = m }
            if let msg = json["message"] as? [String: Any] {
                if msg["role"] as? String == "assistant", let m = msg["model"] as? String, !m.hasPrefix("<") {
                    model = m
                }
                if let u = msg["usage"] as? [String: Any] {
                    var agUsage = AgentUsage()
                    agUsage.inputTokens = u["input_tokens"] as? Int
                    agUsage.outputTokens = u["output_tokens"] as? Int
                    agUsage.cacheReadTokens = u["cache_read_input_tokens"] as? Int
                    agUsage.cacheWriteTokens = u["cache_creation_input_tokens"] as? Int
                    if let details = u["output_tokens_details"] as? [String: Any] {
                        agUsage.thinkingTokens = details["thinking_tokens"] as? Int
                    }
                    usage = agUsage
                }
            }
        }
        return (model, mode, usage)
    }

    /// `[Image #4]` / `[Pasted text #2 +10 lines]`: the TUI's stand-ins for attachments, not words.
    private static let placeholder = try! NSRegularExpression(pattern: #"\[(?:Image|Pasted text|Pasted image)[^\]]*#\d+[^\]]*\]"#)

    /// Harness plumbing Claude Code writes as `user` lines — never something the person typed.
    private static let plumbingPrefixes = ["<command-", "<local-command-", "<system-reminder>", "<task-notification>", "[Request interrupted", "Caveat:",
        // The summary that starts a compacted or copied session.
        "<artifact-content-authored-by-others", "This session is being continued"]

    /// The words a person (or the agent) actually wrote: attachment placeholders removed, a leading
    /// "Transcript Metadata:" header (prompts generated by review/handoff tools) dropped, and nil for
    /// harness plumbing. Shared by the Companion feed and the History panel so both agree.
    public static func humanText(_ source: String, isUser: Bool) -> String? {
        var text = placeholder.stringByReplacingMatches(in: source, range: NSRange(source.startIndex..., in: source), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if isUser, text.hasPrefix("Transcript Metadata:"), let body = text.range(of: "\n\n") {
            text = text[body.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return nil }
        if isUser, plumbingPrefixes.contains(where: text.hasPrefix) { return nil }
        return text
    }

    private static func textItem(_ source: String, isUser: Bool, id: String) -> TranscriptItem? {
        humanText(source, isUser: isUser).map { TranscriptItem(id: id, role: isUser ? .user : .assistant, text: $0) }
    }

    private static func toolTarget(_ input: [String: Any]?) -> String? {
        guard let input else { return nil }
        for key in ["file_path", "path", "filePath", "notebook_path"] {
            if let path = input[key] as? String, !path.isEmpty { return (path as NSString).lastPathComponent }
        }
        for key in ["command", "pattern", "url", "description"] {
            if let value = input[key] as? String, !value.isEmpty { return String(value.prefix(120)) }
        }
        return nil
    }
}

/// Maps a running `claude` process to its transcript. Claude writes `~/.claude/sessions/<pid>.json`
/// (`{pid, sessionId, cwd, …}`) for each live session and rewrites it on `/clear` / `/resume`, so
/// callers re-resolve on every poll instead of caching the answer.
public enum ClaudeSessionLocator {
    /// Returns the active Claude session ID for `pid` from `~/.claude/sessions/<pid>.json`.
    public static func sessionID(
        pid: Int32,
        sessionsDir: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions")
    ) -> String? {
        guard let info = sessionMetadata(pid: pid, sessionsDir: sessionsDir) else { return nil }
        return info.sessionID
    }

    private static func sessionMetadata(
        pid: Int32,
        sessionsDir: URL
    ) -> (sessionID: String, cwd: String?)? {
        guard pid > 0,
              let data = try? Data(contentsOf: sessionsDir.appendingPathComponent("\(pid).json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionID = json["sessionId"] as? String, !sessionID.isEmpty,
              !sessionID.contains("/") else { return nil }
        return (sessionID, json["cwd"] as? String)
    }

    public static func transcriptURL(
        pid: Int32,
        sessionsDir: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions"),
        projectsDir: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
    ) -> URL? {
        guard let meta = sessionMetadata(pid: pid, sessionsDir: sessionsDir) else { return nil }
        let name = "\(meta.sessionID).jsonl"
        // Claude's project dir is the cwd with every non-alphanumeric char turned into "-"; try it
        // directly first (this runs once a second per watching phone), walk the tree only as a fallback.
        if let cwd = meta.cwd {
            let dir = String(cwd.map { $0.isLetter || $0.isNumber ? $0 : "-" })
            let direct = projectsDir.appendingPathComponent(dir).appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: direct.path) { return direct }
        }
        return AgentHistoryScanner.findFile(named: name, under: projectsDir)
    }
}
