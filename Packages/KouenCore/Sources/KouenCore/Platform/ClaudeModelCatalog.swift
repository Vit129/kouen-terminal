import Foundation
import KouenIPC

/// Claude Code has no `models` command, but its binary carries the model ids it knows. Taking the
/// newest id per family from the installed binary means a Claude Code update brings new models
/// into Kouen's pickers without a Kouen release.
public enum ClaudeModelCatalog {
    /// Picker order: most capable first.
    public static let families = ["fable", "opus", "sonnet", "haiku"]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: (binary: String, models: [String])?
    nonisolated(unsafe) private static var cachedEfforts: (binary: String, efforts: [String])?

    /// Newest `claude-<family>-<major>[-<minor>]` per family, in `families` order. Dated snapshot
    /// ids (`claude-opus-4-20250514`) don't match, so each family resolves to its current alias.
    public static func newestPerFamily(_ ids: some Sequence<String>) -> [String] {
        var best: [String: (version: [Int], id: String)] = [:]
        for id in ids {
            let parts = id.split(separator: "-").map(String.init)
            guard (3...4).contains(parts.count), parts[0] == "claude", families.contains(parts[1]) else { continue }
            let numbers = parts.dropFirst(2).compactMap { $0.count <= 2 ? Int($0) : nil }
            guard numbers.count == parts.count - 2 else { continue }
            let version = numbers.count == 1 ? numbers + [0] : numbers
            if let current = best[parts[1]], !current.version.lexicographicallyPrecedes(version) { continue }
            best[parts[1]] = (version, id)
        }
        return families.compactMap { best[$0]?.id }
    }

    /// Every `claude-[a-z0-9-]+` token in `data`.
    public static func ids(in data: Data) -> Set<String> {
        let prefix = Array("claude-".utf8)
        var found = Set<String>()
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            var offset = 0
            while offset < raw.count,
                  let hit = memmem(bytes + offset, raw.count - offset, prefix, prefix.count) {
                let start = bytes.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                var end = start + prefix.count
                while end < raw.count, end - start < 40 {
                    let b = bytes[end]
                    guard (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2D else { break }
                    end += 1
                }
                let token = String(decoding: UnsafeBufferPointer(start: bytes + start, count: end - start), as: UTF8.self)
                found.insert(token.hasSuffix("-") ? String(token.dropLast()) : token)
                offset = end
            }
        }
        return found
    }

    /// Models from the installed `claude`, cached per binary path (an update installs a new path).
    /// Blocks while scanning the binary: call off the main thread. Nil when it can't be read.
    public static func current(force: Bool = false, resolveExecutable: (String) -> String? = AgyModelCatalog.defaultResolve) -> [String]? {
        guard let link = resolveExecutable("claude") else { return nil }
        let binary = URL(fileURLWithPath: link).resolvingSymlinksInPath().path
        lock.lock(); defer { lock.unlock() }
        if !force, let cached, cached.binary == binary { return cached.models }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: binary), options: .alwaysMapped) else { return nil }
        let models = newestPerFamily(ids(in: data))
        guard !models.isEmpty else { return nil }
        cached = (binary, models)
        return models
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
