import Foundation
import KouenIPC

/// Names a session by the first thing the user asked its agent.
public enum AgentTaskTitle {
    /// Same read budget as `ClaudeTranscriptHead` so startup title lookups stay bounded.
    private static let maxHeadBytes = 512_000
    private static let maxHeadLines = 100
    /// Caps directory scanning to match `AutomationSessionPlan.claudeTranscriptExists`.
    private static let maxProjectFolderScan = 500

    private static let systemReminderBlock = try! NSRegularExpression(
        pattern: #"<system-reminder(?:\s[^>]*)?>[\s\S]*?</system-reminder>"#,
        options: [.caseInsensitive]
    )
    private static let pastedContentTag = try! NSRegularExpression(
        pattern: #"</?pasted_content(?:\s[^>]*)?>"#,
        options: [.caseInsensitive]
    )

    private static let slashCommand = try! NSRegularExpression(
        pattern: #"<command-name>\s*(\S+?)\s*</command-name>[\s\S]*?<command-args>\s*([\s\S]*?)\s*</command-args>"#
    )
    /// Some clients put this line in front of what the user typed.
    private static let clientTimestampPrefix = "Current time when this message was sent:"

    /// One readable line from a raw first prompt, or nil when nothing human is left.
    public static func clean(_ rawPrompt: String, maxLength: Int = 60) -> String? {
        guard maxLength >= 2 else { return nil }
        // Strip wrapper tags before `humanText`, because `humanText` drops any string starting with
        // `<system-reminder>` and would discard real text that follows a reminder block.
        let unwrapped = expandSlashCommand(stripWrappers(rawPrompt))
        guard let human = ClaudeTranscriptLine.humanText(unwrapped, isUser: true) else { return nil }
        for rawLine in human.components(separatedBy: .newlines) where !rawLine.hasPrefix(clientTimestampPrefix) {
            let stripped = stripLeadingMarkdownMarks(rawLine)
            let collapsed = stripped
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            if !collapsed.isEmpty {
                return truncate(collapsed, maxLength: maxLength)
            }
        }
        return nil
    }

    /// Reads the agent's local transcript. Does file I/O: never call it on the main thread.
    public static func load(
        kind: AgentKind,
        sessionID: String,
        cwd: String?,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let sid = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty, !sid.contains("/"), !sid.contains("..") else { return nil }
        switch kind {
        case .claudeCode:
            guard let url = claudeTranscriptURL(sessionID: sid, cwd: cwd, home: home) else { return nil }
            return firstClaudeTitle(at: url)
        case .antigravity:
            guard let url = antigravityTranscriptURL(sessionID: sid, home: home) else { return nil }
            return firstAntigravityTitle(at: url)
        default:
            return nil
        }
    }

    /// A command with arguments is a task ("/watch <url>"); a bare one such as /clear is not, so its
    /// markup stays and `humanText` drops it.
    private static func expandSlashCommand(_ source: String) -> String {
        guard let match = slashCommand.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let name = Range(match.range(at: 1), in: source),
              let args = Range(match.range(at: 2), in: source),
              !args.isEmpty else { return source }
        return "\(source[name]) \(source[args])"
    }

    private static func stripWrappers(_ source: String) -> String {
        // Replace reminder blocks with a space so adjacent words do not merge across a removed block.
        var text = systemReminderBlock.stringByReplacingMatches(
            in: source,
            range: NSRange(source.startIndex..., in: source),
            withTemplate: " "
        )
        text = pastedContentTag.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: ""
        )
        return text
    }

    private static func stripLeadingMarkdownMarks(_ line: String) -> String {
        var s = line[...]
        while true {
            while let first = s.first, first.isWhitespace { s = s.dropFirst() }
            var rest = s
            while let first = rest.first, first == "#" || first == ">" || first == "-" || first == "*" {
                rest = rest.dropFirst()
            }
            // Require trailing whitespace or end-of-line so prose like "**bold**" or "--flag" stays intact.
            guard rest.startIndex > s.startIndex, rest.isEmpty || rest.first?.isWhitespace == true else {
                break
            }
            s = rest
        }
        return String(s)
    }

    private static func truncate(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        let limit = maxLength - 1
        let prefix = text.prefix(limit)
        if let space = prefix.lastIndex(of: " "),
           prefix.distance(from: prefix.startIndex, to: space) * 2 >= limit {
            return String(prefix[..<space]) + "…"
        }
        return String(prefix) + "…"
    }

    private static func readHeadData(from url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: maxHeadBytes)
    }

    /// The transcript of a Claude or agy session, nil when there is none on this Mac.
    static func transcriptURL(
        kind: AgentKind, sessionID: String, cwd: String?, home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        switch kind {
        case .claudeCode: claudeTranscriptURL(sessionID: sessionID, cwd: cwd, home: home)
        case .antigravity: antigravityTranscriptURL(sessionID: sessionID, home: home)
        default: nil
        }
    }

    private static func claudeTranscriptURL(sessionID: String, cwd: String?, home: URL) -> URL? {
        let fm = FileManager.default
        let projectsDir = home.appendingPathComponent(".claude/projects", isDirectory: true)
        let fileName = "\(sessionID).jsonl"
        if let cwd, !cwd.isEmpty {
            let dir = String(cwd.map { $0.isLetter || $0.isNumber ? $0 : "-" })
            let direct = projectsDir.appendingPathComponent(dir, isDirectory: true).appendingPathComponent(fileName)
            if fm.fileExists(atPath: direct.path) { return direct }
        }
        // `AutomationSessionPlan.claudeTranscriptExists` returns only Bool; scan directly to get the URL.
        guard let folders = try? fm.contentsOfDirectory(
            at: projectsDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        for folder in folders.prefix(maxProjectFolderScan) {
            let candidate = folder.appendingPathComponent(fileName)
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private static func firstClaudeTitle(at url: URL) -> String? {
        guard let data = readHeadData(from: url) else { return nil }
        for line in data.split(separator: UInt8(ascii: "\n")).prefix(maxHeadLines) {
            guard let json = historyJSONObject(Data(line)),
                  json["isMeta"] as? Bool != true,
                  let message = json["message"] as? [String: Any],
                  (message["role"] as? String)?.lowercased() == "user" else { continue }
            if let title = clean(ClaudeTranscriptLine.messageText(message)) {
                return title
            }
        }
        return nil
    }

    private static func antigravityTranscriptURL(sessionID: String, home: URL) -> URL? {
        let fm = FileManager.default
        for base in [".gemini/antigravity-cli/brain", ".gemini/antigravity/brain"] {
            let sessionDir = home.appendingPathComponent(base, isDirectory: true)
                .appendingPathComponent(sessionID, isDirectory: true)
            for relative in [".system_generated/logs/transcript.jsonl", "transcript.jsonl"] {
                let candidate = sessionDir.appendingPathComponent(relative)
                if fm.fileExists(atPath: candidate.path) { return candidate }
            }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: sessionDir.path, isDirectory: &isDir), isDir.boolValue,
               let found = AgentHistoryScanner.findFile(named: "transcript.jsonl", under: sessionDir) {
                return found
            }
        }
        return nil
    }

    private static func firstAntigravityTitle(at url: URL) -> String? {
        guard let data = readHeadData(from: url) else { return nil }
        for line in data.split(separator: UInt8(ascii: "\n")).prefix(maxHeadLines) {
            if let item = AntigravityTranscriptLine.items(from: Data(line)).first(where: { $0.role == .user }),
               let title = clean(item.text) {
                return title
            }
        }
        return nil
    }
}
