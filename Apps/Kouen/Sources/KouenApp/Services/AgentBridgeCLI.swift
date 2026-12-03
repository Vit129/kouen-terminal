import Foundation
import KouenCore

enum AgentBridgeCLI {
    static let missingCLIError =
        "agent-bridge CLI not found. Install agent-bridge on PATH, or set AGENT_BRIDGE_BIN or agentBridgePath in settings."

    nonisolated static func resolve(
        settingsPath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        if let configured = settingsPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty {
            let expanded = (configured as NSString).expandingTildeInPath
            return isExecutable(expanded) ? expanded : nil
        }

        if let envOverride = environment["AGENT_BRIDGE_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envOverride.isEmpty {
            let expanded = (envOverride as NSString).expandingTildeInPath
            return isExecutable(expanded) ? expanded : nil
        }

        var searchDirs: [String] = []
        if let pathEnv = environment["PATH"] {
            searchDirs.append(contentsOf: pathEnv.split(separator: ":").map(String.init).filter { !$0.isEmpty })
        }
        searchDirs.append(contentsOf: [
            homeDirectory + "/.local/bin",
            homeDirectory + "/.volta/bin",
        ])
        searchDirs.append(contentsOf: ProcessRunner.standardBinSearchPaths)

        var seen = Set<String>()
        for dir in searchDirs where seen.insert(dir).inserted {
            let candidate = (dir as NSString).appendingPathComponent("agent-bridge")
            if isExecutable(candidate) {
                return candidate
            }
        }
        return nil
    }
}
