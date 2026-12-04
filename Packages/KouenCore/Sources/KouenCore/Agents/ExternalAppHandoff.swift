import Foundation

/// Pure helpers for handing off a session's working directory and resume command
/// to any external macOS application specified by name.
public enum ExternalAppHandoff: Sendable {
    public static var defaultSearchDirectories: [URL] {
        [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
        ]
    }

    /// Builds a shell command that enters `cwd` (if present) and runs `resumeCommand` (if present).
    public static func buildShellCommand(cwd: String?, resumeCommand: String?) -> String? {
        let cleanCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCmd = resumeCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCwd = cleanCwd.map { !$0.isEmpty } ?? false
        let hasCmd = cleanCmd.map { !$0.isEmpty } ?? false

        switch (hasCwd, hasCmd) {
        case (true, true):
            return "cd \(shellQuote(cleanCwd!)) && \(cleanCmd!)"
        case (false, true):
            return cleanCmd!
        case (true, false):
            return "cd \(shellQuote(cleanCwd!))"
        case (false, false):
            return nil
        }
    }

    /// Builds arguments for `/usr/bin/open` targeting any app by `appName` and optional `cwd`.
    public static func buildOpenArguments(appName: String, cwd: String?) -> [String]? {
        let cleanApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanApp.isEmpty else { return nil }
        var args = ["-a", cleanApp]
        if let cleanCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanCwd.isEmpty {
            args.append(cleanCwd)
        }
        return args
    }

    /// Returns installed app names from `candidates` found in `searchDirectories`, preserving order.
    public static func discoverInstalledApps(
        candidates: [String],
        searchDirectories: [URL] = defaultSearchDirectories,
        fileManager: FileManager = .default
    ) -> [String] {
        var seen = Set<String>()
        var installed: [String] = []
        for rawName in candidates {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            let bundleName = name.hasSuffix(".app") ? name : "\(name).app"
            let found = searchDirectories.contains { dir in
                let candidateURL = dir.appendingPathComponent(bundleName, isDirectory: true)
                var isDir: ObjCBool = false
                return fileManager.fileExists(atPath: candidateURL.path, isDirectory: &isDir) && isDir.boolValue
            }
            if found {
                installed.append(name)
            }
        }
        return installed
    }

    /// Returns the most recent matching history record (by `updatedAt`) for a tab's
    /// working directory / base `cwd` and optional `agentKind`.
    public static func latestMatchingRecord(
        in records: [AgentSessionRecord],
        cwd: String,
        fallbackCwd: String? = nil,
        agentKind: AgentKind? = nil
    ) -> AgentSessionRecord? {
        records
            .filter { rec in
                let samePath = rec.projectPath == cwd || (fallbackCwd.map { rec.projectPath == $0 } ?? false)
                if let agentKind {
                    return samePath && rec.agentKind == agentKind
                }
                return samePath
            }
            .max(by: { $0.updatedAt < $1.updatedAt })
    }

    private static func shellQuote(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }
}
