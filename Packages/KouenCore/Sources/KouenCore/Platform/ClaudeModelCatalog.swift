import Foundation
import KouenIPC

/// Claude Code's model list for the signed-in account, asked from the CLI itself with the
/// `list_models` control request (no prompt is sent, so it costs no tokens). A Claude Code update or
/// an account change reaches Kouen's pickers without a Kouen release.
public enum ClaudeModelCatalog {
    /// Used when `claude` can't be asked: aliases always resolve to the newest model of a family.
    public static let fallback = [["fable", "Fable"], ["opus", "Opus"], ["sonnet", "Sonnet"], ["haiku", "Haiku"]]

    private static let lock = NSLock()
    /// Held across the subprocess so concurrent first calls share one run; only `current` takes it.
    private static let modelsLock = NSLock()
    nonisolated(unsafe) private static var cached: (binary: String, models: [[String]], at: Date)?
    nonisolated(unsafe) private static var cachedEfforts: (binary: String, efforts: [String])?

    private struct Reply: Decodable {
        struct Response: Decodable { let subtype: String; let response: Body? }
        struct Body: Decodable { let models: [Model]? }
        struct Model: Decodable { let value: String; let displayName: String }
        let type: String
        let response: Response
    }

    /// (value for `--model`, display name) from stream-json output, in the CLI's order. `default` is
    /// dropped (the pickers have their own), as are values unsafe to type into a shell.
    public static func parse(_ output: String) -> [[String]] {
        for line in output.split(separator: "\n") {
            guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(line.utf8)),
                  reply.type == "control_response", let models = reply.response.response?.models
            else { continue }
            return models
                .filter { $0.value != "default" && AutomationOptions.isValidModel($0.value) }
                .map { [$0.value, $0.displayName] }
        }
        return []
    }

    /// The account's models, cached per binary path for `AgyModelCatalog.ttl`; `force` asks again.
    /// Blocks while `claude` runs: call off the main thread. Nil when it can't be asked.
    public static func current(force: Bool = false, resolveExecutable: (String) -> String? = AgyModelCatalog.defaultResolve) -> [[String]]? {
        guard let link = resolveExecutable("claude") else { return nil }
        let binary = URL(fileURLWithPath: link).resolvingSymlinksInPath().path
        modelsLock.lock(); defer { modelsLock.unlock() }
        if !force, let cached, cached.binary == binary, Date().timeIntervalSince(cached.at) < AgyModelCatalog.ttl {
            return cached.models
        }
        let models = load(executable: binary)
        guard !models.isEmpty else { return cached?.binary == binary ? cached?.models : nil }
        cached = (binary, models, Date())
        return models
    }

    private static func load(executable: String) -> [[String]] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        // No setting sources and no MCP: the user's hooks and servers must not start for a list.
        process.arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                             "--strict-mcp-config", "--setting-sources", "", "--no-session-persistence"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let input = Pipe()
        process.standardInput = input
        // Far below the pipe buffer, so writing before launch cannot block.
        let request = #"{"type":"control_request","request_id":"models","request":{"subtype":"list_models"}}"# + "\n"
        do {
            try input.fileHandleForWriting.write(contentsOf: Data(request.utf8))
            try input.fileHandleForWriting.close()
        } catch {
            return []
        }
        let result = ProcessRunner.run(process: process, timeout: 15)
        return result.isTimedOut ? [] : parse(result.stdout)
    }

    /// Levels from the `--effort <level>` entry of `claude --help`. The list sits in parentheses and
    /// wraps onto the next line: `(low, medium, high, xhigh, max)`. [] when there is no such entry.
    /// Tokens that fail `AutomationOptions.isValidEffort` are dropped (they get typed into a shell).
    public static func parseEfforts(helpOutput: String) -> [String] {
        let lines = helpOutput.split(separator: "\n", omittingEmptySubsequences: false)
        guard let start = lines.firstIndex(where: { $0.contains("--effort") }) else { return [] }
        var entry = String(lines[start])
        for line in lines[(start + 1)...] {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("-") { break }
            entry += " " + line
        }
        guard let open = entry.firstIndex(of: "("), let close = entry[open...].firstIndex(of: ")") else { return [] }
        return entry[entry.index(after: open)..<close]
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter(AutomationOptions.isValidEffort)
    }

    /// Effort levels of the installed `claude`, cached per binary path like `current`. Runs
    /// `claude --help` with no lock held; call off the main thread. Nil when unavailable.
    public static func currentEfforts(force: Bool = false, resolveExecutable: (String) -> String? = AgyModelCatalog.defaultResolve) -> [String]? {
        guard let link = resolveExecutable("claude") else { return nil }
        let binary = URL(fileURLWithPath: link).resolvingSymlinksInPath().path
        lock.lock()
        let hit = cachedEfforts
        lock.unlock()
        if !force, let hit, hit.binary == binary { return hit.efforts }
        let result = ProcessRunner.run(executable: binary, arguments: ["--help"], timeout: 15)
        guard !result.isTimedOut, result.exitCode != -1 else { return nil }
        let efforts = parseEfforts(helpOutput: result.stdout)
        guard !efforts.isEmpty else { return nil }
        lock.lock(); cachedEfforts = (binary, efforts); lock.unlock()
        return efforts
    }
}
