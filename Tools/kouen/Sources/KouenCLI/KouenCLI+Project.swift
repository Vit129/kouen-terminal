import Foundation
import KouenCore

extension KouenCLI {
    /// Manages trusted repository `kouen.json` script hashes:
    /// `kouen-cli project trust [<path>]` | `untrust [<path>]` | `list [--json]`
    static func handleProject(_ args: [String]) throws -> Int32 {
        let store = ProjectTrustStore.shared
        let sub = args.count > 1 ? args[1] : "list"
        let jsonOutput = args.contains("--json")
        let positionals = positionalArgs(Array(args.dropFirst()), skippingValuesFor: [])

        switch sub {
        case "list":
            let entries = store.list()
            if jsonOutput {
                print(try JSONOutputFormatter.encode(entries, pretty: args.contains("--pretty")))
            } else if entries.isEmpty {
                print("No trusted repositories. Trust one with: kouen-cli project trust <path>")
            } else {
                for entry in entries {
                    print("\(entry.repoPath)\t\(entry.sha256)")
                }
            }
            return 0

        case "trust":
            let rawPath = positionals.first ?? FileManager.default.currentDirectoryPath
            do {
                let entry = try store.trust(repoPath: rawPath)
                if jsonOutput {
                    print(try JSONOutputFormatter.encode(entry, pretty: args.contains("--pretty")))
                } else {
                    print("Trusted \(entry.repoPath) (sha256: \(entry.sha256))")
                }
                return 0
            } catch {
                fputs("kouen-cli project trust: \(error.localizedDescription)\n", kouenStderr)
                return 1
            }

        case "untrust":
            let rawPath = positionals.first ?? FileManager.default.currentDirectoryPath
            let canonical = ProjectTrustStore.canonicalRepoPath(rawPath)
            let removed = store.untrust(repoPath: canonical)
            if jsonOutput {
                print(try JSONOutputFormatter.encode(["repoPath": canonical, "removed": removed ? "true" : "false"]))
            } else if removed {
                print("Untrusted \(canonical)")
            } else {
                print("Not trusted: \(canonical)")
            }
            return 0

        default:
            fputs("Usage: kouen-cli project <trust [<path>]|untrust [<path>]|list [--json]>\n", kouenStderr)
            return 64
        }
    }
}
