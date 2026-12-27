import Foundation

/// Where a Claude session was started. Never changes: continuing it somewhere else keeps the origin.
public enum ClaudeSessionOrigin: String, Codable, Sendable {
    /// Claude mobile and claude.ai/code both reach this Mac through `claude rc`; the transcript
    /// does not tell them apart.
    case mobileWeb = "Mobile/Web"
    case desktop = "Desktop"
    case kouen = "Kouen"

    public var isExternal: Bool { self != .kouen }

    /// Origin proven by a transcript's first `entrypoint`. `cli` and the SDK ones prove nothing:
    /// a finished session does not say which terminal it ran in.
    static func external(entrypoint: String?) -> ClaudeSessionOrigin? {
        switch entrypoint {
        case "remote-control": return .mobileWeb
        case "claude-desktop": return .desktop
        default: return nil
        }
    }
}

/// What the first lines of a transcript say about the session.
struct ClaudeTranscriptHead: Equatable, Sendable {
    var entrypoint: String?
    var cwd: String?
    var startedAt: Date?
    var title: String?

    /// Real transcripts carry all of this within 64 KB; the rest is headroom for a long first prompt.
    private static let maxBytes = 512_000
    private static let maxLines = 100

    static func read(_ url: URL) -> ClaudeTranscriptHead? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes) else { return nil }
        return parse(data)
    }

    static func parse(_ data: Data) -> ClaudeTranscriptHead {
        var head = ClaudeTranscriptHead()
        for line in data.split(separator: UInt8(ascii: "\n")).prefix(maxLines) {
            guard let json = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            head.entrypoint = head.entrypoint ?? json["entrypoint"] as? String
            head.cwd = head.cwd ?? json["cwd"] as? String
            head.startedAt = head.startedAt ?? (json["timestamp"] as? String).flatMap(date)
            if head.title == nil, json["isMeta"] as? Bool != true,
               let message = json["message"] as? [String: Any], message["role"] as? String == "user" {
                head.title = ClaudeTranscriptLine.humanText(ClaudeTranscriptLine.messageText(message), isUser: true)?
                    .components(separatedBy: .newlines).first.map { String($0.prefix(120)) }
            }
            if head.entrypoint != nil, head.cwd != nil, head.startedAt != nil, head.title != nil { break }
        }
        return head
    }

    private static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }
}
