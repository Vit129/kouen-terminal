import Foundation

/// The words the person typed in one transcript line. Search ranks these above everything else:
/// a session is "about" what was asked in it, while tool names, skill bodies and the agent's
/// long answers mention almost any word somewhere.
enum AgentHistoryUserText {
    /// One long paste must not outweigh the person's own sentences.
    static let maxPromptCharacters = 2000

    /// Claude Code writes these as ordinary user lines, without `isMeta`.
    private static let injectedPrefixes = [
        "Base directory for this skill", "This session is being continued", "Tool loaded.",
    ]

    static func prompt(from json: [String: Any], provider: AgentKind) -> String? {
        switch provider {
        case .claudeCode:
            guard json["type"] as? String == "user", json["isMeta"] as? Bool != true,
                  json["isSidechain"] as? Bool != true,
                  let message = json["message"] as? [String: Any] else { return nil }
            return clean(ClaudeTranscriptLine.messageText(message))
        case .antigravity:
            guard json["type"] as? String == "USER_INPUT", var text = json["content"] as? String else { return nil }
            if let start = text.range(of: "<USER_REQUEST>"), let end = text.range(of: "</USER_REQUEST>"),
               start.upperBound <= end.lowerBound {
                text = String(text[start.upperBound..<end.lowerBound])
            }
            return clean(text)
        case .codex:
            let payload = json["payload"] as? [String: Any]
            guard ((payload?["role"] ?? json["role"]) as? String)?.lowercased() == "user" else { return nil }
            let content = payload?["content"] ?? json["content"]
            let text = (content as? String)
                ?? (content as? [[String: Any]])?.compactMap { ($0["text"] ?? $0["input_text"]) as? String }.joined() ?? ""
            guard !AgentHistoryScanner.isCodexBoilerplatePrompt(text), !text.hasPrefix("<environment_context>") else { return nil }
            return clean(text)
        default:
            return nil
        }
    }

    private static func clean(_ text: String) -> String? {
        guard let human = ClaudeTranscriptLine.humanText(text, isUser: true),
              !injectedPrefixes.contains(where: human.hasPrefix) else { return nil }
        return String(human.prefix(maxPromptCharacters))
    }
}
