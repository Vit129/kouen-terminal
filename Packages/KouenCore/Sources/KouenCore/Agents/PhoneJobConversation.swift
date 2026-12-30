import Foundation
import KouenIPC

/// What a phone job said and which files it changed, read from its local transcript.
public struct PhoneJobConversation: Equatable, Sendable {
    public var items: [TranscriptItem] = []
    /// Full paths, the last changed first.
    public var changedFiles: [String] = []
    /// True when only the end of a long transcript was read.
    public var isPartial = false

    /// shortcut: only the end is read, so `changedFiles` can miss early files of a long job; index them when that is noticed.
    public static let maxBytes = 4 * 1024 * 1024

    /// Changes when the transcript does, so a reader can skip the parsing.
    public struct Version: Equatable, Sendable {
        let size: UInt64
        let modified: Date
    }

    public static func url(of job: PhoneJob) -> URL? {
        AgentTaskTitle.transcriptURL(kind: job.agent, sessionID: job.id, cwd: job.projectPath)
    }

    public static func version(of url: URL) -> Version? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = values[.size] as? UInt64, let modified = values[.modificationDate] as? Date else { return nil }
        return Version(size: size, modified: modified)
    }

    /// Does file I/O: never call it on the main thread. nil when the transcript cannot be read.
    public static func read(_ url: URL, agent: AgentKind, maxBytes: Int = Self.maxBytes) -> PhoneJobConversation? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil, var data = try? handle.readToEnd() ?? Data() else { return nil }
        if start > 0 {
            // The first line is cut in the middle.
            data = data.firstIndex(of: UInt8(ascii: "\n")).map { Data(data[data.index(after: $0)...]) } ?? Data()
        }
        return parse(data.split(separator: UInt8(ascii: "\n")).map { Data($0) }, agent: agent, isPartial: start > 0)
    }

    static func parse(_ lines: [Data], agent: AgentKind, isPartial: Bool = false) -> PhoneJobConversation {
        var result = PhoneJobConversation(isPartial: isPartial)
        for line in lines {
            result.items += agent == .antigravity ? AntigravityTranscriptLine.items(from: line) : ClaudeTranscriptLine.items(from: line)
            for path in changedFiles(in: line, agent: agent) {
                result.changedFiles.removeAll { $0 == path }
                result.changedFiles.insert(path, at: 0)
            }
        }
        return result
    }

    private static func changedFiles(in line: Data, agent: AgentKind) -> [String] {
        guard let json = historyJSONObject(line) else { return [] }
        let calls: [(name: String, input: [String: Any])]
        if agent == .antigravity {
            calls = (json["tool_calls"] as? [[String: Any]] ?? []).map { ($0["name"] as? String ?? "", $0["args"] as? [String: Any] ?? [:]) }
        } else {
            let parts = (json["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            calls = parts.filter { $0["type"] as? String == "tool_use" }
                .map { ($0["name"] as? String ?? "", $0["input"] as? [String: Any] ?? [:]) }
        }
        return calls.filter { writers.contains($0.name) }.compactMap { call in
            ["file_path", "notebook_path", "Path"].lazy
                .compactMap { call.input[$0] as? String }
                // agy writes each argument as JSON text, quotes included.
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\" \n")) }
                .first { $0.hasPrefix("/") }
        }
    }

    private static let writers: Set<String> = [
        "Edit", "Write", "MultiEdit", "NotebookEdit", // Claude
        "edit_file", "write_file", // agy
    ]
}
