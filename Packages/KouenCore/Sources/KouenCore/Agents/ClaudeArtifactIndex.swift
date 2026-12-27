import Foundation

/// A claude.ai page that a Claude Code session published.
public struct ClaudeArtifact: Equatable, Sendable, Identifiable {
    public let url: URL
    public let title: String
    /// Claude's internal id, the only key a delete carries.
    let slug: String?

    public var id: URL { url }

    public init(url: URL, title: String, slug: String? = nil) {
        self.url = url
        self.title = title
        self.slug = slug
    }

    /// Transcript text is not trusted: only https pages under claude.ai's artifact paths open.
    static func validURL(_ string: String?) -> URL? {
        guard let string, let url = URL(string: string), url.scheme == "https", url.host == "claude.ai",
              ["/artifact/", "/code/artifact/"].contains(where: url.path.hasPrefix) else { return nil }
        return url
    }
}

/// Collects the artifacts of one session from its transcript lines, newest update first.
/// Pure: feed it lines in order.
struct ClaudeArtifactCollector {
    private(set) var artifacts: [ClaudeArtifact] = []
    /// Tool calls whose result is still to come: id to the slug it deletes, or nil for a publish.
    private var pending: [String: String?] = [:]

    private static let publishingTools = [
        "publish_files", "publish_version", "edit_version", "create_from_type", "declare_capabilities",
    ]
    private static let marker = Data("rtifact".utf8)

    /// Cheap test before parsing. A delete's result may not say "artifact", so also look for the
    /// ids of calls still waiting for a result.
    func isRelevant(_ data: Data) -> Bool {
        data.range(of: Self.marker) != nil || pending.keys.contains { data.range(of: Data($0.utf8)) != nil }
    }

    mutating func consume(_ line: Data) {
        guard isRelevant(line),
              let json = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        if json["type"] as? String == "frame-link" {
            record(url: json["frameUrl"], title: json["title"], slug: nil)
            return
        }
        guard let message = json["message"] as? [String: Any], let items = message["content"] as? [[String: Any]] else { return }
        for item in items {
            switch item["type"] as? String {
            case "tool_use": noteCall(item)
            case "tool_result": noteResult(item, structured: json["toolUseResult"] as? [String: Any])
            default: break
            }
        }
    }

    private mutating func noteCall(_ item: [String: Any]) {
        guard let id = item["id"] as? String, let name = item["name"] as? String else { return }
        let input = item["input"] as? [String: Any] ?? [:]
        if name == "Artifact" {
            if (input["action"] as? String ?? "publish") == "publish" { pending[id] = .some(nil) }
        } else if name.hasPrefix("mcp__"), name.contains("artifacts__") {
            if Self.publishingTools.contains(where: { name.hasSuffix("__" + $0) }) {
                pending[id] = .some(nil)
            } else if name.hasSuffix("__delete_artifact"), let slug = input["slug"] as? String {
                pending[id] = .some(slug)
            }
        }
    }

    private mutating func noteResult(_ item: [String: Any], structured: [String: Any]?) {
        guard let id = item["tool_use_id"] as? String, let call = pending.removeValue(forKey: id),
              item["is_error"] as? Bool != true else { return }
        if let deleted = call {
            artifacts.removeAll { $0.slug == deleted || $0.url.absoluteString == deleted }
            return
        }
        if let structured, record(url: structured["url"], title: structured["title"], slug: structured["artifact_id"]) { return }
        let texts = (item["content"] as? String).map { [$0] }
            ?? (item["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []
        for text in texts {
            guard let result = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { continue }
            if record(url: result["url"], title: result["title"], slug: result["slug"]) { return }
        }
    }

    @discardableResult
    private mutating func record(url: Any?, title: Any?, slug: Any?) -> Bool {
        guard let url = ClaudeArtifact.validURL(url as? String) else { return false }
        let known = artifacts.first { $0.url == url }
        let name = (title as? String).flatMap { $0.isEmpty ? nil : $0 } ?? known?.title ?? "Untitled artifact"
        artifacts.removeAll { $0.url == url }
        artifacts.insert(ClaudeArtifact(url: url, title: name, slug: slug as? String ?? known?.slug), at: 0)
        return true
    }
}

/// Reads a session's artifacts from disk. A transcript can pass 100 MB and only grows, so each
/// call reads just the bytes added since the last one.
public actor ClaudeArtifactIndex {
    public static let shared = ClaudeArtifactIndex()

    private struct Entry {
        var offset: UInt64 = 0
        var collector = ClaudeArtifactCollector()
    }
    private var entries: [String: Entry] = [:]
    private let chunkSize: Int

    public init(chunkSize: Int = 4_000_000) { self.chunkSize = chunkSize }

    public func artifacts(inTranscript url: URL) -> [ClaudeArtifact] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        var entry = entries[url.path] ?? Entry()
        guard let size = try? handle.seekToEnd() else { return entry.collector.artifacts }
        if size < entry.offset { entry = Entry() } // rewritten file: start over
        guard (try? handle.seek(toOffset: entry.offset)) != nil else { return entry.collector.artifacts }

        var rest = Data()
        while let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty {
            rest.append(chunk)
            // The last line may still be being written, so stop at the last line break.
            guard let end = rest.lastIndex(of: UInt8(ascii: "\n")) else { continue }
            let block = rest[...end]
            if entry.collector.isRelevant(block) {
                for line in block.split(separator: UInt8(ascii: "\n")) { entry.collector.consume(Data(line)) }
            }
            entry.offset += UInt64(block.count)
            rest = Data(rest[(end + 1)...])
        }
        entries[url.path] = entry
        return entry.collector.artifacts
    }
}
