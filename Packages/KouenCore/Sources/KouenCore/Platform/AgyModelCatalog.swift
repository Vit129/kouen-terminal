import Foundation

/// agy's `/model` choices, read from `agy models` instead of a hand-copied list so a model agy adds
/// shows up on the phone without a Kouen release. Cached for a while: the call hits the network.
public enum AgyModelCatalog {
    public struct Catalog: Equatable, Sendable {
        /// (base name for `/model`, display label), in `agy models` order.
        public var models: [[String]]
        public var efforts: [String]
        public init(models: [[String]], efforts: [String]) { self.models = models; self.efforts = efforts }
    }

    private static let effortOrder = ["low", "medium", "high", "xhigh", "max"]
    /// Guards `cached` only, never held across the subprocess.
    private static let lock = NSLock()
    /// Serializes refreshes so concurrent first calls share one `agy models` run.
    private static let loadLock = NSLock()
    nonisolated(unsafe) private static var cached: (catalog: Catalog, at: Date)?
    static let ttl: TimeInterval = 10 * 60

    /// `agy models` prints `gemini-3.8-flash-high<TAB>Gemini 3.8 Flash (High)` per model×effort.
    /// Folds those into base names (what `/model` takes) plus the set of efforts seen.
    public static func parse(_ output: String) -> Catalog {
        var models: [[String]] = [], seen = Set<String>(), efforts = Set<String>()
        for line in output.split(separator: "\n") {
            let cols = line.split(separator: "\t", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard cols.count == 2, !cols[0].isEmpty else { continue }
            var id = cols[0], label = cols[1]
            if let effort = effortOrder.first(where: { id.hasSuffix("-" + $0) }) {
                efforts.insert(effort)
                id.removeLast(effort.count + 1)
                if let paren = label.range(of: " (", options: .backwards) { label = String(label[..<paren.lowerBound]) }
            }
            if seen.insert(id).inserted { models.append([id, label]) }
        }
        return Catalog(models: models, efforts: effortOrder.filter(efforts.contains))
    }

    /// The cached catalog, refreshed by running `agy models` when stale or when `force` is set
    /// (the picker's refresh button). Blocks (call off the main thread); nil when agy isn't
    /// installed or prints nothing usable.
    public static func current(force: Bool = false, resolveExecutable: (String) -> String? = defaultResolve) -> Catalog? {
        func fresh() -> Catalog? {
            lock.lock(); defer { lock.unlock() }
            guard !force, let cached, Date().timeIntervalSince(cached.at) < ttl else { return nil }
            return cached.catalog
        }
        if let hit = fresh() { return hit }
        let started = Date()
        loadLock.lock(); defer { loadLock.unlock() }
        // A caller that waited on loadLock reuses the run that just finished, even when forcing.
        lock.lock()
        if let cached, cached.at >= started { lock.unlock(); return cached.catalog }
        if !force, let cached, Date().timeIntervalSince(cached.at) < ttl { lock.unlock(); return cached.catalog }
        let stale = cached?.catalog
        lock.unlock()
        guard let bin = resolveExecutable("agy"), let catalog = load(executable: bin) else { return stale }
        lock.lock(); cached = (catalog, Date()); lock.unlock()
        return catalog
    }

    /// GUI apps get a minimal PATH, so check the usual install prefixes before `which`.
    public static func defaultResolve(_ name: String) -> String? {
        let home = NSHomeDirectory()
        let candidates = ["/.local/bin/", "/.volta/bin/"].map { home + $0 + name }
            + ["/opt/homebrew/bin/", "/usr/local/bin/", "/usr/bin/"].map { $0 + name }
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return found }
        let result = ProcessRunner.run(executable: "/usr/bin/which", arguments: [name], timeout: 5)
        let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isSuccess && FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    public static func load(executable: String) -> Catalog? {
        let result = ProcessRunner.run(executable: executable, arguments: ["models"], timeout: 15)
        guard !result.isTimedOut, result.exitCode != -1 else { return nil }
        let catalog = parse(result.stdout)
        return catalog.models.isEmpty ? nil : catalog
    }
}
